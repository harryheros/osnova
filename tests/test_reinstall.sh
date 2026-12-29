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
PW="$(generate_random_password)"
yes_ is_valid_password "$PW"
eq "${#PW}$(tr -d 'A-HJ-NP-Za-km-z2-9' <<<"$PW")" 20 "random password: 20 letters and digits that cannot be mistaken"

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
# One bad DNS address and netplan drops the whole file: no network at all.
for a in :: ::1 1:: 1:2:3:4:5:6:7:: ::1:2:3:4:5:6:7 1:2:3:4:5:6:7:8 1:2:3::7:8 2001:DB8::A; do yes_ is_ipv6 "$a"; done
for a in '' : ::: 1:2 12345::1 :1:2:3:4:5:6:7 1:2:3:4:5:6:7: 1:2:3:4:5:6:7:8:: 1:2:3:4::5:6:7:8 1:2:3:4:5:6:7:12345 1:2:3:4:5:6:7:8:9 g::1 fe80::1%eth0; do
    no_ is_ipv6 "$a"
done
yes_ is_ipv4 0.0.0.0
no_  is_ipv4 08.8.8.8
no_  is_ipv4 1.1.1.01
# The options end with -v, which prints the version and stops.
eq "$(bash "$SCRIPT" --dns ' , ' -v | grep -c 'cannot be empty')" 1 "an empty DNS list is refused"

# One default for DNS everywhere: the script, its help and the README (table
# and example), which until 2.3.5 named different servers.
DEF="$(sed -n 's/^DEFAULT_DNS="\(.*\)"$/\1/p' "$SCRIPT")"
eq "$DEF" "1.1.1.1 1.0.0.1" "default DNS servers"
eq "$(bash "$SCRIPT" -h | grep -c -- "--dns .*default: $DEF")" 1 "default DNS servers in the help"
eq "$(grep -oE '[0-9]+(\.[0-9]+){3}' "$ROOT/README.md" | sort -u | xargs)" "1.0.0.1 1.1.1.1" "the README names no other server"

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

# --- The target disk ----------------------------------------------------------
# A disk that cannot be traced is never guessed, with or without --force:
# until 2.3.4 the first disk in name order was taken, and --force skipped the
# question that showed it.
no_ grep -q 'detect_disk_fallback' "$SCRIPT"
sed -n '/^# --- Disk Detection ---/,/^# --- Network Detection ---/p' "$SCRIPT" > "$TMP/select.sh"
yes_ grep -q 'detect_root_disk' "$TMP/select.sh"
for force in 0 1; do
    OUT="$(TARGET_DISK='' UI=0 FORCE_MODE=$force RED='' YELLOW='' NC='' bash -c '
        detect_root_disk() { return 1; }; ui_step() { :; }
        lsblk() { printf "sda 1G disk DATA\nvda 2G disk\n"; }
        source "$1"; echo "GOES ON with $REAL_DISK"' _ "$TMP/select.sh" 2>&1)"
    eq "$?" 1 "an unknown system disk stops OsNova (force=$force)"
    case "$OUT" in *"GOES ON"*) fail "went on without knowing the disk" ;; *"--disk /dev/XXX"*) ok ;; *) fail "no --disk hint" ;; esac
done

# The interface asks instead, and has no answer ready.
OUT="$(TARGET_DISK='' UI=1 bash -c 'detect_root_disk() { echo "MULTI:sda sdb "; }; ui_step() { :; }; set -e; source "$1"; echo "[$REAL_DISK]"' _ "$TMP/select.sh")"
eq "$OUT" "[]" "several disks: the interface starts without one chosen"

