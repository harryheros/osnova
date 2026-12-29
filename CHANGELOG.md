# OsNova Changelog

Releases, newest first.

## 2.4.1 (2026-12-28)

- **A cloned virtual machine has a network.** The new system's network settings
  were tied to the network card's MAC address. A clone gets another one, so it
  started without an address. The settings now also apply by the card's name
  (`ens18`). The MAC address still comes first, so nothing changes on servers
  with several cards. A clone starts with the same IP address as the original:
  change it before running both.
- **A MAC address set by the old system is no longer used.** It is gone after
  the reinstallation, and the new system had no network. The card's own address
  is used now.
- **Debian: the installer never takes the only disk it can see for the right
  one.** If the chosen disk did not show up after the restart, for want of a
  driver, and one other disk did, that one was erased. This is now only done on
  a server that had a single disk before, and only if its size is the same.
  Otherwise nothing is erased and the present system starts again.
- **Debian: LVM is removed from the chosen disk only.** Names were compared by
  their beginning: with `nvme0n1` chosen, LVM on `nvme0n10` went, too.
- **The confirmation always shows the disk that will be erased.** On a low
  window, or with many disks or warnings, the top of the text was cut off: the
  system, the disk and the generated password could be missing while `yes` was
  accepted. What matters less now gives way, warnings that do not fit are shown
  first, and `yes` counts only when everything is on the screen.
- A disk whose start cannot be read is refused instead of being given the
  checksum of an empty file.
- 522 offline checks.

## 2.4.0 (2026-12-27)

- **A full-screen interface**: steps, a progress bar and the download speed, on
  a phone, a desktop terminal or a provider's console. It is still one Bash
  script and installs nothing for it. Its colours are those of GateNova's
  installer.
- **`yes` is still all it takes.** One screen shows the system, the network
  settings, the password and every disk, with the one to be erased marked.
  Typing `set` there opens the settings (system, disk, SSH port, DNS servers,
  password) for those who want to change something without starting over.
- **Preparing and installing are told apart.** Debian is installed after the
  restart, when SSH is off. The last screen says that the installation starts
  after the restart and not to reset the server, and shows a generated password
  once more; it stays on the display when the connection ends.
- When a run stops early, the error is shown on the ordinary terminal and the
  full output is kept in `/var/log/osnova.log`.
- Without a terminal, with `--force` or the new `--plain`, on a small screen
  or with Bash 4 (RHEL 8 and older), OsNova is the text program it was.
- The generated password has letters and digits only, without those that look
  alike (0 O 1 l I). It is easier to read and to type on a phone.
- Changed configuration files are kept when OsNova's tools are installed,
  instead of asking.
- 273 offline checks.

## 2.3.6 (2026-12-26)

- **The default DNS servers are `1.1.1.1 1.0.0.1`** (they were
  `8.8.8.8 8.8.4.4`), the same as in the README's example. `--dns` works as
  before.
- README: the memory the Debian installer needs, and which path the note on
  several network cards belongs to.

## 2.3.5 (2026-12-26)

- **Ubuntu: a dropped SSH connection no longer interrupts the write.** While
  the image was being written over the disk, a lost connection or Ctrl+C
  stopped it half-way and left a disk with neither system on it. Once
  started, the write now runs to its end and reboots by itself. A write that
  fails says so and does not reboot.
- **The system disk is never guessed.** When the running root filesystem
  could not be traced to a disk, the first disk in name order was taken, and
  `--force` skipped the question that showed it. OsNova now stops, lists the
  disks and asks for `--disk`.
- **Debian: the installer finds the disk by its content.** Its kernel may name
  the disks in another order than the running system, and it was told which
  one to erase by name. It now looks for the partition table OsNova saw. If
  no disk matches, it erases nothing and reboots into the present system.
- **Debian: several network cards.** The installer put the address on the
  first card with a link and, when that was another one, stopped without a
  network. It now uses the card the address belongs to.
- **Debian: a cancelled installation leaves a server that boots.** Ctrl+C in
  the countdown put the GRUB settings back but left a menu whose first entry
  was the removed installer kernel, so the next reboot stopped in GRUB. The
  installer's files are now named so that GRUB does not take them for a
  kernel of the present system, and are removed before the menu is rebuilt.
