#!/bin/sh
# tests/run_tests.sh - Automated test suite for extroot-cleaner.sh
# Compiles real C ELF binaries, versioned .so libraries, .ko modules, and .ipk feeds.

set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
CLEANER="$SCRIPT_DIR/../extroot-cleaner.sh"

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/extrootcleaner-tests.XXXXXX")
# shellcheck disable=SC2317,SC2329
cleanup() {
    if [ -n "$TEST_ROOT" ] && [ -d "$TEST_ROOT" ]; then
        rm -rf "$TEST_ROOT"
    fi
}
trap cleanup EXIT INT TERM HUP

PASS_CNT=0
FAIL_CNT=0

pass() {
    PASS_CNT=$((PASS_CNT + 1))
    printf '  [PASS] %s\n' "$1"
}

fail() {
    FAIL_CNT=$((FAIL_CNT + 1))
    printf '  [FAIL] %s\n' "$1" >&2
}

assert_contains() {
    ac_haystack="$1"
    ac_needle="$2"
    ac_msg="$3"
    case "$ac_haystack" in
        *"$ac_needle"*) pass "$ac_msg" ;;
        *)
            fail "$ac_msg (missing '$ac_needle')"
            printf -- '--- OUTPUT ---\n%s\n--------------\n' "$ac_haystack" >&2
            ;;
    esac
}

assert_not_contains() {
    anc_haystack="$1"
    anc_needle="$2"
    anc_msg="$3"
    case "$anc_haystack" in
        *"$anc_needle"*)
            fail "$anc_msg (unexpectedly found '$anc_needle')"
            ;;
        *) pass "$anc_msg" ;;
    esac
}

assert_exists() {
    if [ -e "$1" ] || [ -L "$1" ]; then
        pass "$2"
    else
        fail "$2 (expected '$1' to exist)"
    fi
}

assert_not_exists() {
    if [ ! -e "$1" ] && [ ! -L "$1" ]; then
        pass "$2"
    else
        fail "$2 (expected '$1' to be deleted)"
    fi
}

# Helper to build a valid OpenWrt .ipk (tar.gz containing debian-binary, control.tar.gz, data.tar.gz)
build_ipk() {
    bi_pkg="$1"
    bi_ver="$2"
    bi_arch="$3"
    bi_data_dir="$4"
    bi_out_ipk="$5"

    bi_work="$TEST_ROOT/ipk_build_${bi_pkg}"
    rm -rf "$bi_work"
    mkdir -p "$bi_work/ctrl" "$bi_work/pkg"
    printf '2.0\n' > "$bi_work/pkg/debian-binary"
    cat > "$bi_work/ctrl/control" <<EOF
Package: $bi_pkg
Version: $bi_ver
Architecture: $bi_arch
EOF
    tar -czf "$bi_work/pkg/control.tar.gz" -C "$bi_work/ctrl" .
    tar -czf "$bi_work/pkg/data.tar.gz" -C "$bi_data_dir" .
    tar -czf "$bi_out_ipk" -C "$bi_work/pkg" ./debian-binary ./control.tar.gz ./data.tar.gz
    rm -rf "$bi_work"
}

printf '======================================================================\n'
printf ' Running extroot-cleaner.sh Automated Test Suite\n'
printf '======================================================================\n'

# ---------------------------------------------------------------------------
# Test 1: Startup Tool Preflight & Missing /rom/sbin/block Warning
# ---------------------------------------------------------------------------
printf '\n[Test 1] Startup preflight checks\n'
T1_BIN="$TEST_ROOT/t1_bin"
mkdir -p "$T1_BIN" "$TEST_ROOT/t1_rom/bin"
# Symlink everything needed EXCEPT 'strings'
for cmd in sh awk sed grep find sort tr cut head wc ls rm mv mkdir rmdir \
           readlink dirname basename sync mktemp tar gzip sha256sum hexdump ldd; do
    cmd_path=$(command -v "$cmd" 2>/dev/null || true)
    [ -n "$cmd_path" ] && ln -s "$cmd_path" "$T1_BIN/$cmd"
done

set +e
t1_out=$(PATH="$T1_BIN" /bin/sh "$CLEANER" --rom "$TEST_ROOT/t1_rom" 2>&1)
t1_rc=$?
set -e
if [ "$t1_rc" -eq 2 ]; then
    pass "Exits with code 2 when a required base utility (strings) is missing"
else
    fail "Expected exit code 2 for missing strings, got $t1_rc"
fi
assert_contains "$t1_out" "strings" "Startup check names missing 'strings' utility"

# ---------------------------------------------------------------------------
# Test 2: Mount Discovery (/overlay vs /mnt/* vs Unmounted)
# ---------------------------------------------------------------------------
printf '\n[Test 2] Extroot mount verification (/overlay -> /mnt)\n'
T2="$TEST_ROOT/t2"
mkdir -p "$T2/rom/bin" "$T2/overlay_jffs2/upper" "$T2/mnt/sda1/upper" "$T2/mnt_empty"
gcc -x c - -o "$T2/rom/bin/busybox" <<'EOF'
int main(void) { return 0; }
EOF

