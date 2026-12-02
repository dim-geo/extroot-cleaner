#!/bin/sh
# extroot-cleaner.sh - OpenWrt Post-Sysupgrade Extroot Cleaner
#
# Safely inspects OpenWrt extroot (/overlay or /mnt/*) after sysupgrade,
# detecting stale/duplicate/broken ELF binaries, .so shared libraries,
# mismatched .ko kernel modules, OverlayFS whiteouts hiding /rom binaries,
# stale .extroot-uuid markers, and split-brain opkg/apk package metadata.
#
# Default mode is DRY-RUN (prints what would be deleted). Pass --clean to apply.
# Strictly POSIX /bin/sh + BusyBox awk compatible; requires zero extra packages.

set -u

PROG_NAME=$(basename "$0")
VERSION="1.0.0"

# CLI defaults
DO_CLEAN=0
ROM_DIR="/rom"
EXTROOT_OVERRIDE=""
FEEDS_OVERRIDE=""
OFFLINE_MODE=0
STRICT_FEEDS=0
MAX_PKG_SIZE=15728640
BACKUP_FILE=""
CLEAN_WHITEOUTS=1
CLEAN_KMOD=1
CLEAN_UUID=1
CLEAN_PKGDB=1
VERBOSE=0

# Testability overrides (default to standard OpenWrt paths in production)
PROC_MOUNTS="${EXTROOTCLEANER_PROC_MOUNTS:-/proc/mounts}"
FSTAB_FILE="${EXTROOTCLEANER_FSTAB:-/etc/config/fstab}"
OVERLAY_MOUNT_DIR="${EXTROOTCLEANER_OVERLAY_DIR:-/overlay}"
MNT_BASE_DIR="${EXTROOTCLEANER_MNT_DIR:-/mnt}"
WHITEOUT_TEST_FILE="${EXTROOTCLEANER_TEST_WHITEOUTS:-}"

TAB=$(printf '\t')
US=$(printf '\037')