# The Debian installer finds the disk by its content: its kernel may name the
# disks in another order, and it erases what it is given.
FS="$TMP/find_sys"; FD="$TMP/find_dev"; mkdir -p "$FS" "$FD"
mkdisk() {   # NAME SIZE CONTENT
    mkdir -p "$FS/$1"; echo "$2" > "$FS/$1/size"
    { printf '%s' "$3"; head -c 20000 /dev/zero; } > "$FD/$1"
}
mkdisk sda 100 system; mkdisk sdb 100 data; mkdisk loop0 100 system; mkdisk sdc 0 system
find_disk() { OSNOVA_SYS_BLOCK="$FS" OSNOVA_DEV="$FD" sh "$TMP/find.sh"; }
export OSNOVA_SYS_BLOCK="$FS" OSNOVA_DEV="$FD"   # what write_find_target_disk notes down
write_find_target_disk "$TMP/find.sh" "$(disk_fingerprint "$FD/sda")" sda
eq "$(find_disk)" "$FD/sda" "same names"
mkdisk sda 100 data; mkdisk sdb 100 system
eq "$(find_disk)" "$FD/sdb" "names swapped: the content decides"
mkdisk sda 100 system
eq "$(find_disk)" "$FD/sda" "two alike (cloned RAID members): the one with the same name"
mkdisk sda 100 data; mkdisk sdb 100 other
eq "$(find_disk; echo $?)" 1 "no match among several disks: none is erased"
rm -rf "$FS/sdb"
eq "$(find_disk; echo $?)" 1 "of two disks only the wrong one is left: it is not erased"
mkdisk sda 100 system
eq "$(find_disk)" "$FD/sda" "and the right one is found alone, too"
mkdisk sda 200 system
eq "$(find_disk; echo $?)" 1 "the same start on a disk of another size is another disk"
# A server that had one disk has nothing to confuse, as long as it is that size.
mkdisk sda 100 system
write_find_target_disk "$TMP/find.sh" "$(disk_fingerprint "$FD/sda")" sda
mkdisk sda 100 changed
eq "$(find_disk)" "$FD/sda" "the only disk there ever was is taken as it is"
mkdisk sda 500 changed
eq "$(find_disk; echo $?)" 1 "unless it has another size"
mkdisk sda 100 changed; mkdisk sdb 100 other
eq "$(find_disk; echo $?)" 1 "or is not alone any more"
unset OSNOVA_SYS_BLOCK OSNOVA_DEV
# A disk that cannot be read, or not in full, has no fingerprint; until 2.4.0
# it got that of an empty file, like every other such disk.
eq "$(disk_fingerprint "$TMP/no-such-disk"; echo $?)" 1 "no fingerprint of a disk that cannot be read"
head -c 9000 /dev/zero > "$TMP/short"
eq "$(disk_fingerprint "$TMP/short"; echo $?)" 1 "nor of half its start"
rm -f "$FD/sda"; mkdir "$FD/sda"; rm -rf "$FS/sdb"   # there, but every read fails
eq "$(find_disk; echo $?)" 1 "the installer does not take an unreadable disk"
rmdir "$FD/sda"
# LVM is removed from the target disk only. The name of one disk can be the
# beginning of another's.
for x in nvme0n1/nvme0n1p2 nvme0n10/nvme0n10p2 sda/sda3 sdaa/sdaa1 'cciss!c0d0/cciss!c0d0p2'; do mkdir -p "$FS/$x"; done
write_pv_on_disk "$TMP/pv.sh"
pv_on() { OSNOVA_SYS_BLOCK="$FS" sh "$TMP/pv.sh" "$1" "$2"; }
yes_ pv_on /dev/nvme0n1 /dev/nvme0n1p2
no_  pv_on /dev/nvme0n1 /dev/nvme0n10p2
no_  pv_on /dev/nvme0n1 /dev/nvme0n10
yes_ pv_on /dev/sda /dev/sda3
yes_ pv_on /dev/sda /dev/sda          # LVM on the whole disk
no_  pv_on /dev/sda /dev/sdaa1
no_  pv_on /dev/sda /dev/mapper/vg-lv
no_  pv_on /dev/sda ''
yes_ pv_on /dev/cciss/c0d0 /dev/cciss/c0d0p2
PRESEED="$(sed -n '/^install_debian() {/,/^}/p' "$SCRIPT")"
no_ grep -qE 'partman-auto/disk string|bootdev string' <<<"$PRESEED"   # no disk by name
case "$PRESEED" in *'if ! disk="\$(sh /find-target-disk.sh)"; then'*reboot*'fi;'*'debconf-set partman-auto/disk'*'debconf-set grub-installer/bootdev'*) ok ;;
    *) fail "the installer does not look for the disk" ;; esac
case "$PRESEED" in *'!= "$REAL_DISK" ]; then'*) ok ;; *) fail "the search is not tried before the reboot" ;; esac
no_  grep -q 'pvs .*| *grep' <<<"$PRESEED"
yes_ grep -qF 'sh /pv-on-disk.sh "\$disk" "\$v" && pvremove -ff -y "\$v"' <<<"$PRESEED"
yes_ grep -qF 'write_pv_on_disk ./pv-on-disk.sh' <<<"$PRESEED"
# Every DNS server reaches the installed Debian, not only the installer's first.
sed -n '/^if \[ ! -L \/etc\/resolv.conf \]; then$/,/^fi$/p' <<<"$PRESEED" > "$TMP/resolv.part"
{ echo "cat <<PART"; sed "s#/etc/resolv.conf#$TMP/resolv.conf#g" "$TMP/resolv.part"; echo PART; } > "$TMP/resolv.gen"
printf 'search localdomain\nnameserver 192.0.2.53\n' > "$TMP/resolv.conf"
DNS_SERVERS="192.0.2.53 2001:db8::53" bash "$TMP/resolv.gen" | sh
eq "$(tr '\n' '|' < "$TMP/resolv.conf")" "search localdomain|nameserver 192.0.2.53|nameserver 2001:db8::53|" "all DNS servers in resolv.conf"
yes_ grep -q 'force-efi-extra-removable boolean true' <<<"$PRESEED"
yes_ grep -q 'BOOTIF=01-${NIC_MAC//:/-}' <<<"$PRESEED"

