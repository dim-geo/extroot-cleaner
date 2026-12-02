# OpenWrt Extroot Cleaner (`extroot-cleaner.sh`)

A zero-dependency, POSIX `/bin/sh` + BusyBox `awk` recovery and cleanup utility for OpenWrt routers using **extroot** after an attended or unattended `sysupgrade` (`owut`, `auc`, or `sysupgrade`).

When OpenWrt upgrades internal flash (`/rom`), leftover binaries, older `.so` shared libraries, mismatched `.ko` kernel modules, stale `.extroot-uuid` markers, and OverlayFS whiteouts sitting in `<extroot>/upper/` override or hide the newly flashed `/rom` files—preventing extroot from mounting or causing services to crash on boot.

**By default, `extroot-cleaner.sh` runs in safe DRY-RUN mode** and only prints what it would remove and why. Pass `--clean` to actually delete flagged leftovers and reconcile `opkg`/`apk` metadata.

---

## Features

- **Automatic Extroot Discovery (`/overlay` -> `/mnt`):**
  - Verifies whether `/overlay` points to an external block extroot (`LIVE` mode), distinguishing external drives from internal `jffs2`/`ubifs`/`tmpfs` and eMMC `LABEL="rootfs_data"`.
  - If `/overlay` is on internal storage, automatically inspects mounted paths at `/mnt` and `/mnt/*` (`OFFLINE` mode), prioritizing the UUID/device configured in `/etc/config/fstab`.
