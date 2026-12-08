# Kikko Pick-n-Pull Brick Catalog ("Tailwind CSS for NixOS")

Kikko is designed like a **junkyard of small, boring, auditable NixOS bricks** rather than a mandatory framework. Start with a clunky ~176-line bare NixOS flake ([`templates/bare/`](../templates/bare/INSTALL.md)), audit one file at a time, and either:

1. **Import it from the flake**: `inputs.kikko.nixosModules.<brick>` (or `inputs.kikko.diskoModules.<layout>`), **or**
2. **Steal the single file**: `cp bricks/<brick>.nix ./` into your own repository and delete Kikko from `flake.nix` altogether.

Every brick uses **only standard NixOS module arguments** (`{ config, lib, pkgs, ... }:`), **zero `kikkoVars`**, **zero `specialArgs`**, **zero external templating engines**, and is verified standalone on a bare `nixosSystem` in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).

---

## 1. Bare Starter Template (`flake.templates.bare`)

```bash
mkdir my-nixos && cd my-nixos
nix --experimental-features "nix-command flakes" flake init -t github:vraelg/kikko#bare
```

| File | LoC | Contents |
| :--- | ---: | :--- |
| [`templates/bare/flake.nix`](../templates/bare/flake.nix) | 56 | Plain `nixpkgs` + `disko` + commented optional `kikko` input & brick slots |
| [`templates/bare/disko.nix`](../templates/bare/disko.nix) | 70 | Plain 4K LUKS2 Argon2id + Btrfs (`--csum xxhash`) + GPT ESP |
| [`templates/bare/configuration.nix`](../templates/bare/configuration.nix) | 50 | Stock Linux `6.18` LTS (`mkDefault`), GRUB2 EFI, TTY-only, `vim`, `git`, `admin` user, `sshd` off |
| [`templates/bare/INSTALL.md`](../templates/bare/INSTALL.md) | 43 | Clunky 3-step manual install (`lsblk` → `disko` → `nixos-install` → `reboot`) |

---

## 2. Standalone NixOS Utility Bricks (`flake.nixosModules.*`)

Importing any brick enables its safe defaults (`enable = true` by default); configure or toggle it via plain `kikko.bricks.<camelName>.*` options.

