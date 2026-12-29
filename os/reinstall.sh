#!/usr/bin/env bash
# ==============================================================================
# Project: OsNova - System Deployment & Reinstallation Engine
# Version: 2.4.1
# Description: BIOS + UEFI compatible automated network installer
#              for Debian and Ubuntu systems on VPS and bare-metal servers.
#
# Author: Harry
# GitHub: https://github.com/harryheros/osnova
# Copyright (C) 2026 Harry
#
# License: GNU General Public License v3.0 (GPL-3.0)
# ==============================================================================

set -e

# --- Color and Formatting ---
GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
BOLD='\033[1m'

# --- Defaults ---
OS_TYPE="debian"
RELEASE=""
SSH_PORT="22"
ROOT_PASS=""
VERSION="2.4.1"
TARGET_DISK=""
PASSWORD_WAS_GENERATED=0
DEFAULT_DNS="1.1.1.1 1.0.0.1"
DNS_SERVERS="$DEFAULT_DNS"
FORCE_MODE=0
PLAIN_MODE=0
IPV6_USABLE=1

generate_random_password() {
    # Letters and digits, without those that look alike (0 O 1 l I): easy to
    # read and to type on a phone. 20 of them are 116 bits.
    tr -dc 'A-HJ-NP-Za-km-z2-9' </dev/urandom | head -c 20
}

# ==============================================================================
# HELPER FUNCTIONS
# (pure detection / validation logic — no side effects. Sourcing the script
#  with OSNOVA_LIB_ONLY=1 loads only these, for testing.)
# ==============================================================================

# --- Validation ---------------------------------------------------------------
# Bash regex instead of `grep -P`: minimal images and some providers' stripped
# templates ship a grep without PCRE, where the old check rejected EVERY
# password.
is_valid_password() {
    [[ "$1" =~ ^[A-Za-z0-9!@#%^*_+=.-]+$ ]]
}

is_ipv4() {
    local ip="$1" o
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do
        # No leading zeros: netplan and systemd-networkd refuse them.
        [[ "$o" = 0 || "$o" != 0* ]] && [ "$o" -le 255 ] || return 1
    done
}

# Eight groups of up to four hex digits, or fewer with one "::" standing for
# the rest. A bad address must stop here: netplan drops the whole file over
# one, and the installed system comes up without any network.
is_ipv6() {
    local ip="$1" g='[0-9A-Fa-f]{1,4}' colons="${1//[^:]/}"
    [[ "$ip" =~ ^$g(:$g){7}$ ]] && return 0
    [[ "$ip" =~ ^($g(:$g)*)?::($g(:$g)*)?$ ]] || return 1
    # The "::" stands for at least one group: at most seven others.
    case "$ip" in
        ::*|*::) [ "${#colons}" -le 8 ] ;;
        *)       [ "${#colons}" -le 7 ] ;;
    esac
}

# --- IPv4 / IPv6 arithmetic ---------------------------------------------------
ipv4_to_int() {
    local IFS=.
    # shellcheck disable=SC2086  # split on "." on purpose
    set -- $1
    echo $(( ($1 << 24) + ($2 << 16) + ($3 << 8) + $4 ))
}

# ipv4_in_subnet IP PREFIX OTHER  -> true if OTHER is inside IP/PREFIX
ipv4_in_subnet() {
    local ip prefix other mask
    ip=$(ipv4_to_int "$1"); prefix="$2"; other=$(ipv4_to_int "$3")
    [ "$prefix" -eq 0 ] && return 0
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    [ $(( ip & mask )) -eq $(( other & mask )) ]
}

# Expand an IPv6 address to 8 zero-padded groups (lowercase, no "::").
ipv6_expand() {
    local ip="${1,,}" head tail out="" i n
    local -a h=() t=() g=()
    if [[ "$ip" == *::* ]]; then
        head="${ip%%::*}"; tail="${ip#*::}"
        [ -n "$head" ] && IFS=: read -ra h <<<"$head"
        [ -n "$tail" ] && IFS=: read -ra t <<<"$tail"
        n=$(( 8 - ${#h[@]} - ${#t[@]} ))
        g=("${h[@]}")
        for ((i=0; i<n; i++)); do g+=("0"); done
        g+=("${t[@]}")
    else
        IFS=: read -ra g <<<"$ip"
    fi
    for i in "${g[@]}"; do out+=$(printf '%04x' "$((16#${i:-0}))"); done
    echo "$out"
}

# ipv6_in_subnet IP PREFIX OTHER
ipv6_in_subnet() {
    local a b prefix="$2" full rem
    a=$(ipv6_expand "$1"); b=$(ipv6_expand "$3")
    full=$(( prefix / 4 )); rem=$(( prefix % 4 ))
    [ "${a:0:full}" = "${b:0:full}" ] || return 1
    [ "$rem" -eq 0 ] && return 0
    local mask=$(( (0xF << (4 - rem)) & 0xF ))
    [ $(( 16#${a:full:1} & mask )) -eq $(( 16#${b:full:1} & mask )) ]
}

# Does the default gateway need an on-link route? v2.2 only handled /32 and
# /128; some providers use a gateway outside the assigned subnet at other
# prefix lengths too (e.g. a /24 address with a gateway in another range),
# where a plain route never comes up and the server is unreachable.
gateway4_needs_onlink() {   # IP PREFIX GW
    [ "$2" = "32" ] && return 0
    ! ipv4_in_subnet "$1" "$2" "$3"
}
gateway6_needs_onlink() {   # IP PREFIX GW
    [ "$2" = "128" ] && return 0
    case "${3,,}" in fe80:*) return 1 ;; esac   # link-local: always on-link
    ! ipv6_in_subnet "$1" "$2" "$3"
}

prefix_to_mask() {
    local i mask=""
    local full_octets=$(($1 / 8))
    local partial_octet=$(($1 % 8))
    for ((i=0; i<4; i++)); do
        if [ $i -lt $full_octets ]; then mask+="255"
        elif [ $i -eq $full_octets ]; then mask+=$((256 - 2**(8-partial_octet)))
        else mask+="0"; fi
        [ $i -lt 3 ] && mask+="."
    done
    echo "$mask"
}

# Value that follows KEY in an `ip route` line ("via", "dev", ...).
route_field() {   # LINE KEY
    awk -v k="$2" '{for (i = 1; i < NF; i++) if ($i == k) { print $(i + 1); exit }}' <<<"$1"
}

# Partition device name: /dev/sda + 1 -> /dev/sda1, /dev/nvme0n1 + 1 -> /dev/nvme0n1p1
part_dev() {
    case "$1" in
        *[0-9]) echo "${1}p${2}" ;;
        *)      echo "${1}${2}" ;;
    esac
}

# --- Environment detection ----------------------------------------------------
# OpenVZ / LXC / Docker cannot replace their own kernel or disk; v2.2 ran
# until something failed half-way. Prints the container type, if any.
detect_container() {
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        local c; c=$(systemd-detect-virt -c 2>/dev/null) && [ "$c" != "none" ] && { echo "$c"; return 0; }
    fi
    if [ -d /proc/vz ] && [ ! -d /proc/bc ]; then echo "openvz"; return 0; fi
    if [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then echo "docker/podman"; return 0; fi
    if tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -q '^container='; then echo "lxc"; return 0; fi
    return 1
}

# The disk that holds the running root filesystem, through partitions, LVM,
# LUKS and MD layers. v2.2 took the first non-removable disk in /sys/block
# name order (hd*, nvme*, sd*, vd*), so a VPS booting from vda with an extra
# NVMe or sd* data disk had the DATA disk wiped instead.
_is_blk() { [ -b "$1" ]; }

detect_root_disk() {
    local src disks
    src=$(findmnt -no SOURCE / 2>/dev/null | head -n1)
    src="${src%%\[*}"                           # btrfs: /dev/vda1[/@] -> /dev/vda1
    if [ "$src" = "/dev/root" ] || ! _is_blk "$src"; then
        local r; r=$(sed -n 's/.*\broot=\([^ ]*\).*/\1/p' /proc/cmdline)
        case "$r" in
            UUID=*|PARTUUID=*|LABEL=*) src=$(blkid -t "$r" -o device 2>/dev/null | head -n1) ;;
            /dev/*)                    src="$r" ;;
        esac
    fi
    [ -n "$src" ] && _is_blk "$src" || return 1
    disks=$(lsblk -nsro NAME,TYPE "$src" 2>/dev/null | awk '$2 == "disk" {print $1}' | sort -u)
    [ -n "$disks" ] || return 1
    if [ "$(wc -l <<<"$disks")" -gt 1 ]; then
        echo "MULTI:$(tr '\n' ' ' <<<"$disks")"
        return 0
    fi
    echo "/dev/$disks"
}

# What the start of the target disk holds (its partition tables: MBR, GPT
# header and entries), as a checksum. The installer's kernel may number the
# disks differently, so /dev/sda there can be another disk than /dev/sda
# here; find_target_disk, below, looks for this content instead of the name.
# Fails if that part cannot be read in full: what could be read, or nothing at
# all, would have a checksum too.
disk_fingerprint() {   # DISK
    [ "$(dd if="$1" bs=512 count=34 2>/dev/null | wc -c)" -eq 17408 ] || return 1
    dd if="$1" bs=512 count=34 2>/dev/null | sha256sum | cut -d' ' -f1
}

# Runs inside the Debian installer (busybox sh): prints the disk whose start
# and size match; of several alike (cloned RAID members), the one with the same
# name. The only disk of a server that never had another leaves nothing to
# confuse and is taken by its size. Otherwise it fails, and the caller erases
# nothing: when the installer has no driver for the target disk, the disk it
# does see is one to keep.
write_find_target_disk() {   # FILE FINGERPRINT NAME
    local size
    cat > "$1" <<'FINDEOF'
#!/bin/sh
SYS="${OSNOVA_SYS_BLOCK:-/sys/block}" DEV="${OSNOVA_DEV:-/dev}"
disks=0 matches=0 only="" match="" same=""
for d in "$SYS"/*; do
    n="${d##*/}"
    case "$n" in loop*|ram*|zram*|sr*|fd*|dm-*|md*|nbd*) continue ;; esac
    size="$(cat "$d/size" 2>/dev/null)"
    [ "$size" -gt 0 ] 2>/dev/null || continue
    f="$DEV/$(echo "$n" | tr '!' '/')"
    [ -e "$f" ] || continue
    disks=$((disks + 1))
    [ "$size" = "@SIZE@" ] || continue
    [ "$(dd if="$f" bs=512 count=34 2>/dev/null | wc -c)" -eq 17408 ] || continue
    only="$f"
    if [ "$(dd if="$f" bs=512 count=34 2>/dev/null | sha256sum | cut -d' ' -f1)" = "@FINGERPRINT@" ]; then
        matches=$((matches + 1)); match="$f"
        [ "$n" = "@NAME@" ] && same="$f"
    fi
done
if [ "${1:-}" = count ]; then echo "$disks"; exit 0; fi
if [ "$matches" -eq 1 ]; then echo "$match"; exit 0; fi
if [ -n "$same" ]; then echo "$same"; exit 0; fi
if [ "@DISKS@" = 1 ] && [ "$disks" -eq 1 ] && [ -n "$only" ]; then echo "$only"; exit 0; fi
exit 1
FINDEOF
    size="$(cat "${OSNOVA_SYS_BLOCK:-/sys/block}/$3/size" 2>/dev/null || true)"
    sed -i -e "s/@FINGERPRINT@/$2/" -e "s/@NAME@/$3/" -e "s/@SIZE@/$size/" "$1"
    sed -i "s/@DISKS@/$(sh "$1" count)/" "$1"
}

# Runs inside the Debian installer: is this LVM volume on this disk? The
# kernel lists a disk's partitions below it. Comparing the names is not enough:
# /dev/nvme0n10p2 starts with /dev/nvme0n1, too.
write_pv_on_disk() {   # FILE
    cat > "$1" <<'PVEOF'
#!/bin/sh
# DISK VOLUME
name() { echo "${1#/dev/}" | tr '/' '!'; }
d="$(name "$1")" v="$(name "$2")"
[ -n "$d" ] && [ -n "$v" ] || exit 1
[ "$v" = "$d" ] || [ -e "${OSNOVA_SYS_BLOCK:-/sys/block}/$d/$v" ]
PVEOF
}

# The network card behind an interface: itself, or for a bridge or bond the
# first physical member.
physical_nic() {   # IFACE
    local net="${OSNOVA_SYS_NET:-/sys/class/net}" m
    if [ -e "$net/$1/device" ]; then echo "$1"; return 0; fi
    for m in "$net/$1"/brif/* "$net/$1"/lower_*; do
        [ -e "$m" ] || continue
        m="${m##*/}"; m="${m#lower_}"
        if [ -e "$net/$m/device" ]; then echo "$m"; return 0; fi
    done
    return 1
}

# MAC address to match the NIC in the new system. The installed system may
# name the interface differently (eth0 vs ens3), so v2.2 matched every
# Ethernet NIC instead — giving ALL NICs the same static IP on multi-NIC
# hosts. It is the card's own address: one that the present system has set is
# gone after the reinstallation.
detect_nic_mac() {   # IFACE
    local card mac
    card="$(physical_nic "$1")" || return 1
    mac="$(ip -o link show dev "$card" 2>/dev/null | sed -n 's/.* permaddr \([0-9a-f:]\{17\}\).*/\1/p' || true)"
    [ -n "$mac" ] || mac="$(ethtool -P "$card" 2>/dev/null | sed -n 's/^Permanent address: \([0-9a-f:]\{17\}\)$/\1/p' || true)"
    case "$mac" in
        ""|00:00:00:00:00:00|ff:ff:ff:ff:ff:ff) cat "${OSNOVA_SYS_NET:-/sys/class/net}/$card/address" ;;
        *) echo "$mac" ;;
    esac
}