# 2a: /overlay is jffs2 and /mnt is empty -> error exit 1
cat > "$T2/mounts_unmounted" <<EOF
/dev/mtdblock6 $T2/overlay_jffs2 jffs2 rw,relatime 0 0
EOF
set +e
t2a_out=$(EXTROOTCLEANER_PROC_MOUNTS="$T2/mounts_unmounted" \
          EXTROOTCLEANER_OVERLAY_DIR="$T2/overlay_jffs2" \
          EXTROOTCLEANER_MNT_DIR="$T2/mnt_empty" \
          EXTROOTCLEANER_WARN_MISSING_BLOCK=1 \
          /bin/sh "$CLEANER" --rom "$T2/rom" --offline 2>&1)
t2a_rc=$?
set -e
if [ "$t2a_rc" -eq 1 ]; then
    pass "Exits with code 1 when /overlay is jffs2 and /mnt has no extroot"
else
    fail "Expected exit code 1 when unmounted, got $t2a_rc"
fi
assert_contains "$t2a_out" "NOT extroot" "Explains why /overlay is not extroot"
assert_contains "$t2a_out" "block-mount" "Warns when /rom/sbin/block is missing"

# 2b: /overlay is ext4 on eMMC with LABEL="rootfs_data" (internal!), extroot is at /mnt/sda1 matching fstab UUID
mkdir -p "$T2/rom/sbin"
printf '#!/bin/sh\nexit 0\n' > "$T2/rom/sbin/block"
chmod +x "$T2/rom/sbin/block"
cat > "$T2/mounts_offline" <<EOF
/dev/mmcblk0p3 $T2/overlay_jffs2 ext4 rw,relatime 0 0
/dev/sda1 $T2/mnt/sda1 ext4 rw,relatime 0 0
EOF
cat > "$T2/block_info.txt" <<EOF
/dev/mmcblk0p3: UUID="1111-internal" LABEL="rootfs_data" TYPE="ext4"
/dev/sda1: UUID="9999-extroot" LABEL="extroot" TYPE="ext4"
EOF
cat > "$T2/fstab" <<EOF
config global
	option anon_mount '0'

config mount 'extroot'
	option target '/overlay'
	option uuid '9999-extroot'
	option enabled '1'
EOF
t2b_out=$(EXTROOTCLEANER_PROC_MOUNTS="$T2/mounts_offline" \
          EXTROOTCLEANER_BLOCK_INFO_FILE="$T2/block_info.txt" \
          EXTROOTCLEANER_FSTAB="$T2/fstab" \
          EXTROOTCLEANER_OVERLAY_DIR="$T2/overlay_jffs2" \
          EXTROOTCLEANER_MNT_DIR="$T2/mnt" \
          /bin/sh "$CLEANER" --rom "$T2/rom" --offline 2>&1)
assert_contains "$t2b_out" "Found offline extroot mounted at $T2/mnt/sda1" "Ignores internal rootfs_data ext4 and finds /mnt/sda1"

# 2c: /overlay itself points to /dev/sda1 ext4 extroot -> LIVE mode
mkdir -p "$T2/live_overlay/upper" "$T2/live_overlay/etc"
printf 'valid-live-uuid\n' > "$T2/live_overlay/etc/.extroot-uuid"
cat > "$T2/mounts_live" <<EOF
/dev/sda1 $T2/live_overlay ext4 rw,relatime 0 0
EOF
t2c_out=$(EXTROOTCLEANER_PROC_MOUNTS="$T2/mounts_live" \
          EXTROOTCLEANER_BLOCK_INFO_FILE="$T2/block_info.txt" \
          EXTROOTCLEANER_FSTAB="$T2/fstab" \
          EXTROOTCLEANER_OVERLAY_DIR="$T2/live_overlay" \
          EXTROOTCLEANER_MNT_DIR="$T2/mnt_empty" \
          /bin/sh "$CLEANER" --rom "$T2/rom" --offline 2>&1)
assert_contains "$t2c_out" "mode=LIVE" "Recognizes /overlay on external /dev/sda1 as LIVE extroot"
assert_not_contains "$t2c_out" "EXTROOT_UUID_MISMATCH" "Does not flag .extroot-uuid when live extroot is already mounted"

# ---------------------------------------------------------------------------
# Test 3: End-to-End Multi-Signal Classification, Feed Checksums, Backup & Clean
# ---------------------------------------------------------------------------
printf '\n[Test 3] Full multi-signal classification, .ipk feed checksums, dry-run & --clean\n'
T3="$TEST_ROOT/t3"
ROM="$T3/rom"
OV_INT="$T3/internal_overlay"
EXT="$T3/mnt/sda1"
UP="$EXT/upper"
FEED="$T3/feed"
SRC="$T3/src"

