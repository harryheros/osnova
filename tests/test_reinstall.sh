#!/usr/bin/env bash
# Offline tests for os/reinstall.sh. Nothing here touches disks, GRUB or the
# network: the script is sourced with OSNOVA_LIB_ONLY=1, which loads only the
# helper functions, and commands with side effects are replaced by fakes.
#
#   bash tests/test_reinstall.sh
# shellcheck disable=SC2016,SC2030,SC2031  # literal script text is matched; PATH changes are meant to stay local
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/os/reinstall.sh"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
yes_() { if "$@"; then ok; else fail "expected true: $*"; fi; }
no_()  { if "$@"; then fail "expected false: $*"; else ok; fi; }
eq()   { if [ "$1" = "$2" ]; then ok; else fail "$3: got '$1', expected '$2'"; fi; }

# shellcheck disable=SC1090,SC1091  # sourced by path at run time
OSNOVA_LIB_ONLY=1 source "$SCRIPT"
set +e   # the script turns on errexit; the tests check exit codes themselves

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- Validation ---------------------------------------------------------------
yes_ is_valid_password 'Abc123!@#%^*_+=.-'
no_  is_valid_password 'has space'
no_  is_valid_password 'dollar$'
no_  is_valid_password "quote'"
no_  is_valid_password ''

yes_ is_ipv4 192.0.2.1
yes_ is_ipv4 255.255.255.255
no_  is_ipv4 256.1.1.1
no_  is_ipv4 1.2.3
no_  is_ipv4 2001:db8::1

yes_ is_ipv6 2001:db8::1
yes_ is_ipv6 fe80::1
no_  is_ipv6 192.0.2.1
no_  is_ipv6 2001:db8:::1
no_  is_ipv6 1::2::3

# --- Address arithmetic -------------------------------------------------------
eq "$(prefix_to_mask 24)" 255.255.255.0 "prefix_to_mask 24"
eq "$(prefix_to_mask 20)" 255.255.240.0 "prefix_to_mask 20"
eq "$(prefix_to_mask 32)" 255.255.255.255 "prefix_to_mask 32"
eq "$(prefix_to_mask 0)" 0.0.0.0 "prefix_to_mask 0"

yes_ ipv4_in_subnet 192.0.2.10 24 192.0.2.1
no_  ipv4_in_subnet 192.0.2.10 24 198.51.100.1
yes_ gateway4_needs_onlink 192.0.2.10 32 192.0.2.1
yes_ gateway4_needs_onlink 192.0.2.10 24 198.51.100.1
no_  gateway4_needs_onlink 192.0.2.10 24 192.0.2.1

eq "$(ipv6_expand 2001:db8::1)" 20010db8000000000000000000000001 "ipv6_expand"
yes_ ipv6_in_subnet 2001:db8:1::10 64 2001:db8:1::1
no_  ipv6_in_subnet 2001:db8:1::10 64 2001:db8:2::1
yes_ gateway6_needs_onlink 2001:db8::10 128 2001:db8::1
no_  gateway6_needs_onlink 2001:db8::10 64 fe80::1
yes_ gateway6_needs_onlink 2001:db8:1::10 64 2001:db8:2::1

# --- Parsing ------------------------------------------------------------------
R='default via 192.0.2.1 dev eth0 proto static metric 100'
eq "$(route_field "$R" via)" 192.0.2.1 "route_field via"
eq "$(route_field "$R" dev)" eth0 "route_field dev"
eq "$(route_field 'default dev eth0 scope link' via)" "" "route_field without via"

eq "$(part_dev /dev/sda 1)" /dev/sda1 "part_dev sda"
eq "$(part_dev /dev/nvme0n1 1)" /dev/nvme0n1p1 "part_dev nvme"