# The names the new system may give that card, the likeliest first. A copied
# or restored virtual machine gets a new MAC address, but its card stays in
# the same place and so keeps its name. eth0 is no such place: with several
# cards it can be another one next time.
new_nic_names() {   # IFACE
    local net="${OSNOVA_SYS_NET:-/sys/class/net}" card props n names="" cards=0
    card="$(physical_nic "$1")" || return 0
    props="$(udevadm info -q property -p "$net/$card" 2>/dev/null || true)"
    for n in "$net"/*; do [ ! -e "$n/device" ] || cards=$((cards + 1)); done
    case "$card" in eth*) [ "$cards" -eq 1 ] || card="" ;; esac
    for n in ONBOARD SLOT PATH; do
        names="$names $(sed -n "s/^ID_NET_NAME_$n=//p" <<<"$props")"
    done
    props="$names $card" names=""
    for n in $props; do
        [[ "$n" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || continue
        case " $names " in *" $n "*) ;; *) names="${names:+$names }$n" ;; esac
    done
    echo "$names"
}

# Write an image over the whole disk. The source must not be read from the
# disk being overwritten: since 2.3.4 it is a copy in a tmpfs (see
# stage_image_in_memory). Direct I/O (-t none) keeps the gigabytes written
# out of the page cache; disks that refuse it get the buffered write.
write_image() {   # SRC FMT DISK
    [ "$2" = "qcow2" ] && { cat "$1" >/dev/null 2>&1 || true; }
    qemu-img convert -f "$2" -O raw -t none -p "$1" "$3" \
        || qemu-img convert -f "$2" -O raw -p "$1" "$3"
}

# --- Package manager state (Debian/Ubuntu hosts) ------------------------------
# apt finishes every half-configured package before it installs anything, so
# a package the host left broken makes OsNova's own tool install fail — on a
# VPS that was just bought, before the user has touched it. The usual culprit
# is grub-pc: provider templates record a GRUB install disk that does not
# exist on the customer's VM (often a /dev/disk/by-id path of the machine the
# template was built on). Its postinst cannot ask for the right disk without
# a terminal, so the first unattended GRUB update (unattended-upgrades soon
# after first boot, or apt pulling a newer grub2-common for OsNova) stops
# with "You must correct your GRUB install devices" and leaves it half-done.
# These helpers act only when repair_package_state is called.

# True if the debconf list ("DEV1, DEV2") names at least one device and every
# one of them exists.
grub_devices_valid() {   # LIST
    local d n=0
    for d in ${1//,/ }; do
        [ -e "$d" ] || return 1
        n=$((n + 1))
    done
    [ "$n" -gt 0 ]
}

# The disks BIOS GRUB is installed to: those under the filesystem holding
# /boot (several for /boot on RAID1, which is what grub-pc expects).
detect_boot_disks() {
    local src d out
    src=$(findmnt -no SOURCE -T /boot 2>/dev/null | head -n1)
    src="${src%%\[*}"
    if [ -n "$src" ] && _is_blk "$src"; then
        out=$(lsblk -nsro NAME,TYPE "$src" 2>/dev/null | awk '$2 == "disk" {print "/dev/" $1}' | sort -u)
    else
        d=$(detect_root_disk) || return 1
        case "$d" in
            MULTI:*) out=$(for x in ${d#MULTI:}; do echo "/dev/$x"; done) ;;
            *)       out="$d" ;;
        esac
    fi
    [ -n "$out" ] && echo "$out"
}

_debconf_get() {   # PACKAGE QUESTION
    debconf-show "$1" 2>/dev/null | sed -n "s|^[* ] $2: *||p"
}

# Point grub-pc at the disk(s) this host really boots from when the recorded
# install devices are missing. BIOS hosts only: GRUB already sits in the MBR
# of that disk, so this is the answer the postinst's own dialog would get.
# An empty list is left alone when it was a deliberate choice
# (install_devices_empty=true), as grub-pc upgrades then work without one.
fix_grub_pc_devices() {
    local state cur disks
    state=$(dpkg-query -W -f='${Status}' grub-pc 2>/dev/null | awk '{print $3}')
    case "$state" in ""|not-installed|config-files) return 0 ;; esac
    [ -d "${OSNOVA_EFI_DIR:-/sys/firmware/efi}" ] && return 0
    cur=$(_debconf_get grub-pc grub-pc/install_devices)
    if [ -n "$cur" ]; then
        grub_devices_valid "$cur" && return 0
    elif [ "$(_debconf_get grub-pc grub-pc/install_devices_empty)" = "true" ]; then
        return 0
    fi
    disks=$(detect_boot_disks | paste -sd, - | sed 's/,/, /g')
    [ -n "$disks" ] || return 1
    if [ -n "$cur" ]; then
        echo -e "${YELLOW}grub-pc is set to install GRUB to ${cur}, which does not exist on this system.${NC}"
    else
        echo -e "${YELLOW}grub-pc has no GRUB install disk set.${NC}"
    fi
    echo -e "${YELLOW}Setting it to the boot disk: ${disks}${NC}"
    echo "grub-pc grub-pc/install_devices multiselect ${disks}" | debconf-set-selections
}

# Another package manager at work — typically unattended-upgrades right
# after a fresh VPS boots. (The unattended-upgrade-shutdown helper idles all
# the time and is not counted.)
pkg_manager_busy() {
    pgrep -x 'apt|apt-get|aptitude|dpkg' >/dev/null 2>&1 && return 0
    pgrep -f 'bin/unattended-upgrade( |$)' >/dev/null 2>&1
}

wait_for_package_manager() {   # [SECONDS]
    local waited=0 limit="${1:-600}"
    pkg_manager_busy || return 0
    echo -e "${YELLOW}Another package manager is running (automatic updates?); waiting up to $((limit / 60)) min...${NC}"
    while pkg_manager_busy; do
        [ "$waited" -ge "$limit" ] && return 1
        sleep 5; waited=$((waited + 5))
    done
}

# Bring dpkg to a clean state before OsNova installs its tools: wait for
# automatic updates, correct grub-pc's install devices, and finish what was
# left half-done — the same packages apt would configure anyway, but with
# the GRUB disk fixed first. Fails, with the reason, only if that does not
# work; nothing has been changed on the disk at that point.
repair_package_state() {
    local dpkg_dir="${OSNOVA_DPKG_DIR:-/var/lib/dpkg}" left line
    command -v dpkg >/dev/null 2>&1 || return 0
    wait_for_package_manager 600 || \
        echo -e "${YELLOW}Warning: the other package manager is still running; continuing anyway.${NC}"
    fix_grub_pc_devices || \
        echo -e "${YELLOW}Warning: could not determine the boot disk for grub-pc.${NC}"
    if [ -n "$(dpkg --audit 2>/dev/null)" ] || [ -n "$(ls -A "$dpkg_dir/updates" 2>/dev/null)" ]; then
        echo -e "${YELLOW}Finishing package operations left incomplete on this system (dpkg --configure -a)...${NC}"
        dpkg --force-confdef --force-confold --configure -a || true
    fi
    left=$(dpkg --audit 2>/dev/null)
    [ -z "$left" ] && return 0
    echo -e "${RED}Error: some packages on this system are broken, so OsNova cannot install its tools:${NC}"
    while IFS= read -r line; do echo "        $line"; done <<<"$left"
    echo -e "${YELLOW}Repair them (this asks any questions the packages need), then rerun OsNova:${NC}"
    echo -e "        DEBIAN_FRONTEND=dialog dpkg --configure -a"
    echo -e "${YELLOW}The disk has NOT been erased.${NC}"
    return 1
}

# --- Holding the Ubuntu image in memory ---------------------------------------
# The cloud image is written over the very disk that holds the image file, so
# every block of the file must be read before the write reaches where it
# lies. Until 2.3.3 the write relied on the file staying in the page cache:
# on a host whose memory could not hold it (the 593 MB 24.04 image on a
# 512 MB VPS), or on the loop-device path that never read it beforehand, the
# write read back blocks it had already replaced and left a broken disk. The
# image is now copied into a tmpfs first (swap off, since swap may live on
# that disk), and the install stops before anything is erased when the
# memory is not there.
IMAGE_HEADROOM_MB=128   # kept free beside the image: qemu-img, kernel, shell

mem_available_mb() {
    awk '/^MemAvailable:/ {a = $2} /^MemFree:/ {f = $2} /^Cached:/ {c = $2}
         END {print int((a ? a : f + c) / 1024)}' "${OSNOVA_MEMINFO:-/proc/meminfo}"
}

image_fits_in_memory() {   # SIZE_MB
    [ "$(mem_available_mb)" -ge $(( $1 + IMAGE_HEADROOM_MB )) ]
}

# Data in the file, in MB rounded up (holes in a sparse file not counted).
image_data_mb() {   # FILE
    du -B1M "$1" 2>/dev/null | awk '{print $1}'
}

# Content-Length of a URL in MB rounded up; nothing when the server does not
# say (the check after the download still applies).
remote_size_mb() {   # URL
    wget --spider -S --tries=2 --timeout=20 "$1" 2>&1 \
        | awk 'tolower($1) == "content-length:" {n = $2} END {if (n > 0) print int((n + 1048575) / 1048576)}'
}

swap_in_use() {
    [ "$(grep -c . "${OSNOVA_SWAPS:-/proc/swaps}" 2>/dev/null)" -gt 1 ]
}

# Copy the image into a tmpfs at DIR, compressing a raw image to qcow2 on the
# way, and set STAGED_IMAGE. Returns 2 when the memory is not there, 1 on any
# other failure; the disk is untouched either way.
STAGED_IMAGE="" SWAP_TURNED_OFF=0
stage_image_in_memory() {   # SRC FMT DIR NEED_MB
    local src="$1" fmt="$2" dir="$3" need="$4"
    image_fits_in_memory "$need" || return 2
    if swap_in_use; then
        swapoff -a || return 2
        SWAP_TURNED_OFF=1
        image_fits_in_memory "$need" || return 2
    fi
    mkdir -p "$dir" || return 1
    mount -t tmpfs -o "size=$((need + 64))m,mode=0700" osnova-image "$dir" || return 1
    if [ "$fmt" = "qcow2" ]; then
        cp "$src" "$dir/image.qcow2" || return 1
    else
        qemu-img convert -c -f raw -O qcow2 "$src" "$dir/image.qcow2" || return 1
    fi
    STAGED_IMAGE="$dir/image.qcow2"
}

# --- GRUB files changed for the Debian installer entry -----------------------
# Saved before the change and put back on Ctrl+C or a failure, so the host
# boots exactly as before. Until 2.3.3 an abort removed only the menu entry:
# GRUB_DEFAULT=saved and the other settings stayed, and the host's own
# /etc/grub.d/40_custom was already overwritten.
GRUB_FILES=(/etc/default/grub /etc/grub.d/40_custom /boot/grub/grubenv /boot/grub2/grubenv)

backup_grub_files() {   # DIR
    local f dst
    mkdir -p "$1" || return 1
    for f in "${GRUB_FILES[@]}"; do
        dst="$1/${f//\//_}"
        rm -f "$dst" "$dst.absent"
        if [ -e "${OSNOVA_ROOT:-}$f" ]; then
            cp -p "${OSNOVA_ROOT:-}$f" "$dst" || return 1
        else
            : > "$dst.absent" || return 1
        fi
    done
}

restore_grub_files() {   # DIR
    local f src rc=0
    for f in "${GRUB_FILES[@]}"; do
        src="$1/${f//\//_}"
        if [ -e "$src" ]; then
            cp -p "$src" "${OSNOVA_ROOT:-}$f" || rc=1
        elif [ -e "$src.absent" ]; then
            rm -f "${OSNOVA_ROOT:-}$f" || rc=1
        fi
    done
    return "$rc"
}

# --- One OsNova at a time -----------------------------------------------------
# Two runs would change the same GRUB files and disk. The kernel drops the
# lock when the process ends, however it ends.
take_lock() {
    local f="${OSNOVA_LOCK:-/run/osnova.lock}"
    command -v flock >/dev/null 2>&1 || return 0
    { exec 9>"$f"; } 2>/dev/null || return 0
    flock -n 9
}

# --- NBD ----------------------------------------------------------------------
# A network block device nobody uses. Until 2.3.4 OsNova took /dev/nbd0 and
# disconnected whatever was there, also when it was merely cancelled.
free_nbd_device() {
    local d n sys="${OSNOVA_SYS_BLOCK:-/sys/block}"
    for d in "$sys"/nbd*; do
        n="${d##*/}"
        [ -e "$d/pid" ] && continue
        [ "$(cat "$d/size" 2>/dev/null)" = 0 ] || continue
        _is_blk "/dev/$n" && { echo "/dev/$n"; return 0; }
    done
    return 1
}

# Disconnect, and wait until qemu-nbd has written its last changes to the
# image file and is gone: the file is copied right afterwards.
release_nbd() {   # DEVICE IMAGE
    local i
    qemu-nbd --disconnect "$1" >/dev/null 2>&1 || return 1
    for ((i = 0; i < 60; i++)); do
        pgrep -f "qemu-nbd.*$2" >/dev/null 2>&1 || return 0
        sleep 0.5
    done
    return 1
}

# ==============================================================================
# FULL-SCREEN INTERFACE
# Pure Bash and ANSI colours, the look of GateNova's installer. It is only a
# layer in front: the work prints what it always printed, into a log, and the
# screen shows the steps. Without a terminal, with --force or --plain, or on a
# screen that is too small, OsNova is the text program it was.
# ==============================================================================
UI=0                  # 1 while the interface is on
UI_ROWS=24 UI_COLS=80
UI_DIR="" UI_STTY="" UI_PAINTER=""
UI_BODY=()            # the lines of the window being built
UI_SHOWN=()           # the rows on the screen: only changed ones are sent
UI_KEYS_ONLY=0        # 1 while the disk is overwritten: no program is started

# Styles are single control characters inside the text, so a line is as wide as
# it is long without them.
S0=$'\002'   # text
SK=$'\003'   # quiet: what is not due yet
SH=$'\016'   # names and small headings
SR=$'\004'   # what will be lost, or must not be missed
SG=$'\005'   # accent
SI=$'\006'   # the field and the chosen line
SO=$'\020'   # done
SL=$'\017'   # a bar: lines beginning with it are drawn with # and . as strokes
UI_STYLES="$S0$SK$SH$SR$SG$SI$SO$SL"
UE_PAGE="" UE_BAND="" UE_EDGE="" UE_BODY="" UE_KEY="" UE_HEAD="" UE_TITLE="" UE_ACCENT="" UE_OK="" UE_RED="" UE_PICK=""
UE_TILE="" UE_RIM="" UE_WALL="" UE_LIT="" UE_SHADE="" UE_DARK="" UE_TOP="" UE_FOOT=""   # the window's edges, where there are 256 colours
UE_DEEP=""   # asks the terminal for a deeper blue
UE_BAR="▄"   # what bars are made of

# The colours of GateNova's installer: a grey window, set a little lower than
# the lighter ring around it, on plain blue; bright blue for what is yours to
# use and what goes on, green for what is done, and red for what is lost or
# must not be missed. Without 256 colours, the 16 every terminal has. With
# them, page and ring are coloured twice: from the 256, and then exactly, in
# the notation (48:2::R:G:B) that terminals without exact colours pass over.
ui_colours() {
    local page=$'\e[0;48;5;25' win=$'\e[0;48;5;252' tile=$'\e[0;48;5;253'
    local blue=$'m\e[48:2::0:71:162m' light=$'m\e[48:2::223:223:223m'
    UE_TILE="" UE_DEEP="" UE_BAR="▄"
    case "${TERM:-}" in
        *256color*)
            UE_PAGE="$page;38;5;231$blue" UE_EDGE="$win;38;5;249m"
            UE_BODY="$win;38;5;235m" UE_KEY="$win;38;5;239m" UE_HEAD="$win;1;38;5;235m"
            UE_ACCENT="$win;38;5;27m" UE_OK="$win;1;38;5;28m" UE_RED="$win;1;38;5;160m"
            # A little darker than the accent, for white text to stand out on
            UE_PICK=$'\e[0;1;38;5;231;48;5;26m\e[48:2::0:79:200m' UE_BAND=$'\e[0;1;38;5;231;48;5;27m'
            UE_TILE="$tile;38;5;235$light" UE_TITLE="$tile;1;38;5;27$light" UE_RIM="$tile;38;5;231$light" UE_WALL="$tile;38;5;243$light" UE_DARK="$tile;38;5;235$light"
            UE_LIT="$win;38;5;231m" UE_SHADE="$win;38;5;243m"
            UE_TOP="$page;38;5;231$blue" UE_FOOT="$page;38;5;235$blue"
            UE_BAR="▃"   # not in the font of a provider's console
            # For terminals where only the 256 can be changed, not exceeded
            UE_DEEP=$'\e]4;25;rgb:00/47/a2\a' ;;
        *)
            UE_PAGE=$'\e[0;37;44m' UE_EDGE=$'\e[0;90;47m'
            UE_BODY=$'\e[0;30;47m' UE_KEY=$'\e[0;30;47m' UE_HEAD=$'\e[0;1;30;47m' UE_TITLE=$'\e[0;1;30;47m' UE_ACCENT=$'\e[0;34;47m' UE_OK=$'\e[0;32;47m' UE_RED=$'\e[0;31;47m'
            UE_PICK=$'\e[0;97;44m' UE_BAND=$'\e[0;30;47m' ;;
    esac
}

ui_rep() {   # CHARACTER COUNT -> REPLY
    printf -v REPLY '%*s' "$2" ''
    REPLY="${REPLY// /$1}"
}