| Flake Output (`nixosModules.*`) | File | LoC | Copy-Paste Standalone? | What It Provides |
| :--- | :--- | ---: | :---: | :--- |
| **`polkit-ban`** | [`bricks/polkit-ban.nix`](../bricks/polkit-ban.nix) | 46 | Yes | Disables `security.polkit` and bans `-polkit-` from the runtime system closure (`system.forbiddenDependenciesRegexes`). |
| **`mounts-softpanorama`** | [`bricks/mounts-softpanorama.nix`](../bricks/mounts-softpanorama.nix) | 125 | Yes | `/proc` `hidepid=2,gid=proc`, `/dev/shm` & `/tmp` `noexec,nosuid,nodev`, plus build-time `input`/`proc` group-ban assertions. |
| **`pam-hardening`** | [`bricks/pam-hardening.nix`](../bricks/pam-hardening.nix) | 216 | Yes | `pam_faillock`, `pam_faildelay`, `pam_securetty` (deny root console), `wheel`-only `su`, `umask 0027`, `yescrypt`/`sha512`, opt-in `pwquality`/`u2f`. |
| **`wifi-iwd-impala`** | [`bricks/wifi-iwd-impala.nix`](../bricks/wifi-iwd-impala.nix) | 118 | Yes | Polkit-free Omarchy-style `iwd` + `impala` TUI + least-privilege `kikko-wifi` D-Bus group (keeps desktop users out of `wheel`) + MAC randomization + hardened `dhcpcd`. |
| **`net-dnscrypt-nftables`** | [`bricks/net-dnscrypt-nftables.nix`](../bricks/net-dnscrypt-nftables.nix) | 186 | Yes | Local encrypted DNS (`dnscrypt-proxy` on `127.0.0.1:53`), NTS `chrony`, composable `networking.nftables.tables.kikko_filter` default-deny firewall, optional IPv6 disable, Ethernet MAC randomization. |
| **`ssh-sftp-airlock`** | [`bricks/ssh-sftp-airlock.nix`](../bricks/ssh-sftp-airlock.nix) | 202 | Yes | Closed-by-default hardened `sshd` (`wantedBy = []`, >=4096-bit filtered `/etc/ssh/moduli`, modern KEX/AEAD, `UsePAM no`) + opt-in mutually exclusive chrooted `sshd-sftp.service`. |
| **`kernel-hardened`** | [`bricks/kernel-hardened.nix`](../bricks/kernel-hardened.nix) | 227 | Uses `lib/kernels.nix` + `kconfig.nix` | Pinned upstream `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + PlagueOS/KSPP Kconfig whittling + Lockdown LSM + hardened sysctls (`perf_event_paranoid=3`, `unprivileged_userns_clone=0` default) + modprobe blacklists; byte-identical `.drvPath` to `packages.x86_64-linux.kernel-host-btrfs`. |
| **`desktop-hyprland-seatd`** | [`bricks/desktop-hyprland-seatd.nix`](../bricks/desktop-hyprland-seatd.nix) | 125 | Yes | Polkit-free `seatd` + `Hyprland` (`withUWSM = false`, zero display manager) + `PipeWire` (`rtkit = false` default) + `xdg-desktop-portal-hyprland` + lean Wayland toolkit (`foot`, `fuzzel`, `waybar`, `fnott`, `swaybg`, `hyprlock`). |
| **`vm-isolated-host`** | [`bricks/vm-isolated-host.nix`](../bricks/vm-isolated-host.nix) | 273 | Yes | Privilege-separated Host KVM primitives: static per-VM locked UIDs, namespace-sandboxed `virtiofsd --sandbox=namespace --seccomp=kill`, `PrivatePIDs`/`~io_uring_*`/offline `IPAddressDeny=any` QEMU units, and composable `networking.nftables.tables.kikko_vm_egress` RFC1918/loopback/CGNAT egress cage. |

---

## 3. Standalone Disko Storage Bricks (`flake.diskoModules.*`)

Drop any one of these alongside `disko.nixosModules.disko` and set `kikko.disko.disk = "/dev/...";`:

| Flake Output (`diskoModules.*`) | File | LoC | Layout |
| :--- | :--- | ---: | :--- |
| **`btrfs-luks2`** | [`bricks/disko/btrfs-luks2.nix`](../bricks/disko/btrfs-luks2.nix) | 128 | 4K LUKS2 Argon2id + Btrfs (`--csum xxhash`, `zstd:3`) with `@`, `@home`, `@nix`, `@var_log`, `@snapshots` + `0077` ESP. |
| **`ext4-luks2`** | [`bricks/disko/ext4-luks2.nix`](../bricks/disko/ext4-luks2.nix) | 97 | Minimal 4K LUKS2 Argon2id + Ext4 + `0077` ESP. |
| **`xfs-thin-lvm`** | [`bricks/disko/xfs-thin-lvm.nix`](../bricks/disko/xfs-thin-lvm.nix) | 170 | 4K LUKS2 Argon2id + LVM2 thin-pool + `dmeventd` + XFS `root`/`home`/`nix`/`var_log` LVs. |
| **`zfs-native`** | [`bricks/disko/zfs-native.nix`](../bricks/disko/zfs-native.nix) | 150 | Native OpenZFS `aes-256-gcm` (`ashift=12`, `zstd`, `forceImportRoot = false`) with `root`/`home`/`nix`/`var/log` datasets. |

---

## 4. Standalone Static-PIE Rust Boundary Tools (`flake.packages.<sys>.*`)

Exported individually for both **`x86_64-linux`** and **`aarch64-linux`** with zero external crates and **`allowedReferences = []`** (a single static-PIE `musl` ELF binary with zero `/nix/store` runtime dependencies — usable on NixOS, Void, Alpine, or Debian alike):

```bash
nix build github:vraelg/kikko#kikko-fido2-broker
file ./result/bin/kikko-fido2-broker   # static-pie linked, zero shared libraries
```

| Package | Source LoC | Role |
| :--- | ---: | :--- |
| **`kikko-fido2-broker`** | 2,165 | Host CTAPHID/CBOR FIDO2 hardware-key mediator over `AF_VSOCK` |
| **`kikko-fido2-guest`** | 505 | Guest `uhid` virtual FIDO2/CTAPHID client over `AF_VSOCK` |
| **`kikko-wayland-relay`** | 1,395 | Host Wayland `wp_security_context_v1` / `SCM_RIGHTS` relay for `waypipe` |
| **`kikko-vsock-gate`** | 772 | Host `AF_VSOCK` URL/clipboard broker and explicit transfer gate |
| **`kikko-guest-ipc`** | 1,193 | Guest `AF_VSOCK` IPC helper (URL opener, clipboard bridge, live TTY resize) |
| **`kikko-serial-hub`** | 480 | Multi-client Unix-socket serial console hub for VM `ttyS0` |
| **`kikko-mcast-join`** | 336 | Minimal multicast group join helper for isolated LAN discovery |

---

## 5. Progressive Composition Recipe ("Glomming Bricks Together")

Start from `nix flake init -t github:vraelg/kikko#bare` and layer bricks strictly as your audit confidence grows:

```nix
# Inside your own bare flake.nix `modules = [ ... ];`:
modules = [
  disko.nixosModules.disko
  kikko.diskoModules.btrfs-luks2
  ./configuration.nix

  # Layer 1 — Core OS hardening (Polkit-free, hidepid=2, PAM, encrypted DNS + nftables, closed SSH):
  kikko.nixosModules.polkit-ban
  kikko.nixosModules.mounts-softpanorama
  kikko.nixosModules.pam-hardening
  kikko.nixosModules.net-dnscrypt-nftables
  kikko.nixosModules.ssh-sftp-airlock

  # Layer 2 — Polkit-free Omarchy-style Wi-Fi & Wayland desktop:
  kikko.nixosModules.wifi-iwd-impala
  kikko.nixosModules.desktop-hyprland-seatd

  # Layer 3 — Hardened Linux 6.18.63 LTS kernel + isolated QEMU/KVM sandboxes:
  kikko.nixosModules.kernel-hardened
  kikko.nixosModules.vm-isolated-host

  {
    kikko.disko.disk = "/dev/nvme0n1";
    kikko.bricks.mountsSoftpanorama.banInputGroupUsers = [ "admin" ];
    kikko.bricks.wifiIwdImpala.users                   = [ "admin" ];
    kikko.bricks.desktopHyprlandSeatd.users            = [ "admin" ];
    # Required only when running unprivileged `virtiofsd --sandbox=namespace` / `passt`:
    kikko.bricks.kernelHardened.allowUnprivilegedUserns = true;
    kikko.bricks.vmIsolatedHost.vms.sandbox = {
      uid       = 10100;
      sharedDir = "/home/admin/workspaces/sandbox";
      offline   = true;
    };
  }
];
```

*(This exact 9-brick composition on `templates/bare` is continuously verified against real Nixpkgs in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).)*