# --- Fallback disk detection --------------------------------------------------
# Same choice as v2.2's `ls | grep`: first non-removable sd/vd/xvd/nvme/hd disk
# in name order; loop and removable devices are skipped.
SB="$TMP/sys_block"
for d in loop0:0 nvme0n1:0 sda:1 vda:0; do
    mkdir -p "$SB/${d%:*}"; echo "${d#*:}" > "$SB/${d%:*}/removable"
done
eq "$(OSNOVA_SYS_BLOCK="$SB" detect_disk_fallback)" /dev/nvme0n1 "detect_disk_fallback"
echo 1 > "$SB/nvme0n1/removable"
eq "$(OSNOVA_SYS_BLOCK="$SB" detect_disk_fallback)" /dev/vda "detect_disk_fallback skips removable"

# --- Writing the image --------------------------------------------------------
# write_image uses direct I/O, and falls back to a buffered write when the
# disk refuses it.
FAKEBIN="$TMP/bin"; mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/qemu-img" <<'EOF'
#!/bin/sh
echo "$*" >> "$QEMU_LOG"
case " $* " in *" -t none "*) [ "${QEMU_NO_DIRECT:-0}" = 1 ] && exit 1 ;; esac
exit 0
EOF
chmod +x "$FAKEBIN/qemu-img"
: > "$TMP/img.qcow2"
export QEMU_LOG="$TMP/qemu.log"

: > "$QEMU_LOG"
PATH="$FAKEBIN:$PATH" write_image "$TMP/img.qcow2" qcow2 /dev/fake
eq "$?" 0 "write_image status"
eq "$(cat "$QEMU_LOG")" "convert -f qcow2 -O raw -t none -p $TMP/img.qcow2 /dev/fake" "write_image direct"

: > "$QEMU_LOG"
QEMU_NO_DIRECT=1 PATH="$FAKEBIN:$PATH" write_image "$TMP/img.qcow2" qcow2 /dev/fake
eq "$?" 0 "write_image fallback status"
eq "$(sed -n 2p "$QEMU_LOG")" "convert -f qcow2 -O raw -p $TMP/img.qcow2 /dev/fake" "write_image buffered fallback"

body="$(sed -n '/^ubuntu_write_and_reboot() {/,/^}/p' "$SCRIPT")"
# shellcheck disable=SC2016  # literal text of the call
case "$body" in *'write_image "${WRITE_SRC}" "${WRITE_FMT}" "${REAL_DISK}"'*) ok ;;
    *) fail "ubuntu_write_and_reboot does not write through write_image" ;; esac
case "$body" in *"qemu-img convert"*) fail "ubuntu_write_and_reboot calls qemu-img directly" ;; *) ok ;; esac

# --- Package manager state ----------------------------------------------------
# A freshly bought VPS whose grub-pc was left half-configured: the template
# recorded a GRUB disk this VM does not have, and the first unattended GRUB
# update could not ask for the right one. OsNova must fix the disk, finish
# the configuration, and only stop (with the reason) if that fails.
: > "$TMP/disk_a"; : > "$TMP/disk_b"
yes_ grub_devices_valid "$TMP/disk_a"
yes_ grub_devices_valid "$TMP/disk_a, $TMP/disk_b"
no_  grub_devices_valid "$TMP/disk_a, /dev/disk/by-id/ata-QEMU_HARDDISK_QM00001"
no_  grub_devices_valid ""

PKGBIN="$TMP/pkgbin"; mkdir -p "$PKGBIN"
cat > "$PKGBIN/dpkg-query" <<'EOF'
#!/bin/sh
[ -n "${GRUB_STATE:-}" ] || exit 1
printf 'install ok %s' "$GRUB_STATE"
EOF
cat > "$PKGBIN/debconf-show" <<'EOF'
#!/bin/sh
cat "$DEBCONF_DB"
EOF
cat > "$PKGBIN/debconf-set-selections" <<'EOF'
#!/bin/sh
sed 's/^/set: /' >> "$PKG_LOG"
EOF
cat > "$PKGBIN/dpkg" <<'EOF'
#!/bin/sh
case "$*" in
    --audit) cat "$DPKG_BROKEN" ;;
    *"--configure -a"*) echo "configure: $*" >> "$PKG_LOG"
                        [ "${DPKG_FIX_OK:-1}" = 1 ] && : > "$DPKG_BROKEN"; true ;;