ui_fit() {   # TEXT WIDTH -> REPLY, padded or cut to exactly WIDTH columns
    # shellcheck disable=SC2178  # the brackets are a pattern, not an index
    local t="${1//[$UI_STYLES]/}"
    if [ "${#t}" -gt "$2" ]; then
        REPLY="${t:0:$2 - 1}~"
    else
        printf -v REPLY '%s%*s' "$1" $(($2 - ${#t})) ''
    fi
}

ui_paint() {   # TEXT -> REPLY with the colours of a line in the window
    REPLY="$1"
    REPLY="${REPLY//$S0/"$UE_BODY"}"
    REPLY="${REPLY//$SK/"$UE_KEY"}"
    REPLY="${REPLY//$SH/"$UE_HEAD"}"
    REPLY="${REPLY//$SR/"$UE_RED"}"
    REPLY="${REPLY//$SG/"$UE_ACCENT"}"
    REPLY="${REPLY//$SI/"$UE_PICK"}"
    REPLY="${REPLY//$SO/"$UE_OK"}"
    REPLY="${REPLY//$SL/"$UE_EDGE"}"
}

ui_width() { REPLY=$((UI_COLS - 6 < 64 ? UI_COLS - 6 : 64)); }

# --- Lines of the window ---
ui_new()  { UI_BODY=(); }
ui_line() { UI_BODY+=("$1"); }
ui_rule() { UI_BODY+=(""); }
ui_text() {   # TEXT [STYLE]: wrapped to the window
    local word line="" plain w
    ui_width; w=$((REPLY - 2))
    for word in $1; do
        plain="${line//[$UI_STYLES]/}${word//[$UI_STYLES]/}"
        if [ -n "$line" ] && [ $((${#plain} + 1)) -gt "$w" ]; then
            UI_BODY+=("${2:-}$line"); line="$word"
        else
            line="${line:+$line }$word"
        fi
    done
    [ -z "$line" ] || UI_BODY+=("${2:-}$line")
}
ui_kv() {   # KEY VALUE [STYLE]: a value too long for the line goes on below
    local v="$2" w k
    ui_width; w=$((REPLY - 13))
    printf -v k '%-10s' "$1"
    while [ "${#v}" -gt "$w" ]; do
        UI_BODY+=("$SH$k ${3:-$S0}${v:0:w}"); v="${v:w}"; k="          "
    done
    UI_BODY+=("$SH$k ${3:-$S0}$v")
}
ui_bar() {   # PERCENT TEXT
    local w f a b
    ui_width; w=$((REPLY - 17)); f=$(($1 * w / 100))
    ui_rep '#' "$f"; a="$REPLY"; ui_rep '.' $((w - f)); b="$REPLY"
    printf -v REPLY '%s%s%s%s  %3d%%  %s' "$SG$a" "$SL" "$b" "$SK" "$1" "$2"
    UI_BODY+=("$SL$REPLY")   # drawn as blocks by ui_draw
}

# --- The screen ---
ui_size() {   # sets UI_ROWS and UI_COLS
    local r c
    read -r r c < <(stty size <&5 2>/dev/null)
    [ "${r:-0}" -gt 0 ] || r=24
    [ "${c:-0}" -gt 0 ] || c=80
    if [ "$r" != "$UI_ROWS" ] || [ "$c" != "$UI_COLS" ]; then
        UI_ROWS=$r UI_COLS=$c UI_SHOWN=()
        return 0
    fi
    return 1
}

UI_CUT=0   # 1 when the screen drawn last had no room for all of its lines
ui_room() { if [ -n "$UE_TILE" ]; then REPLY=$((UI_ROWS - 6)); else REPLY=$((UI_ROWS - 5)); fi; }
ui_fits() {   # LINES: do they fit below those in UI_BODY? Blank lines give way.
    local l n="$1"
    for l in "${UI_BODY[@]}"; do [ -z "$l" ] || n=$((n + 1)); done
    ui_room; [ "$n" -le "$REPLY" ]
}

ui_draw() {   # PART TITLE FOOTER: header, window with UI_BODY, footer
    local part="$1" title="$2" footer="$3" w left right top room i r n l out="" pad edge all in gap=" " ground="" high=0 last
    local -a b=() rows=()
    ui_width; w=$REPLY; n=$((UI_COLS - w))
    if [ -n "$UE_TILE" ]; then
        if [ "$n" -ge 12 ]; then ground=" "; elif [ "$n" -lt 8 ]; then gap=""; fi
        all=$((w + 6 + 2 * (${#gap} + ${#ground})))
    else
        all=$((w + 4))
    fi
    ui_room; room=$REPLY UI_CUT=0
    b=("" "${UI_BODY[@]}" "")
    n=$((${#b[@]} - room))
    if [ "$n" -gt 0 ]; then   # a low screen: fewer blank lines, the upper ones first, then the end of it
        b=(); for l in "" "${UI_BODY[@]}" ""; do if [ -z "$l" ] && [ "$n" -gt 0 ]; then n=$((n - 1)); else b+=("$l"); fi; done
        [ "$n" -le 0 ] || { b=("${b[@]:n}"); UI_CUT=1; }
    fi
    n=$((${#b[@]} + 2))   # rows of the window
    if [ -n "$UE_TILE" ]; then
        # The title has a row of tiles above and below it where there is room.
        n=$((n + 2)); [ "$n" -gt $((UI_ROWS - 4)) ] || { high=1; n=$((n + 2)); }
    fi
    left=$(((UI_COLS - all) / 2)); right=$((UI_COLS - left - all)) in=$((w + 2 * ${#gap}))
    top=$((1 + (UI_ROWS - 1 - n) / 2)); [ "$top" -ge 1 ] || top=1

    n=$((UI_COLS - ${#VERSION} - ${#part} - 14))
    if [ "$n" -lt 1 ]; then part=""; n=$((UI_COLS - ${#VERSION} - 14)); fi
    printf -v 'rows[0]' '%s  ◆ OsNova  %s%*s%s  ' "$UE_BAND" "$VERSION" "$n" '' "$part"
    [ "${#footer}" -le $((UI_COLS - 4)) ] || footer="${footer##*    }"
    ui_fit "  $footer" "$UI_COLS"; rows[UI_ROWS - 1]="$UE_PAGE$REPLY"

    [ "${#title}" -le $((w - 3)) ] || title="${title:0:w - 4}~"
    printf -v pad '%s%*s' "$UE_PAGE" "$left" ''
    printf -v edge '%s%*s' "$UE_PAGE" "$right" ''
    r=$top
    if [ -n "$UE_TILE" ]; then
        # The text lies a little lower than what is around it: a ring of tiles,
        # like around a pool, and a strip outside. Every edge is lit from the
        # upper left.
        if [ "$left" -gt 0 ]; then
            printf -v pad '%s%*s%s▕' "$UE_PAGE" $((left - 1)) '' "$UE_TOP"
            printf -v edge '%s▏%s%*s' "$UE_FOOT" "$UE_PAGE" $((right - 1)) ''
        fi
        ui_rep '▔' "$all"; rows[r]="$pad$UE_RIM$REPLY$edge"
        ui_rep '▁' "$all"; last="$pad$UE_DARK$REPLY$edge"
        pad="$pad$UE_RIM$ground▕" edge="$UE_WALL▏$ground$edge" n=$((in + 4))
        if [ "$high" = 1 ]; then
            ui_rep '▔' "$n"; rows[r + 1]="$pad$UE_RIM$REPLY$edge"
            ui_fit "" "$n"; rows[r + 3]="$pad$UE_TILE$REPLY$edge"
        fi
        ui_fit "  $gap $title" "$n"   # above the text
        r=$((r + 1 + high)); rows[r]="$pad$UE_TITLE$REPLY$edge"; r=$((r + high))
        ui_rep '▁' "$n"; room="$pad$UE_WALL$REPLY$edge"
        pad="$pad$UE_TILE $UE_WALL▕" edge="$UE_RIM▏$UE_TILE $edge"
    else
        ui_rep '─' $((w - ${#title} - 1)); rows[r]="$pad$UE_EDGE┌─ $UE_TITLE$title $UE_EDGE$REPLY┐$edge"
        pad="$pad$UE_EDGE│" edge="$UE_EDGE│$edge"
    fi
    for i in "${!b[@]}"; do
        l="${b[i]}"
        case "$l" in
            "$SI"*) ui_fit "$l" "$w" ;;
            *)      ui_fit " $l" "$w" ;;
        esac
        REPLY="$S0$gap$REPLY$S0$gap"
        case "$l" in "$SL"*) REPLY="${REPLY//#/$UE_BAR}"; REPLY="${REPLY//./$UE_BAR}" ;; esac
        ui_paint "$REPLY"
        if [ -n "$UE_TILE" ] && [ -z "$l" ]; then   # the window's upper and lower edge
            if [ "$i" -eq 0 ]; then ui_rep '▔' "$in"; REPLY="$UE_SHADE$REPLY"; fi
            if [ "$i" -eq $((${#b[@]} - 1)) ]; then ui_rep '▁' "$in"; REPLY="$UE_LIT$REPLY"; fi
        fi
        r=$((r + 1)); rows[r]="$pad$REPLY$edge"
    done
    if [ -n "$UE_TILE" ]; then
        rows[r + 1]="$room" rows[r + 2]="$last"
    else
        ui_rep '─' $((w + 2)); rows[r + 1]="${pad%│}└$REPLY┘${edge#*│}"
    fi

    [ "${#UI_SHOWN[@]}" -gt 0 ] || out="$UE_DEEP"$'\e[0m\e[2J\e[?25l'
    printf -v l '%s%*s' "$UE_PAGE" "$UI_COLS" ''
    for ((i = 0; i < UI_ROWS; i++)); do
        r="${rows[i]:-$l}"
        [ "$r" != "${UI_SHOWN[i]:-}" ] || continue
        UI_SHOWN[i]="$r"
        out+=$'\e['"$((i + 1));1H$r"
    done
    [ -z "$out" ] || printf '%s\e[0m' "$out" >&3 2>/dev/null || true
}

# --- Keys ---
ui_key() {   # -> REPLY: up, down, enter, esc, back, resize, or the character
    local k a rc
    while :; do
        IFS= read -rsn1 -t 1 -u 5 k && break
        rc=$?
        if [ "$rc" -gt 128 ]; then   # nothing typed for a second
            if ui_size; then REPLY=resize; return 0; fi
            continue
        fi
        exit 1   # the terminal is gone
    done
    case "$k" in
        '')            REPLY=enter ;;
        $'\177'|$'\b') REPLY=back ;;
        $'\e')
            REPLY=esc
            IFS= read -rsn1 -t 0.1 -u 5 a || return 0
            case "$a" in '['|O) ;; *) return 0 ;; esac
            while IFS= read -rsn1 -t 0.1 -u 5 a; do
                case "$a" in A) REPLY=up; return 0 ;; B) REPLY=down; return 0 ;; [0-9\;]) ;; *) break ;; esac
            done
            REPLY=other ;;
        *) REPLY="$k" ;;
    esac
}
ui_flush_keys() { local k; while IFS= read -rsn1 -t 0.01 -u 5 k; do :; done; }

# --- Dialogs ---
# ui_menu PART TITLE FOOTER START: the lines in UI_BODY, then MENU_KEYS and
# MENU_VALUES ("---" is a rule). REPLY is the number chosen; Esc returns 1.
MENU_KEYS=() MENU_VALUES=()
ui_menu() {
    local sel="$4" i n w num kw=9
    local -a head=("${UI_BODY[@]}")
    for i in "${MENU_KEYS[@]}"; do [ "${#i}" -le "$kw" ] || kw=${#i}; done
    ui_flush_keys
    while :; do
        UI_BODY=("${head[@]}"); ui_width; w=$REPLY; num=0
        for i in "${!MENU_KEYS[@]}"; do
            if [ "${MENU_KEYS[i]}" = "---" ]; then ui_rule; continue; fi
            num=$((num + 1))
            printf -v n ' %d %-*s  ' "$num" "$kw" "${MENU_KEYS[i]}"
            if [ "$i" = "$sel" ]; then
                ui_fit "$n${MENU_VALUES[i]}" "$w"; UI_BODY+=("$SI$REPLY")
            else
                printf -v n '%d %s%-*s%s  ' "$num" "$SG" "$kw" "${MENU_KEYS[i]}" "$S0"
                UI_BODY+=("$n${MENU_VALUES[i]}")
            fi
        done
        ui_draw "$1" "$2" "$3"
        ui_key
        case "$REPLY" in
            up|k)   i=$sel; while :; do i=$(((i - 1 + ${#MENU_KEYS[@]}) % ${#MENU_KEYS[@]})); [ "${MENU_KEYS[i]}" = "---" ] || break; done; sel=$i ;;
            down|j) i=$sel; while :; do i=$(((i + 1) % ${#MENU_KEYS[@]})); [ "${MENU_KEYS[i]}" = "---" ] || break; done; sel=$i ;;
            enter)  REPLY=$sel; return 0 ;;
            esc)    return 1 ;;
            [1-9])
                num=0
                for i in "${!MENU_KEYS[@]}"; do
                    [ "${MENU_KEYS[i]}" != "---" ] || continue
                    num=$((num + 1)); [ "$num" != "$REPLY" ] || { REPLY=$i; return 0; }
                done ;;
        esac
    done
}

# ui_input PART TITLE FOOTER LABEL TEXT [hidden]: a field under the lines in
# UI_BODY. REPLY is what was typed; Esc returns 1.
ui_input() {
    local label="$4" text="$5" hidden="${6:-}" shown w
    [ "${#UI_BODY[@]}" -eq 0 ] || ui_rule   # room above the field
    local -a head=("${UI_BODY[@]}")
    ui_flush_keys
    while :; do
        UI_BODY=("${head[@]}"); ui_width; w=$((REPLY - ${#label} - 5))
        shown="$text"
        if [ -n "$hidden" ]; then ui_rep '*' "${#text}"; shown="$REPLY"; fi
        [ "${#shown}" -lt "$w" ] || shown="${shown: -$((w - 1))}"
        ui_fit "$shown""_" "$w"; UI_BODY+=("$label $SI $REPLY$S0")
        ui_draw "$1" "$2" "$3"
        ui_key
        case "$REPLY" in
            enter) REPLY="$text"; return 0 ;;
            esc)   return 1 ;;
            back)  text="${text%?}" ;;
            up|down|other|resize) ;;
            [[:print:]]) text+="$REPLY" ;;
        esac
    done
}

ui_message() {   # PART TITLE: shows UI_BODY until Enter
    ui_flush_keys
    while :; do
        ui_draw "$1" "$2" "Enter: change the settings"
        ui_key
        case "$REPLY" in enter|esc) return 0 ;; esac
    done
}

# --- Progress ---
# A second process draws while the work runs. It reads the number of the
# current step from a file and percentages from the log.
UI_STEPS=()    # "text", or "%text" for a step whose output has a percentage
UI_WEIGHTS=()
UI_LATER=()    # steps that come after this part
UI_HEAD="" UI_LATER_HEAD="" UI_PART="" UI_TITLE="" UI_FOOT=""

ui_clean() {   # LINE -> REPLY: the printable text of a line of output
    local s="${1%$'\r'}"
    s="${s##*$'\r'}"
    while [[ "$s" == *$'\e['*m* ]]; do
        local a="${s%%$'\e['*}" z="${s#*$'\e['}"
        s="$a${z#*m}"
    done
    s="${s//[^ -~]/}"
    s="${s#"${s%%[! ]*}"}"
    REPLY="$s"
}

ui_progress_body() {   # CURRENT PERCENT TICK SECONDS DETAIL
    local i total=0 sum=0 spin='/-\|' t
    ui_new
    [ -z "$UI_HEAD" ] || ui_line "$SH$UI_HEAD"
    for i in "${!UI_STEPS[@]}"; do
        total=$((total + UI_WEIGHTS[i]))
        if [ "$i" -lt "$1" ]; then
            sum=$((sum + UI_WEIGHTS[i])); ui_line "${SO}[  OK  ]$S0 ${UI_STEPS[i]#%}"
        elif [ "$i" -eq "$1" ]; then
            sum=$((sum + UI_WEIGHTS[i] * $2 / 100)); ui_line "${SG}[  ${spin:$3 % 4:1}   ]$S0 ${UI_STEPS[i]#%}"
        else
            ui_line "${SK}[      ] ${UI_STEPS[i]#%}"
        fi
    done
    ui_line ""
    printf -v t '%02d:%02d' $(($4 / 60)) $(($4 % 60))
    ui_bar $((sum * 100 / total)) "$t"
    ui_rule
    ui_line "$SG${5:-}"
    if [ "${#UI_LATER[@]}" -gt 0 ]; then
        ui_rule
        [ -z "$UI_LATER_HEAD" ] || ui_line "$SH$UI_LATER_HEAD"
        for t in "${UI_LATER[@]}"; do ui_line "${SK}[      ] $t"; done
    fi
}

ui_painter() {
    local cur=0 want pct=0 tick=0 start=$SECONDS line="" detail=""
    set +e
    exec 7<"$UI_DIR/log"
    while IFS= read -r -u 7 line; do :; done   # from here on only
    while :; do
        read -r want < "$UI_DIR/step"
        kill -0 $$ 2>/dev/null || exit 0       # OsNova itself was killed
        [ "$want" != stop ] || cur=${#UI_STEPS[@]}
        if [ "$want" != stop ] && [ "$want" != "$cur" ]; then cur=$want; pct=0; detail=""; fi
        while line=""; IFS= read -r -u 7 line || [ -n "$line" ]; do
            if [[ "${UI_STEPS[cur]:-}" == %* ]] && [[ "$line" =~ ([0-9]{1,3})(\.[0-9]+)?(/100)?%[^%]*$ ]]; then
                pct=$((10#${BASH_REMATCH[1]})); [ "$pct" -le 100 ] || pct=100
                # wget: "... 41% 18.2M 21s"
                if [[ "$line" =~ %\ *([0-9.]+)([KM])\ +([0-9hms]+)$ ]]; then
                    detail="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}B/s, ${BASH_REMATCH[3]} left"
                fi
                continue
            fi
            [[ ! "$line" =~ ^[\ .0-9K]*$ ]] || continue     # the start of such a line
            ui_clean "$line"; [ -z "$REPLY" ] || detail="$REPLY"
        done
        [ "$UI_KEYS_ONLY" = 1 ] || [ $((tick % 8)) != 7 ] || ui_size
        ui_progress_body "$cur" "$pct" "$tick" $((SECONDS - start)) "$detail"
        ui_draw "$UI_PART" "$UI_TITLE" "$UI_FOOT"
        [ "$want" != stop ] || exit 0
        tick=$((tick + 1))
        read -r -t 0.25 -u 6 line              # a pause that starts no program
    done
}

ui_progress() {   # starts drawing UI_STEPS
    [ "$UI" = 1 ] || return 0
    echo 0 > "$UI_DIR/step"
    ui_painter 9>&- &
    UI_PAINTER=$!
}
ui_step() {   # NUMBER, from 0
    [ "$UI" = 1 ] && [ -n "$UI_PAINTER" ] || return 0
    echo "$1" > "$UI_DIR/step"
    echo >&6
}
ui_progress_stop() {
    [ -n "$UI_PAINTER" ] || return 0
    echo stop > "$UI_DIR/step"; echo >&6
    wait "$UI_PAINTER" 2>/dev/null || true
    UI_PAINTER="" UI_SHOWN=()
}

# --- On and off ---
ui_possible() {
    [ "$FORCE_MODE" -eq 0 ] && [ "$PLAIN_MODE" -eq 0 ] && [ -t 0 ] && [ -t 1 ] || return 1
    [ "${BASH_VERSINFO[0]}" -ge 5 ] || return 1   # RHEL 8 and older: text
    case "${TERM:-dumb}" in dumb|unknown) return 1 ;; esac
    [ "$(stat -f -c %T /run 2>/dev/null)" = tmpfs ] || return 1   # the log must not be on the disk being replaced
    local r c
    read -r r c < <(stty size 2>/dev/null)
    [ "${r:-0}" -ge 20 ] && [ "${c:-0}" -ge 46 ]
}

ui_start() {
    UI_DIR="$(mktemp -d /run/osnova.XXXXXX)" || return 0
    if ! mkfifo "$UI_DIR/tick"; then rm -rf "$UI_DIR"; UI_DIR=""; return 0; fi
    : > "$UI_DIR/log"
    export LC_ALL=C
    # 3: the screen, 5: the keyboard, 6: wakes the painter. What the work
    # prints goes to the log, and nothing it starts can wait for a key.
    exec 3>&1 5<&0 6<>"$UI_DIR/tick" 0</dev/null >>"$UI_DIR/log" 2>&1
    UI_STTY="$(stty -g <&5)"
    stty -echo -icanon susp undef <&5 2>/dev/null || true
    UI=1 UI_SHOWN=()
    ui_colours
    ui_size || true
}

# Back to the ordinary terminal. When OsNova stops early, what it printed last
# is shown there: the error, or the last lines before an unexpected end.
ui_end() {
    local first
    [ "$UI" = 1 ] || return 0
    UI=0
    ui_progress_stop
    [ -z "$UE_DEEP" ] || printf '\e]104;25\a' >&3 2>/dev/null || true   # its own blue again
    printf '\e[0m\e[2J\e[H\e[?25h' >&3 2>/dev/null || true
    stty "$UI_STTY" <&5 2>/dev/null || true
    exec 1>&3 2>&1 0<&5
    first="$(grep -n -E 'Error:|Aborted' "$UI_DIR/log" | tail -n1 | cut -d: -f1)" || true
    if [ -n "$first" ]; then
        # The whole message: from the first of adjoining error lines on
        while [ "$first" -gt 1 ] && sed -n "$((first - 1))p" "$UI_DIR/log" | grep -q 'Error:'; do first=$((first - 1)); done
        tail -n +"$first" "$UI_DIR/log"
    else
        echo -e "${RED}Error: OsNova stopped unexpectedly. The last output was:${NC}"
        tail -n 12 "$UI_DIR/log" | sed 's/^/    /'
        echo -e "${YELLOW}The disk has NOT been erased.${NC}"
    fi
    if ! tail -n 3 "$UI_DIR/log" | grep -q 'Aborted' && (umask 077; cat "$UI_DIR/log" > "${OSNOVA_ROOT:-}/var/log/osnova.log") 2>/dev/null; then
        echo "The full output is in /var/log/osnova.log."
    fi
    rm -rf "$UI_DIR"
}

# --- Names of the chosen system ---
name_system() {
    if [ "$OS_TYPE" = "debian" ]; then
        case "$RELEASE" in
            "11") REL_NAME="bullseye" ;;
            "12") REL_NAME="bookworm" ;;
            *)    REL_NAME="trixie"   ;;
        esac
        DISPLAY_NAME="Debian ${RELEASE} (${REL_NAME})"
        DISPLAY_SHORT="Debian ${RELEASE}"
    else
        case "$RELEASE" in
            "22") REL_NAME="jammy";    FULL_VER="22.04" ;;
            "26") REL_NAME="resolute"; FULL_VER="26.04" ;;
            *)    REL_NAME="noble";    FULL_VER="24.04" ;;
        esac
        DISPLAY_NAME="Ubuntu ${FULL_VER} (${REL_NAME})"
        DISPLAY_SHORT="Ubuntu ${FULL_VER}"
        IMG_URL="https://cloud-images.ubuntu.com/releases/${REL_NAME}/release/ubuntu-${FULL_VER}-server-cloudimg-amd64.img"
    fi
}

# --- The screens ---
ui_password_line() {
    if [ "$PASSWORD_WAS_GENERATED" -eq 1 ]; then
        ui_kv Password "$ROOT_PASS" "$SG"
    else
        ui_kv Password "Already set" "$SG"
    fi
}
ui_password_reminder() {   # a password they chose themselves needs none
    [ "$PASSWORD_WAS_GENERATED" -eq 1 ] || return 0
    ui_rule
    ui_password_line
}

# The disks as "NAME SIZE MODEL" lines, without the kernel's virtual ones.
list_disks() {
    lsblk -dno NAME,SIZE,TYPE,MODEL 2>/dev/null \
        | awk '$3 == "disk" && $1 !~ /^(loop|ram|zram|nbd|fd|sr)/ {n = $1; s = $2; $1 = $2 = $3 = ""; sub(/^ +/, ""); print n, s, $0}'
}

# The name servers this system uses now, at most three; its own local
# resolver (127.0.0.53) is replaced by the servers behind it.
current_dns() {
    local r="${OSNOVA_ROOT:-}" f a list=""
    f="$r/etc/resolv.conf"
    if grep -qE '^nameserver +127\.' "$f" 2>/dev/null && [ -r "$r/run/systemd/resolve/resolv.conf" ]; then
        f="$r/run/systemd/resolve/resolv.conf"
    fi
    for a in $(awk '$1 == "nameserver" {print $2}' "$f" 2>/dev/null | head -n 3); do
        case "$a" in 127.*|::1) continue ;; esac
        if is_ipv4 "$a" || is_ipv6 "$a"; then list="${list:+$list }$a"; fi
    done
    echo "$list"
}

ui_pick_system() {
    local -a os=(debian debian debian ubuntu ubuntu ubuntu) rel=(13 12 11 26 24 22)
    local i sel=0
    for i in "${!os[@]}"; do [ "${os[i]}${rel[i]}" != "$OS_TYPE$RELEASE" ] || sel=$i; done
    MENU_KEYS=("Debian 13" "Debian 12" "Debian 11" "Ubuntu 26.04" "Ubuntu 24.04" "Ubuntu 22.04")
    MENU_VALUES=("trixie" "bookworm, LTS" "bullseye, no more updates" "resolute, LTS" "noble, LTS" "jammy, LTS")
    ui_new
    ui_menu "Settings" "System to install" "$UI_FOOT_MENU" "$sel" || return 0
    OS_TYPE="${os[REPLY]}" RELEASE="${rel[REPLY]}"
}

ui_pick_disk() {
    local n s m sel=0 i=0
    MENU_KEYS=() MENU_VALUES=()
    while read -r n s m; do
        [ "/dev/$n" != "$REAL_DISK" ] || sel=$i
        [ "/dev/$n" != "$ROOT_DISK" ] || m="${m:+$m, }holds this system"
        printf -v s '%6s' "$s"
        MENU_KEYS+=("$n"); MENU_VALUES+=("$s  $m"); i=$((i + 1))
    done < <(list_disks)
    [ "$i" -gt 0 ] || return 0
    ui_new
    ui_text "Everything on the disk you choose will be erased. The other disks are left alone."
    ui_rule
    ui_menu "Settings" "Disk to install on" "$UI_FOOT_MENU" "$sel" || return 0
    REAL_DISK="/dev/${MENU_KEYS[REPLY]}"
}

ui_pick_port() {
    local port="$SSH_PORT" bad=""
    while :; do
        ui_new
        ui_text "The new system accepts SSH logins on this port, 1 to 65535. The usual one is 22."
        [ -z "$bad" ] || ui_text "$bad" "$SR"
        ui_input "Settings" "SSH port" "$UI_FOOT_INPUT" "Port" "$port" || return 0
        port="$REPLY"
        if [[ "$port" =~ ^[0-9]{1,5}$ ]] && [ "$((10#$port))" -ge 1 ] && [ "$((10#$port))" -le 65535 ]; then
            SSH_PORT="$((10#$port))"; return 0
        fi
        bad="This is not a port number."
    done
}

ui_pick_dns() {
    local now d bad="" text="$DNS_SERVERS" ok
    now="$(current_dns)"
    MENU_KEYS=(Cloudflare Google) MENU_VALUES=("1.1.1.1 1.0.0.1" "8.8.8.8 8.8.4.4")
    if [ -n "$now" ] && [ "$now" != "${MENU_VALUES[0]}" ] && [ "$now" != "${MENU_VALUES[1]}" ]; then
        MENU_KEYS+=("As now"); MENU_VALUES+=("$now")
    fi
    MENU_KEYS+=(Other) MENU_VALUES+=("type your own, IPv4 or IPv6")
    local sel=$((${#MENU_KEYS[@]} - 1)) i
    for i in "${!MENU_VALUES[@]}"; do [ "${MENU_VALUES[i]}" != "$DNS_SERVERS" ] || sel=$i; done
    ui_new
    ui_menu "Settings" "DNS servers for the new system" "$UI_FOOT_MENU" "$sel" || return 0
    if [ "${MENU_KEYS[REPLY]}" != Other ]; then DNS_SERVERS="${MENU_VALUES[REPLY]}"; return 0; fi
    while :; do
        ui_new
        ui_text "One or more addresses, with spaces between them."
        [ -z "$bad" ] || ui_text "$bad" "$SR"
        ui_input "Settings" "DNS servers for the new system" "$UI_FOOT_INPUT" "DNS" "$text" || return 0
        text="${REPLY//,/ }" ok=""
        bad="Type at least one address."
        for d in $text; do
            if is_ipv4 "$d" || is_ipv6 "$d"; then ok="${ok:+$ok }$d"; bad=""; else bad="$d is not an address."; break; fi
        done
        if [ -z "$bad" ]; then DNS_SERVERS="$ok"; return 0; fi
    done
}

ui_pick_password() {
    local first bad="" sel=1
    [ "$PASSWORD_WAS_GENERATED" -eq 0 ] || sel=0
    MENU_KEYS=(Random Custom) MENU_VALUES=("20 characters, shown before it starts" "type it twice")
    ui_new
    ui_menu "Settings" "Root password" "$UI_FOOT_MENU" "$sel" || return 0
    if [ "$REPLY" = 0 ]; then
        [ "$PASSWORD_WAS_GENERATED" -eq 1 ] || ROOT_PASS="$(generate_random_password)"
        PASSWORD_WAS_GENERATED=1
        return 0
    fi
    while :; do
        ui_new
        ui_text "Letters, digits and ! @ # % ^ * _ + = . -"
        [ -z "$bad" ] || ui_text "$bad" "$SR"
        ui_input "Settings" "Root password" "$UI_FOOT_INPUT" "Password" "" hidden || return 0
        first="$REPLY"
        if [ -z "$first" ]; then bad="The password cannot be empty."; continue; fi
        if ! is_valid_password "$first"; then bad="It has a character that is not in this list."; continue; fi
        ui_new
        ui_text "The same password again."
        ui_input "Settings" "Root password" "$UI_FOOT_INPUT" "Password" "" hidden || return 0
        if [ "$REPLY" = "$first" ]; then ROOT_PASS="$first" PASSWORD_WAS_GENERATED=0; return 0; fi
        bad="The two did not match."
    done
}

# Everything here has a value already; one screen, for those who ask for it.
ui_settings() {
    local sel=0 disk pass
    while :; do
        name_system
        disk="choose one"
        [ -z "$REAL_DISK" ] || disk="$REAL_DISK  $(lsblk -dno SIZE "$REAL_DISK" 2>/dev/null | xargs)"
        pass="already set"
        [ "$PASSWORD_WAS_GENERATED" -eq 0 ] || pass="random, shown on the next screen"
        ui_new
        MENU_KEYS=(System Disk "SSH port" DNS Password --- Done)
        MENU_VALUES=("$DISPLAY_NAME" "$disk" "$SSH_PORT" "$DNS_SERVERS" "$pass" "" "back, to look at it and confirm")
        ui_menu "Settings" "Change the settings" "Up/Down or number: choose    Enter: change" "$sel" || REPLY=6
        sel=$REPLY
        case "${MENU_KEYS[sel]}" in
            System)     ui_pick_system ;;
            Disk)       ui_pick_disk ;;
            "SSH port") ui_pick_port ;;
            DNS)        ui_pick_dns ;;
            Password)   ui_pick_password ;;
            Done)       if [ -n "$REAL_DISK" ]; then return 0; fi; ui_pick_disk ;;
        esac
        sel=6
    done
}

# The lines of the confirmation. LESS leaves out what can be read elsewhere:
# 1: the names of the disks that are kept, 2: the warnings, 3: the network
# settings. The system, the disk that is erased and a generated password stay.
ui_confirm_body() {   # LESS HINT
    local n s m p erased others=0
    ui_new
    ui_width; erased="All data will be erased"
    [ "$REPLY" -ge $((19 + ${#erased})) ] || erased="will be erased"
    ui_kv System "$DISPLAY_NAME"
    if [ "$1" -lt 3 ]; then
        ui_kv IPv4 "$V_IP/$V_PREFIX"
        [ -z "$V_IP6" ] || ui_kv IPv6 "$V_IP6/$V_PREFIX6"
        ui_kv "SSH port" "$SSH_PORT"
        ui_kv DNS "$DNS_SERVERS"
    fi
    ui_password_line
    ui_rule
    while read -r n s m; do
        printf -v p '%-10s %-6s' "$n" "$s"
        if [ "/dev/$n" = "$REAL_DISK" ]; then ui_line "$SR$p $erased"
        elif [ "$1" -lt 1 ]; then ui_line "$SK$p Will be kept"
        else others=$((others + 1)); fi
    done < <(list_disks)
    if [ "$others" -eq 1 ]; then ui_line "${SK}1 other disk      Will be kept"
    elif [ "$others" -gt 1 ]; then printf -v p '%-17s' "$others other disks"; ui_line "$SK$p Will be kept"; fi
    [ "$PASSWORD_WAS_GENERATED" -eq 0 ] || { ui_rule; ui_text "Save this password. You need it to log in."; }
    if [ "$1" -lt 2 ] && [ "${#NOTES[@]}" -gt 0 ]; then ui_rule; for p in "${NOTES[@]}"; do ui_text "$p"; done; fi
    ui_rule
    ui_text "${2:-Type ${SR}yes$S0 to install, or ${SR}set$S0 for settings.}"
}

# Warnings that do not fit on the confirmation, before it: one at a time, for
# the lowest of screens.
ui_notes() {
    local p
    for p in "${NOTES[@]}"; do
        ui_flush_keys
        while :; do
            ui_new; ui_text "$p"
            ui_draw "Confirm" "Please note" "Enter: go on    Ctrl+C: cancel"
            ui_key
            case "$REPLY" in enter) break ;; esac
        done
    done
}

# The one screen everybody sees: what will happen, and "yes" to start, as ever.
# "yes" counts only when the disk to be erased was on the screen.
ui_confirm() {   # 1: the settings are to be changed
    local hint="" less told=0
    while :; do
        for less in 0 1 2 3; do
            ui_confirm_body "$less" "$hint"
            if ui_fits 1; then break; fi
        done
        if [ "$less" -ge 2 ] && [ "$told" = 0 ] && [ "${#NOTES[@]}" -gt 0 ]; then told=1; ui_notes; continue; fi
        ui_input "Confirm" "Reinstall this server" "Enter: confirm    Ctrl+C: cancel" ">" "" || { hint=""; continue; }
        case "$REPLY" in
            yes)      [ "$UI_CUT" = 1 ] || return 0
                      hint="Not started: not everything was on the screen. Look again, then type ${SR}yes$S0." ;;
            set)      return 1 ;;
            n|no|q)   say_not_touched; exit 0 ;;
            *)        hint="Not started. Type ${SR}yes$S0 to install, or ${SR}set$S0 for settings." ;;
        esac
    done
}

ui_problems() {
    local p
    ui_new
    for p in "${PROBLEMS[@]}"; do ui_text "${p^}"; ui_line ""; done
    ui_message "Settings" "This does not work here"
}

ui_busy() {   # PART TITLE TEXT
    [ "$UI" = 1 ] || return 0
    ui_new; ui_text "$3"; ui_draw "$1" "$2" ""
}

ui_prepare() {   # the steps before the disk is touched
    [ "$UI" = 1 ] || return 0
    UI_PART="Part 1 of 2   Prepare" UI_TITLE="Preparing to install $DISPLAY_SHORT"
    UI_FOOT="No data has been erased yet    Ctrl+C: cancel"
    if [ "$OS_TYPE" = "debian" ]; then
        UI_HEAD="1. Prepare (no data is erased)"
        UI_STEPS=("%Download the Debian installer" "Add network, SSH and password" "Add the one-time boot entry")
        UI_WEIGHTS=(60 25 15)
        UI_LATER_HEAD="2. Install after restart (automatic, no SSH)"
        UI_LATER=("Erase $REAL_DISK, install $DISPLAY_SHORT" "Start the new system")
    else
        UI_HEAD="1. Prepare (no data is erased)"
        UI_STEPS=("%Download $DISPLAY_SHORT${IMG_MB:+ ($IMG_MB MB)}" "Verify the image (SHA256SUMS)" "Set up network, SSH and password" "Load the image into memory")
        UI_WEIGHTS=(70 5 15 10)
        UI_LATER_HEAD="2. Install"
        UI_LATER=("Write $DISPLAY_SHORT to $REAL_DISK" "Restart into the new system")
    fi
    WGET_STYLE="--progress=dot:mega"
    ui_progress
}

# The last screen before the point of no return. It stays on the display when
# the connection ends, so it must not look like a finished installation.
ui_ready() {   # SECONDS LEFT, or "now"
    local when="in $1 seconds"
    [ "$1" != 1 ] || when="in 1 second"
    [ "$1" != now ] || when="now"
    ui_new
    if [ "$OS_TYPE" = "debian" ]; then
        ui_line "${SR}Installation will begin after restart"
        ui_line ""
        ui_text "Your server will restart and install $DISPLAY_SHORT automatically. This may take several minutes."
        ui_line ""
        ui_text "SSH will be unavailable during installation. Do not restart or power off the server until it is done."
    else
        ui_line "${SR}Installation is about to begin"
        ui_line ""
        ui_text "$DISPLAY_SHORT will be written to $REAL_DISK. Your server will restart automatically when finished."
        ui_line ""
        ui_text "Installation will continue even if your SSH connection is lost. Do not restart or power off the server."
    fi
    ui_password_reminder
    ui_rule
    if [ "$OS_TYPE" = "debian" ]; then ui_line "Restarting $when..."; else ui_line "Writing to disk $when..."; fi
    if [ "$1" = now ]; then
        ui_draw "Part 1 of 2   Ready" "Ready to install $DISPLAY_SHORT" "Do not power off the server"
    else
        ui_draw "Part 1 of 2   Ready" "Ready to install $DISPLAY_SHORT" "No data has been erased yet    Ctrl+C: cancel"
    fi
}

# While the disk is written only Bash itself may draw: the programs of this
# system are on the disk that is being replaced.
ui_write_start() {
    [ "$UI" = 1 ] || return 0
    UI_KEYS_ONLY=1
    UI_PART="Part 2 of 2   Install" UI_TITLE="Installing $DISPLAY_SHORT" UI_FOOT="Installation continues even if SSH is lost    Do not power off the server"
    UI_HEAD="2. Install" UI_STEPS=("%Write $DISPLAY_SHORT to $REAL_DISK") UI_WEIGHTS=(100)
    UI_LATER_HEAD="" UI_LATER=("Restart into the new system")
    ui_progress
}
ui_write_done() {   # ok|failed
    [ "$UI" = 1 ] || return 0
    ui_progress_stop
    ui_new
    if [ "$1" = ok ]; then
        ui_line "${SO}[  OK  ]$S0 Write $DISPLAY_SHORT to $REAL_DISK"
        ui_line "${SG}[  /   ]$S0 Restart into the new system"
        ui_rule
        ui_line "Your SSH connection will close now."
        ui_password_reminder
        ui_draw "Part 2 of 2   Restart" "$DISPLAY_SHORT is written" ""
        read -r -t 2 -u 6 _ || true   # until it has reached the other end
    else
        ui_text "Writing $REAL_DISK failed. It no longer holds a complete system." "$SR"
        ui_line ""
        ui_text "Do not reboot: this session still runs from memory. Reinstall from the provider's panel or a rescue system."
        ui_draw "Part 2 of 2   Failed" "The disk could not be written" ""
    fi
    printf '\e[%d;1H\e[?25h' "$UI_ROWS" >&3
}

UI_FOOT_MENU="Up/Down or number: choose    Esc: back"
UI_FOOT_INPUT="Enter: confirm    Esc: back"

# Allow tests to load only the helpers above.
# shellcheck disable=SC2317  # exit is reached when the script is executed
if [ "${OSNOVA_LIB_ONLY:-0}" = "1" ]; then return 0 2>/dev/null || exit 0; fi

# --- Help ---
show_help() {
    echo -e "${CYAN}OsNova v${VERSION} - System Deployment & Reinstallation Engine${NC}"
    echo ""
    echo -e "${BOLD}Usage:${NC}"
    echo -e "  bash reinstall.sh [options]"
    echo ""
    echo -e "${BOLD}Options:${NC}"
    echo -e "  ${YELLOW}-d [11|12|13]${NC}           Install Debian (default: 13)"
    echo -e "  ${YELLOW}-u [22|24|26]${NC}           Install Ubuntu (default: 24)"
    echo -e "  ${YELLOW}-p PASSWORD${NC}             Set root password (optional)"
    echo -e "  ${YELLOW}-port PORT, --port PORT${NC} Set SSH port (default: 22)"
    echo -e "  ${YELLOW}--dns \"IP1 IP2\"${NC}         Set DNS servers (default: ${DEFAULT_DNS})"
    echo -e "  ${YELLOW}--disk /dev/XXX${NC}         Target disk (default: the disk holding /)"
    echo -e "  ${YELLOW}-f, --force${NC}             Ask nothing: no interface, no confirmation"
    echo -e "  ${YELLOW}--plain${NC}                 Plain text instead of the full-screen interface"
    echo -e "  ${YELLOW}-v, --version${NC}           Show version info"
    echo -e "  ${YELLOW}-h, --help${NC}              Show this help"
    echo ""
    echo -e "${BOLD}Notes:${NC}"
    echo -e "  • If ${YELLOW}-p${NC} is not provided, a random root password will be generated."
    echo -e "  • The generated password will be shown before reboot."
    echo -e "  • Password may only contain: A-Z a-z 0-9 !@#%^*_+=.-"
    echo ""
    echo -e "${BOLD}Examples:${NC}"
    echo -e "  bash reinstall.sh"
    echo -e "  bash reinstall.sh -d 13"
    echo -e "  bash reinstall.sh -u"
    echo -e "  bash reinstall.sh -u 22"
    echo -e "  bash reinstall.sh -u 24 -p mypass --port 2222"
    echo -e "  bash reinstall.sh -u 24 -p mypass --port 2222 --force"
}

show_version() {
    echo -e "${CYAN}OsNova v${VERSION}${NC}"
    echo -e "GitHub: https://github.com/harryheros/osnova"
    echo -e "Copyright (C) 2026 Harry"
    echo -e "License: GPL-3.0"
}

# ==============================================================================
# ENVIRONMENT PRE-CHECKS
# ==============================================================================
check_env() {
    # 1. Root privilege check
    if [ "$(id -u)" -ne 0 ]; then
        echo -e "${RED}Error: This script must be run as root.${NC}"
        echo -e "${YELLOW}Hint: Use 'sudo bash reinstall.sh' or run as root user.${NC}"
        exit 1
    fi

    # 2. Architecture check (all images are amd64)
    local arch
    arch="$(uname -m)"
    if [ "$arch" != "x86_64" ]; then
        echo -e "${RED}Error: Unsupported architecture '${arch}'.${NC}"
        echo -e "${YELLOW}OsNova only supports x86_64 (amd64) systems.${NC}"
        exit 1
    fi

    # 3. Containers (OpenVZ/LXC/Docker) share the host kernel and cannot
    #    replace their own kernel or disk — fail early with a clear reason.
    local ctype
    if ctype=$(detect_container); then
        echo -e "${RED}Error: This system runs in a container (${ctype}).${NC}"
        echo -e "${YELLOW}OsNova needs a full virtual machine (KVM, Xen, VMware, Hyper-V) or bare metal.${NC}"
        echo -e "${YELLOW}OpenVZ/LXC VPS cannot be reinstalled from inside; use the provider's panel.${NC}"
        exit 1
    fi
}

# --- Password validation (safe characters only) ---
validate_password() {
    local pass="$1"
    if [ -z "$pass" ]; then
        echo -e "${RED}Error: Password cannot be empty.${NC}"; exit 1
    fi
    # Allow: A-Z a-z 0-9 and a safe set of symbols
    # Reject anything that could break shell/heredoc/preseed: $ ` " ' \ spaces newlines ( ) { } | & ; < > ~
    if ! is_valid_password "$pass"; then
        echo -e "${RED}Error: Password contains unsupported characters.${NC}"
        echo -e "${YELLOW}Allowed characters: A-Z a-z 0-9 ! @ # % ^ * _ + = . -${NC}"
        echo -e "${YELLOW}Characters NOT allowed: \$ \` \" ' \\ spaces ( ) { } | & ; < > ~${NC}"
        exit 1
    fi
}

# --- Argument Parsing ---
DEBIAN_SET=0
UBUNTU_SET=0

while [[ "$#" -gt 0 ]]; do
    case $1 in
        -d)
            if [ "$UBUNTU_SET" -eq 1 ]; then
                echo -e "${RED}Error: Cannot use -d and -u together.${NC}"; exit 1
            fi
            DEBIAN_SET=1; OS_TYPE="debian"
            if [[ "$2" =~ ^(11|12|13)$ ]]; then RELEASE="$2"; shift 2
            elif [[ -z "$2" || "$2" == -* ]]; then RELEASE="13"; shift 1
            else
                echo -e "${RED}Error: Unsupported Debian version '$2'. (Available: 11, 12, 13)${NC}"; exit 1
            fi
            ;;
        -u)
            if [ "$DEBIAN_SET" -eq 1 ]; then
                echo -e "${RED}Error: Cannot use -d and -u together.${NC}"; exit 1
            fi
            UBUNTU_SET=1; OS_TYPE="ubuntu"
            if [[ "$2" =~ ^(22|24|26)$ ]]; then RELEASE="$2"; shift 2
            elif [[ -z "$2" || "$2" == -* ]]; then RELEASE="24"; shift 1
            else
                echo -e "${RED}Error: Unsupported Ubuntu version '$2'. (Available: 22, 24, 26)${NC}"; exit 1
            fi
            ;;
        -p)
            if [ -z "$2" ]; then
                echo -e "${RED}Error: Password cannot be empty.${NC}"; exit 1
            fi
            ROOT_PASS="$2"; shift 2
            ;;
        -port|--port)
            if [[ "$2" =~ ^[0-9]+$ ]] && [ "$2" -ge 1 ] && [ "$2" -le 65535 ]; then
                SSH_PORT="$2"; shift 2
            else
                echo -e "${RED}Error: Invalid port number '$2' (1-65535)${NC}"; exit 1
            fi
            ;;
        --dns)
            if [ -z "$2" ] || [[ "$2" == -* ]]; then
                echo -e "${RED}Error: DNS cannot be empty.${NC}"; exit 1
            fi
            DNS_SERVERS="$(echo "$2" | tr ',' ' ' | xargs)"
            if [ -z "$DNS_SERVERS" ]; then
                echo -e "${RED}Error: DNS cannot be empty.${NC}"; exit 1
            fi
            for d in $DNS_SERVERS; do
                if ! is_ipv4 "$d" && ! is_ipv6 "$d"; then
                    echo -e "${RED}Error: Invalid DNS server '$d' (expected an IPv4 or IPv6 address).${NC}"; exit 1
                fi
            done
            shift 2
            ;;
        --disk)
            if [[ ! "$2" =~ ^/dev/[A-Za-z0-9/_.-]+$ ]]; then
                echo -e "${RED}Error: --disk expects a device path such as /dev/vda${NC}"; exit 1
            fi
            TARGET_DISK="$2"; shift 2
            ;;
        -f|--force)
            FORCE_MODE=1; shift 1
            ;;
        --plain)
            PLAIN_MODE=1; shift 1
            ;;
        -v|--version)
            show_version; exit 0
            ;;
        -h|--help)
            show_help; exit 0
            ;;
        *)
            echo -e "${RED}Error: Invalid option '$1'${NC}"
            echo -e "${YELLOW}Hint: Use -d for Debian, -u for Ubuntu, -p for password, --port for SSH port.${NC}"
            exit 1
            ;;
    esac