- **Debian: the installer entry boots once.** It was also the saved GRUB
  default, so a server whose installer had stopped before erasing anything
  went back into it at every reset. A reset now starts the present system.
- **Debian on UEFI: the removable-media boot path is installed too**, as the
  Ubuntu path already did, for firmware that keeps no boot entries.
- **OsNova cleans up only what it made.** Cancelling, even at the
  confirmation, disconnected `/dev/nbd0` from whatever used it and removed
  another run's files. Working files now go to a private folder for each run,
  a free NBD device is used (or loop devices when there is none), and a
  second OsNova on the same system is refused.
- **Addresses are checked in full.** `--dns` accepted some invalid addresses
  (`1:2`, `12345::1`, `08.8.8.8`, an empty list), any of which leaves the new
  system without a network or without DNS, and refused some valid ones
  (`1:2:3:4:5:6:7::`).
- **Debian: every DNS server is used.** The installed system had only the
  first of `--dns` (or of the defaults) in `/etc/resolv.conf`.
- **Ubuntu: no checksum, no install.** When Ubuntu's `SHA256SUMS` could not be
  fetched, only the file's structure was checked. OsNova now stops.
- Point-to-point addresses (shown without a prefix length) are understood; a
  missing terminal type no longer ends the script; the image download works
  with the old wget of CentOS 7; `--disk` takes `/dev/disk/by-id/` paths; the
  installer files, which hold the root password, are readable by root only.
- 182 offline checks.

## 2.3.4 (2026-12-01)

- **Ubuntu: the image is held in memory while it is written.** The cloud
  image is written over the same disk that holds the downloaded file, so
  the write must never read the file back from that disk. 2.3.2 relied on
  the file staying in the page cache, which a host with too little memory
  cannot do (the 593 MB 24.04 image on a 512 MB VPS), and the loop-device
  path (hosts without the nbd module) did not even read it beforehand: the
  write could read blocks it had already replaced and leave a disk that
  does not boot. The image is now copied into a tmpfs, a raw image
  compressed to qcow2 on the way, with swap turned off first (it may be on
  that disk). Too little memory stops the install, before the confirmation
  when the image's size is known from the server and in any case before
  the disk is touched, and suggests Debian (`-d`).
- **Ctrl+C stops OsNova.** Ctrl+C only ran the cleanup and the script then
  went on: in the Ubuntu countdown, which says it aborts safely, it went on
  into the write step with the image already deleted, remounted the root
  filesystem read-only and stopped there. Ctrl+C now ends the script with
  "Aborted. The disk has NOT been erased."
- **Debian: an abort puts GRUB back exactly as it was.** Ctrl+C in the
  countdown removed only the installer's menu entry: `GRUB_DEFAULT=saved`,
  `GRUB_DISABLE_SUBMENU`, the 5-second menu and the disabled OS prober
  stayed in `/etc/default/grub`, and the host's own
  `/etc/grub.d/40_custom` had been overwritten. The GRUB files are now
  saved before they are changed and restored (the boot configuration
  regenerated) on Ctrl+C at any point from the first change, when a step
  fails, and when the installer entry does not make it into the boot
  configuration.
- Cancelling at the confirmation no longer says "No changes were made":
  the tools OsNova needs have been installed by then. It says the disk was
  not touched.
- Offline tests for all of the above (`tests/test_reinstall.sh`, 124
  checks).

## 2.3.3 (2026-11-29)

- **Debian/Ubuntu hosts: broken packages are repaired before OsNova
  installs its tools.** On some freshly bought VPS, `grub-pc` is already
  half-configured at first login: the provider's template recorded a GRUB
  install disk the VM does not have (often a `/dev/disk/by-id` path of the
  build machine), and the first unattended GRUB update could not ask for the
  right one. apt then stopped OsNova at "Pre-installing essential tools"
  with *You must correct your GRUB install devices*. OsNova now:
  - waits (up to 10 minutes) for automatic updates that are still running;
  - on BIOS hosts, points `grub-pc` at the disk(s) holding `/boot` when the
    recorded install devices do not exist — also when `grub-pc` is fully
    configured, so a GRUB upgrade pulled in by OsNova's own apt run cannot
    hit the same error;
  - finishes interrupted or half-configured packages (`dpkg --configure -a`);
  - stops with the broken packages named, the command to repair them and a
    note that the disk has not been erased, if they are still broken.