# --- Network configuration of the new system -----------------------------------
# It is tied to the network card's MAC address. A copied or restored virtual
# machine has another one, so the card's name counts as well.
SN="$TMP/net"; nic() {   # NAME MAC [virtual]
    mkdir -p "$SN/$1"; echo "$2" > "$SN/$1/address"; [ -n "${3:-}" ] || mkdir -p "$SN/$1/device"
}
nic_env() {   # PERMANENT-MAC UDEV-LINES COMMAND...
    ( # shellcheck disable=SC2030
      export OSNOVA_SYS_NET="$SN" P="$1" U="$2"; shift 2
      # shellcheck disable=SC2317,SC2329
      ip() { [ -z "$P" ] || echo "2: x: <UP> link/ether 02:00:00:00:00:01 brd ff:ff:ff:ff:ff:ff permaddr $P"; }
      # shellcheck disable=SC2317,SC2329
      ethtool() { return 1; }
      # shellcheck disable=SC2317,SC2329
      udevadm() { printf '%b' "$U"; }
      "$@" )
}
SLOT='ID_NET_NAME_MAC=enx020000000001\nID_NET_NAME_PATH=enp0s18\nID_NET_NAME_SLOT=ens18\n'
nic ens18 02:00:00:00:00:01; nic lo 00:00:00:00:00:00 virtual; nic docker0 02:42:00:00:00:01 virtual
eq "$(nic_env '' '' detect_nic_mac ens18)" 02:00:00:00:00:01 "the card's MAC address"
eq "$(nic_env bc:24:11:01:02:03 '' detect_nic_mac ens18)" bc:24:11:01:02:03 "a changed MAC address does not survive the reinstallation: the card's own counts"
eq "$(nic_env 00:00:00:00:00:00 '' detect_nic_mac ens18)" 02:00:00:00:00:01 "a card without one of its own"
eq "$(nic_env '' "$SLOT" new_nic_names ens18)" "ens18 enp0s18" "names, the likeliest first"
nic eth0 02:00:00:00:00:02; rm -rf "$SN/ens18"
eq "$(nic_env '' "$SLOT" new_nic_names eth0)" "ens18 enp0s18 eth0" "eth0 now, ens18 in the new system"
eq "$(nic_env '' '' new_nic_names eth0)" eth0 "the only card is eth0 again (Xen, Hyper-V)"
nic eth1 02:00:00:00:00:03
eq "$(nic_env '' '' new_nic_names eth0)" "" "with several cards eth0 can become another one"
eq "$(nic_env '' "$SLOT" new_nic_names eth0)" "ens18 enp0s18" "the other names stay"
mkdir -p "$SN/br0/brif/eth0"; echo 02:00:00:00:00:02 > "$SN/br0/address"
eq "$(nic_env '' "$SLOT" detect_nic_mac br0) $(nic_env '' "$SLOT" new_nic_names br0)" "02:00:00:00:00:02 ens18 enp0s18" "a bridge: its physical card"
nic tun0 '' virtual
eq "$(nic_env '' "$SLOT" new_nic_names tun0)" "" "no physical card, no name"

# The files that Debian gets, written by the script's own lines.
NETSEC="$(sed -n '/^    # --- systemd-networkd configuration for the installed system ---$/,/^    # --- end of systemd-networkd configuration ---$/p' "$SCRIPT")"
netfiles() {   # NIC_MAC NIC_NAMES
    rm -rf "$TMP/nd"; mkdir -p "$TMP/nd"
    ( NIC_MAC="$1" NIC_NAMES="$2" V_IP=192.0.2.5 V_PREFIX=24 V_GATEWAY=192.0.2.1 V_ONLINK4=0 V_ONLINK6=0 IPV6_USABLE=1 V_IP6="" V_PREFIX6="" V_GATEWAY6="" DNS_SERVERS="1.1.1.1 1.0.0.1"
      eval "$NETSEC"; printf '%s\n' "$NETWORKD_INSTALL" | sed "s#/etc/systemd/network#$TMP/nd#g" | sh )
}
yes_ test -n "$NETSEC"
netfiles bc:24:11:01:02:03 "ens18 enp0s18"
eq "$(cd "$TMP/nd" && echo *)" "10-static.network 11-static-by-name.network" "one file for the MAC address, one for the name"
eq "$(sed -n 2p "$TMP/nd/10-static.network")" "MACAddress=bc:24:11:01:02:03" "the MAC address comes first"
eq "$(sed '/^#/d' "$TMP/nd/11-static-by-name.network" | sed -n 2p)" "Name=ens18 enp0s18" "then the name"
eq "$(sed '/^#/d; 1,/^$/d' "$TMP/nd/11-static-by-name.network")" "$(sed '/^#/d; 1,/^$/d' "$TMP/nd/10-static.network")" "with the same settings"
yes_ grep -qx 'Address=192.0.2.5/24' "$TMP/nd/11-static-by-name.network"
netfiles bc:24:11:01:02:03 ""
eq "$(cd "$TMP/nd" && echo *)" "10-static.network" "no name, no second file"
netfiles "" ""
eq "$(sed -n 2p "$TMP/nd/10-static.network")" "Type=ether" "no MAC address: every Ethernet card, as before"

# Ubuntu: the same in one netplan file.
NPSEC="$(sed -n '/^    # 8\. Static netplan\./,/^    chmod 600 .*99-static-ip.yaml"$/p' "$SCRIPT")"
npfile() {   # NIC_MAC NIC_NAMES
    rm -rf "$TMP/np"; mkdir -p "$TMP/np/etc/netplan"
    # shellcheck disable=SC2034  # used by the evaluated lines
    ( ROOT_MNT="$TMP/np" NIC_MAC="$1" NIC_NAMES="$2" V_IP=192.0.2.5 V_PREFIX=24 V_GATEWAY=192.0.2.1 V_ONLINK4=0 V_ONLINK6=0 IPV6_USABLE=1 V_IP6="" V_PREFIX6="" V_GATEWAY6="" DNS_SERVERS="1.1.1.1 1.0.0.1"
      eval "np() { $NPSEC
      }"; np )
    cat "$TMP/np/etc/netplan/99-static-ip.yaml"
}
NP="$(npfile bc:24:11:01:02:03 "ens18 enp0s18")"
eq "$(grep -A1 'match:' <<<"$NP" | grep -E 'macaddress|name' | xargs)" "macaddress: bc:24:11:01:02:03 name: ens18" "netplan: by MAC address, then by name"
eq "$(grep -c 'addresses: \["192.0.2.5/24"\]' <<<"$NP")" 2 "netplan: the same address for both"
eq "$(grep -o 'routes: .*' <<<"$NP" | paste -sd'|' -)" 'routes: [{to: default, via: "192.0.2.1"}]|routes: [{to: default, metric: 100, via: "192.0.2.1"}]' "netplan: no two default routes alike"
eq "$(npfile bc:24:11:01:02:03 "" | grep -c 'match:')" 1 "netplan: no name, no second entry"
eq "$(npfile "" "" | grep -A1 'match:' | tail -n1 | xargs)" 'name: e*' "netplan: no MAC address, as before"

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