mkdir -p "$ROM/bin" "$ROM/sbin" "$ROM/lib" "$ROM/usr/bin" "$ROM/usr/sbin" "$ROM/usr/lib" \
         "$ROM/lib/modules/6.6.73" "$ROM/etc/opkg" "$ROM/etc/rc.d" "$ROM/usr/lib/opkg/info" \
         "$OV_INT/etc" \
         "$EXT/etc" "$EXT/work/work" \
         "$UP/bin" "$UP/sbin" "$UP/lib" "$UP/usr/bin" "$UP/usr/sbin" "$UP/usr/lib" \
         "$UP/lib/modules/5.15.150" "$UP/lib/modules/6.6.73" \
         "$UP/etc/config" "$UP/etc/rc.d" "$UP/usr/lib/opkg/info" \
         "$FEED" "$SRC"

cat > "$ROM/etc/openwrt_release" <<'EOF'
DISTRIB_ID='OpenWrt'
DISTRIB_RELEASE='24.10.1'
DISTRIB_REVISION='r28597-0425664679'
DISTRIB_DESCRIPTION='OpenWrt 24.10.1 r28597-0425664679'
EOF

printf '#!/bin/sh\nexit 0\n' > "$ROM/sbin/block"
chmod +x "$ROM/sbin/block"

# Reference /rom/bin/busybox ELF + identical symlink & identical binary
gcc -x c - -o "$ROM/bin/busybox" <<'EOF'
int main(void) { return 0; }
EOF
ln -s busybox "$ROM/bin/sh"
ln -s busybox "$UP/bin/sh"

gcc -x c - -o "$ROM/usr/bin/samebin" <<'EOF'
#include <stdio.h>
int main(void) { puts("same"); return 0; }
EOF
cp "$ROM/usr/bin/samebin" "$UP/usr/bin/samebin"

# 1. PKG_OLDER_THAN_ROM: dnsmasq 2.90-r3 in /rom vs 2.89-r1 in upper (with protected /etc/config/dhcp conffile)
gcc -x c - -o "$ROM/usr/sbin/dnsmasq" <<'EOF'
const char *ver = "dnsmasq 2.90";
int main(void) { return 0; }
EOF
gcc -x c - -o "$UP/usr/sbin/dnsmasq" <<'EOF'
const char *ver = "dnsmasq 2.89";
int main(void) { return 0; }
EOF
printf 'config dnsmasq\n\toption domainneeded 1\n' > "$UP/etc/config/dhcp"

# 2. Whiteouts: binary/lib whiteout hiding /rom/usr/lib/libhidden.so.1 vs /etc/rc.d/S50disabled whiteout
gcc -shared -fPIC -x c - -Wl,-soname,libhidden.so.1 -o "$ROM/usr/lib/libhidden.so.1" <<'EOF'
int hidden_fn(void) { return 42; }
EOF
printf '#!/bin/sh\n' > "$ROM/etc/rc.d/S50disabled"
: > "$UP/usr/lib/libhidden.so.1"
: > "$UP/etc/rc.d/S50disabled"
cat > "$T3/test_whiteouts.txt" <<'EOF'
/usr/lib/libhidden.so.1
/etc/rc.d/S50disabled
EOF

# 3. ELF_ARCH_MISMATCH: synthetic 32-bit Big-Endian MIPS ELF binary in upper/usr/bin/mips_foreign
python3 -c '
hdr = bytes.fromhex("7f454c4601020100000000000000000000020008") + b"\x00" * 64
open("'"$UP/usr/bin/mips_foreign"'", "wb").write(hdr)
'

# 4. KMOD_VERMAGIC_MISMATCH vs valid custom .ko
gcc -c -x c - -o "$ROM/lib/modules/6.6.73/rom_base.ko" <<'EOF'
const char __module_vermagic[] = "vermagic=6.6.73 SMP mod_unload ";
int init_mod(void) { return 0; }
EOF
gcc -c -x c - -o "$UP/lib/modules/5.15.150/old_kdir.ko" <<'EOF'
const char __module_vermagic[] = "vermagic=5.15.150 SMP mod_unload ";
int init_old(void) { return 0; }
EOF
gcc -c -x c - -o "$UP/lib/modules/6.6.73/bad_vermagic.ko" <<'EOF'
const char __module_vermagic[] = "vermagic=6.6.30 SMP mod_unload ";
int init_bad(void) { return 0; }
EOF
gcc -c -x c - -o "$UP/lib/modules/6.6.73/good_usb.ko" <<'EOF'
const char __module_vermagic[] = "vermagic=6.6.73 SMP mod_unload ";
int init_good(void) { return 0; }
EOF

# 5. LDD_MISSING_LIB, LDD_MISSING_SYMBOL, TRANSITIVE_BROKEN_DEP, DANGLING_SYMLINK
# 5a: Missing library (link against temp libnonexistent.so.9, then don't ship it)
gcc -shared -fPIC -x c - -Wl,-soname,libnonexistent.so.9 -o "$SRC/libnonexistent.so.9" <<'EOF'
int gone_fn(void) { return 1; }
EOF
ln -s libnonexistent.so.9 "$SRC/libnonexistent.so"
gcc -x c - -L"$SRC" -lnonexistent -o "$UP/usr/bin/need_missing_lib" <<'EOF'
int gone_fn(void);
int main(void) { return gone_fn(); }
EOF