esac
EOF
cat > "$PKGBIN/findmnt" <<'EOF'
#!/bin/sh
echo "$FAKE_BOOT_SRC"
EOF
cat > "$PKGBIN/lsblk" <<'EOF'
#!/bin/sh
printf '%b\n' "$FAKE_LSBLK"
EOF
cat > "$PKGBIN/pgrep" <<'EOF'
#!/bin/sh
[ "${FAKE_BUSY:-0}" = 1 ]
EOF
chmod +x "$PKGBIN"/*

export DEBCONF_DB="$TMP/debconf" PKG_LOG="$TMP/pkg.log" DPKG_BROKEN="$TMP/dpkg_broken"
export OSNOVA_EFI_DIR="$TMP/no_efi" OSNOVA_DPKG_DIR="$TMP/dpkg"
export FAKE_BOOT_SRC=/dev/vda1 FAKE_LSBLK='vda1 part\nvda disk'
mkdir -p "$OSNOVA_DPKG_DIR/updates"
STALE='* grub-pc/install_devices: /dev/disk/by-id/ata-QEMU_HARDDISK_QM00001'
# Run a helper with the fakes; device nodes "exist" (a subshell, so the
# override does not leak into the other tests).
# shellcheck disable=SC2317,SC2329  # _is_blk is called by the helper under test
run_pkg() { ( _is_blk() { true; }; PATH="$PKGBIN:$PATH"; "$@" ); }
setup_pkg() {   # GRUB_STATE DEBCONF_LINES BROKEN
    export GRUB_STATE="$1"
    printf '%b\n' "$2" > "$DEBCONF_DB"
    printf '%b' "$3" > "$DPKG_BROKEN"
    : > "$PKG_LOG"
}

eq "$(run_pkg detect_boot_disks)" /dev/vda "detect_boot_disks"
eq "$(FAKE_BOOT_SRC=/dev/md0 FAKE_LSBLK='md0 raid1\nsda1 part\nsda disk\nsdb1 part\nsdb disk' \
    run_pkg detect_boot_disks | paste -sd' ' -)" "/dev/sda /dev/sdb" "detect_boot_disks on RAID1"

# The reported case: stale by-id disk, grub-pc half-configured.
setup_pkg half-configured "$STALE\n  grub-pc/install_devices_empty: false" \
    "The following packages are only half configured:\n grub-pc  GRand Unified Bootloader\n"
run_pkg repair_package_state >/dev/null
eq "$?" 0 "repair_package_state fixes the reported case"
eq "$(cat "$PKG_LOG")" "set: grub-pc grub-pc/install_devices multiselect /dev/vda
configure: --force-confdef --force-confold --configure -a" "GRUB disk corrected before dpkg --configure -a"

# Same stale disk on a fully configured grub-pc: corrected up front, so a
# grub upgrade pulled in by OsNova's own apt-get cannot hit it.
setup_pkg installed "$STALE" ""
run_pkg repair_package_state >/dev/null
eq "$(cat "$PKG_LOG")" "set: grub-pc grub-pc/install_devices multiselect /dev/vda" "stale disk fixed, nothing to configure"

setup_pkg half-configured "$STALE" ""
FAKE_BOOT_SRC=/dev/md0 FAKE_LSBLK='md0 raid1\nsda1 part\nsda disk\nsdb1 part\nsdb disk' run_pkg fix_grub_pc_devices >/dev/null
eq "$(cat "$PKG_LOG")" "set: grub-pc grub-pc/install_devices multiselect /dev/sda, /dev/sdb" "RAID1 /boot: GRUB on both disks"

setup_pkg half-configured "* grub-pc/install_devices:\n  grub-pc/install_devices_empty: false" ""
run_pkg fix_grub_pc_devices >/dev/null
eq "$(cat "$PKG_LOG")" "set: grub-pc grub-pc/install_devices multiselect /dev/vda" "empty install devices are filled in"

# Left alone: valid disks, a deliberate empty choice, UEFI hosts, no grub-pc.
setup_pkg installed "* grub-pc/install_devices: $TMP/disk_a" ""
run_pkg fix_grub_pc_devices >/dev/null; eq "$(cat "$PKG_LOG")" "" "valid install devices are kept"
setup_pkg installed "* grub-pc/install_devices:\n* grub-pc/install_devices_empty: true" ""
run_pkg fix_grub_pc_devices >/dev/null; eq "$(cat "$PKG_LOG")" "" "deliberately empty install devices are kept"
setup_pkg half-configured "$STALE" ""
mkdir -p "$TMP/efi"
OSNOVA_EFI_DIR="$TMP/efi" run_pkg fix_grub_pc_devices >/dev/null; eq "$(cat "$PKG_LOG")" "" "UEFI host: grub-pc untouched"
setup_pkg "" "$STALE" ""
run_pkg fix_grub_pc_devices >/dev/null; eq "$(cat "$PKG_LOG")" "" "no grub-pc: nothing to do"

# A clean system is not touched; an interrupted dpkg run is finished.
setup_pkg installed "* grub-pc/install_devices: $TMP/disk_a" ""
run_pkg repair_package_state >/dev/null
eq "$?$(cat "$PKG_LOG")" 0 "clean system: no dpkg run"
: > "$OSNOVA_DPKG_DIR/updates/0001"
run_pkg repair_package_state >/dev/null
eq "$(cat "$PKG_LOG")" "configure: --force-confdef --force-confold --configure -a" "interrupted dpkg journal is finished"
rm -f "$OSNOVA_DPKG_DIR/updates/0001"

# Still broken afterwards: stop with the package, the fix and the disk state.
setup_pkg half-configured "$STALE" "The following packages are only half configured:\n grub-pc  GRand Unified Bootloader\n"
OUT="$(DPKG_FIX_OK=0 run_pkg repair_package_state 2>&1)"
eq "$?" 1 "repair_package_state fails when packages stay broken"
case "$OUT" in *"grub-pc  GRand"*) ok ;; *) fail "broken package not named: $OUT" ;; esac
case "$OUT" in *"DEBIAN_FRONTEND=dialog dpkg --configure -a"*) ok ;; *) fail "no repair hint: $OUT" ;; esac
case "$OUT" in *"NOT been erased"*) ok ;; *) fail "disk state not stated: $OUT" ;; esac

# Automatic updates running: wait, and give up after the limit.
FAKE_BUSY=0 run_pkg wait_for_package_manager 0 >/dev/null; eq "$?" 0 "no other package manager"
FAKE_BUSY=1 run_pkg wait_for_package_manager 0 >/dev/null; eq "$?" 1 "wait gives up at the limit"

# The repair runs before apt touches anything.
APT="$(sed -n '/^if command -v apt-get/,/^elif/p' "$SCRIPT")"
eq "$(sed 1d <<<"$APT" | grep -m1 -E 'repair_package_state|apt-get' | xargs)" \
    "repair_package_state || exit 1" "repair before apt-get"
unset GRUB_STATE OSNOVA_EFI_DIR OSNOVA_DPKG_DIR

# --- Holding the Ubuntu image in memory ---------------------------------------
# The image is written over the disk that holds it, so it must be in memory:
# 2.3.3 relied on the page cache (a 593 MB image on a 512 MB host could not
# stay there, and the loop-device path never read it beforehand).
printf 'MemTotal: 2048000 kB\nMemFree: 100000 kB\nMemAvailable: 1048576 kB\nCached: 500000 kB\n' > "$TMP/meminfo"
printf 'MemTotal: 2048000 kB\nMemFree: 204800 kB\nCached: 307200 kB\n' > "$TMP/meminfo_old"
printf 'MemTotal: 500000 kB\nMemAvailable: 389120 kB\n' > "$TMP/meminfo_512"
eq "$(OSNOVA_MEMINFO="$TMP/meminfo" mem_available_mb)" 1024 "mem_available_mb"
eq "$(OSNOVA_MEMINFO="$TMP/meminfo_old" mem_available_mb)" 500 "mem_available_mb without MemAvailable"
fits() { OSNOVA_MEMINFO="$1" image_fits_in_memory "$2"; }
yes_ fits "$TMP/meminfo" 593          # 1 GB available: the 24.04 image fits
no_  fits "$TMP/meminfo_512" 593      # a 512 MB host: it does not
no_  fits "$TMP/meminfo" 900          # 900 + 128 headroom > 1024

dd if=/dev/zero of="$TMP/sparse.img" bs=1M count=0 seek=64 2>/dev/null
dd if=/dev/urandom of="$TMP/sparse.img" bs=1M count=3 conv=notrunc 2>/dev/null
eq "$(image_data_mb "$TMP/sparse.img")" 3 "image_data_mb counts data, not holes"

cat > "$FAKEBIN/wget" <<'EOF'
#!/bin/sh
[ "${FAKE_NO_LENGTH:-0}" = 1 ] && { echo "  HTTP/1.1 200 OK" >&2; exit 0; }
printf '  HTTP/1.1 302 Found\n  Content-Length: 0\n  HTTP/1.1 200 OK\n  Content-Length: 621805569\n' >&2
EOF
chmod +x "$FAKEBIN/wget"
eq "$(PATH="$FAKEBIN:$PATH" remote_size_mb https://example.invalid/x.img)" 594 "remote_size_mb (after a redirect)"
eq "$(FAKE_NO_LENGTH=1 PATH="$FAKEBIN:$PATH" remote_size_mb https://example.invalid/x.img)" "" "remote_size_mb without a length"

STAGEBIN="$TMP/stagebin"; mkdir -p "$STAGEBIN"
for c in mount swapoff; do
    printf '#!/bin/sh\necho "%s $*" >> "$STAGE_LOG"\n' "$c" > "$STAGEBIN/$c"
done
cat > "$STAGEBIN/qemu-img" <<'EOF'
#!/bin/sh
echo "qemu-img $*" >> "$STAGE_LOG"
for last; do :; done
echo compressed > "$last"
EOF
chmod +x "$STAGEBIN"/*
export STAGE_LOG="$TMP/stage.log"
printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$TMP/swaps_none"
printf 'Filename\tType\tSize\tUsed\tPriority\n/swapfile file 1048572 0 -2\n' > "$TMP/swaps_on"
echo image-bytes > "$TMP/src.qcow2"
stage() {   # MEMINFO SWAPS SRC FMT NEED -> rc; STAGED_IMAGE and SWAP_TURNED_OFF set
    : > "$STAGE_LOG"; STAGED_IMAGE=""; SWAP_TURNED_OFF=0; rm -rf "$TMP/ram"
    OSNOVA_MEMINFO="$1" OSNOVA_SWAPS="$2" PATH="$STAGEBIN:$PATH" stage_image_in_memory "$3" "$4" "$TMP/ram" "$5"
}
stage "$TMP/meminfo" "$TMP/swaps_none" "$TMP/src.qcow2" qcow2 593
eq "$?" 0 "stage qcow2"
eq "$STAGED_IMAGE" "$TMP/ram/image.qcow2" "staged image path"
eq "$(cat "$TMP/ram/image.qcow2" 2>/dev/null)" image-bytes "qcow2 copied into memory"
eq "$(cat "$STAGE_LOG")" "mount -t tmpfs -o size=657m,mode=0700 osnova-image $TMP/ram" "a tmpfs sized for the image"
stage "$TMP/meminfo" "$TMP/swaps_none" "$TMP/src.raw" raw 650
eq "$?" 0 "stage raw"
eq "$(sed -n 2p "$STAGE_LOG")" "qemu-img convert -c -f raw -O qcow2 $TMP/src.raw $TMP/ram/image.qcow2" "raw compressed into memory"
stage "$TMP/meminfo_512" "$TMP/swaps_none" "$TMP/src.qcow2" qcow2 593
eq "$?$(cat "$STAGE_LOG")$STAGED_IMAGE" 2 "too little memory: refused, nothing mounted"
stage "$TMP/meminfo" "$TMP/swaps_on" "$TMP/src.qcow2" qcow2 593
eq "$?$SWAP_TURNED_OFF$(head -n1 "$STAGE_LOG")" "01swapoff -a" "swap turned off first (it may be on the disk being replaced)"

UBU="$(sed -n '/^install_ubuntu() {/,/^}/p' "$SCRIPT")"
case "$UBU" in *'stage_image_in_memory "${WRITE_SRC}" "${WRITE_FMT}" "${IMAGE_RAM_DIR}"'*) ok ;;
    *) fail "install_ubuntu does not stage the image in memory" ;; esac
# shellcheck disable=SC2016  # literal text of the script
case "$UBU" in *'WRITE_SRC="${STAGED_IMAGE}"; WRITE_FMT="qcow2"'*) ok ;; *) fail "the write does not read the staged image" ;; esac
yes_ test "$(grep -n 'qemu-nbd --disconnect /dev/nbd0$' <<<"$UBU" | cut -d: -f1)" -lt "$(grep -n 'stage_image_in_memory' <<<"$UBU" | cut -d: -f1)"
yes_ test "$(grep -n 'QCOW2_MB="$(image_data_mb' <<<"$UBU" | cut -d: -f1)" -lt "$(grep -n 'rm -f "${IMG_PATH}"$' <<<"$UBU" | head -n1 | cut -d: -f1)"
# Checked before the confirmation too, from the image's size on the server.
yes_ test "$(grep -n 'image_fits_in_memory "$IMG_MB"' "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n '^# CONFIRMATION PROMPT' "$SCRIPT" | cut -d: -f1)"
CLEANUP="$(sed -n '/^cleanup() {/,/^}/p' "$SCRIPT")"
case "$CLEANUP" in *'umount "$IMAGE_RAM_DIR"'*'swapon -a'*) ok ;; *) fail "cleanup leaves the tmpfs or swap" ;; esac

# --- Ctrl+C stops the script --------------------------------------------------
# An INT trap only runs its command; 2.3.3 trapped INT with cleanup alone, so
# Ctrl+C in the Ubuntu countdown cleaned up and went on into the write.
TRAPS="$(sed -n '/^cleanup() {/,/^# --- Disk Detection/p' "$SCRIPT" | grep '^trap ')"
cat > "$TMP/traps.sh" <<EOF
CYAN='' NC=''
cleanup() { echo cleanup; }
$TRAPS
for i in 1 2 3 4 5; do sleep 1; done
echo CONTINUED
EOF
set -m   # job control: a background job would otherwise start with SIGINT ignored
bash "$TMP/traps.sh" > "$TMP/traps.out" 2>&1 & TP=$!
set +m
sleep 1.5; kill -INT "$TP"; wait "$TP"; TRC=$?
eq "$TRC" 130 "Ctrl+C exit status"
eq "$(tr '\n' '|' < "$TMP/traps.out")" "|Aborted. The disk has NOT been erased.|cleanup|" "Ctrl+C: stop, then clean up once"
no_ grep -q 'No changes were made' "$SCRIPT"   # tools were already installed by then

# --- GRUB put back on abort ---------------------------------------------------
# 2.3.3's Ctrl+C removed only the menu entry: GRUB_DEFAULT=saved and the other
# settings stayed, and the host's own 40_custom was already overwritten.
GR="$TMP/grubroot"
mkdir -p "$GR/etc/default" "$GR/etc/grub.d" "$GR/boot/grub"
printf 'GRUB_DEFAULT=2\nGRUB_TIMEOUT=0\n' > "$GR/etc/default/grub"
printf '#!/bin/sh\nexec tail -n +3 $0\nmenuentry "mine" { true }\n' > "$GR/etc/grub.d/40_custom"
printf 'saved_entry=2\n' > "$GR/boot/grub/grubenv"
grubsum() { (cd "$GR" && find . -type f | sort | xargs sha256sum); }
BEFORE="$(grubsum)"
OSNOVA_ROOT="$GR" backup_grub_files "$TMP/grubbak"; eq "$?" 0 "backup_grub_files"
sed -i '/^GRUB_DEFAULT=/d' "$GR/etc/default/grub"
printf 'GRUB_DEFAULT=saved\nGRUB_DISABLE_SUBMENU=y\nGRUB_TIMEOUT=5\n' >> "$GR/etc/default/grub"
printf '#!/bin/sh\nexec tail -n +3 $0\nmenuentry "OsNova-Debian13" { true }\n' > "$GR/etc/grub.d/40_custom"
printf 'saved_entry=OsNova-Debian13\nnext_entry=OsNova-Debian13\n' > "$GR/boot/grub/grubenv"
mkdir -p "$GR/boot/grub2"; echo x > "$GR/boot/grub2/grubenv"
OSNOVA_ROOT="$GR" restore_grub_files "$TMP/grubbak"; eq "$?" 0 "restore_grub_files"
eq "$(grubsum)" "$BEFORE" "GRUB files exactly as before (one created by the change removed)"

GRUBSEC="$(sed -n '/^if \[ "$OS_TYPE" = "debian" \]; then$/,/^fi$/p' "$SCRIPT" | sed -n '/Patching GRUB/,/^fi$/p')"
line() { grep -n -m1 -F -- "$1" <<<"$GRUBSEC" | cut -d: -f1; }
yes_ test "$(line 'backup_grub_files "$GRUB_BACKUP"')" -lt "$(line 'cat > /etc/grub.d/40_custom')"
yes_ test "$(line 'backup_grub_files "$GRUB_BACKUP"')" -lt "$(line "sed -i '/^GRUB_DEFAULT=/d'")"
yes_ test "$(line "trap 'undo_grub_changes; cleanup' EXIT")" -lt "$(line 'cat > /etc/grub.d/40_custom')"
case "$GRUBSEC" in *'did not make it'*undo_grub_changes*'exit 1'*) ok ;; *) fail "failed entry check does not undo" ;; esac
case "$(sed -n '/^revert_debian_grub() {/,/^}/p' "$SCRIPT")" in *undo_grub_changes*) ok ;; *) fail "revert does not undo" ;; esac
yes_ test "$(grep -n '^revert_debian_grub() {' "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n 'trap revert_debian_grub INT TERM' "$SCRIPT" | cut -d: -f1)"
eq "$(grep -B1 -m1 '^    reboot -f$' "$SCRIPT" | head -n1 | xargs)" "trap cleanup EXIT # committed: the installer entry stays" "EXIT trap reset before the reboot"

# --- Version and changelog ----------------------------------------------------
V="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$SCRIPT")"
eq "$(sed -n 's/^# Version: //p' "$SCRIPT")" "$V" "header version"

# --- README -------------------------------------------------------------------
README="$ROOT/README.md"
# Title, a one-line blockquote, then badges: aligned left, as the owner
# prefers (a centered header was tried and dropped).
eq "$(head -n 3 "$README" | cut -c1-2)" "$(printf '# \n\n> ')" "README header"
yes_ grep -qx '# OsNova' "$README"
no_  grep -q '<div' "$README"
# A table reads well when its cells are short and alike in length: one long
# cell widens its column and leaves blank space in every other row. So no
# cell over 60 characters, and in a column whose longest cell is over 30, the
# typical (median) cell is at least 40% of it.
UNEVEN="$(awk '
    function check(   c, i, j, n, tmp, longest, median) {
        for (c = 1; c <= ncol; c++) {
            n = 0
            for (i = 1; i <= nrow; i++) if ((i, c) in len) v[++n] = len[i, c]
            for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (v[j] < v[i]) { tmp = v[i]; v[i] = v[j]; v[j] = tmp }
            if (n == 0) continue
            longest = v[n]; median = v[int(n / 2) + 1]
            if (longest > 60 || (longest > 30 && median < 0.4 * longest)) print "table at line " start ", column " c
        }
        nrow = 0; delete len
    }
    /^```/ { code = !code }
    !code && /^\|/ {
        if (nrow == 0 && !intable) { start = NR; header = 1 }
        intable = 1
        if ($0 ~ /^\|[-|: ]+\|$/) next
        if (header) { header = 0; ncol = split($0, h, / \| /); next }
        line = $0; gsub(/`|\*/, "", line); gsub(/\\\|/, "!", line)
        k = split(line, cells, / \| /)
        if (k != ncol) next
        nrow++
        for (c = 1; c <= k; c++) { x = cells[c]; gsub(/^\| *| *\|$|^ +| +$/, "", x); len[nrow, c] = length(x) }
        next
    }
    intable { check(); intable = 0 }
    END { if (intable) check() }