# A dropped SSH connection (HUP) or Ctrl+C during the write must not stop it:
# until 2.3.4 it did, and left a disk with neither system on it. The function
# runs here with a slow fake qemu-img and a terminal that is already gone.
{
    echo "set -e; RED='' GREEN='' CYAN='' YELLOW='' BOLD='' NC=''"
    echo "WRITE_SRC='$TMP/img.qcow2' WRITE_FMT=qcow2 REAL_DISK=/dev/fake"
    sed -n '/^write_image() {/,/^}/p' "$SCRIPT"
    sed -e "s#/proc/sysrq-trigger#$TMP/sysrq#g" -e "s#/proc/sys/kernel/sysrq#$TMP/sysrq_on#g" <<<"$body"
    echo "sleep() { :; }; sync() { :; }; mount() { :; }; blockdev() { :; }; sgdisk() { :; }"
    echo "reboot() { echo reboot >> '$TMP/write.log'; }; systemctl() { :; }; python3() { :; }"
    echo "trap 'echo cleanup >> $TMP/write.log' EXIT; trap 'exit 130' INT TERM HUP PIPE"
    echo "ubuntu_write_and_reboot"
} > "$TMP/write.sh"
WB="$TMP/writebin"; mkdir -p "$WB"
printf '#!/bin/sh\necho start >> "%s"\nsleep 2\n[ "${QEMU_FAIL:-0}" = 1 ] && exit 1\necho written >> "%s"\n' "$TMP/write.log" "$TMP/write.log" > "$WB/qemu-img"
chmod +x "$WB/qemu-img"
: > "$TMP/write.log"; : > "$TMP/sysrq"
set -m
PATH="$WB:$PATH" bash "$TMP/write.sh" > /dev/full 2>&1 & WP=$!
set +m
sleep 1; kill -HUP -- "-$WP"; kill -INT -- "-$WP"; kill -TERM -- "-$WP"; wait "$WP"
eq "$(tr '\n' ' ' < "$TMP/write.log")" "start written reboot " "the write survives a dropped connection and Ctrl+C"
: > "$TMP/write.log"
OUT="$(QEMU_FAIL=1 PATH="$WB:$PATH" bash "$TMP/write.sh" 2>&1)"
eq "$?" 1 "a failed write is an error"
no_ grep -q reboot "$TMP/write.log"
case "$OUT" in *"Do not reboot"*) ok ;; *) fail "a failed write does not say what to do" ;; esac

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
case "$UBU" in *'could not fetch the image'*'exit 1'*'actual='*) ok ;; *) fail "an image without a checksum is accepted" ;; esac
no_ grep -q -- '--show-progress' "$SCRIPT"   # unknown to CentOS 7's wget
# shellcheck disable=SC2016  # literal text of the script
case "$UBU" in *'WRITE_SRC="${STAGED_IMAGE}"; WRITE_FMT="qcow2"'*) ok ;; *) fail "the write does not read the staged image" ;; esac
yes_ test "$(grep -n 'release_nbd "$NBD_DEV" "$IMG_PATH"' <<<"$UBU" | cut -d: -f1)" -lt "$(grep -n 'stage_image_in_memory' <<<"$UBU" | cut -d: -f1)"
yes_ test "$(grep -n 'QCOW2_MB="$(image_data_mb' <<<"$UBU" | cut -d: -f1)" -lt "$(grep -n 'rm -f "${IMG_PATH}"$' <<<"$UBU" | cut -d: -f1)"
# Checked before the confirmation too, from the image's size on the server.
yes_ test "$(grep -n 'image_fits_in_memory "$IMG_MB"' "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n '^# CONFIRMATION PROMPT' "$SCRIPT" | cut -d: -f1)"

# --- Only its own things are cleaned up ---------------------------------------
# Until 2.3.4 cleanup worked on fixed names whenever OsNova ended: cancelling
# at the confirmation removed another run's files and disconnected /dev/nbd0
# from whatever used it.
CLEANBIN="$TMP/cleanbin"; mkdir -p "$CLEANBIN"
for c in umount swapon losetup qemu-nbd; do
    printf '#!/bin/sh\necho "%s $*" >> "$CLEAN_LOG"\n' "$c" > "$CLEANBIN/$c"; chmod +x "$CLEANBIN/$c"
done
export CLEAN_LOG="$TMP/clean.log"
{ echo 'ui_end() { :; }'; sed -n '/^LOOP_DEVS=""$/,/^}/p' "$SCRIPT"; } > "$TMP/cleanup.sh"
clean() {   # WORKDIR NBD_DEV LOOP_DEVS SWAP
    : > "$CLEAN_LOG"
    PATH="$CLEANBIN:$PATH" bash -c 'source "$1"; WORKDIR=$2 NBD_DEV=$3 LOOP_DEVS=$4 SWAP_TURNED_OFF=$5; cleanup' _ "$TMP/cleanup.sh" "$@"
}
clean "" "" "" 0
eq "$(cat "$CLEAN_LOG")" "" "cancelled before anything was made: nothing touched"
mkdir -p "$TMP/work/root"; : > "$TMP/work/file"
clean "$TMP/work" "" "" 0
eq "$(cat "$CLEAN_LOG")" "umount $TMP/work/root
umount $TMP/work/ram
umount $TMP/work/efi" "no NBD of its own: none disconnected"
no_ test -e "$TMP/work"
mkdir -p "$TMP/work"
clean "$TMP/work" /dev/nbd3 "/dev/loop7 /dev/loop8" 1
eq "$(grep -v ^umount "$CLEAN_LOG" | tr '\n' '|')" "swapon -a|qemu-nbd --disconnect /dev/nbd3|losetup -d /dev/loop7|losetup -d /dev/loop8|" "its own NBD, loops and swap are released"
CODE="$(grep -v '^ *#' "$SCRIPT")"
no_ grep -qE '/dev/nbd0|/var/tmp/(osnova"|ubuntu-cloud)|/tmp/(img_root|efi_fix|osnova_image)' <<<"$CODE"   # no fixed names left