# 5b: Missing symbol against upgraded /rom library!
# Old v1 of libcore.so.1 had core_v1_removed(); new /rom libcore.so.1 dropped core_v1_removed()!
gcc -shared -fPIC -x c - -Wl,-soname,libcore.so.1 -o "$SRC/libcore_v1.so" <<'EOF'
int core_v1_removed(void) { return 10; }
int core_v2_api(void) { return 20; }
EOF
ln -sf libcore_v1.so "$SRC/libcore.so"
gcc -x c - -L"$SRC" -lcore -o "$UP/usr/bin/broken_sym_app" <<'EOF'
int core_v1_removed(void);
int main(void) { return core_v1_removed(); }
EOF
gcc -shared -fPIC -x c - -Wl,-soname,libcore.so.1 -o "$ROM/usr/lib/libcore.so.1" <<'EOF'
int core_v2_api(void) { return 20; }
EOF

# 5c: Transitive broken dependency + dangling symlink
gcc -shared -fPIC -x c - -Wl,-soname,libbrokenchain.so.1 -L"$SRC" -lnonexistent -o "$UP/usr/lib/libbrokenchain.so.1" <<'EOF'
int gone_fn(void);
int chain_fn(void) { return gone_fn() + 1; }
EOF
ln -s libbrokenchain.so.1 "$UP/usr/lib/libbrokenchain.so"
gcc -x c - -L"$UP/usr/lib" -Wl,-rpath-link,"$SRC" -lbrokenchain -o "$UP/usr/bin/chain_consumer" <<'EOF'
int chain_fn(void);
int main(void) { return chain_fn(); }
EOF

# 6. STALE_SO_VERSION (unused old ABI .so deleted vs in-use old ABI .so kept!)
gcc -shared -fPIC -x c - -Wl,-soname,libubox.so.20240329 -o "$ROM/lib/libubox.so.20240329" <<'EOF'
int ubox_new(void) { return 2; }
EOF
gcc -shared -fPIC -x c - -Wl,-soname,libubox.so.20230523 -o "$UP/lib/libubox.so.20230523" <<'EOF'
int ubox_old(void) { return 1; }
EOF

# Old .so in upper that IS actively needed by a healthy extroot binary -> BOTH must be KEPT
gcc -shared -fPIC -x c - -Wl,-soname,libkeepabi.so.1 -o "$UP/usr/lib/libkeepabi.so.1" <<'EOF'
int keepabi_fn(void) { return 7; }
EOF
gcc -shared -fPIC -x c - -Wl,-soname,libkeepabi.so.2 -o "$ROM/usr/lib/libkeepabi.so.2" <<'EOF'
int keepabi_v2(void) { return 8; }
EOF
ln -s "$UP/usr/lib/libkeepabi.so.1" "$SRC/libkeepabi.so"
gcc -x c - -L"$SRC" -Wl,-rpath-link,"$UP/usr/lib" -lkeepabi -o "$UP/usr/bin/keepabi_user" <<'EOF'
int keepabi_fn(void);
int main(void) { return keepabi_fn(); }
EOF

# 7. SHADOWS_NEWER_ROM_BIN via strings OpenWrt r<rev>
gcc -x c - -o "$ROM/usr/bin/shadowtool" <<'EOF'
const char *banner = "Built by OpenWrt GCC 13.3.0 r28597-0425664679";
int main(void) { return 0; }
EOF
gcc -x c - -o "$UP/usr/bin/shadowtool" <<'EOF'
const char *banner = "Built by OpenWrt GCC 12.3.0 r23497-6637af95aa";
int main(void) { return 0; }
EOF

# 8. Healthy extroot-only custom library + binary + static ELF binary (must ALL be KEPT)
gcc -shared -fPIC -x c - -Wl,-soname,libextgood.so.1 -o "$UP/usr/lib/libextgood.so.1" <<'EOF'
int extgood_run(void) { return 99; }
EOF
ln -s libextgood.so.1 "$UP/usr/lib/libextgood.so"
gcc -x c - -L"$UP/usr/lib" -lextgood -o "$UP/usr/bin/goodapp" <<'EOF'
int extgood_run(void);
int main(void) { return extgood_run(); }
EOF

# Build a tiny nostdlib static ELF executable so no static libc package is needed on host
gcc -nostdlib -static -Wl,-e,_start -x c - -o "$UP/usr/bin/static_agent" <<'EOF'
void _start(void) {
#if defined(__x86_64__)
    __asm__ volatile ("mov $60, %%rax; xor %%rdi, %%rdi; syscall" ::: "rax", "rdi");
#else
    for (;;) {}
#endif
}
EOF

