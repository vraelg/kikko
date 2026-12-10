# Manual Install (Clunky, Boring, Auditable)

No wrapper installer, no phase-projection magic, no hidden state. Read `flake.nix`, `disko.nix`, and `configuration.nix` line-by-line (180 lines combined: 53 + 66 + 61), then run standard commands from a NixOS Minimal LiveUSB.

## 1. UEFI Preflight, Check Target Disk & Edit `# --- config.h ---`

```bash
test -d /sys/firmware/efi/efivars && echo "UEFI OK" || echo "STOP: booted in Legacy BIOS"
lsblk -o NAME,SIZE,MODEL,TRAN
vim disko.nix          # Set `disk = "/dev/..."` inside `# --- config.h ---` (WIPED by Disko)
vim flake.nix          # Set `hostName` (must match `configuration.nix`)
vim configuration.nix  # Set `hostName`, `timeZone`, `locale`, and `user`
```

## 2. Lock Inputs & Partition/Format/Mount with Locked `.#disko`

```bash
git init && git add -A
nix --experimental-features "nix-command flakes" flake lock
sudo nix --experimental-features "nix-command flakes" \
  run .#disko -- --mode destroy,format,mount ./disko.nix
```

## 3. Generate Hardware Config, Persist Flake & Install

```bash
sudo nixos-generate-config --no-filesystems --root /mnt
cp /mnt/etc/nixos/hardware-configuration.nix ./hardware-configuration.nix
# Set `includeHardwareConfig = true;` in `configuration.nix`, then persist the repo:
git add -A
sudo mkdir -p /mnt/etc/nixos
sudo cp -a . /mnt/etc/nixos/
sudo nixos-install --flake /mnt/etc/nixos#myhost
sudo nixos-enter --root /mnt -c 'passwd admin'

# Clean teardown before reboot (mandatory for ZFS `zpool export rpool` and good hygiene everywhere):
sync
sudo umount -R /mnt
sudo cryptsetup close crypted-root   # For ZFS: `sudo zpool export rpool` instead
sudo reboot
```

## 4. Offline LiveUSB Rescue (Zero Internet)

When booting a stock NixOS Minimal LiveUSB with **no network** (`disko` is not pre-installed), unlock and mount `/mnt` directly (adjust if using `ext4-luks2`, `xfs-thin-lvm`, or `zfs-native` — see `flake.lib.brickCatalog.foundation.diskoModules.<layout>.recovery`):

```bash
test -d /sys/firmware/efi/efivars && echo UEFI || echo LEGACY-BIOS
lsblk -f && ls -la /dev/disk/by-partlabel/

# Unlock LUKS2 + Btrfs default layout:
sudo cryptsetup open --allow-discards /dev/disk/by-partlabel/disk-main-luks crypted-root
sudo mount -t btrfs -o subvol=@,compress=zstd:3,noatime /dev/mapper/crypted-root /mnt
sudo mkdir -p /mnt/{home,nix,var/log,.snapshots,boot}
sudo mount -t btrfs -o subvol=@home,compress=zstd:3,noatime,nodev,nosuid /dev/mapper/crypted-root /mnt/home
sudo mount -t btrfs -o subvol=@nix,compress=zstd:3,noatime,nodev,nosuid /dev/mapper/crypted-root /mnt/nix
sudo mount -t btrfs -o subvol=@var_log,compress=zstd:3,noatime,nodev,nosuid,noexec /dev/mapper/crypted-root /mnt/var/log
sudo mount -t btrfs -o subvol=@snapshots,compress=zstd:3,noatime,nodev,nosuid,noexec /dev/mapper/crypted-root /mnt/.snapshots
sudo mount -t vfat -o fmask=0077,dmask=0077,nodev,nosuid,noexec,flush /dev/disk/by-partlabel/disk-main-esp /mnt/boot
findmnt -R /mnt

# Enter installed system offline:
sudo nixos-enter --root /mnt
# Common offline repairs inside chroot:
#   /nix/var/nix/profiles/system-<N>-link/bin/switch-to-configuration boot   # roll back generation
#   NIXOS_INSTALL_BOOTLOADER=1 /nix/var/nix/profiles/system/bin/switch-to-configuration boot
#   faillock --user admin --reset && passwd admin                           # reset PAM lockout / password
#   journalctl -D /var/log/journal -b -1 -p err                             # inspect failed boot logs

# Clean teardown after exiting chroot:
sync && sudo umount -R /mnt && sudo cryptsetup close crypted-root
```

## 5. Snap On Bricks (Only What You Trust After Reading)

Once booted into your boring encrypted TTY, pick individual bricks from Kikko — either by uncommenting `inputs.kikko` in `flake.nix`, copying a standalone `bricks/<name>.nix` file into `./bricks/` and adding its basename to `bricks = [ ... ];` in `flake.nix`'s `# --- config.h ---`, or generating a verified vendored tree offline with `janet ./scripts/kikko-brick.janet emit`:

- `polkit-ban` — disable Polkit and ban `-polkit-[0-9]` from the runtime closure
- `mounts-softpanorama` — `/proc` `hidepid=2`, `/dev/shm` + `/tmp` + `/var/tmp` `noexec,nosuid,nodev`, fail-closed `input` group guard
- `pam-hardening` — `faillock`, `allowNullPassword = false`, `securetty`, `wheel`-only `su`, `umask 0027`, `core = 0`, zero-timeout `sudo`
- `wifi-iwd-impala` — Polkit-free `iwd` (full MAC randomization) + `impala` TUI + hardened `dhcpcd`
- `net-dnscrypt-nftables` — `dnscrypt-proxy` (fail-closed direct port-53 reject) + default-deny `nftables` + client-only NTS `chrony`
- `ssh-sftp-airlock` — closed-by-default hardened `sshd` (ML-KEM-768/sntrup761 PQ KEX, `DisableForwarding`) + sandboxed chrooted `sshd-sftp`
- `kernel-hardened` — pinned `anthraxx/linux-hardened` + PlagueOS/KSPP Kconfig + `security.lsm` Lockdown + reproducible signing modes (also requires `lib/kernels.nix` + `modules/kernel/kconfig.nix` when vendored)
- `desktop-hyprland-seatd` — Polkit-free `seatd` + Hyprland + PipeWire + `fnott` + `/etc/kikko/hypr-vm-borders.conf` (launch from TTY with `kikko-hyprland`)
- `vm-isolated-host` — per-VM static UIDs + per-VM `vhost-device-vsock` UDS/`SO_PEERCRED` (zero `/dev/vhost-vsock`) + bounded `virtiofsd` (`sharedDir` guards + RO option) + rootless `passt` + hardened QEMU (`x86_64`/`aarch64`) + egress cage
- `vm-gui-wayland` — Host per-VM UDS Wayland bridge (isolated `kikko-wp-*` `waypipe --no-gpu` UID + `kikko-wayland-relay --secctx/--no-gpu/xdg anti-spoof` + rate-capped `kikko-vsock-gate` + `kikko-gui-clip` + audio/FIDO2/strict SSRF URL gate; flake-linked or custom `packages.*`)
- `vm-app-guests` — declarative NixOS GUI App VMs (Antigravity, Firefox, LibreOffice, Dev Sandbox) over isolated per-VM `vhost-user` vsock with per-Guest `allowUnfreePackages` allowlists (flake-linked or custom `packages.*`)