# An NBD device in use is left alone; the next free one is taken.
NS="$TMP/nbd_sys"
for n in nbd0 nbd1 nbd2 sda; do mkdir -p "$NS/$n"; echo 0 > "$NS/$n/size"; done
echo 605 > "$NS/nbd0/pid"; echo 2048 > "$NS/nbd1/size"
# shellcheck disable=SC2317,SC2329  # _is_blk is called by the helper under test
pick_nbd() { ( _is_blk() { true; }; OSNOVA_SYS_BLOCK="$NS" free_nbd_device ); }
eq "$(pick_nbd)" /dev/nbd2 "free_nbd_device"
echo 606 > "$NS/nbd2/pid"
eq "$(pick_nbd; echo $?)" 1 "every NBD device in use"

# One OsNova at a time; a killed one leaves no lock behind.
if command -v flock >/dev/null 2>&1; then
    export OSNOVA_LOCK="$TMP/lock"
    ( take_lock && echo got > "$TMP/lock_first" && exec sleep 30 ) & LP=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$TMP/lock_first" ] && break; sleep 0.2; done
    ( take_lock ); eq "$?" 1 "a second OsNova is refused"
    kill -9 "$LP"; wait "$LP" 2>/dev/null
    ( take_lock ); eq "$?" 0 "the lock is gone with its process"
    unset OSNOVA_LOCK
fi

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
# The installer's files must not look like a kernel of the present system to
# grub-mkconfig (it takes /boot/vmlinuz-* and kernel-*), and must be gone
# before the menu is made again: until 2.3.4 an abort left a menu whose first
# entry started the removed installer kernel.
eq "$(grep -cE 'KERNEL_PATH="/boot/osnova-debian|INITRD_PATH="/boot/osnova-debian' "$SCRIPT")" 2 "names of the installer files"
no_ grep -qE '(>|PATH=|" )"?/boot/(vmlinuz|kernel|initrd)' <<<"$CODE"
UNDO="$(sed -n '/^undo_grub_changes() {/,/^}/p' "$SCRIPT")"
yes_ test "$(grep -n 'rm -f "${KERNEL_PATH}" "${INITRD_PATH}"' <<<"$UNDO" | cut -d: -f1)" -lt "$(grep -n -m1 'update-grub >/dev/null' <<<"$UNDO" | cut -d: -f1)"
case "$(sed -n '/^revert_debian_grub() {/,/^}/p' "$SCRIPT")" in *undo_grub_changes*) ok ;; *) fail "revert does not undo" ;; esac
yes_ test "$(grep -n '^revert_debian_grub() {' "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n 'trap revert_debian_grub INT TERM' "$SCRIPT" | cut -d: -f1)"
# The entry boots once: a reset before the disk is erased starts the present
# system again.
case "$GRUBSEC" in *'"$c-reboot" "${GRUB_TITLE}" 2>/dev/null || "$c-set-default"'*) ok ;; *) fail "the installer entry is the lasting default" ;; esac
eq "$(grep -B1 -m1 '^    reboot -f$' "$SCRIPT" | head -n1 | xargs)" "trap cleanup EXIT # committed: the installer entry stays" "EXIT trap reset before the reboot"

# --- Full-screen interface ----------------------------------------------------
# Drawn into a file, with a file as the keyboard. RAM holds what the script
# would have worked out by then.
ui_test() {   # ROWS COLS KEYS CODE: runs CODE, prints the screen's last state
    : > "$TMP/screen"; printf '%b' "$3" > "$TMP/keys"
    ( export LC_ALL=C
      # shellcheck disable=SC2317,SC2329  # called by the code under test
      stty() { [ "$1" != size ] || echo "$UI_TEST_SIZE"; }
      # shellcheck disable=SC2317,SC2329
      list_disks() { echo "vda 40G"; echo "vdb 200G QEMU"; }
      # shellcheck disable=SC2317,SC2329  # keys typed ahead are dropped, and here they all are
      ui_flush_keys() { :; }
      # shellcheck disable=SC2034  # used by the interface
      { UI=1 UI_ROWS=$1 UI_COLS=$2 UI_TEST_SIZE="$1 $2" UI_DIR="$TMP" NOTES=() PROBLEMS=()
        OS_TYPE=debian RELEASE=13 DISPLAY_NAME="Debian 13 (trixie)" DISPLAY_SHORT="Debian 13" REAL_DISK=/dev/vda ROOT_DISK=/dev/vda
        V_IP=203.0.113.25 V_PREFIX=24 V_GATEWAY=203.0.113.1 V_IP6="" SSH_PORT=2222 DNS_SERVERS="1.1.1.1 1.0.0.1"
        ROOT_PASS=Secret123 PASSWORD_WAS_GENERATED=1; }
      exec 3>"$TMP/screen" 5<"$TMP/keys"
      eval "$4" )
}
# The rows on the screen at the end, one line each, box characters as ASCII.
screen() {
    LC_ALL=C sed $'s/\xe2\x94\x80/-/g; s/\xe2\x94\x82/!/g; s/\xe2\x96[\x80\x83\x84\x88]/#/g; s/\xe2\x97\x86/*/g; s/\xe2\x94[\x8c\x90\x94\x98]/+/g; s/\xe2\x96[\x81\x8f\x94\x95]/+/g' "$TMP/screen" | tr -d '\n' \
        | sed $'s/\x1b\\[\\([0-9]*\\);1H/\\n\\1|/g' | sed $'s/\x1b\\[[?0-9;:]*[a-zA-Z]//g' \
        | awk -F'|' 'NF > 1 {row[$1] = substr($0, length($1) + 2); if ($1 + 0 > n) n = $1 + 0} END {for (i = 1; i <= n; i++) print row[i]}'
}
for size in "20 46" "24 80" "30 52" "40 46" "50 200"; do for term in linux xterm-256color; do
    # shellcheck disable=SC2086  # rows and columns
    TERM=$term ui_test $size '' 'ui_colours; ui_new; ui_kv Address "2001:0db8:aaaa:bbbb:cccc:dddd:eeee:ffff/64 via fe80::1"; ui_rule
        ui_text "A sentence that is a good deal longer than one line of the window on any of these screens, so that it has to be wrapped."
        ui_bar 58 01:42; ui_line "${SR}A warning"; for i in 1 2 3 4 5 6; do ui_line "[  OK  ] line $i"; ui_line ""; done
        ui_draw "Part 1 of 2   Prepare" "A title" "Nothing has been erased yet    Ctrl+C: cancel"'
    eq "$(screen | wc -l) $(screen | awk '{print length}' | sort -u | xargs)" "$size" "every row fills the screen exactly ($size, $term)"
    eq "$(screen | grep -c 'line [1-6]')" 6 "the end of the window is visible ($size, $term)"