- A failed package list update or tool install now ends with the same note
  instead of a bare apt error, and apt waits for another package manager's
  lock for up to 5 minutes.
- Offline tests for the repair, including the reported case.
- No changes to options or defaults.

## 2.3.2 (2026-11-24)

- **Ubuntu: safer final write on small hosts.** The cloud image is written
  over the same disk that holds the downloaded image file, so that file has
  to be read from memory, not from blocks the write has already replaced.
  The write now uses direct I/O, which keeps the gigabytes being written out
  of the page cache so they cannot push the image file out of memory, and
  the file is read once beforehand so it starts out cached. Disks that
  refuse direct I/O get the previous buffered write.
- Offline tests (`tests/test_reinstall.sh`) for the address, route, disk and
  password helpers, the image write, the version and this changelog; a CI
  workflow runs them with `bash -n` and ShellCheck on every push.
- The script is ShellCheck-clean; changelog headings carry release dates.
- No changes to options or defaults.

## 2.3.1 (2026-11-03)

- Shorter README; the release history moved to `CHANGELOG.md`.
- No changes to installation behaviour.

## 2.3.0 (2026-09-25)

Fixes for installations that failed on some providers / source systems:

- **Wrong disk could be erased**: the target used to be the first non-removable disk in name order (hd*, nvme*, sd*, vd*), so a VPS booting from vda with an extra NVMe/sd* data disk had the *data disk* overwritten. The target is now derived from the running root filesystem (partitions, LVM, RAID, LUKS, Btrfs subvolumes); `--disk` overrides it, and roots spanning several disks require it. All disks are shown with the target marked before confirmation.
- **Ubuntu: no network after install**: the netplan file used `match: type: ethernet`, but netplan's `match` only accepts `name`, `macaddress` and `driver` and rejects unknown keys — with the other netplan files deleted and cloud-init networking disabled, nothing configured the NIC. Now matched by MAC address.
- **Multi-NIC hosts**: both paths applied the static IP to *every* Ethernet NIC (`Type=ether`), creating duplicate addresses. The configuration is now bound to the NIC's MAC address (falling back to all Ethernet NICs only when the source interface is not a physical NIC).
- **RHEL-family source systems (CentOS/Rocky/Alma)**: the GRUB entry was generated into `/boot/grub/grub.cfg`, which these systems do not read, so the host simply rebooted into the old OS. The config GRUB actually reads is regenerated (including the ESP on RHEL 7/8 UEFI), and the script verifies the entry exists before rebooting. The boot entry also loads XFS, Btrfs, LVM and RAID modules.
- **Gateways outside the subnet**: on-link routing was only used for /32 and /128; it is now used whenever the gateway lies outside the assigned subnet.
- **Containers**: OpenVZ/LXC/Docker are detected up front with a clear message instead of failing half-way.
- **Hosts without the nbd module** (e.g. Debian's cloud kernel) or without `qemu-nbd` (RHEL's qemu-img package): the Ubuntu path falls back to a raw image on loop devices. CentOS 7 now installs `qemu-img` and `gdisk`.
- **Password check** no longer depends on `grep -P`, which minimal systems lack (every password was rejected there).
- **Broken IPv6** is now disabled in the installed system too (previously only in the installer; the system picked it back up via router advertisements). IPv6 DNS servers are dropped when there is no working IPv6.
- **Route parsing** uses the `via`/`dev` keywords instead of column positions; the IPv6 default route must be on the same interface; temporary/deprecated IPv6 addresses are ignored; link-local gateways are probed with an interface scope.

Safety:

- **Ubuntu**: the image is now written only after the summary and countdown, with the running filesystem remounted read-only first and an immediate reboot afterwards. Previously the old system kept running for the countdown on top of the freshly written image.
- **Debian**: Ctrl+C during the countdown now restores normal booting. Previously the installer entry stayed the GRUB default, so the next reboot — whenever it happened — would start the installer and wipe the disk.
- Pre-flight checks before confirmation: free space in /boot (Debian) and /var/tmp (Ubuntu), disk size (and exact image size for Ubuntu), low-memory warning for the Debian installer.
- `--dns` values are validated.

Updates:

