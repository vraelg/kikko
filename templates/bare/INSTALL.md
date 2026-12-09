# Manual Install (Clunky, Boring, Auditable)

No wrapper installer, no phase-projection magic, no hidden state. Read `flake.nix`, `disko.nix`, and `configuration.nix` line-by-line (~185 lines combined), then run standard commands from a NixOS Minimal LiveUSB.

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
# Uncomment `./hardware-configuration.nix` in `configuration.nix`, then persist the repo:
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

Once booted into your boring encrypted TTY, pick individual bricks from Kikko (either by uncommenting `inputs.kikko` in `flake.nix` or by copying a single `bricks/<name>.nix` file into `./bricks/` and editing `# --- config.h ---` yourself):

- `polkit-ban` — ban Polkit from the runtime closure
- `mounts-softpanorama` — `/proc` `hidepid=2`, `noexec`/`nosuid`/`nodev` mounts, fail-closed `input` group guard
- `pam-hardening` — `faillock`, `securetty`, `wheel`-only `su`, `umask 0027`, `core = 0`, zero-timeout `sudo`
- `wifi-iwd-impala` — Polkit-free `iwd` + `impala` TUI + `dhcpcd`
- `net-dnscrypt-nftables` — `dnscrypt-proxy` + default-deny `nftables` + client-only NTS `chrony`
- `ssh-sftp-airlock` — closed-by-default hardened `sshd` + sandboxed chrooted `sshd-sftp`
- `kernel-hardened` — pinned `anthraxx/linux-hardened` + PlagueOS/KSPP Kconfig + `security.lsm` Lockdown
- `desktop-hyprland-seatd` — Polkit-free `seatd` + Hyprland + PipeWire + `fnott`
- `vm-isolated-host` — per-VM static UIDs + sandboxed `virtiofsd` + rootless `passt` + QEMU isolation template
- `vm-gui-wayland` — Host `AF_VSOCK` Wayland bridge (`kikko-wayland-relay` + `waypipe` + `kikko-vsock-gate` + audio/FIDO2/URL gate)
- `vm-app-guests` — declarative NixOS GUI App VMs (Antigravity, Firefox, LibreOffice, Dev Sandbox) over `AF_VSOCK` with per-Guest `allowUnfreePackages`