done; done
eq "$(screen | grep -c 'Ctrl+C: cancel')" 1 "footer"
ui_test 24 80 '' 'ui_new; ui_line one; ui_draw a b c; exec 3>"$TMP/screen"; UI_BODY=(two); ui_draw a b c'
eq "$(screen | grep -c .)" 1 "only changed rows are sent again"

keys() { ui_test 24 80 "$1" 'while [ "$(tail -c +1 /dev/null)" = "" ]; do ui_key; echo "$REPLY"; [ "$REPLY" != q ] || exit 0; done' | xargs; }
eq "$(keys '\e[A\e[B\eOAa7\177\nq')" "up down up a 7 back enter q" "keys"

# As before 2.4.0, "yes" is all it takes. "set" leads to the settings.
ui_test 28 96 'yes\n' 'ui_confirm; echo "rc=$?"' > "$TMP/ui.out"
eq "$(cat "$TMP/ui.out")" "rc=0" "one screen, one word"
for t in 'Debian 13 (trixie)' 203.0.113.25/24 2222 '1.1.1.1 1.0.0.1' Secret123 'Save this password' 'Type yes to install'; do
    yes_ grep -qF "$t" <<<"$(screen)"
done
eq "$(screen | grep -A1 'Type yes to install' | tail -n1 | tr -d '! ')" "" "room between the sentence and the field"
eq "$(screen | grep -A2 'Type yes to install' | tail -n1 | tr -d '! ')" ">yes_" "and then the field"
eq "$(screen | grep -E 'vd[ab]  ' | tr -d '!' | xargs)" "vda 40G All data will be erased vdb 200G Will be kept" "disks on the confirmation"
ui_test 20 46 'yes\n' 'ui_confirm'
yes_ grep -qE 'vda +40G +will be erased ' <<<"$(screen)"   # whole on the narrowest screen, too
eq "$(screen | grep -B1 '> yes_' | head -n1 | tr -d '! ')" "" "room above the field there, too"
# What must be read before "yes" is on the screen whenever "yes" is accepted,
# however low the window is and however much there is to say. Until 2.4.0 the
# top of the text was cut off, the disk to be erased with it.
MANY='list_disks() { echo "vda 40G"; for d in vdb vdc vdd vde vdf vdg vdh vdi vdj vdk vdl; do echo "$d 200G QEMU"; done; }; V_IP6=2001:db8:aaaa:bbbb:cccc:dddd:eeee:ffff V_PREFIX6=64 DNS_SERVERS="2001:db8:aaaa:bbbb::1 1.1.1.1 1.0.0.1";'
WARN='NOTES=("Warning: eth0 is not a physical NIC; the new system will configure every Ethernet NIC." "Warning: only 480 MB RAM. Below ~512 MB the Debian installer runs in low-memory mode and may stop at prompts. Ubuntu (-u) avoids the installer." "Note: Debian 11 reached end of life on 2026-08-31 (no more security updates).");'
essential() {   # DESCRIPTION
    local t scr; scr="$(screen)"
    for t in 'Debian 13 (trixie)' Secret123 'yes_'; do yes_ grep -qF "$t" <<<"$scr"; done
    if grep -qE 'vda +40G +(will be erased|All data will be erased)' <<<"$scr"; then ok; else fail "$1: the disk to be erased is not on the screen"; fi
}
for size in "20 46" "20 80" "22 46" "24 80" "28 96"; do for term in linux xterm-256color; do
    # shellcheck disable=SC2086  # rows and columns
    for what in "" "$MANY" "$WARN" "$MANY $WARN"; do
        TERM=$term ui_test $size '\n\n\nyes\n' "ui_colours; $what ui_confirm; echo rc=\$?" > "$TMP/ui.out"
        eq "$(cat "$TMP/ui.out")" "rc=0" "confirmed ($size, $term)"
        essential "$size, $term${what:+, much to say}"
    done