# 9. Upstream Feed .ipk packages:
#    - goodapp (1.2.0-r1): upper binary matches .ipk data.tar.gz -> KEPT
#    - corruptpkg (2.0.0-r1): upper claims 2.0.0-r1 == feed, but binary bytes differ -> FEED_CHECKSUM_MISMATCH
#    - oldextpkg (1.0.0-r1 in upper, 1.5.0-r1 in feed): working binary -> notice by default, cleaned with --strict-feeds
mkdir -p "$T3/pkg_good/usr/bin" "$T3/pkg_good/usr/lib"
cp "$UP/usr/bin/goodapp" "$T3/pkg_good/usr/bin/goodapp"
cp "$UP/usr/lib/libextgood.so.1" "$T3/pkg_good/usr/lib/libextgood.so.1"
cp -P "$UP/usr/lib/libextgood.so" "$T3/pkg_good/usr/lib/libextgood.so"
build_ipk "goodapp" "1.2.0-r1" "x86_64" "$T3/pkg_good" "$FEED/goodapp_1.2.0-r1_x86_64.ipk"

mkdir -p "$T3/pkg_corrupt/usr/bin" "$T3/pkg_corrupt/usr/lib"
gcc -x c - -o "$T3/pkg_corrupt/usr/bin/corrupt_bin" <<'EOF'
const char *clean_build = "official-24.10-build";
int main(void) { return 0; }
EOF
gcc -shared -fPIC -x c - -Wl,-soname,libcorrupt.so.1 -o "$T3/pkg_corrupt/usr/lib/libcorrupt.so.1" <<'EOF'
int corrupt_lib_fn(void) { return 2410; }
EOF
build_ipk "corruptpkg" "2.0.0-r1" "x86_64" "$T3/pkg_corrupt" "$FEED/corruptpkg_2.0.0-r1_x86_64.ipk"
# Corrupt/alter the copies on extroot upper, and link an untracked binary against libcorrupt.so.1
# so ldd passes on transitive_consumer while Stage 6 cascades TRANSITIVE_BROKEN_DEP!
gcc -x c - -o "$UP/usr/bin/corrupt_bin" <<'EOF'
const char *clean_build = "stale-or-corrupted-usb-binary";
int main(void) { return 1; }
EOF
gcc -shared -fPIC -x c - -Wl,-soname,libcorrupt.so.1 -o "$UP/usr/lib/libcorrupt.so.1" <<'EOF'
int corrupt_lib_fn(void) { return 2305; }
EOF
ln -s "$UP/usr/lib/libcorrupt.so.1" "$SRC/libcorrupt.so"
gcc -x c - -L"$SRC" -Wl,-rpath-link,"$UP/usr/lib" -lcorrupt -o "$UP/usr/bin/transitive_consumer" <<'EOF'
int corrupt_lib_fn(void);
int main(void) { return corrupt_lib_fn(); }
EOF

mkdir -p "$T3/pkg_oldext/usr/bin"
gcc -x c - -o "$UP/usr/bin/oldext_tool" <<'EOF'
int main(void) { return 0; }
EOF
gcc -x c - -o "$T3/pkg_oldext/usr/bin/oldext_tool" <<'EOF'
const char *v = "1.5.0";
int main(void) { return 0; }
EOF
build_ipk "oldextpkg" "1.5.0-r1" "x86_64" "$T3/pkg_oldext" "$FEED/oldextpkg_1.5.0-r1_x86_64.ipk"

# Generate Packages.gz for our local feed
good_sha=$(sha256sum "$FEED/goodapp_1.2.0-r1_x86_64.ipk" | awk '{print $1}')
good_sz=$(wc -c < "$FEED/goodapp_1.2.0-r1_x86_64.ipk" | tr -d ' ')
corr_sha=$(sha256sum "$FEED/corruptpkg_2.0.0-r1_x86_64.ipk" | awk '{print $1}')
corr_sz=$(wc -c < "$FEED/corruptpkg_2.0.0-r1_x86_64.ipk" | tr -d ' ')
olde_sha=$(sha256sum "$FEED/oldextpkg_1.5.0-r1_x86_64.ipk" | awk '{print $1}')
olde_sz=$(wc -c < "$FEED/oldextpkg_1.5.0-r1_x86_64.ipk" | tr -d ' ')

cat > "$FEED/Packages" <<EOF
Package: goodapp
Version: 1.2.0-r1
Filename: goodapp_1.2.0-r1_x86_64.ipk
Size: $good_sz
SHA256sum: $good_sha

Package: corruptpkg
Version: 2.0.0-r1
Filename: corruptpkg_2.0.0-r1_x86_64.ipk
Size: $corr_sz
SHA256sum: $corr_sha

Package: oldextpkg
Version: 1.5.0-r1
Filename: oldextpkg_1.5.0-r1_x86_64.ipk
Size: $olde_sz
SHA256sum: $olde_sha

EOF
gzip -c "$FEED/Packages" > "$FEED/Packages.gz"
printf 'src/gz openwrt_packages file://%s\n' "$FEED" > "$ROM/etc/opkg/distfeeds.conf"

