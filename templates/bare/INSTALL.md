# Manual Install (Clunky, Boring, Auditable)

No wrapper installer, no phase-projection magic, no hidden state. Read `flake.nix`, `disko.nix`, and `configuration.nix` line-by-line (~179 lines combined), then run three standard commands from a NixOS Minimal LiveUSB.

## 1. Check Your Target Disk & Edit `disko.nix`

```bash
lsblk -o NAME,SIZE,MODEL,TRAN
vim disko.nix          # Set `device = "/dev/..."` — Disko WIPES this disk
vim configuration.nix  # Set hostName, timeZone, locale, and username
```

## 2. Partition, Format & Mount with Disko

```bash
sudo nix --experimental-features "nix-command flakes" \
  run github:nix-community/disko -- --mode destroy,format,mount ./disko.nix
```

## 3. Generate Hardware Config & Install

```bash
sudo nixos-generate-config --no-filesystems --root /mnt
cp /mnt/etc/nixos/hardware-configuration.nix ./hardware-configuration.nix
# Uncomment `./hardware-configuration.nix` in `configuration.nix`, then:
git init && git add -A
sudo nixos-install --flake .#myhost
sudo nixos-enter --root /mnt -c 'passwd admin'
sudo reboot
```

## 4. Snap On Bricks (Only What You Trust After Reading)

Once booted into your boring encrypted TTY, pick individual bricks from Kikko (either by uncommenting `inputs.kikko` in `flake.nix` or by literally copying a single `bricks/<name>.nix` file into this repo and editing it yourself):

- `polkit-ban` — ban Polkit from the runtime closure
- `mounts-softpanorama` — `/proc` `hidepid=2`, `noexec`/`nosuid`/`nodev` mounts, `input`/`proc` group guards
- `pam-hardening` — `faillock`, `securetty`, `wheel`-only `su`, `umask 0027`
- `wifi-iwd-impala` — Polkit-free `iwd` + `impala` TUI + `dhcpcd`
- `net-dnscrypt-nftables` — `dnscrypt-proxy` + default-deny `nftables` + `chrony` NTS
- `ssh-sftp-airlock` — closed-by-default hardened `sshd` + chrooted `sshd-sftp`
- `kernel-hardened` — pinned `anthraxx/linux-hardened` + PlagueOS/KSPP Kconfig + Lockdown LSM
- `desktop-hyprland-seatd` — Polkit-free `seatd` + Hyprland + PipeWire
- `vm-isolated-host` — per-VM static UIDs + sandboxed `virtiofsd` + rootless `passt` + QEMU isolation template
- `vm-gui-wayland` — Host `AF_VSOCK` Wayland bridge (`kikko-wayland-relay --no-clipboard` + `waypipe` + `kikko-vsock-gate` + audio/FIDO2/URL gate)
- `vm-app-guests` — declarative NixOS GUI App VMs (Antigravity, Firefox) over `AF_VSOCK` with scoped per-Guest `allowUnfree`