done; done
TERM=linux ui_test 20 46 'yes\n' "$MANY ui_confirm"
yes_ grep -qE '11 other disks +Will be kept' <<<"$(screen)"
TERM=linux ui_test 50 96 'yes\n' "$MANY ui_confirm"
eq "$(screen | grep -c 'Will be kept')" 11 "every disk by name where there is room"
# Warnings that do not fit come first, on a screen of their own.
OUT="$(TERM=linux ui_test 20 46 '' "$WARN ui_confirm"; screen)"
yes_ grep -q 'not a physical NIC' <<<"$OUT"; no_ grep -q 'Type yes' <<<"$OUT"
# A window made smaller while the question is open: "yes" does not count.
SHRINK='ui_size() { if [ "$UI_ROWS" != "$NOWROWS" ]; then UI_ROWS=$NOWROWS UI_SHOWN=(); return 0; fi; return 1; }; NOWROWS=28; ui_flush_keys() { NOWROWS=${LATER:-9}; ui_size; };'
eq "$(ui_test 28 96 'yes\n' "$SHRINK ui_confirm; echo rc=\$?")" "" "not confirmed on a screen that cannot show the disk"
eq "$(ui_test 28 96 'yes\n' "$SHRINK LATER=20; ui_confirm; echo rc=\$?")" "rc=0" "but on one that can"
eq "$(ui_test 28 96 'set\n' 'ui_confirm; echo "rc=$?"')" "rc=1" "set: the settings"
eq "$(ui_test 28 96 's\nset\n' 'ui_confirm; echo "rc=$?"' | xargs)" "rc=1" "only the whole word"
yes_ grep -q 'Not started' <<<"$(ui_test 28 96 's\n' 'ui_confirm'; screen)"
eq "$(ui_test 28 96 'y\nYES\nyes\n' 'ui_confirm; echo "rc=$?"')" "rc=0" "anything but yes does not start"
yes_ grep -q 'Not started' <<<"$(ui_test 28 96 'y\n' 'ui_confirm'; screen)"
eq "$(ui_test 28 96 'no\n' 'say_not_touched() { echo untouched; }; ui_confirm; echo "went on"')" untouched "no: cancelled"
yes_ grep -qxF '    [ -n "$REAL_DISK" ] || ui_settings' "$SCRIPT"   # they come up unasked only without a disk

# Settings
eq "$(ui_test 28 96 '35\1771'"$(printf '\\177%.0s' 1 2 3 4 5)"'99999\n'"$(printf '\\177%.0s' 1 2 3 4 5)"'8022\n6' 'ui_settings; echo "$SSH_PORT"')" 8022 "SSH port, after a refused one"
eq "$(ui_test 28 96 '426' 'current_dns() { echo 10.0.0.2; }; ui_settings; echo "$DNS_SERVERS"')" "8.8.8.8 8.8.4.4" "DNS: a preset"
eq "$(ui_test 28 96 '436' 'current_dns() { echo 10.0.0.2; }; ui_settings; echo "$DNS_SERVERS"')" "10.0.0.2" "DNS: what the server uses now"
eq "$(ui_test 28 96 '43'"$(printf '\\177%.0s' {1..20})"'1:2\n'"$(printf '\\177%.0s' {1..20})"'2606:4700:4700::1111, 9.8.7.6\n6' 'current_dns() { :; }; ui_settings; echo "$DNS_SERVERS"')" \
    "2606:4700:4700::1111 9.8.7.6" "DNS: typed, after a refused one"
eq "$(ui_test 28 96 '52bad one\nAbc123\nAbc124\nAbc123\nAbc123\n6' 'ui_settings; echo "$ROOT_PASS $PASSWORD_WAS_GENERATED"')" "Abc123 0" "own password, typed twice"
no_ grep -qF 'Abc123' "$TMP/screen"
eq "$(ui_test 28 96 '156' 'ui_settings; echo "$OS_TYPE $RELEASE $DISPLAY_SHORT"')" "ubuntu 24 Ubuntu 24.04" "system"
eq "$(ui_test 28 96 '226' 'ui_settings; echo "$REAL_DISK"')" /dev/vdb "disk"
eq "$(ui_test 28 96 '\e6' 'ui_settings; echo back')" back "Esc: back to the confirmation"

mkdir -p "$TMP/dnsroot/etc" "$TMP/dnsroot/run/systemd/resolve"
printf 'nameserver 127.0.0.53\n' > "$TMP/dnsroot/etc/resolv.conf"
printf 'nameserver 10.0.0.2\nnameserver fe80::1%%eth0\nnameserver 2001:db8::53\n' > "$TMP/dnsroot/run/systemd/resolve/resolv.conf"
eq "$(OSNOVA_ROOT="$TMP/dnsroot" current_dns)" "10.0.0.2 2001:db8::53" "the servers behind systemd-resolved"

# The last screen stays on the display when the connection ends: it must not
# read as if Debian were installed, which happens only after the restart.
ui_test 28 96 '' 'ui_ready now'
yes_ grep -q 'Installation will begin after restart' <<<"$(screen)"
yes_ grep -qE 'Password +Secret123' <<<"$(screen)"
no_  grep -q 'root@' <<<"$(screen)"
no_  grep -qiE 'complete|finished|success|is installed' <<<"$(screen)"
ui_test 28 96 '' 'PASSWORD_WAS_GENERATED=0; ui_ready now'
no_  grep -qiE 'password|secret' <<<"$(screen)"   # their own needs no reminder