- Ubuntu 26.04 LTS (`-u 26`).
- Debian default changed from 12 to 13 (current stable; 12 is in LTS). Use `-d 12` for the previous default.
- Debian 11 reached end of life on 2026-08-31: a warning is shown, and the installer switches to archive.debian.org automatically once the release is removed from the live mirrors.
- Ubuntu images are verified against Ubuntu's published SHA256SUMS.
- New option `--disk /dev/XXX`.

## 2.2.0 (2026-06-15)

- Fixed Debian installer hang at "Loading additional components / Retrieving *.udeb" on hosts with broken IPv6: the script now probes actual IPv6 reachability and, if an address is present but unroutable (common on budget VPS), disables IPv6 for both the installer (`ipv6.disable=1` on the kernel cmdline) and the installed system — degrading cleanly to IPv4-only. Hosts with working IPv6 keep full dual-stack; IPv4-only hosts are unaffected
- Fixed Debian installer hang by adding an explicit mirror block (`mirror/http/hostname`, `directory`, `suite`) to both the preseed and the kernel command line — previously no mirror was specified, so the installer had no host to fetch udebs from
- Fixed `netcfg/get_nameservers` passing a space-separated DNS list (d-i treats it as a single token, breaking udeb-stage DNS); the installer now uses the first DNS, while the full list is still written into the installed system
- Added `netcfg/get_hostname` and `netcfg/get_domain` to prevent hidden prompts when DNS is unstable
- Made `preseed/late_command` robust: searches multiple known locations for `post-install.sh`, uses `&&` chaining so failures surface, and logs to `/var/log/osnova-postinstall.log` in the target system
- post-install.sh is now staged in multiple initrd locations so it survives regardless of d-i build layout
- Added `partman/early_command` to wipe pre-existing LVM/MD/partition signatures (`vgchange`, `pvremove`, `mdadm --stop`, `wipefs`) plus `partman-lvm/device_remove_lvm` and `partman-md/device_remove_md`, preventing silent partitioner hangs on previously-provisioned disks
- Switched GRUB default selection to the canonical `GRUB_DEFAULT=saved` + `grub-set-default`/`grub-reboot` method and forced `GRUB_DISABLE_SUBMENU=y`, so the installer entry boots reliably even when GRUB builds a submenu
- No user-facing CLI changes — fully compatible with v2.1.0 invocation

## 2.1.0 (2026-05-26)

- Fixed network detection on hosts with multi-IP interfaces (cloud VPS with main IP + alias addresses)
- Fixed mixed IPv4/IPv6 default routes pointing at different interfaces (`ip -4` / `ip -6` now used explicitly)
- Fixed disk detection to use awk exact-equality on the TYPE column instead of substring match
- Added wget `--tries=3 --timeout=30/60` to both Debian netboot and Ubuntu cloud image downloads
- Added qcow2 format pre-check via `qemu-img info` (catches HTML error pages saved as `.img`)
- Ubuntu image download no longer uses `--continue` — stale images from a different release URL are removed first
- Added IPv4 default-route guard: script now aborts cleanly if no default route is detected
- Added qemu-nbd settle delay between disconnect and connect
- Refactored systemd-networkd IPv6 block to use a single pre-built string instead of nested heredoc-in-command-substitution
- No user-facing CLI changes — fully compatible with v2.0.0 invocation

## 2.0.0 (2026-03-31)

- Added root privilege and x86_64 architecture pre-checks
- Added interactive confirmation prompt before disk erasure (`--force` to skip)
- Added `--version` / `-v` parameter
- Added password validation to reject shell-unsafe characters
- Upgraded random password generation to 20 characters with symbols
- Fixed preseed password injection to prevent shell expansion issues
- Fixed SSH port configuration to reliably write Port even when missing from sshd_config
- Fixed GRUB_DISABLE_OS_PROBER repeated append (now idempotent)
- Fixed disk detection fallback to exclude loop, nbd, ram, and zram devices
- Added Ubuntu cloud image integrity verification via qemu-img check
- Added IPv6 /128 on-link route support for both Debian and Ubuntu paths
- Improved cleanup trap to cover HUP/PIPE signals and temporary work directory
- Debian BBR configuration moved to dedicated sysctl.d file
- Debian SSH configuration now uses sshd_config.d override for reliability

## 1.0.0 (2026-03-25)

- Initial release