done

if [ "$OS_TYPE" = "debian" ] && [ -z "$RELEASE" ]; then RELEASE="13"; fi
if [ "$OS_TYPE" = "ubuntu" ] && [ -z "$RELEASE" ]; then RELEASE="24"; fi

# --- Password handling (validate all input before touching the system) ---
if [ -n "$ROOT_PASS" ]; then
    validate_password "$ROOT_PASS"
else
    ROOT_PASS="$(generate_random_password)"
    PASSWORD_WAS_GENERATED=1
fi

# --- Run environment checks (root, arch, container) ---
check_env

if ! take_lock; then
    echo -e "${RED}Error: another OsNova is already running on this system.${NC}"
    exit 1
fi

show_banner() {
    clear 2>/dev/null || true   # fails without a terminal type (ssh host 'bash ...')
    echo -e "${CYAN}"
    cat << "ASCIIEOF"
   ____  _____ _   __                 
  / __ \/ ___// | / /___ _   ______ _ 
 / / / /\__ \/  |/ / __ \ | / / __ `/ 
/ /_/ /___/ / /|  / /_/ / |/ / /_/ /  
\____//____/_/ |_/\____/|___/\__,_/   
 >> System Deployment & Reinstallation Engine <<
ASCIIEOF
    echo -e "${NC}"
    echo -e "${CYAN}❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊${NC}"
    echo -e "${GREEN}${BOLD}               OsNova Deployment Engine v${VERSION}${NC}"
    echo -e "${GREEN}                     Copyright (C) 2026 Harry${NC}"
    echo -e "${CYAN}❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊${NC}"

    if [ "$PASSWORD_WAS_GENERATED" -eq 1 ]; then
        echo -e "\n${YELLOW}${BOLD}No root password was provided.${NC}"
        echo -e "${YELLOW}A random password has been generated for this installation:${NC}"
        echo -e "${GREEN}${BOLD}${ROOT_PASS}${NC}"
        echo -e "${RED}${BOLD}Please save this password now. It will be required after installation.${NC}"
    fi
}

if ui_possible; then ui_start; fi
if [ "$UI" = 1 ]; then
    trap ui_end EXIT
    trap 'echo -e "\n${CYAN}Aborted. The disk has NOT been erased.${NC}"; exit 130' INT TERM HUP PIPE
    UI_PART="Start" UI_TITLE="Looking at this server" UI_FOOT="Nothing is erased here    Ctrl+C: cancel"
    UI_STEPS=("Install the tools OsNova needs" "Find the system disk" "Read the network settings")
    UI_WEIGHTS=(80 5 15)
    ui_progress
else
    show_banner
fi

echo -e "\n${BOLD}${CYAN}Step: Pre-installing essential tools...${NC}"
export DEBIAN_FRONTEND=noninteractive

IS_CENTOS7=0
if [ -f /etc/centos-release ] && grep -q "CentOS Linux release 7" /etc/centos-release; then
    IS_CENTOS7=1
    echo -e "${YELLOW}CentOS 7 detected (EOL). Ensuring Vault 7.9.2009 repo is available...${NC}"
    cat >/etc/yum.repos.d/osnova-vault-7.9.2009.repo <<'VAULTEOF'
[osnova-vault-base]
name=OsNova Vault 7.9.2009 - Base
baseurl=http://vault.centos.org/7.9.2009/os/$basearch/
enabled=1
gpgcheck=0

[osnova-vault-updates]
name=OsNova Vault 7.9.2009 - Updates
baseurl=http://vault.centos.org/7.9.2009/updates/$basearch/
enabled=1
gpgcheck=0

[osnova-vault-extras]
name=OsNova Vault 7.9.2009 - Extras
baseurl=http://vault.centos.org/7.9.2009/extras/$basearch/
enabled=1
gpgcheck=0
VAULTEOF
    yum clean all >/dev/null 2>&1 || true
fi

if command -v apt-get >/dev/null 2>&1; then
    repair_package_state || exit 1
    if ! apt-get update -y; then
        echo -e "${RED}Error: updating the package lists failed (see the apt output above).${NC}"
        echo -e "${YELLOW}The disk has NOT been erased.${NC}"
        exit 1
    fi
    # A changed configuration file is kept: nobody may be there to be asked.
    if ! apt-get install -y -o DPkg::Lock::Timeout=300 \
            -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
            curl util-linux wget ca-certificates kexec-tools tar gzip cpio \
            grub2-common cloud-guest-utils e2fsprogs qemu-utils gdisk; then
        echo -e "${RED}Error: installing the tools OsNova needs failed (see the apt output above).${NC}"
        echo -e "${YELLOW}The disk has NOT been erased.${NC}"
        exit 1
    fi
elif command -v dnf >/dev/null 2>&1; then
    dnf install -y curl util-linux wget ca-certificates kexec-tools tar gzip cpio qemu-img gdisk \
        grub2 grub2-tools cloud-utils-growpart e2fsprogs
    [ ! -f /usr/sbin/grub-probe ] && [ -f /usr/sbin/grub2-probe ] && \
        ln -sf /usr/sbin/grub2-probe /usr/sbin/grub-probe
elif command -v yum >/dev/null 2>&1; then
    if [ "$IS_CENTOS7" -eq 1 ]; then
        yum --disablerepo="*" --enablerepo="osnova-vault-*" install -y \
            curl util-linux wget ca-certificates kexec-tools tar gzip cpio \
            grub2 grub2-tools cloud-utils-growpart e2fsprogs qemu-img gdisk
    else
        yum install -y curl util-linux wget ca-certificates kexec-tools tar gzip cpio \
            grub2 grub2-tools cloud-utils-growpart e2fsprogs qemu-img gdisk
    fi
    [ ! -f /usr/sbin/grub-probe ] && [ -f /usr/sbin/grub2-probe ] && \
        ln -sf /usr/sbin/grub2-probe /usr/sbin/grub-probe
else
    echo -e "${RED}Error: Package manager not found. Please install wget manually.${NC}"; exit 1
fi

echo -e "\n${BOLD}${CYAN}Step: Detecting environment and network...${NC}"

# Things worth knowing about this server and choice, and what rules it out:
# printed, and shown in the interface.
NOTES=()
PROBLEMS=()
notice()  { NOTES+=("$1"); echo -e "${YELLOW}$1${NC}"; }
problem() { PROBLEMS+=("$1"); echo -e "${RED}Error: $1${NC}"; }   # MESSAGE

# --- Cleanup trap ---
# Only what this run made is undone. Until 2.3.4 the names were fixed and
# cleanup ran whenever OsNova ended, so cancelling at the confirmation
# removed another run's files and disconnected /dev/nbd0 from its user.
LOOP_DEVS=""
NBD_DEV=""
WORKDIR=""         # private to this run, made after the confirmation
IMAGE_RAM_DIR=""
cleanup() {
    local d
    ui_end
    if [ "$SWAP_TURNED_OFF" -eq 1 ]; then swapon -a 2>/dev/null || true; fi
    [ -n "$WORKDIR" ] || return 0
    for d in root ram efi; do umount "$WORKDIR/$d" 2>/dev/null || true; done
    if [ -n "$NBD_DEV" ]; then qemu-nbd --disconnect "$NBD_DEV" >/dev/null 2>&1 || true; fi
    for d in $LOOP_DEVS; do losetup -d "$d" 2>/dev/null || true; done
    # --one-file-system: never descend into something that is still mounted.
    rm -rf --one-file-system "$WORKDIR" 2>/dev/null || true
}
# A trap on INT only runs its command and the script then goes on: until
# 2.3.3 Ctrl+C ran cleanup and the script carried on (in the Ubuntu
# countdown, into the write step with the image already deleted). It now
# stops; the EXIT trap cleans up. Before the write, the disk is untouched.
trap cleanup EXIT
trap 'echo -e "\n${CYAN}Aborted. The disk has NOT been erased.${NC}"; exit 130' INT TERM HUP PIPE

# --- Disk Detection ---
ui_step 1
ROOT_DISK="$(detect_root_disk || true)"
if [ -n "$TARGET_DISK" ]; then
    REAL_DISK="$TARGET_DISK"
    if [ ! -b "$REAL_DISK" ] || [ "$(lsblk -dno TYPE "$REAL_DISK" 2>/dev/null)" != "disk" ]; then
        echo -e "${RED}Error: --disk ${REAL_DISK} is not a whole disk.${NC}"
        lsblk -dno NAME,SIZE,TYPE,MODEL 2>/dev/null | awk '$3=="disk"' | sed 's/^/        /'
        exit 1
    fi
    REAL_DISK="$(readlink -f "$REAL_DISK")"   # /dev/disk/by-id/... -> /dev/vda
else
    REAL_DISK="$ROOT_DISK"
    if [ "$UI" = 1 ]; then
        case "$REAL_DISK" in MULTI:*) REAL_DISK="" ;; esac   # the interface asks
    else
        case "$REAL_DISK" in
            MULTI:*)
                echo -e "${RED}Error: the root filesystem spans several disks (${REAL_DISK#MULTI:}).${NC}"
                echo -e "${YELLOW}OsNova installs onto one disk. Choose it explicitly with --disk /dev/XXX.${NC}"
                exit 1
                ;;
            "")
                echo -e "${RED}Error: could not tell which disk holds the running system.${NC}"
                lsblk -dno NAME,SIZE,TYPE,MODEL 2>/dev/null | awk '$3=="disk"' | sed 's/^/        /'
                echo -e "${YELLOW}Choose the disk to erase explicitly with --disk /dev/XXX.${NC}"
                exit 1
                ;;
        esac
    fi
fi

# --- Network Detection ---
ui_step 2
# Parse `ip route` by keyword (via/dev) rather than column position: a route
# without "via" (e.g. "default dev eth0 scope link") would otherwise yield an
# interface name as the "gateway".
ROUTE4=$(ip -4 route show default 2>/dev/null | head -n1)
INTERFACE=$(route_field "$ROUTE4" dev)
V_GATEWAY=$(route_field "$ROUTE4" via)
if [ -z "$INTERFACE" ]; then
    echo -e "${RED}Error: No IPv4 default route detected. Cannot continue.${NC}"
    echo -e "${YELLOW}Hint: verify the system has working IPv4 connectivity before running OsNova.${NC}"
    exit 1
fi

# First global address on the interface (cloud VPS often add aliases).
V_CIDR=$(ip -4 -o addr show dev "$INTERFACE" scope global 2>/dev/null | awk '{print $4; exit}')
# "inet A peer B/32": a point-to-point address is shown without a prefix.
case "$V_CIDR" in ""|*/*) ;; *) V_CIDR="$V_CIDR/32" ;; esac
V_IP="${V_CIDR%/*}"
V_PREFIX="${V_CIDR#*/}"

if [ -z "$V_CIDR" ] || [ -z "$V_GATEWAY" ] || ! is_ipv4 "$V_IP" || ! is_ipv4 "$V_GATEWAY"; then
    echo -e "${RED}Error: Could not determine IPv4 configuration for ${INTERFACE}.${NC}"
    echo -e "${YELLOW}Detected: IP='${V_IP}' prefix='${V_PREFIX}' gw='${V_GATEWAY}'${NC}"
    exit 1
fi

V_ONLINK4=0
gateway4_needs_onlink "$V_IP" "$V_PREFIX" "$V_GATEWAY" && V_ONLINK4=1

NIC_MAC="$(detect_nic_mac "$INTERFACE" || true)"
NIC_NAMES="$(new_nic_names "$INTERFACE" || true)"
if [ -z "$NIC_MAC" ]; then
    notice "Warning: ${INTERFACE} is not a physical NIC; the new system will configure every Ethernet NIC."
fi

# IPv6 (optional). Only a stable global address (no temporary/deprecated/
# tentative SLAAC privacy addresses) and a default route on the SAME
# interface are carried over.
V_CIDR6=$(ip -6 -o addr show dev "$INTERFACE" scope global 2>/dev/null \
          | grep -v -e temporary -e deprecated -e tentative | awk '{print $4; exit}')
case "$V_CIDR6" in ""|*/*) ;; *) V_CIDR6="$V_CIDR6/128" ;; esac
V_IP6="${V_CIDR6%/*}"
V_PREFIX6="${V_CIDR6#*/}"
ROUTE6=$(ip -6 route show default dev "$INTERFACE" 2>/dev/null | head -n1)
V_GATEWAY6=$(route_field "$ROUTE6" via)
if [ -z "$V_CIDR6" ]; then V_IP6=""; V_PREFIX6=""; fi

# IPv6 reachability validation. Some VPS (common on budget providers) hand out
# an IPv6 address and even a default route that does NOT actually work — the
# upstream simply doesn't route IPv6. Detecting the address alone is not enough:
# if we carry a half-broken IPv6 into the install, the Debian netboot installer
# tries the AAAA record of deb.debian.org when fetching udebs, times out, and
# stalls at a random "Retrieving *-udeb" step. We therefore probe actual
# connectivity and DISABLE IPv6 entirely if it fails — degrading cleanly to
# IPv4-only. Machines with working IPv6 keep full dual-stack; IPv4-only machines
# are unaffected.
if [ -n "$V_IP6" ] && [ -n "$V_GATEWAY6" ]; then
    # Only trust the probe if a v6-capable ping tool actually exists; otherwise
    # a missing tool would falsely "fail" the test and wrongly disable working
    # IPv6. If no tool is available, keep the old behavior (assume usable).
    if command -v ping6 >/dev/null 2>&1 || command -v ping >/dev/null 2>&1; then
        # Try gateway first (fast, local), then a public anycast as a second chance.
        # A link-local gateway (fe80::/10) must be pinged with an interface scope.
        GW6_PING="$V_GATEWAY6"
        case "${V_GATEWAY6,,}" in fe80:*) GW6_PING="${V_GATEWAY6}%${INTERFACE}" ;; esac
        if ping6 -c1 -W2 "$GW6_PING" >/dev/null 2>&1 \
           || ping -6 -c1 -W2 "$GW6_PING" >/dev/null 2>&1 \
           || ping6 -c1 -W3 2606:4700:4700::1111 >/dev/null 2>&1 \
           || ping -6 -c1 -W3 2606:4700:4700::1111 >/dev/null 2>&1; then
            : # IPv6 works — keep it
        else
            notice "IPv6 address detected but not reachable: disabling IPv6 (IPv4-only install)."
            V_IP6=""; V_PREFIX6=""; V_GATEWAY6=""
            IPV6_USABLE=0
        fi
    fi
fi

V_ONLINK6=0
if [ -n "$V_IP6" ] && [ -n "$V_GATEWAY6" ]; then
    gateway6_needs_onlink "$V_IP6" "$V_PREFIX6" "$V_GATEWAY6" && V_ONLINK6=1
fi

# IPv6 resolvers are useless (and slow every lookup down) when the new system
# will have no working IPv6 — keep only IPv4 servers in that case.
filter_dns() {
    if [ "$IPV6_USABLE" -eq 0 ] || [ -z "$V_IP6" ] || [ -z "$V_GATEWAY6" ]; then
        DNS_V4_ONLY=""
        for d in $DNS_SERVERS; do is_ipv4 "$d" && DNS_V4_ONLY="${DNS_V4_ONLY:+$DNS_V4_ONLY }$d"; done
        if [ "$DNS_V4_ONLY" != "$DNS_SERVERS" ]; then
            [ -z "$DNS_V4_ONLY" ] && DNS_V4_ONLY="$DEFAULT_DNS"
            notice "No working IPv6 on this host: using IPv4 DNS only (${DNS_V4_ONLY})."
            DNS_SERVERS="$DNS_V4_ONLY"
        fi
    fi
}

V_NETMASK=$(prefix_to_mask "$V_PREFIX")

# ==============================================================================
# PRE-FLIGHT CHECKS (before anything is modified)
# ==============================================================================
avail_mb() { df -Pm "$1" 2>/dev/null | awk 'NR==2 {print $4}'; }
SERVER_NOTES=("${NOTES[@]}")   # about the server; those about the choice are made anew each time

# Works out everything that follows from the choice; PROBLEMS is empty when it
# can be installed here.
check_choice() {
    NOTES=("${SERVER_NOTES[@]}") PROBLEMS=()
    name_system
    filter_dns
    echo -e "      Target OS : ${YELLOW}${DISPLAY_NAME}${NC}"
    echo -e "      Root Disk : ${YELLOW}${REAL_DISK}${NC}"
    echo -e "      IP Config : ${YELLOW}${V_IP} / ${V_NETMASK} via ${V_GATEWAY}${NC}$([ "$V_ONLINK4" -eq 1 ] && echo " (on-link)")"
    echo -e "      Interface : ${YELLOW}${INTERFACE}${NC}${NIC_MAC:+ (MAC ${NIC_MAC})}"
    [ -n "$V_IP6" ] && echo -e "      IPv6      : ${YELLOW}${V_IP6}/${V_PREFIX6}${V_GATEWAY6:+ via ${V_GATEWAY6}}${NC}"

    MEM_MB=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)
    if [ "$OS_TYPE" = "debian" ] && [ "${MEM_MB:-0}" -lt 512 ]; then
        notice "Warning: only ${MEM_MB} MB RAM. Below ~512 MB the Debian installer runs in low-memory mode and may stop at prompts. Ubuntu (-u) avoids the installer."
    fi

    if [ "$OS_TYPE" = "debian" ]; then
        BOOT_FREE=$(avail_mb /boot)
        if [ -n "$BOOT_FREE" ] && [ "$BOOT_FREE" -lt 150 ]; then
            problem "/boot has only ${BOOT_FREE} MB free; the installer needs about 150 MB. Remove old kernels (e.g. apt autoremove / package-cleanup --oldkernels) and retry."
        fi
        if [ "$RELEASE" = "11" ]; then
            notice "Note: Debian 11 reached end of life on 2026-08-31 (no more security updates)."
        fi
    else
        TMP_FREE=$(avail_mb /var/tmp)
        if [ -n "$TMP_FREE" ] && [ "$TMP_FREE" -lt 1500 ]; then
            problem "/var/tmp has only ${TMP_FREE} MB free; the Ubuntu image needs at least 1.5 GB."
        fi
        # The image is held in memory while it is written over the disk.
        IMG_MB="$(remote_size_mb "$IMG_URL")"
        if [ -n "$IMG_MB" ] && ! image_fits_in_memory "$IMG_MB"; then
            problem "the Ubuntu image (${IMG_MB} MB) is held in memory while it is written over the disk, plus ${IMAGE_HEADROOM_MB} MB to spare; this host has $(mem_available_mb) MB available. Install Debian instead (-d): its installer fetches packages from the network."
        fi
    fi

    DISK_BYTES=$(lsblk -bdno SIZE "$REAL_DISK" 2>/dev/null || echo 0)
    if [ "${DISK_BYTES:-0}" -gt 0 ] && [ "$DISK_BYTES" -lt $((4 * 1024 * 1024 * 1024)) ]; then
        problem "${REAL_DISK} is smaller than 4 GB."
    fi
}

say_not_touched() {
    echo -e "${CYAN}Aborted. The disk was not touched (only the tools OsNova needs were installed).${NC}"
}

if [ "$UI" = 1 ]; then
    ui_progress_stop
    [ -n "$REAL_DISK" ] || ui_settings
    while :; do
        ui_busy "Confirm" "Reinstall this server" "One moment..."
        check_choice
        if [ "${#PROBLEMS[@]}" -gt 0 ]; then
            ui_problems
        elif ui_confirm; then
            break
        fi
        ui_settings
    done
else
    check_choice
    [ "${#PROBLEMS[@]}" -eq 0 ] || exit 1
fi

echo ""
echo -e "      Disks on this system (target marked):"
lsblk -dno NAME,SIZE,TYPE,MODEL 2>/dev/null | awk -v t="$(basename "$REAL_DISK")" \
    '$3 == "disk" { printf "        %s %s\n", ($1 == t ? "=>" : "  "), $0 }'

# ==============================================================================
# CONFIRMATION PROMPT (skip with --force / -f; the interface has asked already)
# ==============================================================================
if [ "$FORCE_MODE" -eq 0 ] && [ "$UI" = 0 ]; then
    echo ""
    echo -e "${RED}${BOLD}WARNING: This will ERASE ALL DATA on ${REAL_DISK} and reinstall ${DISPLAY_NAME}.${NC}"
    echo -e "${RED}${BOLD}This action is irreversible.${NC}"
    echo ""
    echo -ne "${YELLOW}Type 'yes' to continue, or anything else to abort: ${NC}"
    read -r CONFIRM
    if [ "$CONFIRM" != "yes" ]; then
        say_not_touched
        exit 0
    fi
fi

WORKDIR="$(mktemp -d /var/tmp/osnova.XXXXXX)"
IMAGE_RAM_DIR="$WORKDIR/ram"
WGET_STYLE=""   # how wget shows its progress, when not its own way
ui_prepare

# ==============================================================================
# DEBIAN INSTALLATION PATH
# ==============================================================================
install_debian() {
    echo -e "\n${BOLD}${CYAN}Step: Fetching Debian network installer...${NC}"

    # Releases past end of life are moved from deb.debian.org to
    # archive.debian.org. Probe the regular mirror first, fall back to the
    # archive (Debian 11 reached EOL on 2026-08-31 and will be moved).
    MIRROR_HOST="deb.debian.org"
    MIRROR="https://${MIRROR_HOST}/debian/dists/${REL_NAME}/main/installer-amd64/current/images/netboot/"
    if ! wget -q --spider --tries=2 --timeout=20 "${MIRROR}netboot.tar.gz"; then
        ARCHIVE_MIRROR="https://archive.debian.org/debian/dists/${REL_NAME}/main/installer-amd64/current/images/netboot/"
        if wget -q --spider --tries=2 --timeout=20 "${ARCHIVE_MIRROR}netboot.tar.gz"; then
            echo -e "${YELLOW}${REL_NAME} is no longer on deb.debian.org — using archive.debian.org.${NC}"
            MIRROR_HOST="archive.debian.org"
            MIRROR="$ARCHIVE_MIRROR"
        fi
    fi
    # --tries=3 --timeout=30: transient hiccups (mirror DNS jitter, brief TLS
    # reset) shouldn't force the operator to restart the entire reinstall.
    wget ${WGET_STYLE:+"$WGET_STYLE"} --tries=3 --timeout=30 -O "${WORKDIR}/netboot.tar.gz" "${MIRROR}netboot.tar.gz"
    ui_step 1

    # --- systemd-networkd configuration for the installed system ---
    # Match the NIC by MAC address: the new system may name it differently
    # (eth0 vs ens3), and matching every Ethernet NIC (v2.2) gave all NICs
    # the same static IP on multi-NIC hosts. A second file matches it by name,
    # for a card whose MAC address has changed since (a copied or restored
    # virtual machine); networkd takes the first file that fits.
    if [ -n "$NIC_MAC" ]; then
        NETWORKD_MATCH="MACAddress=${NIC_MAC}"
    else
        NETWORKD_MATCH="Type=ether"
    fi

    NETWORKD_ROUTE4="
[Route]
Destination=0.0.0.0/0
Gateway=${V_GATEWAY}"
    [ "$V_ONLINK4" -eq 1 ] && NETWORKD_ROUTE4="${NETWORKD_ROUTE4}
GatewayOnLink=yes"

    NETWORKD_IPV6_BLOCK=""
    NETWORKD_IPV6_NETWORK=""
    if [ "$IPV6_USABLE" -eq 0 ]; then
        # IPv6 was found broken: keep it off in the installed system too
        # (v2.2 only disabled it for the installer; networkd still accepted
        # router advertisements and picked the broken IPv6 back up).
        NETWORKD_IPV6_NETWORK="IPv6AcceptRA=no
LinkLocalAddressing=ipv4"
    elif [ -n "$V_IP6" ] && [ -n "$V_PREFIX6" ]; then
        NETWORKD_IPV6_BLOCK="
[Address]
Address=${V_IP6}/${V_PREFIX6}"
        if [ -n "$V_GATEWAY6" ]; then
            NETWORKD_IPV6_BLOCK="${NETWORKD_IPV6_BLOCK}

[Route]
Destination=::/0
Gateway=${V_GATEWAY6}"
            [ "$V_ONLINK6" -eq 1 ] && NETWORKD_IPV6_BLOCK="${NETWORKD_IPV6_BLOCK}
GatewayOnLink=yes"
        fi
    fi

    # shellcheck disable=SC2086  # one line for each server
    NETWORKD_SETTINGS="[Network]
Address=${V_IP}/${V_PREFIX}
$(printf 'DNS=%s\n' $DNS_SERVERS)
${NETWORKD_IPV6_NETWORK}
${NETWORKD_ROUTE4}
${NETWORKD_IPV6_BLOCK}"
    NETWORKD_INSTALL="cat > /etc/systemd/network/10-static.network <<'EOF'
[Match]
${NETWORKD_MATCH}

${NETWORKD_SETTINGS}
EOF"
    if [ -n "$NIC_MAC" ] && [ -n "$NIC_NAMES" ]; then
        NETWORKD_INSTALL="${NETWORKD_INSTALL}
cat > /etc/systemd/network/11-static-by-name.network <<'EOF'
# Used when no card has the MAC address in 10-static.network any more, as in a
# copied or restored virtual machine.
[Match]
Name=${NIC_NAMES}

${NETWORKD_SETTINGS}
EOF"
    fi
    # --- end of systemd-networkd configuration ---

    IPV6_SYSCTL=""
    if [ "$IPV6_USABLE" -eq 0 ]; then
        IPV6_SYSCTL="net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1"
    fi

    cat > "${WORKDIR}/post-install.sh" <<POSTINSTALL
#!/bin/sh
set -e

# --- SSH config ---
# Primary mechanism: a sshd_config.d drop-in (Debian 12+/Ubuntu read these via
# the Include at the top of sshd_config, and first-match-wins means our values
# take effect). chmod 644 is REQUIRED — sshd refuses to load a drop-in that is
# group/other-writable and silently ignores it.
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/99-osnova.conf <<'SSHEOF'
PermitRootLogin yes
PasswordAuthentication yes
Port ${SSH_PORT}
SSHEOF
chmod 644 /etc/ssh/sshd_config.d/99-osnova.conf

# Fallback: also patch the main config for systems without an Include line.
# Guarded with a file-existence test and || true so that a missing or unusual
# main config can never abort this script under set -e (which would otherwise
# skip the BBR/network steps below).
if [ -f /etc/ssh/sshd_config ]; then
    sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/g' /etc/ssh/sshd_config || true
    sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/g' /etc/ssh/sshd_config || true
    if grep -qE '^#?\s*Port\s' /etc/ssh/sshd_config; then
        sed -i 's/^#\?\s*Port\s.*/Port ${SSH_PORT}/g' /etc/ssh/sshd_config || true
    else
        echo "Port ${SSH_PORT}" >> /etc/ssh/sshd_config
    fi
fi

# Debian ships ssh as socket-activated (ssh.socket), whose ListenStream=22
# OVERRIDES the Port in sshd_config — so a custom port silently fails to take
# effect. Disable the socket unit and fall back to the classic ssh.service so
# the configured Port is the one that listens. Guarded for chroot (no running
# systemd) and for systems that don't use the socket.
if [ -e /lib/systemd/system/ssh.socket ] || [ -e /etc/systemd/system/ssh.socket ]; then
    systemctl disable ssh.socket 2>/dev/null || true
    rm -f /etc/systemd/system/ssh.service.requires/ssh.socket 2>/dev/null || true
fi
systemctl enable ssh 2>/dev/null || systemctl enable sshd 2>/dev/null || true

# --- BBR ---
cat > /etc/sysctl.d/99-osnova-bbr.conf <<'BBREOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
BBREOF

# --- Network: systemd-networkd, NIC matched by MAC address, then by name ---
mkdir -p /etc/systemd/network
${NETWORKD_INSTALL}

# The DNS= lines above are for systemd-resolved, which Debian does not install.
# Without it /etc/resolv.conf counts, and the installer put only the first
# server there.
if [ ! -L /etc/resolv.conf ]; then
    sed -i '/^nameserver /d' /etc/resolv.conf 2>/dev/null || true
    printf 'nameserver %s\\n' ${DNS_SERVERS} >> /etc/resolv.conf
fi

if [ -n "${IPV6_SYSCTL}" ]; then
    printf '%s\n' "${IPV6_SYSCTL}" > /etc/sysctl.d/99-osnova-ipv6.conf
fi

# Enable systemd-networkd, disable legacy networking
# In the d-i chroot there is no running systemd/D-Bus, so these can return
# non-zero even when the symlink is created correctly. Guard with || true so
# set -e does not abort the script (which would skip the steps below).
systemctl enable systemd-networkd 2>/dev/null || true
systemctl disable networking 2>/dev/null || true

# Disable /etc/network/interfaces to avoid conflict
printf '# Managed by systemd-networkd\n# See /etc/systemd/network/\n' > /etc/network/interfaces

# Ensure all writes are flushed to disk before reboot
sync
POSTINSTALL
    chmod +x "${WORKDIR}/post-install.sh"

    cat > "${WORKDIR}/preseed.cfg" <<'PRESEEDEOF'
d-i debconf/priority string critical
d-i auto-install/enable boolean true
d-i debian-installer/locale string en_US.UTF-8
d-i console-setup/ask_detect boolean false
d-i keyboard-configuration/xkb-keymap select us
d-i netcfg/choose_interface select auto
d-i netcfg/disable_autoconfig boolean true
d-i hw-detect/load_firmware boolean false
PRESEEDEOF

    # Append network and disk config (these contain variables, use expanding heredoc)
    # NOTE: netcfg/get_nameservers must be a SINGLE address for d-i — a
    # space-separated list breaks udeb-stage DNS resolution (the installer
    # uses it verbatim as one token). Use the first DNS for the installer;
    # the full DNS_SERVERS list is still written into the final system by
    # post-install.sh. The mirror/* block is REQUIRED: without it the
    # installer stalls at "Loading additional components / Retrieving *.udeb"
    # because it has no mirror host to fetch udebs from.
    # The installer needs an IPv4 resolver (IPv6 may be disabled for it).
    FIRST_DNS=""
    for d in $DNS_SERVERS; do is_ipv4 "$d" && { FIRST_DNS="$d"; break; }; done
    [ -z "$FIRST_DNS" ] && FIRST_DNS="${DEFAULT_DNS%% *}"
    cat >> "${WORKDIR}/preseed.cfg" <<EOF
d-i netcfg/get_ipaddress string ${V_IP}
d-i netcfg/get_netmask string ${V_NETMASK}
d-i netcfg/get_gateway string ${V_GATEWAY}
d-i netcfg/get_nameservers string ${FIRST_DNS}
d-i netcfg/confirm_static boolean true
d-i netcfg/get_hostname string debian
d-i netcfg/get_domain string localdomain
d-i netcfg/hostname string debian

d-i mirror/country string manual
d-i mirror/protocol string http
d-i mirror/http/hostname string ${MIRROR_HOST}
d-i mirror/http/directory string /debian
d-i mirror/http/proxy string
d-i mirror/suite string ${REL_NAME}
d-i apt-setup/use_mirror boolean true
EOF
    if [ "$MIRROR_HOST" = "archive.debian.org" ]; then
        cat >> "${WORKDIR}/preseed.cfg" <<'EOF'
# Archived release: the security/updates services are not available the
# same way as on live mirrors, and archived Release files are expired.
d-i apt-setup/services-select multiselect
d-i apt-setup/check_valid_until boolean false
EOF
    fi
    # shellcheck disable=SC2129  # the preseed is built up in readable parts
    cat >> "${WORKDIR}/preseed.cfg" <<EOF

tasksel tasksel/first multiselect standard, ssh-server
# Belt-and-suspenders: explicitly include openssh-server. The ssh-server
# tasksel entry can be skipped on some mirrors/releases, which would leave the
# box with no sshd at all — sshd_config edits then apply to nothing and the
# host is unreachable. pkgsel/include guarantees the package is installed.
d-i pkgsel/include string openssh-server
d-i pkgsel/upgrade select none

# Wipe any pre-existing LVM/MD/partition signatures BEFORE partman scans the
# disk. On VPS that were previously provisioned with LVM or software RAID,
# partman otherwise stops to ask about active volume groups / md arrays —
# a prompt that priority=critical cannot auto-answer, causing a silent hang.
#
# The disk is found by its content, not by its name here (${REAL_DISK}): the
# installer's kernel may name the disks in another order. If it cannot be
# told, nothing is erased and the machine boots its present system again.
d-i partman/early_command string \
    if ! disk="\$(sh /find-target-disk.sh)"; then \
        logger -t osnova "target disk not found, rebooting without changes"; \
        sync; sleep 5; reboot; sleep 60; reboot -f; exit 1; \
    fi; \
    debconf-set partman-auto/disk "\$disk"; \
    debconf-set grub-installer/bootdev "\$disk"; \
    vgchange -an 2>/dev/null || true; \
    for v in \$(pvs --noheadings -o pv_name 2>/dev/null); do sh /pv-on-disk.sh "\$disk" "\$v" && pvremove -ff -y "\$v" 2>/dev/null || true; done; \
    mdadm --stop --scan 2>/dev/null || true; \
    wipefs -a "\$disk" 2>/dev/null || true

d-i partman-auto/method string regular
d-i partman-lvm/device_remove_lvm boolean true
d-i partman-md/device_remove_md boolean true
d-i partman-lvm/confirm boolean true
d-i partman-lvm/confirm_nooverwrite boolean true
d-i partman-auto/choose_recipe select atomic
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true

d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean true
# Firmware that keeps no boot entries (UEFI on many clouds) starts
# EFI/BOOT/BOOTX64.EFI; without it the new system would not boot there.
d-i grub-installer/force-efi-extra-removable boolean true

d-i passwd/make-user boolean false
EOF

    # Append password lines using printf to avoid any shell expansion issues
    printf 'd-i passwd/root-password password %s\n' "${ROOT_PASS}" >> "${WORKDIR}/preseed.cfg"
    printf 'd-i passwd/root-password-again password %s\n' "${ROOT_PASS}" >> "${WORKDIR}/preseed.cfg"

    cat >> "${WORKDIR}/preseed.cfg" <<'PRESEEDTAILEOF'
d-i finish-install/reboot_in_progress note

# late_command runs in the d-i environment (not the target), where the
# initrd root is /, so post-install.sh is at /post-install.sh (a copy is
# also kept in /preseed). Chaining with && (not ;) makes a copy/run failure
# visible in the installer's /var/log/syslog rather than silently rebooting
# into a half-configured network.
d-i preseed/late_command string \
    mkdir -p /target/tmp; \
    cp /post-install.sh /target/tmp/post-install.sh && \
    in-target chmod +x /tmp/post-install.sh && \
    in-target /tmp/post-install.sh; \
    sync; sleep 3
PRESEEDTAILEOF

    cd "$WORKDIR" && tar -xzf netboot.tar.gz
    mkdir -p initrd_work && cd initrd_work
    gzip -dc "../debian-installer/amd64/initrd.gz" | cpio -idmu >/dev/null 2>&1
    cp "${WORKDIR}/preseed.cfg" ./preseed.cfg
    # Place post-install.sh in several locations the late_command searches,
    # so it survives regardless of how this d-i build lays out its root.
    cp "${WORKDIR}/post-install.sh" ./post-install.sh
    mkdir -p ./preseed && cp "${WORKDIR}/post-install.sh" ./preseed/post-install.sh
    chmod +x ./post-install.sh ./preseed/post-install.sh
    write_pv_on_disk ./pv-on-disk.sh
    local disk_name="${REAL_DISK#/dev/}" disk_start
    if ! disk_start="$(disk_fingerprint "$REAL_DISK")"; then
        echo -e "${RED}Error: the start of ${REAL_DISK} cannot be read, so the installer could not recognise the disk.${NC}"
        echo -e "${YELLOW}The disk has NOT been erased.${NC}"
        exit 1
    fi
    write_find_target_disk ./find-target-disk.sh "$disk_start" "${disk_name//\//!}"
    if [ "$(sh ./find-target-disk.sh)" != "$REAL_DISK" ]; then
        echo -e "${RED}Error: ${REAL_DISK} cannot be told from the other disks, so the installer could take the wrong one.${NC}"
        echo -e "${YELLOW}The disk has NOT been erased.${NC}"
        exit 1
    fi

    # Not "vmlinuz-...": grub-mkconfig lists every file of that name as a kernel
    # of the present system, and sorted this one first. Until 2.3.4 Ctrl+C in
    # the countdown left a menu that started with the removed installer kernel,
    # so the next reboot stopped in GRUB.
    KERNEL_PATH="/boot/osnova-debian${RELEASE}.linux"
    INITRD_PATH="/boot/osnova-debian${RELEASE}.initrd.gz"
    rm -f /boot/vmlinuz-*osnova /boot/initrd-*osnova.gz /boot/osnova-debian* 2>/dev/null
    # It holds the root password: readable by root only.
    (umask 077; find . | cpio -H newc -o 2>/dev/null | gzip -1 > "$INITRD_PATH")
    cp "${WORKDIR}/debian-installer/amd64/linux" "$KERNEL_PATH"

    NET_APPEND="netcfg/disable_autoconfig=true netcfg/get_ipaddress=${V_IP} netcfg/get_netmask=${V_NETMASK} netcfg/get_gateway=${V_GATEWAY} netcfg/get_nameservers=${FIRST_DNS} netcfg/confirm_static=true netcfg/get_hostname=debian netcfg/get_domain=localdomain"
    MIRROR_APPEND="mirror/http/hostname=${MIRROR_HOST} mirror/http/directory=/debian mirror/suite=${REL_NAME}"
    # If IPv6 was found unusable (address present but unreachable), disable it at
    # the kernel level for the installer. Otherwise d-i resolves deb.debian.org's
    # AAAA record, tries IPv6 to fetch udebs, times out, and stalls at a random
    # "Retrieving *-udeb" step. ipv6.disable=1 forces the whole udeb fetch over
    # IPv4. Working-IPv6 and IPv4-only machines never reach this branch.
    IPV6_APPEND=""
    if [ "$IPV6_USABLE" -eq 0 ]; then
        IPV6_APPEND="ipv6.disable=1"
    fi
    # With several NICs the installer would pick the first one with a link.
    BOOTIF_APPEND=""
    if [ -n "$NIC_MAC" ]; then BOOTIF_APPEND="BOOTIF=01-${NIC_MAC//:/-}"; fi
    KERNEL_APPEND="auto=true priority=critical file=/preseed.cfg locale=en_US.UTF-8 keymap=us hostname=debian domain=localdomain ${NET_APPEND} ${MIRROR_APPEND} ${IPV6_APPEND} ${BOOTIF_APPEND} vga=788 --- quiet"
    GRUB_TITLE="OsNova-Debian${RELEASE}"
}

# ==============================================================================
# UBUNTU INSTALLATION PATH
# NBD mount → chroot config → EFI fix → disconnect → convert → reboot
# ==============================================================================
install_ubuntu() {
    echo -e "\n${BOLD}${CYAN}Step: Installing Ubuntu via cloud image...${NC}"
    IMG_PATH="${WORKDIR}/ubuntu-cloud.img"
    RAW_PATH="${WORKDIR}/ubuntu-cloud.raw"
    echo -e "${CYAN}Downloading Ubuntu ${FULL_VER} cloud image...${NC}"
    wget ${WGET_STYLE:+"$WGET_STYLE"} --tries=3 --timeout=60 -O "${IMG_PATH}" "${IMG_URL}"
    ui_step 1

    # 1. Checksum against Ubuntu's published SHA256SUMS (same directory).
    echo -e "${CYAN}Verifying image checksum...${NC}"
    local sums expected actual
    sums="$(wget -q --tries=3 --timeout=30 -O - "${IMG_URL%/*}/SHA256SUMS" 2>/dev/null || true)"
    expected="$(awk -v f="$(basename "$IMG_URL")" '$2 == f || $2 == "*" f {print $1; exit}' <<<"$sums")"
    if [ -z "$expected" ]; then
        echo -e "${RED}Error: could not fetch the image's checksum from Ubuntu, so the download cannot be verified.${NC}"
        echo -e "${YELLOW}The disk has NOT been erased. Try again later.${NC}"
        exit 1
    fi
    actual="$(sha256sum "${IMG_PATH}" | awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
        echo -e "${RED}Error: checksum mismatch — the download is corrupted or incomplete.${NC}"
        exit 1
    fi
    echo -e "${GREEN}Checksum OK (SHA256SUMS).${NC}"

    # 2. Structural check: must be a consistent qcow2 file.
    if ! qemu-img info "${IMG_PATH}" 2>/dev/null | grep -q 'file format: qcow2'; then
        echo -e "${RED}Error: Downloaded file is not a qcow2 image.${NC}"
        echo -e "${YELLOW}Most likely an incomplete download or an HTML error page from the mirror.${NC}"
        exit 1
    fi
    if ! qemu-img check "${IMG_PATH}" >/dev/null 2>&1; then
        echo -e "${RED}Error: Downloaded image failed integrity check.${NC}"
        exit 1
    fi

    # 3. The image must fit on the target disk.
    local vsize disk_bytes
    vsize="$(qemu-img info "${IMG_PATH}" | sed -n 's/^virtual size:.*(\([0-9]*\) bytes).*/\1/p')"
    disk_bytes="$(lsblk -bdno SIZE "${REAL_DISK}")"
    if [ -n "$vsize" ] && [ "$disk_bytes" -lt "$vsize" ]; then
        echo -e "${RED}Error: ${REAL_DISK} ($((disk_bytes / 1048576)) MB) is smaller than the image ($((vsize / 1048576)) MB).${NC}"
        exit 1
    fi

    ui_step 2
    # 4. Open the image: NBD if the kernel has it, otherwise a raw copy on
    #    loop devices (Debian's "cloud" kernel and some provider kernels ship
    #    without the nbd module, and RHEL's qemu-img package has no qemu-nbd;
    #    v2.2 aborted in both cases).
    #    A device in use by something else is left alone.
    IMG_MODE="loop"
    if command -v qemu-nbd >/dev/null 2>&1 && modprobe nbd max_part=16 2>/dev/null \
            && NBD_DEV="$(free_nbd_device)"; then
        echo -e "${CYAN}Mounting image via NBD...${NC}"
        # 9>&-: qemu-nbd stays in the background and must not hold the lock.
        if qemu-nbd --connect="$NBD_DEV" "${IMG_PATH}" 9>&-; then IMG_MODE="nbd"; else NBD_DEV=""; fi
    fi
    if [ "$IMG_MODE" = "nbd" ]; then
        sleep 2
        IMG_ROOT=$(lsblk -lnpb -o NAME,FSTYPE,SIZE "$NBD_DEV" 2>/dev/null | awk '$2=="ext4"' | sort -nk3 | tail -n1 | awk '{print $1}')
        IMG_EFI=$(lsblk -lnp -o NAME,FSTYPE "$NBD_DEV" 2>/dev/null | awk '$2=="vfat" {print $1; exit}')
    else
        local tmp_free_mb need_mb
        tmp_free_mb=$(df -Pm /var/tmp | awk 'NR==2 {print $4}')
        need_mb=$(( ${vsize:-4294967296} / 1048576 + 200 ))
        if [ "$tmp_free_mb" -lt "$need_mb" ]; then
            echo -e "${RED}Error: the nbd kernel module is unavailable and /var/tmp needs ${need_mb} MB free for a raw copy (has ${tmp_free_mb} MB).${NC}"
            exit 1
        fi
        echo -e "${CYAN}nbd unavailable — converting to raw and using loop devices...${NC}"
        QCOW2_MB="$(image_data_mb "${IMG_PATH}")"   # what the image needs in memory later
        qemu-img convert -f qcow2 -O raw "${IMG_PATH}" "${RAW_PATH}"
        rm -f "${IMG_PATH}"
        # Map partitions by offset from the partition table (no reliance on
        # udev creating partition nodes).
        local start sectors fstype dev best_size=0
        while read -r _ start sectors; do
            fstype=$(blkid -p -O $((start * 512)) -o export "${RAW_PATH}" 2>/dev/null | sed -n 's/^TYPE=//p')
            case "$fstype" in
                ext4|vfat)
                    dev=$(losetup -f --show --offset $((start * 512)) --sizelimit $((sectors * 512)) "${RAW_PATH}")
                    LOOP_DEVS="${LOOP_DEVS} ${dev}"
                    if [ "$fstype" = "ext4" ] && [ "$sectors" -gt "$best_size" ]; then
                        IMG_ROOT="$dev"; best_size="$sectors"
                    elif [ "$fstype" = "vfat" ] && [ -z "$IMG_EFI" ]; then
                        IMG_EFI="$dev"
                    fi
                    ;;
            esac
        done < <(partx -g -o NR,START,SECTORS "${RAW_PATH}")
    fi
    echo -e "${CYAN}Root: ${IMG_ROOT} | EFI: ${IMG_EFI:-none} (${IMG_MODE})${NC}"
    if [ -z "$IMG_ROOT" ]; then
        echo -e "${RED}Error: could not find the root filesystem inside the image.${NC}"
        exit 1
    fi

    ROOT_MNT="${WORKDIR}/root"
    mkdir -p "${ROOT_MNT}"
    mount -t ext4 "${IMG_ROOT}" "${ROOT_MNT}"

    # 5. Root password (chpasswd inside the image; validated charset).
    echo "root:${ROOT_PASS}" | chroot "${ROOT_MNT}" chpasswd

    # 6. SSH — patch main config + write .d override. Removing the image's
    #    own drop-ins drops 60-cloudimg-settings.conf (PasswordAuthentication no).
    sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/' "${ROOT_MNT}/etc/ssh/sshd_config"
    sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/' "${ROOT_MNT}/etc/ssh/sshd_config"
    if grep -qE '^#?\s*Port\s' "${ROOT_MNT}/etc/ssh/sshd_config"; then
        sed -i "s/^#\?\s*Port\s.*/Port ${SSH_PORT}/" "${ROOT_MNT}/etc/ssh/sshd_config"
    else
        echo "Port ${SSH_PORT}" >> "${ROOT_MNT}/etc/ssh/sshd_config"
    fi
    mkdir -p "${ROOT_MNT}/etc/ssh/sshd_config.d"
    rm -f "${ROOT_MNT}/etc/ssh/sshd_config.d/"*
    cat > "${ROOT_MNT}/etc/ssh/sshd_config.d/99-osnova.conf" <<EOF
PermitRootLogin yes
PasswordAuthentication yes
Port ${SSH_PORT}
EOF
    chmod 644 "${ROOT_MNT}/etc/ssh/sshd_config.d/99-osnova.conf"

    # 7. BBR (+ IPv6 off if it was found broken)
    cat > "${ROOT_MNT}/etc/sysctl.d/99-osnova-bbr.conf" <<EOF
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    if [ "$IPV6_USABLE" -eq 0 ]; then
        cat > "${ROOT_MNT}/etc/sysctl.d/99-osnova-ipv6.conf" <<EOF
net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1
EOF
    fi

    # 8. Static netplan. netplan's `match:` only accepts name / macaddress /
    #    driver; v2.2 used `type: ethernet`, which netplan rejects as an
    #    unknown key — leaving the installed system without any network.
    rm -f "${ROOT_MNT}/etc/netplan/"*.yaml
    local match route4 route6="" addrs v6opts=""
    if [ -n "$NIC_MAC" ]; then
        match="macaddress: \"${NIC_MAC}\""
    else
        match="name: \"e*\""
    fi
    addrs="\"${V_IP}/${V_PREFIX}\""
    # Note: build optional parts with if/else — under `set -e`, an assignment
    # like x="$([ cond ] && echo y)" aborts the script when cond is false.
    local onlink4="" onlink6=""
    [ "$V_ONLINK4" -eq 1 ] && onlink4=", on-link: true"
    [ "$V_ONLINK6" -eq 1 ] && onlink6=", on-link: true"
    route4="{to: default, via: \"${V_GATEWAY}\"${onlink4}}"
    if [ "$IPV6_USABLE" -eq 0 ]; then
        v6opts="
      accept-ra: false
      link-local: [ ipv4 ]"
    elif [ -n "$V_IP6" ] && [ -n "$V_PREFIX6" ]; then
        addrs="${addrs}, \"${V_IP6}/${V_PREFIX6}\""
        if [ -n "$V_GATEWAY6" ]; then
            route6=", {to: \"::/0\", via: \"${V_GATEWAY6}\"${onlink6}}"
        fi
    fi
    local dns_list="" d
    for d in $DNS_SERVERS; do dns_list="${dns_list:+${dns_list}, }\"${d}\""; done

    local settings="dhcp4: false
      dhcp6: false${v6opts}
      addresses: [${addrs}]
      routes: [${route4}${route6}]
      nameservers: {addresses: [${dns_list}]}"
    cat > "${ROOT_MNT}/etc/netplan/99-static-ip.yaml" <<EOF
network:
  version: 2
  renderer: networkd
  ethernets:
    primary:
      match:
        ${match}
      ${settings}
EOF
    # The same for a card whose MAC address has changed since, as in a copied
    # or restored virtual machine. "primary" sorts first and is taken when both
    # fit; the start of the system does not wait for this one. With the same
    # metric, netplan would warn about two default routes.
    if [ -n "$NIC_MAC" ] && [ -n "$NIC_NAMES" ]; then
        cat >> "${ROOT_MNT}/etc/netplan/99-static-ip.yaml" <<EOF
    static-by-name:
      match:
        name: "${NIC_NAMES%% *}"
      optional: true
      ${settings//, via: /, metric: 100, via: }
EOF
    fi
    chmod 600 "${ROOT_MNT}/etc/netplan/99-static-ip.yaml"

    # 9. Disable cloud-init network generation
    mkdir -p "${ROOT_MNT}/etc/cloud/cloud.cfg.d"
    echo "network: {config: disabled}" > "${ROOT_MNT}/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg"

    # 10. Cloud-init seed — grow the root partition to the full disk
    REAL_PART="$(part_dev "${REAL_DISK}" 1)"
    mkdir -p "${ROOT_MNT}/var/lib/cloud/seed/nocloud"
    cat > "${ROOT_MNT}/var/lib/cloud/seed/nocloud/meta-data" <<EOF
instance-id: i-$(date +%s)
local-hostname: ubuntu
EOF
    cat > "${ROOT_MNT}/var/lib/cloud/seed/nocloud/user-data" <<EOF
#cloud-config
runcmd:
  - growpart ${REAL_DISK} 1 || true
  - resize2fs ${REAL_PART} || true
EOF

    sync
    umount "${ROOT_MNT}"
    echo -e "${GREEN}Root filesystem configured!${NC}"

    # 11. EFI fallback path (firmware without an NVRAM entry boots EFI/BOOT)
    if [ -n "$IMG_EFI" ] && [ -b "$IMG_EFI" ]; then
        EFI_MNT="${WORKDIR}/efi"
        mkdir -p "${EFI_MNT}"
        if mount -t vfat "${IMG_EFI}" "${EFI_MNT}" 2>/dev/null; then
            mkdir -p "${EFI_MNT}/EFI/BOOT"
            if [ -f "${EFI_MNT}/EFI/ubuntu/shimx64.efi" ]; then
                cp "${EFI_MNT}/EFI/ubuntu/shimx64.efi" "${EFI_MNT}/EFI/BOOT/BOOTX64.EFI"
                cp "${EFI_MNT}/EFI/ubuntu/grubx64.efi" "${EFI_MNT}/EFI/BOOT/grubx64.efi" 2>/dev/null || true
                echo -e "${GREEN}EFI/BOOT/BOOTX64.EFI written!${NC}"
            fi
            sync
            umount "${EFI_MNT}"
        fi
    fi

    # Release the image; the destructive write happens at the very end.
    if [ "$IMG_MODE" = "nbd" ]; then
        if ! release_nbd "$NBD_DEV" "$IMG_PATH"; then
            echo -e "${RED}Error: could not detach the image from ${NBD_DEV}.${NC}"
            echo -e "${YELLOW}The disk has NOT been erased.${NC}"
            exit 1
        fi
        NBD_DEV=""
        WRITE_SRC="${IMG_PATH}"; WRITE_FMT="qcow2"
    else
        for d in $LOOP_DEVS; do losetup -d "$d" 2>/dev/null || true; done
        LOOP_DEVS=""
        WRITE_SRC="${RAW_PATH}"; WRITE_FMT="raw"
    fi
    sync

    # 12. Hold the image in memory: the write must not read it back from the
    #     disk it is replacing. A raw image is compressed to qcow2 first.
    ui_step 3
    local need rc=0
    if [ "$WRITE_FMT" = "qcow2" ]; then
        need="$(image_data_mb "${WRITE_SRC}")"
    else
        need=$(( ${QCOW2_MB:-1024} + ${QCOW2_MB:-1024} / 4 ))   # recompressed: about the download's size
        echo -e "${CYAN}Compressing the image into memory (this takes a minute or two)...${NC}"
    fi
    stage_image_in_memory "${WRITE_SRC}" "${WRITE_FMT}" "${IMAGE_RAM_DIR}" "${need:-0}" || rc=$?
    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 2 ]; then
            echo -e "${RED}Error: the image (${need} MB) must be held in memory while it is written, plus ${IMAGE_HEADROOM_MB} MB to spare;${NC}"
            echo -e "${RED}       this host has $(mem_available_mb) MB available.${NC}"
            echo -e "${YELLOW}Install Debian instead (-d): its installer runs from memory and fetches packages from the network.${NC}"
        else
            echo -e "${RED}Error: could not copy the image into memory.${NC}"
        fi
        echo -e "${YELLOW}The disk has NOT been erased.${NC}"
        exit 1
    fi
    WRITE_SRC="${STAGED_IMAGE}"; WRITE_FMT="qcow2"
    GRUB_TITLE=""
}

# Write the prepared image over the live system disk and reboot at once.
# The running filesystem is first remounted read-only (sysrq "u") so it can
# no longer flush logs/metadata on top of the new image — in v2.2 the image
# was written first and the old system kept running for the countdown.
#
# From here on nothing may stop it half-way: a dropped SSH connection (which
# sends HUP, and makes every later echo fail) or Ctrl+C would leave a disk
# that holds neither system. Until 2.3.4 both did.
ubuntu_write_and_reboot() {
    set +e
    trap - EXIT
    trap '' INT TERM HUP PIPE   # ignored, by the commands started here too
    echo -e "\n${BOLD}${CYAN}Step: Writing Ubuntu to ${REAL_DISK} — do not interrupt...${NC}"
    echo -e "${CYAN}It finishes and reboots by itself, even if this connection drops.${NC}"
    ui_write_start
    echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true
    sync
    if [ -w /proc/sysrq-trigger ]; then
        echo u > /proc/sysrq-trigger
        sleep 3
    else
        mount -o remount,ro / 2>/dev/null || \
            echo -e "${YELLOW}Warning: could not remount / read-only; continuing.${NC}"
    fi
    if ! write_image "${WRITE_SRC}" "${WRITE_FMT}" "${REAL_DISK}"; then
        echo -e "${RED}${BOLD}Error: writing ${REAL_DISK} failed; it no longer holds a complete system.${NC}"
        echo -e "${RED}Do not reboot: this session still runs from memory. Reinstall from the provider's panel or a rescue system.${NC}"
        ui_write_done failed
        exit 1
    fi
    blockdev --flushbufs "${REAL_DISK}" 2>/dev/null || true
    # Move the GPT backup header to the real end of the (larger) disk.
    sgdisk -e "${REAL_DISK}" >/dev/null 2>&1 || true
    blockdev --flushbufs "${REAL_DISK}" 2>/dev/null || true
    echo -e "${GREEN}Ubuntu written to disk. Rebooting now.${NC}"
    ui_write_done ok
    echo b > /proc/sysrq-trigger 2>/dev/null || true
    reboot -f -n 2>/dev/null || true
    systemctl reboot --force --force 2>/dev/null || true
    python3 -c "import ctypes; ctypes.CDLL('libc.so.6').reboot(0x1234567)" 2>/dev/null || true
}

# --- Run installer ---
if [ "$OS_TYPE" = "debian" ]; then
    install_debian
else
    install_ubuntu
fi

# ==============================================================================
# GRUB CONFIGURATION (Debian only)
# ==============================================================================
# Put GRUB back as it was: the saved files, the config regenerated from them
# and the installer kernel removed. Used on Ctrl+C and when the entry cannot
# be added.
GRUB_BACKUP="${WORKDIR}/grub-backup"
GRUB_CFGS=""
# The configs grub(2)-mkconfig writes where there is no update-grub.
# RHEL-family systems use /boot/grub2/grub.cfg; RHEL/CentOS 7-8 UEFI keep
# the real config on the ESP, RHEL 9+ only a stub there (it contains
# "configfile"), which is left alone.
mkconfig_targets() {
    local c
    for c in /boot/grub2/grub.cfg /boot/grub/grub.cfg; do
        [ -f "$c" ] && echo "$c"
    done
    for c in /boot/efi/EFI/*/grub.cfg; do
        [ -f "$c" ] || continue
        grep -q 'configfile' "$c" && continue
        echo "$c"
    done
    return 0
}
undo_grub_changes() {
    trap cleanup EXIT   # once is enough
    # First the files, so that the menu is made without them.
    rm -f "${KERNEL_PATH}" "${INITRD_PATH}" 2>/dev/null || true
    restore_grub_files "$GRUB_BACKUP" || \
        echo -e "${YELLOW}Warning: could not restore every GRUB file from ${GRUB_BACKUP}.${NC}"
    if command -v update-grub >/dev/null 2>&1; then
        update-grub >/dev/null 2>&1 || true
    else
        local mk c
        mk="$(command -v grub2-mkconfig || command -v grub-mkconfig)"
        for c in $(mkconfig_targets); do "$mk" -o "$c" >/dev/null 2>&1 || true; done
    fi
}

# Ctrl+C from the first GRUB change on must leave a normally-booting system:
# once the installer entry is the GRUB default, the NEXT reboot, whenever it
# happens, would start the installer and wipe the disk.
revert_debian_grub() {
    ui_progress_stop
    ui_busy "Cancelled" "Putting GRUB back as it was" "One moment: the boot menu is made again without the installer."
    echo -e "\n${YELLOW}Putting GRUB back as it was...${NC}"
    undo_grub_changes
    echo -e "${CYAN}Aborted. The current system will boot normally.${NC}"
    exit 1
}

if [ "$OS_TYPE" = "debian" ]; then
    ui_step 2
    echo -e "\n${BOLD}${CYAN}Step: Patching GRUB bootloader (Debian)...${NC}"

    if ! backup_grub_files "$GRUB_BACKUP"; then
        echo -e "${RED}Error: could not save the GRUB configuration before changing it.${NC}"
        echo -e "${YELLOW}The disk has NOT been erased; nothing was changed in GRUB.${NC}"
        exit 1
    fi
    # From here on, any way out but the reboot into the installer puts GRUB
    # back: Ctrl+C, and a failing step (set -e) through the EXIT trap.
    trap revert_debian_grub INT TERM
    trap 'undo_grub_changes; cleanup' EXIT
    BOOT_UUID=$(/usr/sbin/grub-probe --target=fs_uuid /boot 2>/dev/null || grub-probe --target=fs_uuid /boot)
    KERN_BN="$(basename "${KERNEL_PATH}")"
    INIT_BN="$(basename "${INITRD_PATH}")"
    cat > /etc/grub.d/40_custom <<EOF
#!/bin/sh
exec tail -n +3 \$0
menuentry '${GRUB_TITLE}' {
    load_video
    insmod gzio
    insmod part_gpt
    insmod part_msdos
    insmod ext2
    insmod xfs
    insmod btrfs
    insmod lvm
    insmod mdraid1x
    search --no-floppy --fs-uuid --set=root ${BOOT_UUID}
    if [ -f /boot/${KERN_BN} ]; then
        linux /boot/${KERN_BN} ${KERNEL_APPEND}
        initrd /boot/${INIT_BN}
    else
        linux /${KERN_BN} ${KERNEL_APPEND}
        initrd /${INIT_BN}
    fi
}
EOF
    chmod +x /etc/grub.d/40_custom

    # Selecting the default by menuentry TITLE only works when the entry is at
    # the top level. If GRUB builds a submenu (default on many distros), named
    # entries get nested and "GRUB_DEFAULT=title" silently fails — the box
    # boots the OLD kernel and the reinstall never starts. The canonical fix is
    # GRUB_DEFAULT=saved + grub-reboot, which resolves the title against
    # grubenv and works regardless of nesting. Also force top-level for safety.
    sed -i '/^GRUB_DEFAULT=/d' /etc/default/grub
    echo "GRUB_DEFAULT=saved" >> /etc/default/grub
    sed -i '/^GRUB_DISABLE_SUBMENU=/d' /etc/default/grub
    echo "GRUB_DISABLE_SUBMENU=y" >> /etc/default/grub
    sed -i '/^GRUB_TIMEOUT=/d' /etc/default/grub
    echo "GRUB_TIMEOUT=5" >> /etc/default/grub
    sed -i '/^GRUB_TIMEOUT_STYLE=/d' /etc/default/grub
    echo "GRUB_TIMEOUT_STYLE=menu" >> /etc/default/grub
    # Idempotent: remove existing line before appending
    sed -i '/^GRUB_DISABLE_OS_PROBER=/d' /etc/default/grub
    echo "GRUB_DISABLE_OS_PROBER=true" >> /etc/default/grub
    # Regenerate the config GRUB actually reads. RHEL-family systems use
    # /boot/grub2/grub.cfg; v2.2 wrote /boot/grub/grub.cfg there, so the
    # installer entry never appeared and the host rebooted into the old OS.
    if command -v update-grub >/dev/null 2>&1; then
        update-grub
        GRUB_CFGS="/boot/grub/grub.cfg"
    else
        MKCONFIG="$(command -v grub2-mkconfig || command -v grub-mkconfig)"
        for c in $(mkconfig_targets); do
            "$MKCONFIG" -o "$c"; GRUB_CFGS="$GRUB_CFGS $c"
        done
    fi
    # shellcheck disable=SC2086  # one argument per config file
    if [ -z "$GRUB_CFGS" ] || ! grep -qs "menuentry '${GRUB_TITLE}'" $GRUB_CFGS; then
        echo -e "${RED}Error: the installer entry did not make it into the GRUB configuration.${NC}"
        undo_grub_changes
        echo -e "${YELLOW}The disk has NOT been erased; GRUB is back as it was and the current system keeps booting normally.${NC}"
        exit 1
    fi

    # Boot our entry once, by exact title (grub-reboot writes next_entry to
    # grubenv, which GRUB_DEFAULT=saved reads and clears at boot). If the
    # installer stops before it erases the disk, a reset from the provider's
    # panel then starts the present system again; until 2.3.4 the entry was
    # also the saved default, and every reset went back into the installer.
    for c in grub grub2; do
        command -v "$c-reboot" >/dev/null 2>&1 || continue
        "$c-reboot" "${GRUB_TITLE}" 2>/dev/null || "$c-set-default" "${GRUB_TITLE}" 2>/dev/null || true
        break
    done
fi

# ==============================================================================
# SUMMARY
# ==============================================================================
show_summary() {
    echo -e "\n${CYAN}❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊${NC}"
    echo -e "${GREEN}${BOLD}                   OsNova Deployment Summary${NC}"
    echo -e "${CYAN}❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊${NC}"
    echo -e "  OS       : ${YELLOW}${DISPLAY_NAME}${NC}"
    echo -e "  Disk     : ${YELLOW}${REAL_DISK}${NC}"
    echo -e "  IP       : ${YELLOW}${V_IP}/${V_PREFIX}${NC}"
    echo -e "  Gateway  : ${YELLOW}${V_GATEWAY}${NC}"
    [ -n "$V_IP6" ] && echo -e "  IPv6     : ${YELLOW}${V_IP6}/${V_PREFIX6}${NC}"
    echo -e "  SSH Port : ${YELLOW}${SSH_PORT}${NC}"
    echo -e "  DNS      : ${YELLOW}${DNS_SERVERS}${NC}"

    if [ "$PASSWORD_WAS_GENERATED" -eq 1 ]; then
        echo -e "  Password : ${YELLOW}${ROOT_PASS}${NC} ${RED}(generated automatically — save it now)${NC}"
    else
        echo -e "  Password : ${GREEN}(custom password set)${NC}"
    fi

    echo -e "${CYAN}❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊❊${NC}"

    if [ "$PASSWORD_WAS_GENERATED" -eq 1 ]; then
        echo -e "\n${RED}${BOLD}IMPORTANT: Save the generated root password before reboot:${NC} ${YELLOW}${ROOT_PASS}${NC}"
    fi

    if [ "$OS_TYPE" = "debian" ]; then
        echo -e "\n${YELLOW}Press Ctrl+C now to abort and restore normal booting.${NC}"
    fi

    if [ "$OS_TYPE" = "ubuntu" ]; then
        echo -e "\n${YELLOW}The disk has not been modified yet — press Ctrl+C now to abort safely.${NC}"
        echo -ne "Writing ${DISPLAY_NAME} to ${REAL_DISK} and rebooting in "
    else
        echo -ne "\nRebooting into the Debian installer in "
    fi
    for i in {10..1}; do echo -n "$i... "; sleep 1; done
    echo -e "\n${RED}${BOLD}Rebooting now!${NC}"
}
if [ "$UI" = 1 ]; then
    ui_progress_stop
    for i in {10..1}; do ui_ready "$i"; sleep 1; done
    ui_ready now
else
    show_summary
fi
sync && sleep 2

if [ "$OS_TYPE" = "debian" ]; then
    [ "$UI" = 0 ] || printf '\e[%d;1H\e[?25h' "$UI_ROWS" >&3
    trap cleanup EXIT   # committed: the installer entry stays
    reboot -f
else
    ubuntu_write_and_reboot
fi