' "$README")"
eq "$UNEVEN" "" "README tables with uneven cells"
# A static version badge, updated with each release: badges that make
# shields.io query GitHub on every view showed as broken images on GitHub.
yes_ grep -qF "img.shields.io/badge/version-v${V}-blue" "$README"
no_  grep -q 'img.shields.io/github/' "$README"
no_  grep -qi 'novaod' "$README"                         # a free tool: no commercial licensing
eq "$(tail -n 1 "$README")" "Part of the [Nova infrastructure toolkit](https://github.com/harryheros)." "README last line"
# Every #anchor link points at a heading (GitHub's slug: lowercase, spaces to
# hyphens, punctuation dropped).
SLUGS="$(grep -E '^#{1,6} ' "$README" | sed -E 's/^#+ //; s/`//g' | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9 _-]//g; s/ /-/g')"
while read -r a; do
    if grep -qxF "$a" <<<"$SLUGS"; then ok; else fail "README link #$a has no heading"; fi
done < <(grep -oE '\]\(#[^)]+\)' "$README" | sed -E 's/^\]\(#//; s/\)$//' | sort -u)
while read -r f; do
    yes_ test -e "$ROOT/$f"
done < <(grep -oE '\]\(\./[^)#]+' "$README" | sed -E 's/^\]\(\.\///' | sort -u)

HEADS="$(grep '^## ' "$ROOT/CHANGELOG.md")"
BAD="$(grep -vE '^## [0-9]+\.[0-9]+\.[0-9]+ \([0-9]{4}-[0-9]{2}-[0-9]{2}\)$' <<<"$HEADS")"
eq "$BAD" "" "CHANGELOG headings must be '## X.Y.Z (YYYY-MM-DD)'"
VERS="$(sed -E 's/^## ([0-9.]+) .*/\1/' <<<"$HEADS")"
eq "$(head -n1 <<<"$VERS")" "$V" "newest CHANGELOG entry"
eq "$(tail -n1 <<<"$VERS")" 1.0.0 "oldest CHANGELOG entry"
eq "$VERS" "$(sort -t. -k1,1nr -k2,2nr -k3,3nr <<<"$VERS")" "CHANGELOG order (newest first)"

# --- Static checks ------------------------------------------------------------
yes_ bash -n "$SCRIPT"
if command -v shellcheck >/dev/null 2>&1; then
    yes_ shellcheck "$SCRIPT" "$0"
else
    echo "shellcheck not installed: skipped"
fi

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