# Colours: 256 where the terminal has them, else its own background.
eq "$(TERM=xterm-256color; ui_colours; printf '%q' "$UE_PAGE")" "\$'\\E[0;48;5;25;38;5;231m\\E[48:2::0:71:162m'" "256 colours, and the exact one after it"
eq "$(TERM=linux; ui_colours; printf '%q' "$UE_BODY")" "\$'\\E[0;30;47m'" "a provider's console"
eq "$(TERM=linux; ui_colours; echo "$UE_TILE$UE_DEEP")" "" "which has neither the frame's characters nor other blues"

# While the disk is overwritten, the drawing starts no program.
printf 'before 99%%\n' > "$TMP/log"; rm -f "$TMP/tick"; mkfifo "$TMP/tick"
ui_test 28 96 '' 'unset -f stty list_disks; exec 6<>"$TMP/tick"; PATH=/nonexistent; ui_write_start; read -r -t 0.6 -u 6
    printf "    (12.00/100%%)\r    (41.02/100%%)\r" >> "$TMP/log"
    for i in 1 2 3 4; do read -r -t 0.3 -u 6; done; echo stop > "$TMP/step"; wait "$UI_PAINTER"' 2> "$TMP/painter.err"
eq "$(cat "$TMP/painter.err")" "" "no program is called for"
yes_ grep -q 'Write Debian 13 to /dev/vda' <<<"$(screen)"
# Nor may it write a file, as "<<<" does in Bash 5.0: the disk is not there.
no_  grep -q '<<' <<<"$(declare -f ui_draw ui_paint ui_fit ui_rep ui_bar ui_line ui_rule ui_new ui_progress_body ui_painter ui_write_done ui_password_reminder)"
eq "$(grep -ao ' 41%' "$TMP/screen" | head -n1)" " 41%" "progress read from qemu-img"

# Text instead: without a terminal, with --force or --plain.
# shellcheck disable=SC2034  # used by ui_possible
( FORCE_MODE=0 PLAIN_MODE=0; ui_possible < /dev/null ); eq "$?" 1 "no terminal: text"
yes_ grep -qF '[ "$FORCE_MODE" -eq 0 ] && [ "$PLAIN_MODE" -eq 0 ] && [ -t 0 ] && [ -t 1 ] || return 1' "$SCRIPT"

# An early end shows on the ordinary terminal what went wrong.
end_with() {   # LOG
    mkdir -p "$TMP/uidir"; printf '%b' "$1" > "$TMP/uidir/log"
    # shellcheck disable=SC2034,SC2317,SC2329  # used by ui_end
    ( stty() { :; }; OSNOVA_ROOT="$TMP/nowhere" UI=1 UI_DIR="$TMP/uidir" UI_PAINTER="" RED='' YELLOW='' NC=''; exec 3>&1 5</dev/null; ui_end 2>&1 ) | sed $'s/\x1b\\[[?0-9;:]*[a-zA-Z]//g'
}
eq "$(end_with 'x\nError: first line,\nError: second line.\nThe disk has NOT been erased.\n' | grep -v osnova.log | paste -sd'|' -)" "Error: first line,|Error: second line.|The disk has NOT been erased." "an error is shown whole"
yes_ grep -q 'stopped unexpectedly' <<<"$(end_with 'mount: something odd\n')"
yes_ grep -q 'something odd' <<<"$(end_with 'mount: something odd\n')"
eq "$(end_with 'a\nAborted. The disk has NOT been erased.\n')" "Aborted. The disk has NOT been erased." "a cancelled run says only that"
no_ test -e "$TMP/uidir"
TERM=xterm-256color ui_test 28 96 '' 'ui_colours; ui_new; ui_draw a b c'
yes_ grep -qF $'\e]4;25;rgb:' "$TMP/screen"
eq "$(grep -ao '48:2::[0-9:]*m' "$TMP/screen" | sort -u | xargs)" "48:2::0:71:162m 48:2::223:223:223m" "the page is one blue, and all around the window is one grey"
no_  grep -q $'[\001-\006\016-\020]' "$TMP/screen"
# The name is on a bar of its own colour, from edge to edge.
eq "$(TERM=xterm-256color; ui_colours; [ "$UE_BAND" != "$UE_PAGE" ] && echo differs)" differs "the bar stands out from the page"
eq "$(screen | sed -n 1p | cut -c1-20 | xargs)" "* OsNova $VERSION" "the name on it"
# What to type is in red, and one's own password is mentioned, not shown.
TERM=xterm-256color ui_test 32 52 'yes\n' 'ui_colours; PASSWORD_WAS_GENERATED=0; ui_confirm'
yes_ grep -qF $'1;38;5;160myes\e' "$TMP/screen"
yes_ grep -qF $'1;38;5;160mset\e' "$TMP/screen"
yes_ grep -qF $'38;5;27mAlready set' "$TMP/screen"
no_  grep -qF Secret123 "$TMP/screen"
yes_ grep -qF 'Type yes to install, or set for settings.' <<<"$(screen)"   # the colours take no room
# What goes on (the download, at first) is not in the grey of what is not due.
TERM=xterm-256color ui_test 28 96 '' 'ui_colours; UI_STEPS=(one two); UI_WEIGHTS=(50 50); ui_progress_body 0 0 0 0 "from deb.debian.org"; ui_draw a b c'
yes_ grep -qF $'38;5;27mfrom deb.debian.org' "$TMP/screen"
TERM=linux ui_test 28 96 '' 'ui_colours; ui_new; ui_draw a b c'
no_  grep -qE '48:|48;5|]4;' "$TMP/screen"
yes_ grep -qF $'\e]104;25\a' <<<"$(UE_DEEP=x end_with 'Error: x\n')"   # and back at the end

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
eq "$(tail -n 1 "$README")" "Part of the [Nova family](https://github.com/harryheros)." "README last line"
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