# Populate /rom and upper opkg status + info/*.list
cat > "$ROM/usr/lib/opkg/status" <<'EOF'
Package: busybox
Version: 1.36.1-r2
Status: install ok installed

Package: dnsmasq
Version: 2.90-r3
Conffiles:
 /etc/config/dhcp 1111111111111111
Status: install ok installed

EOF
printf '/usr/sbin/dnsmasq\n/etc/config/dhcp\n' > "$ROM/usr/lib/opkg/info/dnsmasq.list"
printf '/etc/config/dhcp\n' > "$ROM/usr/lib/opkg/info/dnsmasq.conffiles"

cat > "$UP/usr/lib/opkg/status" <<'EOF'
Package: busybox
Version: 1.35.0-r1
Status: install ok installed

Package: dnsmasq
Version: 2.89-r1
Conffiles:
 /etc/config/dhcp 2222222222222222
Status: install ok installed

Package: goodapp
Version: 1.2.0-r1
Status: install user installed

Package: corruptpkg
Version: 2.0.0-r1
Status: install user installed

Package: oldextpkg
Version: 1.0.0-r1
Status: install user installed

EOF

printf '/usr/sbin/dnsmasq\n/etc/config/dhcp\n' > "$UP/usr/lib/opkg/info/dnsmasq.list"
printf '/etc/config/dhcp\n' > "$UP/usr/lib/opkg/info/dnsmasq.conffiles"
printf 'Package: dnsmasq\nVersion: 2.89-r1\n' > "$UP/usr/lib/opkg/info/dnsmasq.control"

printf '/usr/bin/goodapp\n/usr/lib/libextgood.so.1\n/usr/lib/libextgood.so\n' > "$UP/usr/lib/opkg/info/goodapp.list"
printf '/usr/bin/corrupt_bin\n/usr/lib/libcorrupt.so.1\n' > "$UP/usr/lib/opkg/info/corruptpkg.list"
printf '/usr/bin/oldext_tool\n' > "$UP/usr/lib/opkg/info/oldextpkg.list"

# 10. .extroot-uuid mismatch in offline mode
printf 'new-rom-uuid-2410\n' > "$OV_INT/etc/.extroot-uuid"
printf 'old-rom-uuid-2305\n' > "$EXT/etc/.extroot-uuid"
printf 'stale-work-file\n' > "$EXT/work/work/stale"

cat > "$T3/mounts" <<EOF
/dev/mtdblock6 $OV_INT jffs2 rw,relatime 0 0
/dev/sda1 $EXT ext4 rw,relatime 0 0
EOF

# Snapshot directory tree before dry-run to prove zero disk mutations
find "$EXT" -print | sort > "$T3/before_dryrun.txt"

dry_out=$(EXTROOTCLEANER_PROC_MOUNTS="$T3/mounts" \
          EXTROOTCLEANER_OVERLAY_DIR="$OV_INT" \
          EXTROOTCLEANER_MNT_DIR="$T3/mnt" \
          EXTROOTCLEANER_TEST_WHITEOUTS="$T3/test_whiteouts.txt" \
          /bin/sh "$CLEANER" --rom "$ROM" -v 2>&1)

find "$EXT" -print | sort > "$T3/after_dryrun.txt"
if cmp -s "$T3/before_dryrun.txt" "$T3/after_dryrun.txt"; then
    pass "Dry-run mode modifies zero files on disk"
else
    fail "Dry-run modified files on disk!"
fi

assert_contains "$dry_out" "WHITEOUT_HIDING_ROM" "Detects binary/lib whiteout hiding /rom library"
assert_not_contains "$dry_out" "S50disabled" "Protects /etc/rc.d whiteout for disabled init service"
assert_contains "$dry_out" "IDENTICAL_TO_ROM" "Detects identical binary/symlink to /rom"
assert_contains "$dry_out" "PKG_OLDER_THAN_ROM" "Detects older opkg package binary shadowing /rom"
assert_contains "$dry_out" "ELF_ARCH_MISMATCH" "Detects foreign CPU/endianness ELF binary"
assert_contains "$dry_out" "KMOD_VERMAGIC_MISMATCH" "Detects mismatched kernel module directory & vermagic"
assert_contains "$dry_out" "FEED_CHECKSUM_MISMATCH" "Detects corrupted/rebuilt binary via .ipk data.tar.gz SHA256"
assert_contains "$dry_out" "OUTDATED_EXTROOT_PKG" "Reports working outdated extroot-only package against feed"
assert_contains "$dry_out" "LDD_MISSING_LIB" "Detects missing DT_NEEDED shared library via dynamic linker"
assert_contains "$dry_out" "LDD_MISSING_SYMBOL" "Detects missing relocation symbol against upgraded /rom .so"
assert_contains "$dry_out" "TRANSITIVE_BROKEN_DEP" "Cascades deletion to binary depending on broken upper .so"
assert_contains "$dry_out" "DANGLING_SYMLINK" "Detects symlink becoming dangling after broken .so removal"
assert_contains "$dry_out" "STALE_SO_VERSION" "Detects unused older ABI-dated libubox.so superseded by /rom"
assert_contains "$dry_out" "SHADOWS_NEWER_ROM_BIN" "Detects untracked binary shadowing newer OpenWrt r<rev> in /rom"
assert_contains "$dry_out" "EXTROOT_UUID_MISMATCH" "Detects stale .extroot-uuid marker in offline mode"
assert_contains "$dry_out" "opkg update && opkg install corruptpkg" "Prints exact reinstall hint for purged broken extroot package"