- **Startup Tool & Boot-Readiness Preflight:**
  - Runs using only stock OpenWrt `/rom` utilities (`busybox`, musl's `/rom/lib/ld-musl-*.so.1`, `opkg`/`apk`, `uclient-fetch`/`wget`), prepending `/rom` binary paths so broken files in `/overlay/upper` cannot crash the cleaner.
  - Warns if `/rom/sbin/block` (`block-mount`) is missing from the newly flashed `/rom` (which prevents OpenWrt `preinit` from mounting extroot at boot).
- **Multi-Signal Smart Detection:**
  1. **OverlayFS Whiteouts (`WHITEOUT_HIDING_ROM`):** Finds `0, 0` character device whiteout markers in binary/library directories (`bin`, `sbin`, `lib*`, `usr/{bin,sbin,lib*,libexec}`) that blank out `/rom` binaries or `.so` libraries, while strictly preserving `/etc` whiteouts (such as disabled `/etc/rc.d/S*` services).
  2. **Exact Checksum Deduplication (`IDENTICAL_TO_ROM`):** Removes `upper/` files and symlinks whose SHA-256/MD5 digest or symlink target is identical to `/rom`.
  3. **Package Database Comparison (`PKG_OLDER_THAN_ROM`):** Compares `<upper>` vs. `/rom` package versions across both **`opkg`** (OpenWrt <= 24.10) and **`apk`** (OpenWrt >= 25.12), removing older/equal `upper/` binaries while preserving `/etc` configs and `conffiles`.
  4. **Upstream Feed & `.ipk`/`.apk` Payload Checksums (`FEED_CHECKSUM_MISMATCH`, `FEED_ROM_VERIFIED_CURRENT`):** Reads `/rom`'s `distfeeds`, fetches `Packages.gz`, and streams candidate `.ipk`/`.apk` archives one at a time in `/tmp` (low-RAM safe) to verify `upper/` binary digests against official packages—catching silent USB/SD corruption and same-version snapshot ABI rebuilds. Degrades gracefully when offline.
  5. **ELF Header & Kernel `vermagic` Checks (`ELF_ARCH_MISMATCH`, `KMOD_VERMAGIC_MISMATCH`):** Validates 20-byte ELF architecture/endianness headers via `hexdump` and checks `.ko` kernel module `vermagic=` tags via `strings`.
  6. **Dynamic Linker Verification (`LDD_MISSING_LIB`, `LDD_MISSING_SYMBOL`):** Invokes `/rom/lib/ld-musl-*.so.1 --library-path ... --list` (with `/rom` library precedence) to catch missing `DT_NEEDED` SONAMEs and unresolved relocation symbols against upgraded `/rom` libraries, while keeping healthy extroot-only packages and static ELF binaries (`tailscale`, `adguardhome`, etc.).
  7. **ABI `.so` Stems, `strings` Revisions & Transitive Graph (`STALE_SO_VERSION`, `SHADOWS_NEWER_ROM_BIN`, `TRANSITIVE_BROKEN_DEP`, `DANGLING_SYMLINK`):** Cleans unused older `.so` versions (e.g. `libubox.so.20230523` when `/rom` has `libubox.so.20240329`), untracked binaries with older OpenWrt `r<rev>` strings, binaries depending on deleted `upper/` libraries, and dangling symlinks.
  8. **`.extroot-uuid` Recovery & Package DB Reconciliation (`EXTROOT_UUID_MISMATCH`):** Removes mismatched `.extroot-uuid` markers in offline `/mnt` mode and atomically reconciles `upper/usr/lib/opkg/status` (or `upper/lib/apk/db/installed`) with `/rom`.

---

## Quick Start on OpenWrt

Copy `extroot-cleaner.sh` to `/tmp` on your router:

```sh
scp extroot-cleaner.sh root@192.168.1.1:/tmp/
```

### Scenario A: Router fell back to internal flash after sysupgrade (`/overlay` is not extroot)
1. Mount your extroot partition under `/mnt` (if not already auto-mounted under `/mnt/sda1`):
   ```sh
   mount /dev/sda1 /mnt
   ```
2. Run a **dry-run** inspection (verbose `-v` also shows kept extroot binaries):
   ```sh
   sh /tmp/extroot-cleaner.sh -v
   ```
3. Apply cleanup (optionally saving a rollback archive to `/tmp/extroot-backup.tgz`):
   ```sh
   sh /tmp/extroot-cleaner.sh --backup /tmp/extroot-backup.tgz --clean
   umount /mnt
   reboot
   ```

### Scenario B: Extroot is actively mounted on `/overlay`
1. Preview what will be removed:
   ```sh
   sh /tmp/extroot-cleaner.sh -v
   ```
2. Clean and immediately reboot so the kernel's OverlayFS dentry cache refreshes:
   ```sh
   sh /tmp/extroot-cleaner.sh --backup /tmp/extroot-backup.tgz --clean
   reboot
   ```

---

## CLI Reference

```text
Usage: extroot-cleaner.sh [OPTIONS]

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
  -h, --help               Show help message and exit
```

---

## Required OpenWrt Tools (Checked at Startup)

No additional packages need to be installed; every required utility is built into stock OpenWrt `/rom`:
- **BusyBox (`default y`):** `sh` (`ash`), `awk`, `sed`, `grep`, `find`, `sort`, `tr`, `cut`, `head`, `wc`, `ls`, `rm`, `mv`, `mkdir`, `rmdir`, `readlink`, `dirname`, `basename`, `sync`, `mktemp`, `tar`, `gzip`, `sha256sum` (`md5sum` fallback), `hexdump` (`od`+`dd` fallback), `strings`.
- **C Library (`libc`):** `/rom/lib/ld-musl-*.so.1` (provides `--list` dynamic linking checks natively without needing the optional `ldd` or `binutils` packages).
- **System (`DEFAULT_PACKAGES`):** `opkg` or `apk`, and `uclient-fetch` (`/bin/wget` + `libustream-*` + `ca-bundle`) for online feed verification (automatically falls back to `--offline` if unreachable or absent).

---

## Running Tests

Lint for strict POSIX `sh` compliance and run the automated integration suite:

```sh
shellcheck -s sh extroot-cleaner.sh tests/run_tests.sh
sh tests/run_tests.sh
```