TMP_DIR=""
# shellcheck disable=SC2317,SC2329
cleanup_tmp() {
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup_tmp EXIT INT TERM HUP

log_info() {
    printf '[INFO] %s\n' "$*"
}

log_warn() {
    printf '[WARN] %s\n' "$*" >&2
}

log_err() {
    printf '[ERROR] %s\n' "$*" >&2
}

usage() {
    cat <<EOF
Usage: $PROG_NAME [OPTIONS]

OpenWrt post-sysupgrade extroot leftover cleaner (v$VERSION).
Verifies if /overlay points to extroot (otherwise checks /mnt and /mnt/*).
By default runs in DRY-RUN mode and only prints what would be deleted.

Modes:
  (default)                Dry-run: print all items that would be deleted
  --clean                  Actually delete flagged items & reconcile metadata

Options:
  --extroot <dir>          Explicitly specify mounted extroot directory
  --rom <dir>              Override /rom baseline directory (default: /rom)
  --feeds <file>           Override package feed list file
  --offline                Skip online package feed & .ipk/.apk hash checks
  --strict-feeds           Also clean extroot-only binaries older than feed
  --max-pkg-size <size>    Max .ipk/.apk download size in bytes, K, or M (default: 15M)
  --backup <file.tgz>      Create backup archive before --clean deletes files
  --no-whiteouts           Do not clean OverlayFS whiteouts hiding /rom binaries/libs
  --no-kmod                Do not clean mismatched kernel modules (.ko)
  --no-uuid                Do not remove mismatched .extroot-uuid markers
  --no-pkgdb               Do not reconcile upper opkg/apk package databases
  -v, --verbose            Show kept extroot-only binaries/packages & details
  -h, --help               Show this help message and exit
EOF
}

parse_size_bytes() {
    ps_val="$1"
    case "$ps_val" in
        *[Mm])
            ps_num=${ps_val%[Mm]}
            printf '%s\n' "$((ps_num * 1048576))"
            ;;
        *[Kk])
            ps_num=${ps_val%[Kk]}
            printf '%s\n' "$((ps_num * 1024))"
            ;;
        *[0-9])
            printf '%s\n' "$ps_val"
            ;;
        *)
            return 1
            ;;
    esac
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --clean)
                DO_CLEAN=1
                ;;
            --extroot)
                [ $# -ge 2 ] || { log_err "--extroot requires a directory argument"; exit 2; }
                EXTROOT_OVERRIDE="$2"
                shift
                ;;
            --extroot=*)
                EXTROOT_OVERRIDE="${1#*=}"
                ;;
            --rom)
                [ $# -ge 2 ] || { log_err "--rom requires a directory argument"; exit 2; }
                ROM_DIR="$2"
                shift
                ;;
            --rom=*)
                ROM_DIR="${1#*=}"
                ;;
            --feeds)
                [ $# -ge 2 ] || { log_err "--feeds requires a file argument"; exit 2; }
                FEEDS_OVERRIDE="$2"
                shift
                ;;
            --feeds=*)
                FEEDS_OVERRIDE="${1#*=}"
                ;;
            --offline)
                OFFLINE_MODE=1
                ;;
            --strict-feeds)
                STRICT_FEEDS=1
                ;;
            --max-pkg-size)
                [ $# -ge 2 ] || { log_err "--max-pkg-size requires a size argument"; exit 2; }
                MAX_PKG_SIZE=$(parse_size_bytes "$2") || { log_err "Invalid size: $2"; exit 2; }
                shift
                ;;
            --max-pkg-size=*)
                MAX_PKG_SIZE=$(parse_size_bytes "${1#*=}") || { log_err "Invalid size: ${1#*=}"; exit 2; }
                ;;
            --backup)
                [ $# -ge 2 ] || { log_err "--backup requires a file path"; exit 2; }
                BACKUP_FILE="$2"
                shift
                ;;
            --backup=*)
                BACKUP_FILE="${1#*=}"
                ;;
            --no-whiteouts)
                CLEAN_WHITEOUTS=0
                ;;
            --no-kmod)
                CLEAN_KMOD=0
                ;;
            --no-uuid)
                CLEAN_UUID=0
                ;;
            --no-pkgdb)
                CLEAN_PKGDB=0
                ;;
            -v|--verbose)
                VERBOSE=1
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_err "Unknown argument: $1"
                usage >&2
                exit 2
                ;;
        esac
        shift
    done

    ROM_DIR=${ROM_DIR%/}
    [ -n "$ROM_DIR" ] || ROM_DIR="/"
    if [ -n "$EXTROOT_OVERRIDE" ]; then
        EXTROOT_OVERRIDE=${EXTROOT_OVERRIDE%/}
        [ -n "$EXTROOT_OVERRIDE" ] || EXTROOT_OVERRIDE="/"
    fi
}

# ---------------------------------------------------------------------------
# Stage 0: Startup Tool & /rom Readiness Check
# ---------------------------------------------------------------------------
HASH_CMD=""
HEX_CMD=""
ROM_MUSL_LDSO=""
LDD_CMD=""
FETCH_CMD=""
PKG_MGR="none"

check_required_tools() {
    if [ ! -d "$ROM_DIR" ]; then
        log_err "ROM baseline directory '$ROM_DIR' does not exist."
        exit 2
    fi

    # Prefer pristine /rom binaries so corrupted /overlay/upper binaries cannot break us
    if [ -d "$ROM_DIR/bin" ] && [ -x "$ROM_DIR/bin/busybox" ]; then
        PATH="$ROM_DIR/bin:$ROM_DIR/sbin:$ROM_DIR/usr/bin:$ROM_DIR/usr/sbin:$PATH"
        export PATH
    fi

    crt_missing=""
    for crt_cmd in awk sed grep find sort tr cut head wc ls rm mv mkdir rmdir \
                   readlink dirname basename sync mktemp tar gzip strings; do
        if ! command -v "$crt_cmd" >/dev/null 2>&1; then
            crt_missing="$crt_missing $crt_cmd"
        fi
    done

    if command -v sha256sum >/dev/null 2>&1; then
        HASH_CMD="sha256sum"
    elif command -v md5sum >/dev/null 2>&1; then
        HASH_CMD="md5sum"
        if [ "$OFFLINE_MODE" -eq 0 ]; then
            log_warn "sha256sum not found (using md5sum locally); disabling online .ipk SHA256 verification."
            OFFLINE_MODE=1
        fi
    else
        crt_missing="$crt_missing sha256sum/md5sum"
    fi

    if command -v hexdump >/dev/null 2>&1; then
        HEX_CMD="hexdump"
    elif command -v od >/dev/null 2>&1 && command -v dd >/dev/null 2>&1; then
        HEX_CMD="od"
    else
        crt_missing="$crt_missing hexdump"
    fi

    ROM_MUSL_LDSO=""
    for crt_ld in "$ROM_DIR"/lib/ld-musl-*.so.1; do
        if [ -f "$crt_ld" ] && [ -x "$crt_ld" ]; then
            ROM_MUSL_LDSO="$crt_ld"
            break
        fi
    done
    if [ -z "$ROM_MUSL_LDSO" ] && [ "$ROM_DIR" = "/rom" ]; then
        for crt_ld in /lib/ld-musl-*.so.1; do
            if [ -f "$crt_ld" ] && [ -x "$crt_ld" ]; then
                ROM_MUSL_LDSO="$crt_ld"
                break
            fi
        done
    fi
    if [ -z "$ROM_MUSL_LDSO" ]; then
        if command -v ldd >/dev/null 2>&1; then
            LDD_CMD=$(command -v ldd)
        else
            crt_missing="$crt_missing ld-musl/ldd"
        fi
    fi

    if [ -n "$crt_missing" ]; then
        log_err "Missing required OpenWrt base tools:$crt_missing"
        exit 2
    fi

    # Detect active package manager from /rom first
    if [ -f "$ROM_DIR/lib/apk/db/installed" ]; then
        PKG_MGR="apk"
    elif [ -f "$ROM_DIR/usr/lib/opkg/status" ] || [ -d "$ROM_DIR/usr/lib/opkg/info" ]; then
        PKG_MGR="opkg"
    elif command -v apk >/dev/null 2>&1; then
        PKG_MGR="apk"
    elif command -v opkg >/dev/null 2>&1; then
        PKG_MGR="opkg"
    else
        PKG_MGR="none"
        log_warn "Neither opkg nor apk database found in $ROM_DIR; package-DB rules will be skipped."
    fi

    # Detect HTTP/HTTPS fetcher for online feed stage
    FETCH_CMD=""
    if [ -x "$ROM_DIR/bin/uclient-fetch" ]; then
        FETCH_CMD="$ROM_DIR/bin/uclient-fetch"
    elif command -v uclient-fetch >/dev/null 2>&1; then
        FETCH_CMD=$(command -v uclient-fetch)
    elif command -v wget >/dev/null 2>&1; then
        FETCH_CMD=$(command -v wget)
    elif command -v curl >/dev/null 2>&1; then
        FETCH_CMD=$(command -v curl)
    fi

    # Check if /rom has /sbin/block (block-mount) needed by OpenWrt preinit to mount extroot
    if [ ! -x "$ROM_DIR/sbin/block" ]; then
        if [ "$ROM_DIR" = "/rom" ] || [ "${EXTROOTCLEANER_WARN_MISSING_BLOCK:-0}" = "1" ]; then
            log_warn "$ROM_DIR/sbin/block ('block-mount') is missing from /rom! OpenWrt preinit cannot auto-mount extroot at boot until block-mount and filesystem kmods are installed."
        fi
    fi
}

# Helper: compute digest of a file
file_hash() {
    "$HASH_CMD" "$1" 2>/dev/null | awk '{print $1; exit}'
}

file_sha256() {
    sha256sum "$1" 2>/dev/null | awk '{print $1; exit}'
}

file_size_bytes() {
    wc -c < "$1" 2>/dev/null | tr -d ' \t\r\n'
}

# Read first 20 bytes of a file as 40 lowercase hex characters
read_elf_header_hex() {
    if [ "$HEX_CMD" = "hexdump" ]; then
        hexdump -v -n 20 -e '20/1 "%02x" "\n"' "$1" 2>/dev/null | head -n 1 | tr 'A-F' 'a-f'
    else
        dd if="$1" bs=1 count=20 2>/dev/null | od -An -tx1 -v 2>/dev/null | tr -d ' \t\r\n' | tr 'A-F' 'a-f'
    fi
}

# Fetch URL (supports file://, uclient-fetch, wget, curl)
fetch_url() {
    fu_url="$1"
    fu_dest="$2"
    case "$fu_url" in
        file://*)
            fu_path="${fu_url#file://}"
            [ -r "$fu_path" ] && cp "$fu_path" "$fu_dest" 2>/dev/null
            return $?
            ;;
    esac
    if [ -z "$FETCH_CMD" ]; then
        return 1
    fi
    case "$FETCH_CMD" in
        *curl)
            "$FETCH_CMD" -fsSL --connect-timeout 5 --max-time 30 -o "$fu_dest" "$fu_url" 2>/dev/null
            ;;
        *uclient-fetch)
            if [ -d "$ROM_DIR/lib" ] && [ "$ROM_DIR" = "/rom" ]; then
                LD_LIBRARY_PATH="$ROM_DIR/lib:$ROM_DIR/usr/lib" "$FETCH_CMD" -q -T 5 -O "$fu_dest" "$fu_url" 2>/dev/null
            else
                "$FETCH_CMD" -q -T 5 -O "$fu_dest" "$fu_url" 2>/dev/null
            fi
            ;;
        *)
            "$FETCH_CMD" -q -T 5 -O "$fu_dest" "$fu_url" 2>/dev/null
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Stage 1: Verify if /overlay points to extroot; otherwise check /mnt & /mnt/*
# ---------------------------------------------------------------------------
EXTROOT_DIR=""
UPPER_DIR=""
EXTROOT_MODE=""
EXTROOT_DEV=""
EXTROOT_FSTYPE=""

parse_fstab_extroot() {
    FSTAB_UUID=""
    FSTAB_LABEL=""
    FSTAB_DEVICE=""
    [ -r "$FSTAB_FILE" ] || return 0

    eval "$(awk '
        function trim_quotes(s) {
            gsub(/^[ \t]+|[ \t]+$/, "", s)
            if ((substr(s, 1, 1) == "\047" && substr(s, length(s), 1) == "\047") ||
                (substr(s, 1, 1) == "\"" && substr(s, length(s), 1) == "\"")) {
                s = substr(s, 2, length(s) - 2)
            }
            return s
        }
        function flush_sec() {
            if (in_mount && target == "/overlay" && enabled != "0") {
                gsub(/[^A-Za-z0-9_.:\/-]/, "", uuid)
                gsub(/[^A-Za-z0-9_.:\/-]/, "", label)
                gsub(/[^A-Za-z0-9_.:\/-]/, "", device)
                printf "FSTAB_UUID=\"%s\"\nFSTAB_LABEL=\"%s\"\nFSTAB_DEVICE=\"%s\"\n", uuid, label, device
                found = 1
            }
        }
        /^config[ \t]+/ {
            if (!found) flush_sec()
            in_mount = ($2 == "mount" || $2 == "\047mount\047" || $2 == "\"mount\"")
            target = ""; uuid = ""; label = ""; device = ""; enabled = "1"
            next
        }
        in_mount && /^[ \t]*option[ \t]+/ {
            key = $2
            sub(/^[ \t]*option[ \t]+[^ \t]+[ \t]+/, "")
            val = trim_quotes($0)
            if (key == "target") target = val
            else if (key == "uuid") uuid = val
            else if (key == "label") label = val
            else if (key == "device") device = val
            else if (key == "enabled") enabled = val
        }
        END {
            if (!found) flush_sec()
        }
    ' "$FSTAB_FILE")"
}

collect_block_info() {
    : > "$TMP_DIR/block_info.tsv"
    if [ -n "${EXTROOTCLEANER_BLOCK_INFO_FILE:-}" ] && [ -r "$EXTROOTCLEANER_BLOCK_INFO_FILE" ]; then
        cat "$EXTROOTCLEANER_BLOCK_INFO_FILE" > "$TMP_DIR/block_raw.txt"
    elif [ -x "$ROM_DIR/sbin/block" ]; then
        "$ROM_DIR/sbin/block" info > "$TMP_DIR/block_raw.txt" 2>/dev/null || true
    elif command -v block >/dev/null 2>&1; then
        block info > "$TMP_DIR/block_raw.txt" 2>/dev/null || true
    else
        return 0
    fi

    awk '
        /^[\/A-Za-z0-9_.-]+:/ {
            dev = $1
            sub(/:$/, "", dev)
            uuid = ""; label = ""; type = ""
            if (match($0, /UUID="[^"]*"/)) {
                uuid = substr($0, RSTART + 6, RLENGTH - 7)
            }
            if (match($0, /LABEL="[^"]*"/)) {
                label = substr($0, RSTART + 7, RLENGTH - 8)
            }
            if (match($0, /TYPE="[^"]*"/)) {
                type = substr($0, RSTART + 6, RLENGTH - 7)
            }
            printf "%s\t%s\t%s\t%s\n", dev, uuid, label, type
        }
    ' "$TMP_DIR/block_raw.txt" > "$TMP_DIR/block_info.tsv"
}

is_block_extroot_fstype() {
    case "$1" in
        ext2|ext3|ext4|f2fs|btrfs|xfs|vfat|exfat)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

is_internal_flash_dev() {
    ifd_dev="$1"
    case "$ifd_dev" in
        /dev/mtd*|mtd*|ubi*|/dev/ubi*|tmpfs|ramfs|none|overlay|overlayfs|rootfs_data|/dev/root)
            return 0
            ;;
    esac
    # Check if block info labels this partition as internal OpenWrt rootfs_data
    if [ -s "$TMP_DIR/block_info.tsv" ]; then
        ifd_label=$(awk -F '\t' -v d="$ifd_dev" '$1 == d {print $3; exit}' "$TMP_DIR/block_info.tsv")
        if [ "$ifd_label" = "rootfs_data" ]; then
            if [ -n "$FSTAB_DEVICE" ] && [ "$FSTAB_DEVICE" = "$ifd_dev" ]; then
                return 1
            fi
            return 0
        fi
    fi
    return 1
}

dev_matches_fstab() {
    dmf_dev="$1"
    [ -n "$FSTAB_UUID$FSTAB_LABEL$FSTAB_DEVICE" ] || return 1
    if [ -n "$FSTAB_DEVICE" ] && [ "$dmf_dev" = "$FSTAB_DEVICE" ]; then
        return 0
    fi
    if [ -s "$TMP_DIR/block_info.tsv" ]; then
        dmf_row=$(awk -F '\t' -v d="$dmf_dev" '$1 == d {print $2 "\t" $3; exit}' "$TMP_DIR/block_info.tsv")
        if [ -n "$dmf_row" ]; then
            dmf_uuid=${dmf_row%%"$TAB"*}
            dmf_label=${dmf_row#*"$TAB"}
            if [ -n "$FSTAB_UUID" ] && [ "$dmf_uuid" = "$FSTAB_UUID" ]; then
                return 0
            fi
            if [ -n "$FSTAB_LABEL" ] && [ "$dmf_label" = "$FSTAB_LABEL" ]; then
                return 0
            fi
        fi
    fi
    return 1
}

detect_extroot_target() {
    parse_fstab_extroot
    collect_block_info

    if [ -n "$EXTROOT_OVERRIDE" ]; then
        if [ ! -d "$EXTROOT_OVERRIDE" ]; then
            log_err "Specified --extroot directory '$EXTROOT_OVERRIDE' does not exist."
            exit 1
        fi
        if [ ! -d "$EXTROOT_OVERRIDE/upper" ]; then
            log_err "Specified --extroot '$EXTROOT_OVERRIDE' does not contain an 'upper/' overlay directory."
            exit 1
        fi
        EXTROOT_DIR="$EXTROOT_OVERRIDE"
        UPPER_DIR="$EXTROOT_DIR/upper"
        if [ "$EXTROOT_DIR" = "$OVERLAY_MOUNT_DIR" ]; then
            EXTROOT_MODE="LIVE"
        else
            EXTROOT_MODE="OFFLINE"
        fi
        EXTROOT_DEV="manual-override"
        EXTROOT_FSTYPE="override"
        return 0
    fi

    if [ ! -r "$PROC_MOUNTS" ]; then
        log_err "Cannot read mount table '$PROC_MOUNTS'."
        exit 1
    fi

    # Normalize /proc/mounts decoding \040 escapes
    awk '{
        mp = $2
        gsub(/\\040/, " ", mp)
        printf "%s\t%s\t%s\n", $1, mp, $3
    }' "$PROC_MOUNTS" > "$TMP_DIR/mounts.tsv"

    # 1. Check /overlay
    ov_line=$(awk -F '\t' -v target="$OVERLAY_MOUNT_DIR" '$2 == target {line = $0} END {if (line != "") print line}' "$TMP_DIR/mounts.tsv")
    if [ -n "$ov_line" ]; then
        ov_dev=$(printf '%s\n' "$ov_line" | cut -f1)
        ov_fstype=$(printf '%s\n' "$ov_line" | cut -f3)
        if ! is_internal_flash_dev "$ov_dev" && is_block_extroot_fstype "$ov_fstype" && [ -d "$OVERLAY_MOUNT_DIR/upper" ]; then
            EXTROOT_DIR="$OVERLAY_MOUNT_DIR"
            UPPER_DIR="$EXTROOT_DIR/upper"
            EXTROOT_MODE="LIVE"
            EXTROOT_DEV="$ov_dev"
            EXTROOT_FSTYPE="$ov_fstype"
            log_info "Verified $OVERLAY_MOUNT_DIR points to active extroot ($ov_dev, $ov_fstype)."
            return 0
        fi
        log_info "$OVERLAY_MOUNT_DIR is NOT extroot (dev=$ov_dev, fstype=$ov_fstype); checking $MNT_BASE_DIR..."
    else
        log_info "$OVERLAY_MOUNT_DIR is not mounted as extroot; checking $MNT_BASE_DIR..."
    fi

    # 2. Check /mnt and immediate subdirectories /mnt/*
    : > "$TMP_DIR/mnt_candidates.tsv"
    while IFS="$TAB" read -r m_dev m_mp m_fstype; do
        [ -n "$m_mp" ] || continue
        case "$m_mp" in
            "$MNT_BASE_DIR"|"$MNT_BASE_DIR"/*)
                # Restrict to /mnt itself or immediate /mnt/<child>
                m_rel="${m_mp#"$MNT_BASE_DIR"}"
                m_rel="${m_rel#/}"
                case "$m_rel" in
                    */*) continue ;;
                esac
                if ! is_internal_flash_dev "$m_dev" && is_block_extroot_fstype "$m_fstype" && [ -d "$m_mp/upper" ]; then
                    m_pref=0
                    if dev_matches_fstab "$m_dev"; then
                        m_pref=1
                    fi
                    printf '%s\t%s\t%s\t%s\n' "$m_pref" "$m_mp" "$m_dev" "$m_fstype" >> "$TMP_DIR/mnt_candidates.tsv"
                fi
                ;;
        esac
    done < "$TMP_DIR/mounts.tsv"

    if [ ! -s "$TMP_DIR/mnt_candidates.tsv" ]; then
        log_err "No mounted extroot filesystem (with upper/ directory) found at $OVERLAY_MOUNT_DIR, $MNT_BASE_DIR, or $MNT_BASE_DIR/*."
        log_err "Mount your extroot partition under $MNT_BASE_DIR (e.g. 'mount /dev/sda1 /mnt') and re-run."
        exit 1
    fi

    # Prefer fstab-matched mount if multiple exist
    best_row=$(sort -t "$TAB" -k1,1nr "$TMP_DIR/mnt_candidates.tsv" | head -n 1)
    pref_count=$(awk -F '\t' '$1 == 1 {c++} END {print c+0}' "$TMP_DIR/mnt_candidates.tsv")
    total_count=$(wc -l < "$TMP_DIR/mnt_candidates.tsv" | tr -d ' ')
    if [ "$total_count" -gt 1 ] && [ "$pref_count" -ne 1 ]; then
        log_err "Multiple mounted extroot candidates found under $MNT_BASE_DIR; pass --extroot <dir> to choose one:"
        awk -F '\t' '{printf "  - %s (%s, %s)\n", $2, $3, $4}' "$TMP_DIR/mnt_candidates.tsv" >&2
        exit 1
    fi

    EXTROOT_DIR=$(printf '%s\n' "$best_row" | cut -f2)
    EXTROOT_DEV=$(printf '%s\n' "$best_row" | cut -f3)
    EXTROOT_FSTYPE=$(printf '%s\n' "$best_row" | cut -f4)
    UPPER_DIR="$EXTROOT_DIR/upper"
    EXTROOT_MODE="OFFLINE"
    log_info "Found offline extroot mounted at $EXTROOT_DIR ($EXTROOT_DEV, $EXTROOT_FSTYPE)."
}

# ---------------------------------------------------------------------------
# Stage 2: Inspect /rom Baseline (ELF Arch, Kernel Vermagic, Release, .so Map)
# ---------------------------------------------------------------------------
ROM_ELF_SIG=""
ROM_KVER=""
ROM_VERMAGIC=""
ROM_RELEASE_DESC="unknown"

inspect_rom_baseline() {
    if [ -r "$ROM_DIR/etc/openwrt_release" ]; then
        ROM_RELEASE_DESC=$(awk -F '=' '
            /^DISTRIB_DESCRIPTION=/ {
                v = $2; gsub(/^[\047"]|[\047"]$/, "", v); desc = v
            }
            /^DISTRIB_RELEASE=/ {
                v = $2; gsub(/^[\047"]|[\047"]$/, "", v); rel = v
            }
            /^DISTRIB_REVISION=/ {
                v = $2; gsub(/^[\047"]|[\047"]$/, "", v); rev = v
            }
            END {
                if (desc != "") print desc
                else if (rel != "") print rel " (" rev ")"
                else print "unknown"
            }
        ' "$ROM_DIR/etc/openwrt_release")
    fi

    # Locate a reference ELF binary in /rom to establish EI_CLASS:EI_DATA:e_machine
    for irb_cand in "$ROM_DIR/bin/busybox" "$ROM_DIR/bin/sh" "$ROM_DIR/sbin/init" "$ROM_DIR/sbin/procd"; do
        if [ -f "$irb_cand" ] && [ ! -L "$irb_cand" ]; then
            irb_hex=$(read_elf_header_hex "$irb_cand")
            if [ "${irb_hex#7f454c46}" != "$irb_hex" ] && [ "${#irb_hex}" -ge 40 ]; then
                ROM_ELF_SIG="$(printf '%s' "$irb_hex" | cut -c9-10):$(printf '%s' "$irb_hex" | cut -c11-12):$(printf '%s' "$irb_hex" | cut -c37-40)"
                break
            fi
        fi
    done
    if [ -z "$ROM_ELF_SIG" ]; then
        for irb_dir in "$ROM_DIR/bin" "$ROM_DIR/sbin" "$ROM_DIR/usr/bin" "$ROM_DIR/lib" "$ROM_DIR/usr/lib"; do
            [ -d "$irb_dir" ] || continue
            irb_found=$(find "$irb_dir" -maxdepth 2 -type f 2>/dev/null | head -n 25)
            for irb_cand in $irb_found; do
                irb_hex=$(read_elf_header_hex "$irb_cand")
                if [ "${irb_hex#7f454c46}" != "$irb_hex" ] && [ "${#irb_hex}" -ge 40 ]; then
                    ROM_ELF_SIG="$(printf '%s' "$irb_hex" | cut -c9-10):$(printf '%s' "$irb_hex" | cut -c11-12):$(printf '%s' "$irb_hex" | cut -c37-40)"
                    break 2
                fi
            done
        done
    fi

    # Detect /rom kernel version and vermagic
    if [ -d "$ROM_DIR/lib/modules" ]; then
        for irb_kdir in "$ROM_DIR/lib/modules"/*; do
            [ -d "$irb_kdir" ] || continue
            ROM_KVER=$(basename "$irb_kdir")
            irb_ko=$(find "$irb_kdir" -name '*.ko' -type f 2>/dev/null | head -n 1)
            if [ -n "$irb_ko" ]; then
                ROM_VERMAGIC=$(strings "$irb_ko" 2>/dev/null | sed -n 's/^vermagic=//p' | head -n 1)
            fi
            break
        done
    fi
    if [ -z "$ROM_KVER" ] && [ "$ROM_DIR" = "/rom" ] && command -v uname >/dev/null 2>&1; then
        ROM_KVER=$(uname -r 2>/dev/null || true)
    fi

    # Index /rom shared libraries (SONAME/basename and stem -> version)
    : > "$TMP_DIR/rom_solibs.tsv"
    for irb_ldir in lib lib64 usr/lib usr/lib64; do
        [ -d "$ROM_DIR/$irb_ldir" ] || continue
        find "$ROM_DIR/$irb_ldir" -maxdepth 1 \( -type f -o -type l \) -name 'lib*.so*' 2>/dev/null
    done | awk -v rom="$ROM_DIR" '
        {
            full = $0
            rel = substr(full, length(rom) + 1)
            n = split(rel, parts, "/")
            base = parts[n]
            stem = ""; ver = ""
            if (match(base, /\.so(\.[0-9][A-Za-z0-9._+-]*)?$/)) {
                stem = substr(base, 1, RSTART - 1)
                ver = substr(base, RSTART + 3)
                sub(/^\./, "", ver)
            }
            printf "%s\t%s\t%s\t%s\n", base, rel, stem, ver
        }
    ' > "$TMP_DIR/rom_solibs.tsv"
}

# ---------------------------------------------------------------------------
# Reusable AWK Debian/OpenWrt/APK Version Comparator Snippet
# ---------------------------------------------------------------------------
AWK_VER_LIB='
function char_ord(c,    idx) {
    if (c == "~") return -1
    if (c == "") return 0
    idx = index("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", c)
    if (idx > 0) return idx
    idx = index("+-.:_", c)
    return 100 + idx
}
function cmp_part(a, b,    ia, ib, la, lb, ca, cb, oa, ob, na, nb) {
    ia = 1; ib = 1
    la = length(a); lb = length(b)
    while (ia <= la || ib <= lb) {
        while (ia <= la || ib <= lb) {
            ca = (ia <= la) ? substr(a, ia, 1) : ""
            cb = (ib <= lb) ? substr(b, ib, 1) : ""
            if ((ca ~ /[0-9]/ || ca == "") && (cb ~ /[0-9]/ || cb == "")) break
            if (ca ~ /[0-9]/) ca = ""
            if (cb ~ /[0-9]/) cb = ""
            oa = char_ord(ca); ob = char_ord(cb)
            if (oa != ob) return (oa < ob) ? -1 : 1
            if (ca != "") ia++
            if (cb != "") ib++
        }
        na = ""; nb = ""
        while (ia <= la && substr(a, ia, 1) ~ /[0-9]/) { na = na substr(a, ia, 1); ia++ }
        while (ib <= lb && substr(b, ib, 1) ~ /[0-9]/) { nb = nb substr(b, ib, 1); ib++ }
        sub(/^0+/, "", na); sub(/^0+/, "", nb)
        if (length(na) != length(nb)) return (length(na) < length(nb)) ? -1 : 1
        if (na != nb) return (na < nb) ? -1 : 1
    }
    return 0
}
function ver_cmp(v1, v2,    e1, e2, r1, r2, u1, u2, d1, d2, p, c) {
    if (v1 == v2) return 0
    e1 = 0; r1 = v1
    if (match(r1, /^[0-9]+:/)) { e1 = substr(r1, 1, RLENGTH - 1) + 0; r1 = substr(r1, RLENGTH + 1) }
    e2 = 0; r2 = v2
    if (match(r2, /^[0-9]+:/)) { e2 = substr(r2, 1, RLENGTH - 1) + 0; r2 = substr(r2, RLENGTH + 1) }
    if (e1 != e2) return (e1 < e2) ? -1 : 1

    u1 = r1; d1 = ""
    if (match(r1, /-[^-]*$/)) { u1 = substr(r1, 1, RSTART - 1); d1 = substr(r1, RSTART + 1) }
    u2 = r2; d2 = ""
    if (match(r2, /-[^-]*$/)) { u2 = substr(r2, 1, RSTART - 1); d2 = substr(r2, RSTART + 1) }

    c = cmp_part(u1, u2)
    if (c != 0) return c
    return cmp_part(d1, d2)
}
'

# ---------------------------------------------------------------------------
# Stage 3: Parse Package Databases (/rom vs <upper>) for opkg and apk
# ---------------------------------------------------------------------------
parse_opkg_tree() {
    pot_root="$1"
    pot_prefix="$2"
    : > "$TMP_DIR/${pot_prefix}_pkgs.tsv"
    : > "$TMP_DIR/${pot_prefix}_files.tsv"
    : > "$TMP_DIR/${pot_prefix}_conffiles.tsv"

    if [ -r "$pot_root/usr/lib/opkg/status" ]; then
        awk -v pkgs_out="$TMP_DIR/${pot_prefix}_pkgs.tsv" \
            -v conf_out="$TMP_DIR/${pot_prefix}_conffiles.tsv" '
            function flush_pkg() {
                if (pkg != "") {
                    printf "%s\t%s\t%s\t%s\n", pkg, ver, abi, prov >> pkgs_out
                }
                pkg = ""; ver = ""; abi = ""; prov = ""; in_conf = 0
            }
            /^[ \t]*$/ { flush_pkg(); next }
            /^Package:[ \t]*/ { in_conf = 0; sub(/^Package:[ \t]*/, ""); pkg = $0; next }
            /^Version:[ \t]*/ { in_conf = 0; sub(/^Version:[ \t]*/, ""); ver = $0; next }
            /^ABIVersion:[ \t]*/ { in_conf = 0; sub(/^ABIVersion:[ \t]*/, ""); abi = $0; next }
            /^Provides:[ \t]*/ { in_conf = 0; sub(/^Provides:[ \t]*/, ""); prov = $0; next }
            /^Conffiles:/ {
                in_conf = 1
                sub(/^Conffiles:[ \t]*/, "")
                if ($1 ~ /^\//) print $1 >> conf_out
                next
            }
            in_conf && /^[ \t]+\// {
                print $1 >> conf_out
                next
            }
            /^[A-Za-z0-9-]+:/ { in_conf = 0 }
            END { flush_pkg() }
        ' "$pot_root/usr/lib/opkg/status"
    fi

    if [ -d "$pot_root/usr/lib/opkg/info" ]; then
        for pot_cf in "$pot_root/usr/lib/opkg/info"/*.conffiles; do
            [ -r "$pot_cf" ] || continue
            awk '/^\// {print $1}' "$pot_cf" >> "$TMP_DIR/${pot_prefix}_conffiles.tsv"
        done

        for pot_lf in "$pot_root/usr/lib/opkg/info"/*.list; do
            [ -r "$pot_lf" ] || continue
            pot_base=$(basename "$pot_lf" .list)
            pot_ctrl="$pot_root/usr/lib/opkg/info/$pot_base.control"
            pot_pkg="$pot_base"
            if [ -r "$pot_ctrl" ]; then
                pot_p=$(awk '/^Package:[ \t]*/ {sub(/^Package:[ \t]*/, ""); print $0; exit}' "$pot_ctrl")
                [ -n "$pot_p" ] && pot_pkg="$pot_p"
            fi
            awk -v p="$pot_pkg" '/^\// {printf "%s\t%s\n", $0, p}' "$pot_lf" >> "$TMP_DIR/${pot_prefix}_files.tsv"
        done
    fi
}

parse_apk_tree() {
    pat_root="$1"
    pat_prefix="$2"
    : > "$TMP_DIR/${pat_prefix}_pkgs.tsv"
    : > "$TMP_DIR/${pat_prefix}_files.tsv"
    : > "$TMP_DIR/${pat_prefix}_conffiles.tsv"

    [ -r "$pat_root/lib/apk/db/installed" ] || return 0
    awk -v pkgs_out="$TMP_DIR/${pat_prefix}_pkgs.tsv" \
        -v files_out="$TMP_DIR/${pat_prefix}_files.tsv" \
        -v conf_out="$TMP_DIR/${pat_prefix}_conffiles.tsv" '
        function flush_pkg() {
            if (pkg != "") {
                printf "%s\t%s\t%s\t%s\n", pkg, ver, "", prov >> pkgs_out
            }
            pkg = ""; ver = ""; prov = ""; cur_dir = ""
        }
        /^[ \t]*$/ { flush_pkg(); next }
        /^P:/ { pkg = substr($0, 3); next }
        /^V:/ { ver = substr($0, 3); next }
        /^p:/ { prov = substr($0, 3); next }
        /^F:/ {
            cur_dir = substr($0, 3)
            sub(/^\/+/, "", cur_dir)
            sub(/\/+$/, "", cur_dir)
            next
        }
        /^R:/ {
            rel_name = substr($0, 3)
            full_rel = (cur_dir == "") ? ("/" rel_name) : ("/" cur_dir "/" rel_name)
            gsub(/\/+/, "/", full_rel)
            if (pkg != "") {
                printf "%s\t%s\n", full_rel, pkg >> files_out
            }
            if (full_rel ~ /^\/etc\//) {
                print full_rel >> conf_out
            }
            next
        }
        END { flush_pkg() }
    ' "$pat_root/lib/apk/db/installed"
}

load_package_databases() {
    : > "$TMP_DIR/rom_pkgs.tsv"
    : > "$TMP_DIR/rom_files.tsv"
    : > "$TMP_DIR/rom_conffiles.tsv"
    : > "$TMP_DIR/upper_pkgs.tsv"
    : > "$TMP_DIR/upper_files.tsv"
    : > "$TMP_DIR/upper_conffiles.tsv"
    : > "$TMP_DIR/all_conffiles.tsv"
    : > "$TMP_DIR/superseded_pkgs.tsv"
    : > "$TMP_DIR/apk_corrupt_files.tsv"

    if [ "$PKG_MGR" = "opkg" ]; then
        parse_opkg_tree "$ROM_DIR" "rom"
        parse_opkg_tree "$UPPER_DIR" "upper"
    elif [ "$PKG_MGR" = "apk" ]; then
        parse_apk_tree "$ROM_DIR" "rom"
        parse_apk_tree "$UPPER_DIR" "upper"
        # Optional local apk audit check on OpenWrt 25.12+ (needs neither sha1sum nor base64)
        if command -v apk >/dev/null 2>&1 && [ -f "$UPPER_DIR/lib/apk/db/installed" ]; then
            apk --root "$UPPER_DIR" audit --system 2>/dev/null | awk '
                /^[A-Za-z][ \t]+/ && $1 != "A" && $1 != "D" {
                    p = "/" $2
                    gsub(/\/+/, "/", p)
                    if (p !~ /^\/etc\//) print p
                }
            ' > "$TMP_DIR/apk_corrupt_files.tsv" || true
        fi
    fi

    cat "$TMP_DIR/rom_conffiles.tsv" "$TMP_DIR/upper_conffiles.tsv" 2>/dev/null | sort -u > "$TMP_DIR/all_conffiles.tsv"

    # Identify packages in upper whose version is <= /rom version
    if [ -s "$TMP_DIR/rom_pkgs.tsv" ] && [ -s "$TMP_DIR/upper_pkgs.tsv" ]; then
        awk -F '\t' "$AWK_VER_LIB"'
            NR == FNR {
                rom_ver[$1] = $2
                next
            }
            ($1 in rom_ver) {
                c = ver_cmp($2, rom_ver[$1])
                if (c <= 0) {
                    printf "%s\t%s\t%s\n", $1, $2, rom_ver[$1]
                }
            }
        ' "$TMP_DIR/rom_pkgs.tsv" "$TMP_DIR/upper_pkgs.tsv" > "$TMP_DIR/superseded_pkgs.tsv"
    fi
}

# ---------------------------------------------------------------------------
# Stage 4: Upstream Package Feed & .ipk/.apk Checksum Cross-Check
# ---------------------------------------------------------------------------
run_feed_crosscheck() {
    : > "$TMP_DIR/feed_verified_ok.tsv"
    : > "$TMP_DIR/feed_flagged.tsv"
    : > "$TMP_DIR/feed_outdated_notices.tsv"
    : > "$TMP_DIR/reinstall_pkgs.tsv"

    [ "$OFFLINE_MODE" -eq 0 ] || return 0
    [ "$PKG_MGR" = "opkg" ] || [ "$PKG_MGR" = "apk" ] || return 0
    [ -s "$TMP_DIR/upper_pkgs.tsv" ] || return 0

    if [ "$PKG_MGR" = "opkg" ]; then
        rfc_feed_cfg="$FEEDS_OVERRIDE"
        if [ -z "$rfc_feed_cfg" ]; then
            if [ -r "$ROM_DIR/etc/opkg/distfeeds.conf" ]; then
                rfc_feed_cfg="$ROM_DIR/etc/opkg/distfeeds.conf"
            elif [ -r "$ROM_DIR/etc/opkg.conf" ]; then
                rfc_feed_cfg="$ROM_DIR/etc/opkg.conf"
            fi
        fi
        if [ -z "$rfc_feed_cfg" ] || [ ! -r "$rfc_feed_cfg" ]; then
            return 0
        fi

        : > "$TMP_DIR/feed_sources.tsv"
        awk '
            /^src\/gz[ \t]+/ && NF >= 3 { printf "gz\t%s\t%s\n", $2, $3 }
            /^src[ \t]+/ && NF >= 3 { printf "plain\t%s\t%s\n", $2, $3 }
        ' "$rfc_feed_cfg" > "$TMP_DIR/feed_sources.tsv"

        if [ -z "$FEEDS_OVERRIDE" ] && [ -r "$UPPER_DIR/etc/opkg/customfeeds.conf" ]; then
            awk '
                /^src\/gz[ \t]+/ && NF >= 3 { printf "gz\t%s\t%s\n", $2, $3 }
                /^src[ \t]+/ && NF >= 3 { printf "plain\t%s\t%s\n", $2, $3 }
            ' "$UPPER_DIR/etc/opkg/customfeeds.conf" >> "$TMP_DIR/feed_sources.tsv"
        fi

        [ -s "$TMP_DIR/feed_sources.tsv" ] || return 0

        : > "$TMP_DIR/feed_pkgs.tsv"
        rfc_fetched_any=0
        while IFS="$TAB" read -r f_kind _ f_url; do
            [ -n "$f_url" ] || continue
            f_url=${f_url%/}
            if [ "$f_kind" = "gz" ]; then
                if fetch_url "$f_url/Packages.gz" "$TMP_DIR/idx.gz"; then
                    rfc_fetched_any=1
                    gzip -dc "$TMP_DIR/idx.gz" 2>/dev/null > "$TMP_DIR/idx.txt" || : > "$TMP_DIR/idx.txt"
                    rm -f "$TMP_DIR/idx.gz"
                else
                    continue
                fi
            else
                if fetch_url "$f_url/Packages" "$TMP_DIR/idx.txt"; then
                    rfc_fetched_any=1
                else
                    continue
                fi
            fi

            if [ -s "$TMP_DIR/idx.txt" ]; then
                awk -v base="$f_url" -v targets="$TMP_DIR/upper_pkgs.tsv" '
                    BEGIN {
                        while ((getline line < targets) > 0) {
                            split(line, a, "\t")
                            want[a[1]] = 1
                        }
                        close(targets)
                    }
                    function flush_p() {
                        if ((pkg in want) && fn != "") {
                            printf "%s\t%s\t%s\t%s\t%s\t%s\n", pkg, ver, sha, sz + 0, base, fn
                        }
                        pkg = ""; ver = ""; sha = ""; sz = 0; fn = ""
                    }
                    /^[ \t]*$/ { flush_p(); next }
                    /^Package:[ \t]*/ { sub(/^Package:[ \t]*/, ""); pkg = $0; next }
                    /^Version:[ \t]*/ { sub(/^Version:[ \t]*/, ""); ver = $0; next }
                    /^SHA256sum:[ \t]*/ { sub(/^SHA256sum:[ \t]*/, ""); sha = tolower($0); next }
                    /^Size:[ \t]*/ { sub(/^Size:[ \t]*/, ""); sz = $0 + 0; next }
                    /^Filename:[ \t]*/ { sub(/^Filename:[ \t]*/, ""); fn = $0; next }
                    END { flush_p() }
                ' "$TMP_DIR/idx.txt" >> "$TMP_DIR/feed_pkgs.tsv"
            fi
            rm -f "$TMP_DIR/idx.txt"
        done < "$TMP_DIR/feed_sources.tsv"

        if [ "$rfc_fetched_any" -eq 0 ]; then
            log_warn "Upstream package feeds unreachable; continuing with local verification stages."
            return 0
        fi
        log_info "Loaded upstream package feed index from $rfc_feed_cfg."
        [ -s "$TMP_DIR/feed_pkgs.tsv" ] || return 0

        # Build candidate package worklist for upper packages NOT already superseded by /rom
        awk -F '\t' "$AWK_VER_LIB"'
            FILENAME == ARGV[1] { sup[$1] = 1; next }
            FILENAME == ARGV[2] { rom_v[$1] = $2; next }
            FILENAME == ARGV[3] {
                if (!($1 in feed_v) || ver_cmp($2, feed_v[$1]) > 0) {
                    feed_v[$1] = $2; feed_sha[$1] = $3; feed_sz[$1] = $4; feed_base[$1] = $5; feed_fn[$1] = $6
                }
                next
            }
            FILENAME == ARGV[4] {
                if ($1 in sup) next
                if (!($1 in feed_v)) next
                rv = ($1 in rom_v) ? rom_v[$1] : ""
                printf "%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n", $1, $2, rv, feed_v[$1], feed_sha[$1], feed_sz[$1], feed_base[$1], feed_fn[$1]
            }
        ' "$TMP_DIR/superseded_pkgs.tsv" "$TMP_DIR/rom_pkgs.tsv" "$TMP_DIR/feed_pkgs.tsv" "$TMP_DIR/upper_pkgs.tsv" > "$TMP_DIR/feed_worklist.usv"

        while IFS="$US" read -r fp_pkg fp_uver fp_rver fp_fver fp_sha fp_sz fp_base fp_fn; do
            [ -n "$fp_pkg" ] || continue

            # Collect existing non-conffile regular files owned by fp_pkg in UPPER_DIR
            awk -F '\t' -v p="$fp_pkg" -v conf="$TMP_DIR/all_conffiles.tsv" '
                BEGIN {
                    while ((getline c < conf) > 0) is_conf[c] = 1
                    close(conf)
                }
                $2 == p && !($1 in is_conf) && $1 !~ /^\/etc\// { print $1 }
            ' "$TMP_DIR/upper_files.tsv" > "$TMP_DIR/pkg_cur_files.txt"

            fp_has_upper_file=0
            while IFS= read -r fp_rel; do
                [ -n "$fp_rel" ] || continue
                if [ -f "$UPPER_DIR$fp_rel" ] && [ ! -L "$UPPER_DIR$fp_rel" ]; then
                    # Skip if identical to /rom (already handled by IDENTICAL_TO_ROM)
                    if [ -f "$ROM_DIR$fp_rel" ] && [ ! -L "$ROM_DIR$fp_rel" ]; then
                        if [ "$(file_size_bytes "$UPPER_DIR$fp_rel")" = "$(file_size_bytes "$ROM_DIR$fp_rel")" ] && \
                           [ "$(file_hash "$UPPER_DIR$fp_rel")" = "$(file_hash "$ROM_DIR$fp_rel")" ]; then
                            continue
                        fi
                    fi
                    fp_has_upper_file=1
                    break
                fi
            done < "$TMP_DIR/pkg_cur_files.txt"
            [ "$fp_has_upper_file" -eq 1 ] || continue

            fp_cmp=$(awk "$AWK_VER_LIB"' BEGIN { print ver_cmp(ARGV[1], ARGV[2]); exit }' "$fp_uver" "$fp_fver")

            # Extroot-only outdated package (V_upper < V_feed)
            if [ -z "$fp_rver" ] && [ "$fp_cmp" -lt 0 ]; then
                if [ "$STRICT_FEEDS" -eq 1 ]; then
                    while IFS= read -r fp_rel; do
                        [ -n "$fp_rel" ] || continue
                        if [ -f "$UPPER_DIR$fp_rel" ] || [ -L "$UPPER_DIR$fp_rel" ]; then
                            printf '%s\tFEED_OUTDATED_PKG (%s: upper %s < feed %s)\n' "$fp_rel" "$fp_pkg" "$fp_uver" "$fp_fver" >> "$TMP_DIR/feed_flagged.tsv"
                        fi
                    done < "$TMP_DIR/pkg_cur_files.txt"
                    printf '%s\n' "$fp_pkg" >> "$TMP_DIR/reinstall_pkgs.tsv"
                else
                    printf '%s\t%s\t%s\n' "$fp_pkg" "$fp_uver" "$fp_fver" >> "$TMP_DIR/feed_outdated_notices.tsv"
                fi
                continue
            fi

            # Stream-fetch .ipk one at a time if within size limit
            if [ "$fp_sz" -gt "$MAX_PKG_SIZE" ]; then
                log_warn "Skipping .ipk download for '$fp_pkg' ($fp_sz bytes > --max-pkg-size $MAX_PKG_SIZE)."
                continue
            fi

            fp_url="$fp_base/${fp_fn#./}"
            if ! fetch_url "$fp_url" "$TMP_DIR/cur.ipk"; then
                log_warn "Could not download $fp_url; skipping feed hash check for '$fp_pkg'."
                rm -f "$TMP_DIR/cur.ipk"
                continue
            fi

            if [ -n "$fp_sha" ]; then
                fp_got_sha=$(file_sha256 "$TMP_DIR/cur.ipk" | tr 'A-F' 'a-f')
                if [ "$fp_got_sha" != "$fp_sha" ]; then
                    log_warn "Archive SHA256 mismatch for '$fp_pkg' ($fp_got_sha != $fp_sha); ignoring."
                    rm -f "$TMP_DIR/cur.ipk"
                    continue
                fi
            fi

            mkdir -p "$TMP_DIR/payload"
            fp_unpacked=0
            if tar -xzOf "$TMP_DIR/cur.ipk" ./data.tar.gz 2>/dev/null | tar -xzf - -C "$TMP_DIR/payload" 2>/dev/null; then
                fp_unpacked=1
            elif tar -xzOf "$TMP_DIR/cur.ipk" data.tar.gz 2>/dev/null | tar -xzf - -C "$TMP_DIR/payload" 2>/dev/null; then
                fp_unpacked=1
            fi
            rm -f "$TMP_DIR/cur.ipk"

            if [ "$fp_unpacked" -eq 1 ]; then
                fp_any_bad=0
                while IFS= read -r fp_rel; do
                    [ -n "$fp_rel" ] || continue
                    [ -f "$UPPER_DIR$fp_rel" ] && [ ! -L "$UPPER_DIR$fp_rel" ] || continue
                    [ -f "$TMP_DIR/payload$fp_rel" ] && [ ! -L "$TMP_DIR/payload$fp_rel" ] || continue

                    h_upper=$(file_hash "$UPPER_DIR$fp_rel")
                    h_feed=$(file_hash "$TMP_DIR/payload$fp_rel")

                    if [ "$fp_cmp" -eq 0 ]; then
                        if [ "$h_upper" = "$h_feed" ]; then
                            printf '%s\t%s\n' "$fp_rel" "$fp_pkg" >> "$TMP_DIR/feed_verified_ok.tsv"
                        else
                            printf '%s\tFEED_CHECKSUM_MISMATCH (%s %s: upper digest != official .ipk)\n' "$fp_rel" "$fp_pkg" "$fp_uver" >> "$TMP_DIR/feed_flagged.tsv"
                            fp_any_bad=1
                        fi
                    elif [ -n "$fp_rver" ] && [ "$fp_rver" = "$fp_fver" ] && [ -f "$ROM_DIR$fp_rel" ]; then
                        h_rom=$(file_hash "$ROM_DIR$fp_rel")
                        if [ "$h_rom" = "$h_feed" ] && [ "$h_upper" != "$h_feed" ]; then
                            printf '%s\tFEED_ROM_VERIFIED_CURRENT (%s: /rom matches feed %s, upper %s is stale)\n' "$fp_rel" "$fp_pkg" "$fp_fver" "$fp_uver" >> "$TMP_DIR/feed_flagged.tsv"
                        fi
                    fi
                done < "$TMP_DIR/pkg_cur_files.txt"

                if [ "$fp_any_bad" -eq 1 ] && [ -z "$fp_rver" ]; then
                    printf '%s\n' "$fp_pkg" >> "$TMP_DIR/reinstall_pkgs.tsv"
                fi
            fi
            rm -rf "$TMP_DIR/payload"
        done < "$TMP_DIR/feed_worklist.usv"
    elif [ "$PKG_MGR" = "apk" ] && command -v apk >/dev/null 2>&1; then
        rfc_apk_repos="$FEEDS_OVERRIDE"
        if [ -z "$rfc_apk_repos" ] && [ -r "$ROM_DIR/etc/apk/repositories.d/distfeeds.list" ]; then
            rfc_apk_repos="$ROM_DIR/etc/apk/repositories.d/distfeeds.list"
        fi
        if [ -n "$rfc_apk_repos" ] && [ -r "$rfc_apk_repos" ]; then
            awk -F '\t' '
                NR == FNR { sup[$1] = 1; next }
                !($1 in sup) { print $1 "\t" $2 }
            ' "$TMP_DIR/superseded_pkgs.tsv" "$TMP_DIR/upper_pkgs.tsv" > "$TMP_DIR/apk_worklist.tsv"

            while IFS="$TAB" read -r ap_pkg ap_uver; do
                [ -n "$ap_pkg" ] || continue
                mkdir -p "$TMP_DIR/apk_dl" "$TMP_DIR/payload"
                if apk fetch --repositories-file "$rfc_apk_repos" -o "$TMP_DIR/apk_dl" "$ap_pkg" >/dev/null 2>&1; then
                    ap_arc=$(find "$TMP_DIR/apk_dl" -name '*.apk' -type f 2>/dev/null | head -n 1)
                    if [ -n "$ap_arc" ] && tar -xzf "$ap_arc" -C "$TMP_DIR/payload" 2>/dev/null; then
                        awk -F '\t' -v p="$ap_pkg" -v conf="$TMP_DIR/all_conffiles.tsv" '
                            BEGIN { while ((getline c < conf) > 0) is_conf[c] = 1; close(conf) }
                            $2 == p && !($1 in is_conf) && $1 !~ /^\/etc\// { print $1 }
                        ' "$TMP_DIR/upper_files.tsv" > "$TMP_DIR/pkg_cur_files.txt"
                        while IFS= read -r ap_rel; do
                            [ -n "$ap_rel" ] || continue
                            [ -f "$UPPER_DIR$ap_rel" ] && [ ! -L "$UPPER_DIR$ap_rel" ] || continue
                            [ -f "$TMP_DIR/payload$ap_rel" ] && [ ! -L "$TMP_DIR/payload$ap_rel" ] || continue
                            if [ "$(file_hash "$UPPER_DIR$ap_rel")" = "$(file_hash "$TMP_DIR/payload$ap_rel")" ]; then
                                printf '%s\t%s\n' "$ap_rel" "$ap_pkg" >> "$TMP_DIR/feed_verified_ok.tsv"
                            else
                                printf '%s\tFEED_CHECKSUM_MISMATCH (%s %s: upper digest != official .apk)\n' "$ap_rel" "$ap_pkg" "$ap_uver" >> "$TMP_DIR/feed_flagged.tsv"
                            fi
                        done < "$TMP_DIR/pkg_cur_files.txt"
                    fi
                fi
                rm -rf "$TMP_DIR/apk_dl" "$TMP_DIR/payload"
            done < "$TMP_DIR/apk_worklist.tsv"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Stage 5 & 6: Scan <upper>, Classify Binaries/.so/.ko/Whiteouts, Run ldd & Graph
# ---------------------------------------------------------------------------
is_dlopen_plugin_path() {
    case "$1" in
        /usr/lib/lua/*|/usr/lib/ucode/*|/usr/lib/pppd/*|/usr/lib/iptables/*|/usr/lib/xtables/*|/usr/lib/collectd/*|/usr/lib/asterisk/*|/usr/lib/python*/*|/usr/lib/nginx/*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

extract_openwrt_rev() {
    strings "$1" 2>/dev/null | awk '
        /OpenWrt/ && match($0, /r[0-9][0-9][0-9][0-9]+/) {
            print substr($0, RSTART + 1, RLENGTH - 1)
            exit
        }
    '
}

extract_embedded_ver() {
    eev_base=$(basename "$1")
    eev_stem=${eev_base%%.*}
    strings "$1" 2>/dev/null | awk -v stem="$eev_stem" '
        tolower($0) ~ tolower(stem) && match($0, /[0-9]+\.[0-9]+(\.[0-9]+)?/) {
            print substr($0, RSTART, RLENGTH)
            exit
        }
    '
}

run_ldd_inspect() {
    rli_file="$1"
    rli_libpath="$2"
    if [ -n "$ROM_MUSL_LDSO" ]; then
        "$ROM_MUSL_LDSO" --library-path "$rli_libpath" --list "$rli_file" 2>&1
    else
        LD_LIBRARY_PATH="$rli_libpath" "$LDD_CMD" -r "$rli_file" 2>&1
    fi
}

scan_and_classify_upper() {
    : > "$TMP_DIR/flagged_raw.tsv"
    : > "$TMP_DIR/elf_dynamic.usv"
    : > "$TMP_DIR/kept_elf_info.tsv"
    : > "$TMP_DIR/upper_symlinks.tsv"
    : > "$TMP_DIR/kept_whiteouts.tsv"

    # Build lookup sets for fast classification
    # 1. OverlayFS Whiteouts in binary/library directories (never /etc!)
    for scu_sub in bin sbin lib lib64 usr/bin usr/sbin usr/lib usr/lib64 usr/libexec; do
        [ -d "$UPPER_DIR/$scu_sub" ] || continue
        find "$UPPER_DIR/$scu_sub" -type c 2>/dev/null > "$TMP_DIR/char_devs.txt"
        while IFS= read -r scu_cdev; do
            [ -n "$scu_cdev" ] || continue
            # Verify major 0, minor 0 character device via ls -ln
            scu_ls=$(ls -ln -- "$scu_cdev" 2>/dev/null || true)
            if printf '%s\n' "$scu_ls" | awk '/^c[^ ]*[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+0,[ \t]*0[ \t]/ {ok=1} END {exit(ok ? 0 : 1)}'; then
                scu_rel="${scu_cdev#"$UPPER_DIR"}"
                if [ -e "$ROM_DIR$scu_rel" ] || [ -L "$ROM_DIR$scu_rel" ]; then
                    if [ "$CLEAN_WHITEOUTS" -eq 1 ]; then
                        printf '%s\t0\tWHITEOUT_HIDING_ROM (hides %s)\n' "$scu_rel" "$ROM_DIR$scu_rel" >> "$TMP_DIR/flagged_raw.tsv"
                    else
                        printf '%s\n' "$scu_rel" >> "$TMP_DIR/kept_whiteouts.tsv"
                    fi
                fi
            fi
        done < "$TMP_DIR/char_devs.txt"
    done

    # Support unprivileged unit-test whiteout fixture list (when mknod c 0 0 requires CAP_MKNOD)
    if [ -n "$WHITEOUT_TEST_FILE" ] && [ -r "$WHITEOUT_TEST_FILE" ]; then
        while IFS= read -r scu_wrel; do
            [ -n "$scu_wrel" ] || continue
            case "$scu_wrel" in
                /etc/*|/root/*|/home/*) continue ;;
                /bin/*|/sbin/*|/lib/*|/lib64/*|/usr/bin/*|/usr/sbin/*|/usr/lib/*|/usr/lib64/*|/usr/libexec/*)
                    if [ -e "$UPPER_DIR$scu_wrel" ] && { [ -e "$ROM_DIR$scu_wrel" ] || [ -L "$ROM_DIR$scu_wrel" ]; }; then
                        if [ "$CLEAN_WHITEOUTS" -eq 1 ]; then
                            printf '%s\t0\tWHITEOUT_HIDING_ROM (hides %s)\n' "$scu_wrel" "$ROM_DIR$scu_wrel" >> "$TMP_DIR/flagged_raw.tsv"
                        else
                            printf '%s\n' "$scu_wrel" >> "$TMP_DIR/kept_whiteouts.tsv"
                        fi
                    fi
                    ;;
            esac
        done < "$WHITEOUT_TEST_FILE"
    fi

    # 2. Gather candidate paths across system binary/lib/module trees + superseded package files
    : > "$TMP_DIR/scan_paths.txt"
    for scu_sub in bin sbin lib lib64 usr/bin usr/sbin usr/lib usr/lib64 usr/libexec \
                   usr/local/bin usr/local/sbin usr/local/lib; do
        [ -d "$UPPER_DIR/$scu_sub" ] || continue
        find "$UPPER_DIR/$scu_sub" \( -type f -o -type l \) 2>/dev/null | while IFS= read -r scu_p; do
            scu_rel="${scu_p#"$UPPER_DIR"}"
            case "$scu_rel" in
                /usr/lib/opkg/*|/lib/apk/*) continue ;;
            esac
            printf '%s\n' "$scu_rel"
        done >> "$TMP_DIR/scan_paths.txt"
    done

    if [ -s "$TMP_DIR/superseded_pkgs.tsv" ] && [ -s "$TMP_DIR/upper_files.tsv" ]; then
        awk -F '\t' '
            NR == FNR { sup[$1] = 1; next }
            ($2 in sup) && $1 !~ /^\/etc\// && $1 !~ /^\/usr\/lib\/opkg\// && $1 !~ /^\/lib\/apk\// { print $1 }
        ' "$TMP_DIR/superseded_pkgs.tsv" "$TMP_DIR/upper_files.tsv" >> "$TMP_DIR/scan_paths.txt"
    fi
    if [ -s "$TMP_DIR/feed_flagged.tsv" ]; then
        cut -f1 "$TMP_DIR/feed_flagged.tsv" >> "$TMP_DIR/scan_paths.txt"
    fi
    if [ -s "$TMP_DIR/apk_corrupt_files.tsv" ]; then
        cat "$TMP_DIR/apk_corrupt_files.tsv" >> "$TMP_DIR/scan_paths.txt"
    fi

    sort -u "$TMP_DIR/scan_paths.txt" > "$TMP_DIR/scan_unique.txt"

    # Pre-annotate package ownership, conffile status, feed status, and apk status via awk
    awk -F '\t' '
        FILENAME == ARGV[1] { conf[$1] = 1; next }
        FILENAME == ARGV[2] { sup[$1] = $2 " <= " $3; next }
        FILENAME == ARGV[3] { owner[$1] = $2; next }
        FILENAME == ARGV[4] { up_ver[$1] = $2; next }
        FILENAME == ARGV[5] { rom_ver[$1] = $2; next }
        FILENAME == ARGV[6] { feed_ok[$1] = 1; next }
        FILENAME == ARGV[7] { feed_bad[$1] = $2; next }
        FILENAME == ARGV[8] { apk_bad[$1] = 1; next }
        FILENAME == ARGV[9] { whiteout_flagged[$1] = 1; next }
        FILENAME == ARGV[10] {
            rel = $1
            if (rel == "" || rel ~ /^\/etc\// || rel ~ /^\/root\// || rel ~ /^\/home\//) next
            if (rel in conf) next
            if (rel in whiteout_flagged) next
            pkg = (rel in owner) ? owner[rel] : ""
            s_info = (pkg != "" && (pkg in sup)) ? (pkg ": " sup[pkg]) : ""
            f_bad = (rel in feed_bad) ? feed_bad[rel] : ""
            f_ok = (rel in feed_ok) ? 1 : 0
            a_bad = (rel in apk_bad) ? 1 : 0
            u_v = (pkg != "" && (pkg in up_ver)) ? up_ver[pkg] : ""
            r_v = (pkg != "" && (pkg in rom_ver)) ? rom_ver[pkg] : ""
            printf "%s\037%s\037%s\037%s\037%d\037%d\037%s\037%s\n", rel, pkg, s_info, f_bad, f_ok, a_bad, u_v, r_v
        }
    ' "$TMP_DIR/all_conffiles.tsv" \
      "$TMP_DIR/superseded_pkgs.tsv" \
      "$TMP_DIR/upper_files.tsv" \
      "$TMP_DIR/upper_pkgs.tsv" \
      "$TMP_DIR/rom_pkgs.tsv" \
      "$TMP_DIR/feed_verified_ok.tsv" \
      "$TMP_DIR/feed_flagged.tsv" \
      "$TMP_DIR/apk_corrupt_files.tsv" \
      "$TMP_DIR/flagged_raw.tsv" \
      "$TMP_DIR/scan_unique.txt" > "$TMP_DIR/annotated_paths.usv"

    while IFS="$US" read -r rel pkg sup_info feed_bad feed_ok apk_bad u_ver r_ver; do
        [ -n "$rel" ] || continue
        uf="$UPPER_DIR$rel"
        rf="$ROM_DIR$rel"

        if [ ! -e "$uf" ] && [ ! -L "$uf" ]; then
            continue
        fi

        # Handle symlinks
        if [ -L "$uf" ]; then
            u_target=$(readlink "$uf" 2>/dev/null || true)
            if [ -L "$rf" ]; then
                r_target=$(readlink "$rf" 2>/dev/null || true)
                if [ "$u_target" = "$r_target" ]; then
                    printf '%s\t0\tIDENTICAL_TO_ROM (symlink -> %s)\n' "$rel" "$u_target" >> "$TMP_DIR/flagged_raw.tsv"
                    continue
                fi
            fi
            if [ -n "$sup_info" ]; then
                printf '%s\t0\tPKG_OLDER_THAN_ROM (%s)\n' "$rel" "$sup_info" >> "$TMP_DIR/flagged_raw.tsv"
                continue
            fi
            if [ -n "$feed_bad" ]; then
                printf '%s\t0\t%s\n' "$rel" "$feed_bad" >> "$TMP_DIR/flagged_raw.tsv"
                continue
            fi
            # Check if .so symlink shadows a newer versioned .so target in /rom
            if [ -L "$rf" ]; then
                r_target=$(readlink "$rf" 2>/dev/null || true)
                case "$rel" in
                    *.so|*.so.*)
                        s_cmp=$(awk "$AWK_VER_LIB"'
                            function so_ver(s) {
                                if (match(s, /\.so\.[0-9][A-Za-z0-9._+-]*$/)) return substr(s, RSTART + 4)
                                return ""
                            }
                            BEGIN {
                                v1 = so_ver(ARGV[1]); v2 = so_ver(ARGV[2])
                                if (v1 != "" && v2 != "") print ver_cmp(v1, v2)
                                else print 99
                                exit
                            }
                        ' "$u_target" "$r_target")
                        if [ "$s_cmp" != "99" ] && [ "$s_cmp" -le 0 ]; then
                            printf '%s\t0\tSHADOWS_NEWER_ROM_SO (symlink %s <= rom %s)\n' "$rel" "$u_target" "$r_target" >> "$TMP_DIR/flagged_raw.tsv"
                            continue
                        fi
                        ;;
                esac
            fi
            printf '%s\t%s\t%s\n' "$rel" "$u_target" "$pkg" >> "$TMP_DIR/upper_symlinks.tsv"
            continue
        fi

        # Regular files only below
        [ -f "$uf" ] || continue
        f_sz=$(file_size_bytes "$uf")
        [ -n "$f_sz" ] || f_sz=0

        # Check 1: Exact digest match with /rom
        if [ -f "$rf" ] && [ ! -L "$rf" ]; then
            r_sz=$(file_size_bytes "$rf")
            if [ "$f_sz" = "$r_sz" ]; then
                if [ "$(file_hash "$uf")" = "$(file_hash "$rf")" ]; then
                    printf '%s\t%s\tIDENTICAL_TO_ROM (digest match)\n' "$rel" "$f_sz" >> "$TMP_DIR/flagged_raw.tsv"
                    continue
                fi
            fi
        fi

        # Check 2: Owned by package older than or equal to /rom
        if [ -n "$sup_info" ]; then
            printf '%s\t%s\tPKG_OLDER_THAN_ROM (%s)\n' "$rel" "$f_sz" "$sup_info" >> "$TMP_DIR/flagged_raw.tsv"
            continue
        fi

        # Check 3: Local APK audit mismatch
        if [ "$apk_bad" -eq 1 ]; then
            printf '%s\t%s\tAPK_LOCAL_AUDIT_MISMATCH (%s modified/corrupted)\n' "$rel" "$f_sz" "${pkg:-untracked}" >> "$TMP_DIR/flagged_raw.tsv"
            continue
        fi

        # Check 4: Upstream feed checksum / version mismatch
        if [ -n "$feed_bad" ]; then
            printf '%s\t%s\t%s\n' "$rel" "$f_sz" "$feed_bad" >> "$TMP_DIR/flagged_raw.tsv"
            continue
        fi

        # Check 5: ELF header inspection
        if [ "$f_sz" -lt 52 ]; then
            continue
        fi
        e_hex=$(read_elf_header_hex "$uf")
        case "$e_hex" in
            7f454c46*) ;;
            *) continue ;;
        esac
        [ "${#e_hex}" -ge 40 ] || continue

        ei_class=$(printf '%s' "$e_hex" | cut -c9-10)
        ei_data=$(printf '%s' "$e_hex" | cut -c11-12)
        e_type_raw=$(printf '%s' "$e_hex" | cut -c33-36)
        e_mach=$(printf '%s' "$e_hex" | cut -c37-40)
        e_sig="$ei_class:$ei_data:$e_mach"

        if [ -n "$ROM_ELF_SIG" ] && [ "$e_sig" != "$ROM_ELF_SIG" ]; then
            printf '%s\t%s\tELF_ARCH_MISMATCH (%s != rom %s)\n' "$rel" "$f_sz" "$e_sig" "$ROM_ELF_SIG" >> "$TMP_DIR/flagged_raw.tsv"
            continue
        fi

        # Decode e_type (1=ET_REL, 2=ET_EXEC, 3=ET_DYN)
        e_kind="other"
        if [ "$ei_data" = "01" ]; then
            case "$e_type_raw" in
                0100) e_kind="rel" ;;
                0200) e_kind="exec" ;;
                0300) e_kind="dyn" ;;
            esac
        elif [ "$ei_data" = "02" ]; then
            case "$e_type_raw" in
                0001) e_kind="rel" ;;
                0002) e_kind="exec" ;;
                0003) e_kind="dyn" ;;
            esac
        fi

        # Check 6: Kernel modules (.ko / ET_REL in /lib/modules)
        case "$rel" in
            /lib/modules/*.ko|/usr/lib/modules/*.ko)
                if [ "$CLEAN_KMOD" -eq 1 ]; then
                    ko_kver=$(printf '%s\n' "$rel" | awk -F '/' '{for (i=1;i<=NF;i++) if ($i=="modules") {print $(i+1); exit}}')
                    if [ -n "$ROM_KVER" ] && [ -n "$ko_kver" ] && [ "$ko_kver" != "$ROM_KVER" ]; then
                        printf '%s\t%s\tKMOD_VERMAGIC_MISMATCH (dir %s != rom %s)\n' "$rel" "$f_sz" "$ko_kver" "$ROM_KVER" >> "$TMP_DIR/flagged_raw.tsv"
                        continue
                    fi
                    ko_vm=$(strings "$uf" 2>/dev/null | sed -n 's/^vermagic=//p' | head -n 1)
                    if [ -n "$ROM_VERMAGIC" ] && [ -n "$ko_vm" ] && [ "$ko_vm" != "$ROM_VERMAGIC" ]; then
                        printf '%s\t%s\tKMOD_VERMAGIC_MISMATCH (%s != rom %s)\n' "$rel" "$f_sz" "$ko_vm" "$ROM_VERMAGIC" >> "$TMP_DIR/flagged_raw.tsv"
                        continue
                    fi
                fi
                continue
                ;;
        esac

        if [ "$e_kind" != "exec" ] && [ "$e_kind" != "dyn" ]; then
            continue
        fi

        # Check 7: Untracked or ambiguous ELF shadowing an existing /rom ELF
        if [ -f "$rf" ] && [ "$feed_ok" -eq 0 ]; then
            # Was this owned by a known strictly-newer package in upper?
            u_strictly_newer=0
            if [ -n "$pkg" ] && [ -n "$u_ver" ] && [ -n "$r_ver" ]; then
                if [ "$(awk "$AWK_VER_LIB"' BEGIN {print (ver_cmp(ARGV[1], ARGV[2]) > 0) ? 1 : 0; exit}' "$u_ver" "$r_ver")" = "1" ]; then
                    u_strictly_newer=1
                fi
            fi

            if [ "$u_strictly_newer" -eq 0 ]; then
                u_rev=$(extract_openwrt_rev "$uf")
                r_rev=$(extract_openwrt_rev "$rf")
                if [ -n "$u_rev" ] && [ -n "$r_rev" ] && [ "$u_rev" -le "$r_rev" ]; then
                    printf '%s\t%s\tSHADOWS_NEWER_ROM_BIN (OpenWrt r%s <= rom r%s)\n' "$rel" "$f_sz" "$u_rev" "$r_rev" >> "$TMP_DIR/flagged_raw.tsv"
                    continue
                fi

                u_embv=$(extract_embedded_ver "$uf")
                r_embv=$(extract_embedded_ver "$rf")
                if [ -n "$u_embv" ] && [ -n "$r_embv" ]; then
                    if [ "$(awk "$AWK_VER_LIB"' BEGIN {print (ver_cmp(ARGV[1], ARGV[2]) <= 0) ? 1 : 0; exit}' "$u_embv" "$r_embv")" = "1" ]; then
                        case "$rel" in
                            *.so|*.so.*)
                                printf '%s\t%s\tSHADOWS_NEWER_ROM_SO (version %s <= rom %s)\n' "$rel" "$f_sz" "$u_embv" "$r_embv" >> "$TMP_DIR/flagged_raw.tsv"
                                ;;
                            *)
                                printf '%s\t%s\tSHADOWS_NEWER_ROM_BIN (version %s <= rom %s)\n' "$rel" "$f_sz" "$u_embv" "$r_embv" >> "$TMP_DIR/flagged_raw.tsv"
                                ;;
                        esac
                        continue
                    fi
                fi

                # Untracked shadow over critical OpenWrt core runtime binaries/libs
                if [ -z "$pkg" ]; then
                    case "$rel" in
                        /bin/busybox|/sbin/procd|/sbin/ubusd|/sbin/netifd|/sbin/block|/sbin/uci|/lib/ld-musl*|/lib/libc.so*|/lib/libubox.so*|/lib/libubus.so*|/lib/libuci.so*)
                            printf '%s\t%s\tSHADOWS_NEWER_ROM_BIN (untracked shadow of core /rom file)\n' "$rel" "$f_sz" >> "$TMP_DIR/flagged_raw.tsv"
                            continue
                            ;;
                    esac
                fi
            fi
        fi

        printf '%s\037%s\037%s\037%s\n' "$rel" "$f_sz" "$e_kind" "$pkg" >> "$TMP_DIR/elf_dynamic.usv"
    done < "$TMP_DIR/annotated_paths.usv"

    # Stage 5b: Dynamic Linker (ld-musl --list / ldd -r) Inspection
    # Put /rom library directories FIRST so upgraded /rom libraries take precedence over shadowed upper libs,
    # followed by upper library directories so genuine extroot-only shared libraries remain resolvable.
    scu_libpath=""
    for scu_d in "$ROM_DIR/lib" "$ROM_DIR/lib64" "$ROM_DIR/usr/lib" "$ROM_DIR/usr/lib64" \
                 "$UPPER_DIR/lib" "$UPPER_DIR/lib64" "$UPPER_DIR/usr/lib" "$UPPER_DIR/usr/lib64" \
                 "$UPPER_DIR/usr/local/lib"; do
        if [ -d "$scu_d" ]; then
            scu_libpath="${scu_libpath:+$scu_libpath:}$scu_d"
        fi
    done

    : > "$TMP_DIR/ldd_edges.tsv"
    : > "$TMP_DIR/elf_surviving.tsv"

    while IFS="$US" read -r rel f_sz e_kind pkg; do
        [ -n "$rel" ] || continue
        uf="$UPPER_DIR$rel"
        ldd_out=$(run_ldd_inspect "$uf" "$scu_libpath")

        # Static ELF binaries have no dynamic dependencies -> healthy
        case "$ldd_out" in
            *"Not a valid dynamic program"*|*"not a dynamic executable"*|*"statically linked"*)
                printf '%s\t%s\t%s\t%s\tstatic\n' "$rel" "$f_sz" "$e_kind" "$pkg" >> "$TMP_DIR/elf_surviving.tsv"
                continue
                ;;
        esac

        # Check for missing DT_NEEDED shared libraries (musl & glibc formats)
        miss_lib=$(printf '%s\n' "$ldd_out" | awk '
            match($0, /Error loading shared library [^:]+:/) {
                s = substr($0, RSTART + 29, RLENGTH - 30)
                print s; exit
            }
            /=>[ \t]*not found/ {
                gsub(/^[ \t]+/, "")
                print $1; exit
            }
        ')
        if [ -n "$miss_lib" ]; then
            printf '%s\t%s\tLDD_MISSING_LIB (missing %s)\n' "$rel" "$f_sz" "$miss_lib" >> "$TMP_DIR/flagged_raw.tsv"
            if [ -n "$pkg" ]; then
                printf '%s\t%s\n' "$pkg" "$rel" >> "$TMP_DIR/broken_pkg_hits.tsv"
            fi
            continue
        fi

        # Check for unresolved relocation symbols (skip host-provided symbols on dlopen plugin .so paths)
        if ! is_dlopen_plugin_path "$rel"; then
            miss_sym=$(printf '%s\n' "$ldd_out" | awk '
                match($0, /Error relocating [^:]+: [^:]+: symbol not found/) {
                    s = substr($0, RSTART, RLENGTH)
                    sub(/^Error relocating [^:]+: /, "", s)
                    sub(/: symbol not found$/, "", s)
                    print s; exit
                }
                /^undefined symbol:/ {
                    s = $3
                    gsub(/[()]/, "", s)
                    # Ignore main/host symbols if inspecting a shared library directly
                    if (s != "main") { print s; exit }
                }
            ')
            if [ -n "$miss_sym" ]; then
                printf '%s\t%s\tLDD_MISSING_SYMBOL (symbol %s)\n' "$rel" "$f_sz" "$miss_sym" >> "$TMP_DIR/flagged_raw.tsv"
                if [ -n "$pkg" ]; then
                    printf '%s\t%s\n' "$pkg" "$rel" >> "$TMP_DIR/broken_pkg_hits.tsv"
                fi
                continue
            fi
        fi

        # Record resolved dependency edges for transitive closure & stale .so orphan detection
        printf '%s\n' "$ldd_out" | awk -v src="$rel" -v upper="$UPPER_DIR" -v rom="$ROM_DIR" '
            /=>/ {
                gsub(/^[ \t]+/, "")
                soname = $1
                sub(/^[^=]*=>[ \t]*/, "")
                sub(/[ \t]*\(0x[0-9A-Fa-f]+\).*$/, "")
                rpath = $1
                if (rpath ~ /^\//) {
                    layer = "other"; rel_dep = rpath
                    if (index(rpath, upper "/") == 1) {
                        layer = "upper"
                        rel_dep = substr(rpath, length(upper) + 1)
                    } else if (index(rpath, rom "/") == 1) {
                        layer = "rom"
                        rel_dep = substr(rpath, length(rom) + 1)
                    }
                    printf "%s\t%s\t%s\t%s\n", src, soname, layer, rel_dep
                }
            }
        ' >> "$TMP_DIR/ldd_edges.tsv"

        printf '%s\t%s\t%s\t%s\tdynamic\n' "$rel" "$f_sz" "$e_kind" "$pkg" >> "$TMP_DIR/elf_surviving.tsv"
    done < "$TMP_DIR/elf_dynamic.usv"

    # Stage 6: Fixed-Point Graph Pass (Transitive Broken Deps, Stale .so Versions, Dangling Symlinks)
    # Build inventory of all files/symlinks existing in /rom and <upper> for accurate target resolution
    find "$UPPER_DIR" \( -type f -o -type l \) 2>/dev/null | awk -v p="$UPPER_DIR" '{print substr($0, length(p)+1)}' > "$TMP_DIR/all_upper_entries.txt"
    find "$ROM_DIR" \( -type f -o -type l \) 2>/dev/null | awk -v p="$ROM_DIR" '{print substr($0, length(p)+1)}' > "$TMP_DIR/all_rom_entries.txt"

    awk -F '\t' "$AWK_VER_LIB"'
        function norm_path(base_dir, target,    raw, n, i, m, parts, out, res) {
            raw = (target ~ /^\//) ? target : (base_dir "/" target)
            n = split(raw, parts, "/")
            m = 0
            for (i = 1; i <= n; i++) {
                if (parts[i] == "" || parts[i] == ".") continue
                if (parts[i] == "..") { if (m > 0) m--; continue }
                out[++m] = parts[i]
            }
            res = ""
            for (i = 1; i <= m; i++) res = res "/" out[i]
            return (res == "") ? "/" : res
        }
        function dirname_of(p,    s) {
            s = p
            sub(/\/[^\/]*$/, "", s)
            return (s == "") ? "/" : s
        }
        function basename_of(p,    s) {
            s = p
            sub(/^.*\//, "", s)
            return s
        }
        FILENAME == ARGV[1] {
            rom_so_rel[$1] = $2
            if ($3 != "" && $4 != "") {
                if (!($3 in rom_stem_ver) || ver_cmp($4, rom_stem_ver[$3]) > 0) {
                    rom_stem_ver[$3] = $4
                    rom_stem_name[$3] = $1
                }
            }
            next
        }
        FILENAME == ARGV[2] {
            flagged[$1] = 1
            next
        }
        FILENAME == ARGV[3] {
            surv[$1] = 1
            surv_sz[$1] = $2
            surv_kind[$1] = $3
            surv_pkg[$1] = $4
            surv_link[$1] = $5
            next
        }
        FILENAME == ARGV[4] {
            ec = ++edge_cnt[$1]
            edge_so[$1, ec] = $2
            edge_layer[$1, ec] = $3
            edge_dep[$1, ec] = $4
            next
        }
        FILENAME == ARGV[5] {
            sym_target[$1] = $2
            sym_pkg[$1] = $3
            next
        }
        FILENAME == ARGV[6] {
            upper_exists[$1] = 1
            next
        }
        FILENAME == ARGV[7] {
            rom_exists[$1] = 1
            next
        }
        FILENAME == ARGV[8] {
            kept_wo[$1] = 1
            next
        }
        END {
            # Resolve symlink chains inside upper to canonical relative paths for .so usage tracking
            for (s in sym_target) {
                cur = s
                for (hop = 1; hop <= 8; hop++) {
                    if (!(cur in sym_target)) break
                    cur = norm_path(dirname_of(cur), sym_target[cur])
                }
                sym_resolved[s] = cur
            }

            changed = 1
            while (changed) {
                changed = 0

                # Pass A: Transitive broken dependency cascade
                for (f in surv) {
                    if (f in flagged) continue
                    n = edge_cnt[f] + 0
                    for (i = 1; i <= n; i++) {
                        so = edge_so[f, i]
                        lyr = edge_layer[f, i]
                        dep = edge_dep[f, i]
                        resolved_dep = (dep in sym_resolved) ? sym_resolved[dep] : dep
                        if (lyr == "upper" && ((dep in flagged) || (resolved_dep in flagged))) {
                            if (!(so in rom_so_rel)) {
                                flagged[f] = 1
                                new_flag_order[++nf_cnt] = f
                                new_flag_sz[f] = surv_sz[f]
                                new_flag_reason[f] = "TRANSITIVE_BROKEN_DEP (depends on removed " so ")"
                                new_flag_pkg[f] = surv_pkg[f]
                                changed = 1
                                break
                            }
                        }
                    }
                }

                # Pass B: Stale .so version superseded by /rom with zero healthy upper consumers
                delete needed_so
                delete needed_path
                for (f in surv) {
                    if (f in flagged) continue
                    n = edge_cnt[f] + 0
                    for (i = 1; i <= n; i++) {
                        needed_so[edge_so[f, i]] = 1
                        dep = edge_dep[f, i]
                        needed_path[dep] = 1
                        if (dep in sym_resolved) needed_path[sym_resolved[dep]] = 1
                    }
                }

                for (f in surv) {
                    if (f in flagged) continue
                    b = basename_of(f)
                    if (b !~ /^lib.*\.so\.[0-9]/) continue
                    stem = ""; ver = ""
                    if (match(b, /\.so\.[0-9][A-Za-z0-9._+-]*$/)) {
                        stem = substr(b, 1, RSTART - 1)
                        ver = substr(b, RSTART + 4)
                    }
                    if (stem != "" && (stem in rom_stem_ver)) {
                        if (ver_cmp(ver, rom_stem_ver[stem]) < 0) {
                            if (!(b in needed_so) && !(f in needed_path)) {
                                flagged[f] = 1
                                new_flag_order[++nf_cnt] = f
                                new_flag_sz[f] = surv_sz[f]
                                new_flag_reason[f] = "STALE_SO_VERSION (superseded by /rom " rom_stem_name[stem] ", unused)"
                                new_flag_pkg[f] = surv_pkg[f]
                                changed = 1
                            }
                        }
                    }
                }
            }

            # Pass C: Dangling symlinks in binary/lib directories (loop for chained symlinks)
            sym_changed = 1
            while (sym_changed) {
                sym_changed = 0
                for (s in sym_target) {
                    if (s in flagged) continue
                    tgt = norm_path(dirname_of(s), sym_target[s])
                    in_upper_after = ((tgt in upper_exists) && !(tgt in flagged))
                    in_rom_after = ((tgt in rom_exists) && !(tgt in kept_wo))
                    if (!in_upper_after && !in_rom_after) {
                        flagged[s] = 1
                        new_flag_order[++nf_cnt] = s
                        new_flag_sz[s] = 0
                        new_flag_reason[s] = "DANGLING_SYMLINK (-> " sym_target[s] ")"
                        new_flag_pkg[s] = sym_pkg[s]
                        sym_changed = 1
                    }
                }
            }

            for (k = 1; k <= nf_cnt; k++) {
                p = new_flag_order[k]
                printf "FLAG\t%s\t%s\t%s\t%s\n", p, new_flag_sz[p], new_flag_reason[p], new_flag_pkg[p]
            }
            for (f in surv) {
                if (!(f in flagged)) {
                    printf "KEEP\t%s\t%s\t%s\t%s\n", f, surv_sz[f], surv_link[f], surv_pkg[f]
                }
            }
        }
    ' "$TMP_DIR/rom_solibs.tsv" \
      "$TMP_DIR/flagged_raw.tsv" \
      "$TMP_DIR/elf_surviving.tsv" \
      "$TMP_DIR/ldd_edges.tsv" \
      "$TMP_DIR/upper_symlinks.tsv" \
      "$TMP_DIR/all_upper_entries.txt" \
      "$TMP_DIR/all_rom_entries.txt" \
      "$TMP_DIR/kept_whiteouts.tsv" > "$TMP_DIR/graph_results.tsv"

    awk -F '\t' '$1 == "FLAG" {printf "%s\t%s\t%s\n", $2, $3, $4}' "$TMP_DIR/graph_results.tsv" >> "$TMP_DIR/flagged_raw.tsv"
    awk -F '\t' '$1 == "FLAG" && $5 != "" {printf "%s\t%s\n", $5, $2}' "$TMP_DIR/graph_results.tsv" >> "$TMP_DIR/broken_pkg_hits.tsv"
    awk -F '\t' '$1 == "KEEP" {printf "%s\t%s\t%s\t%s\n", $2, $3, $4, $5}' "$TMP_DIR/graph_results.tsv" > "$TMP_DIR/kept_elf_info.tsv"

    # Deduplicate flagged_raw.tsv preserving first reason per relative path
    awk -F '\t' '!seen[$1]++ {print $0}' "$TMP_DIR/flagged_raw.tsv" | sort -t "$TAB" -k1,1 > "$TMP_DIR/flagged_upper.tsv"
}

# ---------------------------------------------------------------------------
# Stage 7: Check Stale .extroot-uuid Markers (Offline Mode Only)
# ---------------------------------------------------------------------------
check_extroot_uuid() {
    : > "$TMP_DIR/flagged_uuid.tsv"
    [ "$CLEAN_UUID" -eq 1 ] || return 0
    [ "$EXTROOT_MODE" = "OFFLINE" ] || return 0

    ceu_int_uuid=""
    if [ -r "$OVERLAY_MOUNT_DIR/etc/.extroot-uuid" ]; then
        ceu_int_uuid=$(tr -d ' \t\r\n' < "$OVERLAY_MOUNT_DIR/etc/.extroot-uuid" 2>/dev/null || true)
    fi

    for ceu_cand in "$EXTROOT_DIR/etc/.extroot-uuid" "$EXTROOT_DIR/.extroot-uuid" "$UPPER_DIR/etc/.extroot-uuid"; do
        [ -f "$ceu_cand" ] || continue
        ceu_ext_uuid=$(tr -d ' \t\r\n' < "$ceu_cand" 2>/dev/null || true)
        if [ "$ceu_cand" != "$EXTROOT_DIR/etc/.extroot-uuid" ]; then
            if [ -z "$ceu_int_uuid" ] || [ "$ceu_ext_uuid" != "$ceu_int_uuid" ]; then
                ceu_sz=$(file_size_bytes "$ceu_cand")
                printf '%s\t%s\tEXTROOT_UUID_MISMATCH (stray marker %s != internal %s)\n' \
                    "$ceu_cand" "${ceu_sz:-0}" "${ceu_ext_uuid:-empty}" "${ceu_int_uuid:-new-rom}" >> "$TMP_DIR/flagged_uuid.tsv"
            fi
        else
            if [ -z "$ceu_int_uuid" ] || [ "$ceu_ext_uuid" != "$ceu_int_uuid" ]; then
                ceu_sz=$(file_size_bytes "$ceu_cand")
                printf '%s\t%s\tEXTROOT_UUID_MISMATCH (extroot %s != internal %s)\n' \
                    "$ceu_cand" "${ceu_sz:-0}" "${ceu_ext_uuid:-empty}" "${ceu_int_uuid:-new-rom}" >> "$TMP_DIR/flagged_uuid.tsv"
            fi
        fi
    done
}

# ---------------------------------------------------------------------------
# Stage 8: Plan & Reconcile opkg / apk Package Metadata
# ---------------------------------------------------------------------------
plan_pkgdb_reconciliation() {
    : > "$TMP_DIR/purge_upper_pkgs.tsv"
    : > "$TMP_DIR/keep_upper_pkgs.tsv"
    [ "$CLEAN_PKGDB" -eq 1 ] || return 0
    [ -s "$TMP_DIR/upper_pkgs.tsv" ] || return 0

    # Determine which upper packages are superseded by /rom OR had all non-conffile upper files removed
    awk -F '\t' '
        FILENAME == ARGV[1] { conf[$1] = 1; next }
        FILENAME == ARGV[2] { sup[$1] = "superseded by /rom (" $2 " <= " $3 ")"; next }
        FILENAME == ARGV[3] { rom_pkg[$1] = 1; next }
        FILENAME == ARGV[4] { flagged[$1] = 1; next }
        FILENAME == ARGV[5] { up_exists[$1] = 1; next }
        FILENAME == ARGV[6] {
            rel = $1; pkg = $2
            if (rel in conf || rel ~ /^\/etc\//) next
            pkg_total[pkg]++
            if ((rel in up_exists) && !(rel in flagged)) {
                pkg_rem[pkg]++
            }
            next
        }
        FILENAME == ARGV[7] {
            pkg = $1; ver = $2
            if (pkg in sup) {
                printf "PURGE\t%s\t%s\t%s\n", pkg, ver, sup[pkg]
            } else if ((pkg_total[pkg] + 0) > 0 && (pkg_rem[pkg] + 0) == 0) {
                printf "PURGE\t%s\t%s\tall non-config files removed\n", pkg, ver
                if (!(pkg in rom_pkg)) {
                    printf "REINSTALL\t%s\n", pkg
                }
            } else {
                printf "KEEP\t%s\t%s\n", pkg, ver
            }
        }
    ' "$TMP_DIR/all_conffiles.tsv" \
      "$TMP_DIR/superseded_pkgs.tsv" \
      "$TMP_DIR/rom_pkgs.tsv" \
      "$TMP_DIR/flagged_upper.tsv" \
      "$TMP_DIR/all_upper_entries.txt" \
      "$TMP_DIR/upper_files.tsv" \
      "$TMP_DIR/upper_pkgs.tsv" > "$TMP_DIR/pkgdb_plan.tsv"

    awk -F '\t' '$1 == "PURGE" {printf "%s\t%s\t%s\n", $2, $3, $4}' "$TMP_DIR/pkgdb_plan.tsv" > "$TMP_DIR/purge_upper_pkgs.tsv"
    awk -F '\t' '$1 == "KEEP" {printf "%s\t%s\n", $2, $3}' "$TMP_DIR/pkgdb_plan.tsv" > "$TMP_DIR/keep_upper_pkgs.tsv"
    awk -F '\t' '$1 == "REINSTALL" {print $2}' "$TMP_DIR/pkgdb_plan.tsv" >> "$TMP_DIR/reinstall_pkgs.tsv"

    if [ -s "$TMP_DIR/reinstall_pkgs.tsv" ]; then
        sort -u "$TMP_DIR/reinstall_pkgs.tsv" > "$TMP_DIR/reinstall_unique.tsv"
        mv "$TMP_DIR/reinstall_unique.tsv" "$TMP_DIR/reinstall_pkgs.tsv"
    fi
}

apply_pkgdb_reconciliation() {
    [ "$CLEAN_PKGDB" -eq 1 ] || return 0
    [ -s "$TMP_DIR/purge_upper_pkgs.tsv" ] || return 0

    if [ "$PKG_MGR" = "opkg" ]; then
        # Remove upper/usr/lib/opkg/info/<pkg>.* for purged/superseded packages
        if [ -d "$UPPER_DIR/usr/lib/opkg/info" ]; then
            while IFS="$TAB" read -r p_pkg p_ver p_why; do
                [ -n "$p_pkg" ] || continue
                for p_inf in "$UPPER_DIR/usr/lib/opkg/info/$p_pkg".*; do
                    [ -e "$p_inf" ] || [ -L "$p_inf" ] || continue
                    rm -f -- "$p_inf"
                done
            done < "$TMP_DIR/purge_upper_pkgs.tsv"
        fi

        # Reconcile upper/usr/lib/opkg/status
        if [ -f "$UPPER_DIR/usr/lib/opkg/status" ]; then
            # Count extroot-only / newer kept packages not identical to /rom
            kept_extra=$(awk -F '\t' '
                NR == FNR { rom[$1] = $2; next }
                !($1 in rom) || rom[$1] != $2 { c++ }
                END { print c + 0 }
            ' "$TMP_DIR/rom_pkgs.tsv" "$TMP_DIR/keep_upper_pkgs.tsv")

            if [ "$kept_extra" -eq 0 ] && [ -f "$ROM_DIR/usr/lib/opkg/status" ]; then
                rm -f -- "$UPPER_DIR/usr/lib/opkg/status"
            else
                awk -v keep_file="$TMP_DIR/keep_upper_pkgs.tsv" \
                    -v purge_file="$TMP_DIR/purge_upper_pkgs.tsv" '
                    BEGIN {
                        while ((getline line < keep_file) > 0) {
                            split(line, a, "\t"); keep_up[a[1]] = 1
                        }
                        close(keep_file)
                        while ((getline line < purge_file) > 0) {
                            split(line, a, "\t"); purge_up[a[1]] = 1
                        }
                        close(purge_file)
                    }
                    function flush_stanza(is_rom) {
                        if (pkg != "") {
                            if (is_rom) {
                                if (!(pkg in keep_up)) {
                                    printf "%s\n\n", stanza
                                    emitted[pkg] = 1
                                }
                            } else {
                                if ((pkg in keep_up) && !(pkg in purge_up) && !(pkg in emitted)) {
                                    printf "%s\n\n", stanza
                                    emitted[pkg] = 1
                                }
                            }
                        }
                        pkg = ""; stanza = ""
                    }
                    FNR == 1 && NR > 1 {
                        flush_stanza(1)
                        in_upper = 1
                    }
                    /^[ \t]*$/ {
                        flush_stanza(in_upper ? 0 : 1)
                        next
                    }
                    {
                        if ($0 ~ /^Package:[ \t]*/) {
                            pkg = $0
                            sub(/^Package:[ \t]*/, "", pkg)
                        }
                        stanza = (stanza == "") ? $0 : (stanza "\n" $0)
                    }
                    END {
                        flush_stanza(in_upper ? 0 : 1)
                    }
                ' "${ROM_DIR}/usr/lib/opkg/status" "${UPPER_DIR}/usr/lib/opkg/status" > "$UPPER_DIR/usr/lib/opkg/status.tmp"
                mv "$UPPER_DIR/usr/lib/opkg/status.tmp" "$UPPER_DIR/usr/lib/opkg/status"
            fi
        fi
    elif [ "$PKG_MGR" = "apk" ] && [ -f "$UPPER_DIR/lib/apk/db/installed" ]; then
        kept_extra=$(awk -F '\t' '
            NR == FNR { rom[$1] = $2; next }
            !($1 in rom) || rom[$1] != $2 { c++ }
            END { print c + 0 }
        ' "$TMP_DIR/rom_pkgs.tsv" "$TMP_DIR/keep_upper_pkgs.tsv")

        if [ "$kept_extra" -eq 0 ] && [ -f "$ROM_DIR/lib/apk/db/installed" ]; then
            rm -f -- "$UPPER_DIR/lib/apk/db/installed"
        elif [ -f "$ROM_DIR/lib/apk/db/installed" ]; then
            awk -v keep_file="$TMP_DIR/keep_upper_pkgs.tsv" \
                -v purge_file="$TMP_DIR/purge_upper_pkgs.tsv" '
                BEGIN {
                    while ((getline line < keep_file) > 0) {
                        split(line, a, "\t"); keep_up[a[1]] = 1
                    }
                    close(keep_file)
                    while ((getline line < purge_file) > 0) {
                        split(line, a, "\t"); purge_up[a[1]] = 1
                    }
                    close(purge_file)
                }
                function flush_stanza(is_rom) {
                    if (pkg != "") {
                        if (is_rom) {
                            if (!(pkg in keep_up)) {
                                printf "%s\n\n", stanza
                                emitted[pkg] = 1
                            }
                        } else {
                            if ((pkg in keep_up) && !(pkg in purge_up) && !(pkg in emitted)) {
                                printf "%s\n\n", stanza
                                emitted[pkg] = 1
                            }
                        }
                    }
                    pkg = ""; stanza = ""
                }
                FNR == 1 && NR > 1 {
                    flush_stanza(1)
                    in_upper = 1
                }
                /^[ \t]*$/ {
                    flush_stanza(in_upper ? 0 : 1)
                    next
                }
                {
                    if ($0 ~ /^P:/) pkg = substr($0, 3)
                    stanza = (stanza == "") ? $0 : (stanza "\n" $0)
                }
                END {
                    flush_stanza(in_upper ? 0 : 1)
                }
            ' "$ROM_DIR/lib/apk/db/installed" "$UPPER_DIR/lib/apk/db/installed" > "$UPPER_DIR/lib/apk/db/installed.tmp"
            mv "$UPPER_DIR/lib/apk/db/installed.tmp" "$UPPER_DIR/lib/apk/db/installed"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Stage 9: Report, Backup, and Execute Cleanup (--clean)
# ---------------------------------------------------------------------------
format_bytes() {
    fb_b="${1:-0}"
    if [ "$fb_b" -ge 1048576 ]; then
        awk -v b="$fb_b" 'BEGIN {printf "%.2f MiB (%d B)", b / 1048576, b}'
    elif [ "$fb_b" -ge 1024 ]; then
        awk -v b="$fb_b" 'BEGIN {printf "%.1f KiB (%d B)", b / 1024, b}'
    else
        printf '%d B' "$fb_b"
    fi
}

create_preclean_backup() {
    [ -n "$BACKUP_FILE" ] || return 0
    mkdir -p "$TMP_DIR/bk_stage/manifest"
    cp "$TMP_DIR/flagged_upper.tsv" "$TMP_DIR/bk_stage/manifest/flagged_upper.tsv" 2>/dev/null || true
    cp "$TMP_DIR/flagged_uuid.tsv" "$TMP_DIR/bk_stage/manifest/flagged_uuid.tsv" 2>/dev/null || true
    cp "$TMP_DIR/purge_upper_pkgs.tsv" "$TMP_DIR/bk_stage/manifest/purge_upper_pkgs.tsv" 2>/dev/null || true

    while IFS="$TAB" read -r b_rel _; do
        [ -n "$b_rel" ] || continue
        b_src="$UPPER_DIR$b_rel"
        # Skip character device whiteout nodes (cannot mknod without root on restore; recorded in manifest)
        [ -c "$b_src" ] && continue
        if [ -f "$b_src" ] || [ -L "$b_src" ]; then
            b_dst_dir="$TMP_DIR/bk_stage/upper$(dirname "$b_rel")"
            mkdir -p "$b_dst_dir"
            cp -P "$b_src" "$b_dst_dir/" 2>/dev/null || return 1
        fi
    done < "$TMP_DIR/flagged_upper.tsv"

    while IFS="$TAB" read -r u_path _; do
        [ -n "$u_path" ] || continue
        if [ -f "$u_path" ]; then
            mkdir -p "$TMP_DIR/bk_stage/uuid"
            cp "$u_path" "$TMP_DIR/bk_stage/uuid/$(basename "$u_path").$(printf '%s' "$u_path" | tr '/' '_')" || return 1
        fi
    done < "$TMP_DIR/flagged_uuid.tsv"

    if [ -d "$UPPER_DIR/usr/lib/opkg" ]; then
        mkdir -p "$TMP_DIR/bk_stage/pkgdb"
        cp -R "$UPPER_DIR/usr/lib/opkg" "$TMP_DIR/bk_stage/pkgdb/" 2>/dev/null || return 1
    fi
    if [ -d "$UPPER_DIR/lib/apk/db" ]; then
        mkdir -p "$TMP_DIR/bk_stage/pkgdb"
        cp -R "$UPPER_DIR/lib/apk/db" "$TMP_DIR/bk_stage/pkgdb/" 2>/dev/null || return 1
    fi

    mkdir -p "$(dirname "$BACKUP_FILE")"
    tar -czf "$BACKUP_FILE" -C "$TMP_DIR/bk_stage" . || return 1
    rm -rf "$TMP_DIR/bk_stage"
    log_info "Saved pre-clean backup archive to $BACKUP_FILE"
}

prune_empty_upper_dirs() {
    for peu_sub in bin sbin lib lib64 usr/bin usr/sbin usr/lib usr/lib64 usr/libexec \
                   usr/local/bin usr/local/sbin usr/local/lib; do
        [ -d "$UPPER_DIR/$peu_sub" ] || continue
        find "$UPPER_DIR/$peu_sub" -depth -type d 2>/dev/null | while IFS= read -r peu_d; do
            [ -n "$peu_d" ] || continue
            rmdir "$peu_d" 2>/dev/null || true
        done
    done
    for peu_top in usr/local usr; do
        [ -d "$UPPER_DIR/$peu_top" ] && { rmdir "$UPPER_DIR/$peu_top" 2>/dev/null || true; }
    done
}

print_report_and_act() {
    upper_cnt=$(wc -l < "$TMP_DIR/flagged_upper.tsv" | tr -d ' ')
    uuid_cnt=$(wc -l < "$TMP_DIR/flagged_uuid.tsv" | tr -d ' ')
    pkg_purge_cnt=$(wc -l < "$TMP_DIR/purge_upper_pkgs.tsv" | tr -d ' ')
    total_cnt=$((upper_cnt + uuid_cnt))

    total_bytes=$(awk -F '\t' '{s += ($2 + 0)} END {print s + 0}' "$TMP_DIR/flagged_upper.tsv" "$TMP_DIR/flagged_uuid.tsv")
    human_bytes=$(format_bytes "$total_bytes")

    printf '\n======================================================================\n'
    if [ "$DO_CLEAN" -eq 1 ]; then
        printf ' OpenWrt Extroot Cleaner — CLEAN MODE\n'
    else
        printf ' OpenWrt Extroot Cleaner — DRY-RUN MODE (pass --clean to delete)\n'
    fi
    printf '======================================================================\n'
    printf '  ROM Baseline : %s (%s)\n' "$ROM_DIR" "$ROM_RELEASE_DESC"
    printf '  ELF Arch/Kmod: %s | kernel=%s\n' "${ROM_ELF_SIG:-unknown}" "${ROM_KVER:-unknown}"
    printf '  Extroot Mount: %s (mode=%s, dev=%s, fs=%s)\n' "$EXTROOT_DIR" "$EXTROOT_MODE" "$EXTROOT_DEV" "$EXTROOT_FSTYPE"
    printf '  Package Mgr  : %s\n' "$PKG_MGR"
    printf -- '----------------------------------------------------------------------\n'

    if [ "$VERBOSE" -eq 1 ] && [ -s "$TMP_DIR/kept_elf_info.tsv" ]; then
        kept_cnt=$(wc -l < "$TMP_DIR/kept_elf_info.tsv" | tr -d ' ')
        printf '\n[KEPT HEALTHY EXTROOT ELF BINARIES / LIBRARIES: %s]\n' "$kept_cnt"
        while IFS="$TAB" read -r k_rel k_sz k_link k_pkg; do
            printf '  [KEEP] %s (%s, %s%s)\n' "$UPPER_DIR$k_rel" "$k_link" "$(format_bytes "$k_sz")" "${k_pkg:+, pkg=$k_pkg}"
        done < "$TMP_DIR/kept_elf_info.tsv"
    fi

    if [ -s "$TMP_DIR/feed_outdated_notices.tsv" ]; then
        printf '\n[NOTICE: WORKING EXTROOT-ONLY PACKAGES OLDER THAN CURRENT RELEASE FEED]\n'
        while IFS="$TAB" read -r o_pkg o_uv o_fv; do
            printf '  [OUTDATED_EXTROOT_PKG] %s (installed: %s -> feed: %s; pass --strict-feeds to purge)\n' "$o_pkg" "$o_uv" "$o_fv"
        done < "$TMP_DIR/feed_outdated_notices.tsv"
    fi

    if [ "$total_cnt" -eq 0 ] && [ "$pkg_purge_cnt" -eq 0 ]; then
        printf '\nNo stale binaries, broken .so libraries, whiteouts, UUID mismatches, or stale package entries found.\n'
        return 0
    fi

    if [ "$upper_cnt" -gt 0 ]; then
        printf '\n[ITEMS IN %s FLAGGED FOR DELETION: %s]\n' "$UPPER_DIR" "$upper_cnt"
        while IFS="$TAB" read -r f_rel f_sz f_reason; do
            printf '  [DELETE] %s  [%s] (%s)\n' "$UPPER_DIR$f_rel" "$f_reason" "$(format_bytes "$f_sz")"
        done < "$TMP_DIR/flagged_upper.tsv"
    fi

    if [ "$uuid_cnt" -gt 0 ]; then
        printf '\n[EXTROOT UUID MARKERS FLAGGED FOR DELETION: %s]\n' "$uuid_cnt"
        while IFS="$TAB" read -r u_path _ u_reason; do
            printf '  [DELETE] %s  [%s]\n' "$u_path" "$u_reason"
        done < "$TMP_DIR/flagged_uuid.tsv"
    fi

    if [ "$pkg_purge_cnt" -gt 0 ]; then
        printf '\n[PACKAGE DATABASE ENTRIES TO RECONCILE (%s): %s]\n' "$PKG_MGR" "$pkg_purge_cnt"
        while IFS="$TAB" read -r p_pkg p_ver p_why; do
            printf '  [PKGDB] %s (%s) — %s\n' "$p_pkg" "$p_ver" "$p_why"
        done < "$TMP_DIR/purge_upper_pkgs.tsv"
    fi

    printf '\nSummary: %s file(s)/marker(s) (%s), %s package record(s).\n' "$total_cnt" "$human_bytes" "$pkg_purge_cnt"

    if [ -s "$TMP_DIR/reinstall_pkgs.tsv" ]; then
        reinst_list=$(tr '\n' ' ' < "$TMP_DIR/reinstall_pkgs.tsv" | sed 's/[ \t]*$//')
        if [ "$PKG_MGR" = "apk" ]; then
            printf 'Reinstall hint (post-reboot): apk -U add %s\n' "$reinst_list"
        else
            printf 'Reinstall hint (post-reboot): opkg update && opkg install %s\n' "$reinst_list"
        fi
    fi

    if [ "$DO_CLEAN" -eq 0 ]; then
        printf '\nDry-run complete — no files were modified. Re-run with --clean to apply.\n'
        return 0
    fi

    # --clean execution
    if [ -n "$BACKUP_FILE" ]; then
        if ! create_preclean_backup; then
            log_err "Failed to create backup archive '$BACKUP_FILE'; aborting before deleting any files."
            exit 1
        fi
    fi

    del_ok=0
    del_fail=0

    while IFS="$TAB" read -r f_rel _; do
        [ -n "$f_rel" ] || continue
        f_target="$UPPER_DIR$f_rel"
        if rm -f -- "$f_target" 2>/dev/null; then
            del_ok=$((del_ok + 1))
        else
            log_err "Failed to remove $f_target"
            del_fail=$((del_fail + 1))
        fi
    done < "$TMP_DIR/flagged_upper.tsv"

    while IFS="$TAB" read -r u_path _; do
        [ -n "$u_path" ] || continue
        if rm -f -- "$u_path" 2>/dev/null; then
            del_ok=$((del_ok + 1))
        else
            log_err "Failed to remove $u_path"
            del_fail=$((del_fail + 1))
        fi
    done < "$TMP_DIR/flagged_uuid.tsv"

    apply_pkgdb_reconciliation
    prune_empty_upper_dirs

    # In offline mode, clear stale OverlayFS workdir contents if writable
    if [ "$EXTROOT_MODE" = "OFFLINE" ] && [ -d "$EXTROOT_DIR/work" ]; then
        find "$EXTROOT_DIR/work" -mindepth 1 -depth -exec rm -rf -- {} + 2>/dev/null || true
    fi

    sync

    printf '\nCleanup complete: removed %s item(s) (%s), reconciled %s package record(s).\n' "$del_ok" "$human_bytes" "$pkg_purge_cnt"
    if [ "$EXTROOT_MODE" = "LIVE" ]; then
        printf 'IMPORTANT: Extroot was cleaned live on %s. Run '\''reboot'\'' immediately so OverlayFS refreshes cleanly.\n' "$EXTROOT_DIR"
    else
        printf 'Extroot at %s is ready. Unmount if temporary and run '\''reboot'\'' to boot with extroot.\n' "$EXTROOT_DIR"
    fi

    if [ "$del_fail" -gt 0 ]; then
        exit 1
    fi
}

main() {
    parse_args "$@"
    check_required_tools
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/extrootcleaner.XXXXXX") || {
        log_err "Failed to create temporary working directory in ${TMPDIR:-/tmp}."
        exit 1
    }
    detect_extroot_target
    inspect_rom_baseline
    load_package_databases
    run_feed_crosscheck
    scan_and_classify_upper
    check_extroot_uuid
    plan_pkgdb_reconciliation
    print_report_and_act
}

main "$@"