# Now execute --clean with --backup!
BACKUP_TGZ="$T3/preclean_backup.tgz"
clean_out=$(EXTROOTCLEANER_PROC_MOUNTS="$T3/mounts" \
            EXTROOTCLEANER_OVERLAY_DIR="$OV_INT" \
            EXTROOTCLEANER_MNT_DIR="$T3/mnt" \
            EXTROOTCLEANER_TEST_WHITEOUTS="$T3/test_whiteouts.txt" \
            /bin/sh "$CLEANER" --rom "$ROM" --backup "$BACKUP_TGZ" --clean 2>&1)

assert_contains "$clean_out" "Cleanup complete:" "Executes --clean successfully"
assert_exists "$BACKUP_TGZ" "Creates pre-clean backup tarball"

# Verify deleted items are gone
assert_not_exists "$UP/usr/bin/samebin" "Deleted IDENTICAL_TO_ROM binary"
assert_not_exists "$UP/bin/sh" "Deleted IDENTICAL_TO_ROM symlink"
assert_not_exists "$UP/usr/sbin/dnsmasq" "Deleted PKG_OLDER_THAN_ROM dnsmasq binary"
assert_not_exists "$UP/usr/lib/libhidden.so.1" "Deleted WHITEOUT_HIDING_ROM marker"
assert_not_exists "$UP/usr/bin/mips_foreign" "Deleted ELF_ARCH_MISMATCH binary"
assert_not_exists "$UP/lib/modules/5.15.150/old_kdir.ko" "Deleted wrong-kver .ko module"
assert_not_exists "$UP/lib/modules/5.15.150" "Pruned empty old kernel module directory"
assert_not_exists "$UP/lib/modules/6.6.73/bad_vermagic.ko" "Deleted mismatched-vermagic .ko module"
assert_not_exists "$UP/usr/bin/corrupt_bin" "Deleted FEED_CHECKSUM_MISMATCH binary"
assert_not_exists "$UP/usr/bin/need_missing_lib" "Deleted LDD_MISSING_LIB binary"
assert_not_exists "$UP/usr/bin/broken_sym_app" "Deleted LDD_MISSING_SYMBOL binary"
assert_not_exists "$UP/usr/lib/libbrokenchain.so.1" "Deleted broken upper .so"
assert_not_exists "$UP/usr/lib/libbrokenchain.so" "Deleted DANGLING_SYMLINK .so symlink"
assert_not_exists "$UP/usr/bin/chain_consumer" "Deleted consumer of missing-lib .so"
assert_not_exists "$UP/usr/bin/transitive_consumer" "Deleted TRANSITIVE_BROKEN_DEP consumer"
assert_not_exists "$UP/lib/libubox.so.20230523" "Deleted unused STALE_SO_VERSION libubox"
assert_not_exists "$UP/usr/bin/shadowtool" "Deleted SHADOWS_NEWER_ROM_BIN binary"
assert_not_exists "$EXT/etc/.extroot-uuid" "Deleted mismatched .extroot-uuid"
assert_not_exists "$EXT/work/work/stale" "Cleared stale offline OverlayFS workdir"

# Verify protected & healthy items are strictly KEPT
assert_exists "$UP/etc/config/dhcp" "Preserved /etc/config/dhcp conffile"
assert_exists "$UP/etc/rc.d/S50disabled" "Preserved /etc/rc.d/S50disabled whiteout"
assert_exists "$UP/lib/modules/6.6.73/good_usb.ko" "Preserved matching-vermagic .ko module"
assert_exists "$UP/usr/lib/libkeepabi.so.1" "Preserved older ABI .so still needed by healthy extroot binary"
assert_exists "$UP/usr/bin/keepabi_user" "Preserved healthy binary using libkeepabi.so.1"
assert_exists "$UP/usr/lib/libextgood.so.1" "Preserved healthy extroot custom .so"
assert_exists "$UP/usr/lib/libextgood.so" "Preserved valid extroot .so symlink"
assert_exists "$UP/usr/bin/goodapp" "Preserved feed-verified healthy extroot binary"
assert_exists "$UP/usr/bin/static_agent" "Preserved healthy static ELF binary"
assert_exists "$UP/usr/bin/oldext_tool" "Preserved working outdated extroot binary when --strict-feeds is off"

# Verify reconciled opkg status & info
assert_not_exists "$UP/usr/lib/opkg/info/dnsmasq.list" "Removed superseded dnsmasq.list from upper opkg info"
assert_not_exists "$UP/usr/lib/opkg/info/corruptpkg.list" "Removed purged corruptpkg.list from upper opkg info"
assert_exists "$UP/usr/lib/opkg/info/goodapp.list" "Kept healthy goodapp.list in upper opkg info"
status_after=$(cat "$UP/usr/lib/opkg/status")
assert_contains "$status_after" "Version: 2.90-r3" "Reconciled opkg status now reflects /rom dnsmasq 2.90-r3"
assert_not_contains "$status_after" "Version: 2.89-r1" "Purged stale dnsmasq 2.89-r1 from upper opkg status"
assert_contains "$status_after" "Package: goodapp" "Retained healthy extroot-only goodapp in opkg status"
assert_not_contains "$status_after" "Package: corruptpkg" "Purged broken corruptpkg from opkg status"

# Verify --strict-feeds cleans oldextpkg
strict_out=$(EXTROOTCLEANER_PROC_MOUNTS="$T3/mounts" \
             EXTROOTCLEANER_OVERLAY_DIR="$OV_INT" \
             EXTROOTCLEANER_MNT_DIR="$T3/mnt" \
             /bin/sh "$CLEANER" --rom "$ROM" --strict-feeds --clean 2>&1)
assert_contains "$strict_out" "FEED_OUTDATED_PKG" "--strict-feeds flags working outdated extroot package"
assert_not_exists "$UP/usr/bin/oldext_tool" "--strict-feeds removes outdated extroot binary"

# ---------------------------------------------------------------------------
# Test 4: OpenWrt 25.12+ APK Database Mode (/lib/apk/db/installed)
# ---------------------------------------------------------------------------
printf '\n[Test 4] OpenWrt 25.12+ apk database reconciliation\n'
T4="$TEST_ROOT/t4"
mkdir -p "$T4/rom/bin" "$T4/rom/usr/bin" "$T4/rom/lib/apk/db" "$T4/rom/sbin" \
         "$T4/ext/upper/usr/bin" "$T4/ext/upper/etc/config" "$T4/ext/upper/lib/apk/db"
cp "$ROM/bin/busybox" "$T4/rom/bin/busybox"
cp "$ROM/sbin/block" "$T4/rom/sbin/block"

gcc -x c - -o "$T4/rom/usr/bin/uhttpd" <<'EOF'
int main(void) { return 0; }
EOF
gcc -x c - -o "$T4/ext/upper/usr/bin/uhttpd" <<'EOF'
int old_uhttpd(void) { return 1; }
int main(void) { return old_uhttpd(); }
EOF
gcc -x c - -o "$T4/ext/upper/usr/bin/htop_ext" <<'EOF'
int main(void) { return 0; }
EOF
printf 'config uhttpd main\n' > "$T4/ext/upper/etc/config/uhttpd"

cat > "$T4/rom/lib/apk/db/installed" <<'EOF'
P:uhttpd
V:2024.10.01-r1
F:usr/bin
R:uhttpd
F:etc/config
R:uhttpd

EOF

cat > "$T4/ext/upper/lib/apk/db/installed" <<'EOF'
P:uhttpd
V:2023.05.01-r1
F:usr/bin
R:uhttpd
F:etc/config
R:uhttpd

P:htop
V:3.3.0-r2
F:usr/bin
R:htop_ext

EOF

t4_out=$(/bin/sh "$CLEANER" --rom "$T4/rom" --extroot "$T4/ext" --offline --clean 2>&1)
assert_contains "$t4_out" "Package Mgr  : apk" "Auto-detects apk package manager from /rom/lib/apk/db/installed"
assert_contains "$t4_out" "PKG_OLDER_THAN_ROM (uhttpd: 2023.05.01-r1 <= 2024.10.01-r1)" "Flags older apk package binary in upper"
assert_not_exists "$T4/ext/upper/usr/bin/uhttpd" "Removes older apk uhttpd binary from upper"
assert_exists "$T4/ext/upper/etc/config/uhttpd" "Preserves /etc/config/uhttpd in apk mode"
assert_exists "$T4/ext/upper/usr/bin/htop_ext" "Preserves healthy extroot htop binary in apk mode"

apk_db_after=$(cat "$T4/ext/upper/lib/apk/db/installed")
assert_contains "$apk_db_after" "V:2024.10.01-r1" "Reconciled apk installed DB contains /rom uhttpd version"
assert_not_contains "$apk_db_after" "V:2023.05.01-r1" "Removed stale uhttpd version from apk installed DB"
assert_contains "$apk_db_after" "P:htop" "Retained healthy extroot htop stanza in apk installed DB"

printf '\n======================================================================\n'
printf ' Test Summary: %d passed, %d failed\n' "$PASS_CNT" "$FAIL_CNT"
printf '======================================================================\n'

if [ "$FAIL_CNT" -gt 0 ]; then
    exit 1
fi
exit 0
