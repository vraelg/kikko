# Kikko Pick-n-Pull Brick & Appliance Catalog

Kikko is organized as a collection of small, independent, auditable NixOS modules and transparent appliance recipes rather than a mandatory framework. Start with a plain ~179-line encrypted NixOS flake ([`templates/bare/`](../templates/bare/INSTALL.md)), read one module at a time, and either:

1. **Import it from the flake**: `inputs.kikko.nixosModules.<brick>` (or `inputs.kikko.diskoModules.<layout>`), **or**
2. **Steal the single file**: `cp bricks/<brick>.nix ./` into your own repository and delete Kikko from `flake.nix` altogether.

Every brick uses **only standard NixOS module arguments** (`{ config, lib, pkgs, ... }:`), **zero `kikkoVars`**, **zero `specialArgs`**, **zero external templating engines**, and is verified on a bare `nixosSystem` in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).

### Normalized `# --- config.h ---` Copy-Paste & Patch Convention

Starter files (`templates/bare/*.nix`), Disko layouts (`bricks/disko/*.nix`), and normalized bricks place all scalar/list defaults inside a flat, single-line `# --- config.h ---` ... `# --- /config.h ---` table at the top of the file. When vendoring a brick into `/etc/nixos/bricks/`, either a human or a dumb line-based CLI patches that header directly — keeping `configuration.nix` free of remote `kikko.bricks.*` clutter and ensuring `./disko.nix` always carries the real target disk when running standalone `disko --mode mount ./disko.nix` from a LiveUSB.

---

## 1. Bare Starter Template (`flake.templates.bare`)

```bash
mkdir my-nixos && cd my-nixos
nix --experimental-features "nix-command flakes" flake init -t github:vraelg/kikko#bare
```

| File | LoC | Contents |
| :--- | ---: | :--- |
| [`templates/bare/flake.nix`](../templates/bare/flake.nix) | 59 | Plain `nixpkgs` + `disko` + commented optional `kikko` input & brick slots |
| [`templates/bare/disko.nix`](../templates/bare/disko.nix) | 70 | Plain 4K LUKS2 Argon2id + Btrfs (`--csum xxhash`) + GPT ESP |
| [`templates/bare/configuration.nix`](../templates/bare/configuration.nix) | 50 | Stock Linux `6.18` LTS (`mkDefault`), GRUB2 EFI, TTY-only, `vim`, `git`, `admin` user, `sshd` off |
| [`templates/bare/INSTALL.md`](../templates/bare/INSTALL.md) | 45 | Manual 3-step install (`lsblk` → `disko` → `nixos-install` → `reboot`) |

---

## 2. Standalone NixOS Utility Bricks (`flake.nixosModules.*`)

Importing any brick enables its safe defaults (`enable = true` by default); configure or toggle it via plain `kikko.bricks.<camelName>.*` options.

| Flake Output (`nixosModules.*`) | File | LoC | Copy-Paste Standalone? | What It Provides |
| :--- | :--- | ---: | :---: | :--- |
| **`polkit-ban`** | [`bricks/polkit-ban.nix`](../bricks/polkit-ban.nix) | 46 | Yes | Disables `security.polkit` and bans `-polkit-` from the runtime system closure (`system.forbiddenDependenciesRegexes`). |
| **`mounts-softpanorama`** | [`bricks/mounts-softpanorama.nix`](../bricks/mounts-softpanorama.nix) | 125 | Yes | `/proc` `hidepid=2,gid=proc`, `/dev/shm` & `/tmp` `noexec,nosuid,nodev`, plus build-time `input`/`proc` group-ban assertions. |
| **`pam-hardening`** | [`bricks/pam-hardening.nix`](../bricks/pam-hardening.nix) | 216 | Yes | `pam_faillock`, `pam_faildelay`, `pam_securetty` (deny root console), `wheel`-only `su`, `umask 0027`, `yescrypt`/`sha512`, opt-in `pwquality`/`u2f`. |
| **`wifi-iwd-impala`** | [`bricks/wifi-iwd-impala.nix`](../bricks/wifi-iwd-impala.nix) | 118 | Yes | Polkit-free `iwd` + `impala` TUI + least-privilege `kikko-wifi` D-Bus group (keeps desktop users out of `wheel`) + MAC randomization + hardened `dhcpcd`. |
| **`net-dnscrypt-nftables`** | [`bricks/net-dnscrypt-nftables.nix`](../bricks/net-dnscrypt-nftables.nix) | 186 | Yes | Local encrypted DNS (`dnscrypt-proxy` on `127.0.0.1:53`), NTS `chrony`, composable `networking.nftables.tables.kikko_filter` default-deny firewall, optional IPv6 disable, Ethernet MAC randomization. |
| **`ssh-sftp-airlock`** | [`bricks/ssh-sftp-airlock.nix`](../bricks/ssh-sftp-airlock.nix) | 202 | Yes | Closed-by-default hardened `sshd` (`wantedBy = []`, >=4096-bit filtered `/etc/ssh/moduli`, modern KEX/AEAD, `UsePAM no`) + opt-in mutually exclusive chrooted `sshd-sftp.service`. |
| **`kernel-hardened`** | [`bricks/kernel-hardened.nix`](../bricks/kernel-hardened.nix) | 227 | Uses `lib/kernels.nix` + `kconfig.nix` | Pinned upstream `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + PlagueOS/KSPP Kconfig whittling + Lockdown LSM + hardened sysctls (`perf_event_paranoid=3`, `unprivileged_userns_clone=0` default) + modprobe blacklists; byte-identical `.drvPath` to `packages.x86_64-linux.kernel-host-btrfs`. |
| **`desktop-hyprland-seatd`** | [`bricks/desktop-hyprland-seatd.nix`](../bricks/desktop-hyprland-seatd.nix) | 125 | Yes | Polkit-free `seatd` + `Hyprland` (`withUWSM = false`, zero display manager) + `PipeWire` (`rtkit = false` default) + `xdg-desktop-portal-hyprland` + lean Wayland toolkit (`foot`, `fuzzel`, `waybar`, `fnott`, `swaybg`, `hyprlock`). |
| **`vm-isolated-host`** | [`bricks/vm-isolated-host.nix`](../bricks/vm-isolated-host.nix) | 397 | Yes | Privilege-separated Host KVM primitives: static per-VM locked UIDs, namespace-sandboxed `virtiofsd --sandbox=namespace --seccomp=kill` (with userns UID/GID squashing), unprivileged `passt` (`--no-map-gw --map-host-loopback none`), `vhost-vsock-pci`, `PrivatePIDs`/`~io_uring_*`/offline `IPAddressDeny=any` QEMU units, and composable `networking.nftables.tables.kikko_vm_egress` RFC1918/loopback/CGNAT/multicast egress cage (preserving Host `127.0.0.1:53` DNS for `passt`). |
| **`vm-gui-wayland`** | [`bricks/vm-gui-wayland.nix`](../bricks/vm-gui-wayland.nix) | 442 | Uses `pkgs/ipc-helpers.nix` (or `packages.*`) | Host-side CID-pinned `AF_VSOCK` GUI bridge (`systemd --user` units): `kikko-wayland-relay` (`--secctx` + `--no-clipboard` default) + `waypipe client` + `kikko-vsock-gate`, plus optional mediated PipeWire-Pulse audio, `kikko-fido2-broker` (CTAPHID/CBOR with Fuzzel touch confirmation), Deny-first `OPEN_URL` gate, and `kikko-gui-bridge`. |
| **`vm-app-guests`** | [`bricks/vm-app-guests.nix`](../bricks/vm-app-guests.nix) | 637 | Composes `vm-isolated-host` + `vm-gui-wayland` | Declarative NixOS GUI App VMs built directly from standard `nixpkgs` (`guestPkgs.nixos` + zstd SquashFS `/nix/store`) with **per-App scoped `allowUnfree`** (Host stays 100% free while proprietary apps like Google Antigravity run in isolated KVM Guests), `waypipe --vsock` autostart, `kikko-guest-ipc`, `kikko-fido2-guest`, Fuzzel `.desktop` launchers, and narrow Polkit-free `kikko-app-launch`. |

---

## 3. Two-Realm Pure-JSON Catalog & Transparent Appliances (`flake.lib.brickCatalog`)

[`bricks/appliances.nix`](../bricks/appliances.nix) (`schemaVersion = 2`) splits the catalog into two explicit architectural realms — **`foundation`** (bare-metal Host OS plumbing + Disko layouts with LiveUSB recovery specs) and **`isolation`** (VM containment bricks, static-PIE Rust tools, and an open **`containedApps`** Guest catalog) — plus **`bootstrapContract`** (`zeroCostAbstraction = true`, `installedBootstrapperOnHost = false`) and 5 transparent **appliance recipes**.

Appliances are **pure JSON-serializable data manifests** — never opaque NixOS meta-modules. A CLI bootstrapper (such as the planned KikkoScript `kk` wizard) reads `nix eval --json github:vraelg/kikko#lib.brickCatalog` and materializes flat, self-owned NixOS files (`flake.nix`, `disko.nix`, `configuration.nix`, `RECOVERY.md`) into `/mnt/etc/nixos/`, then disappears from the target Host.

```bash
nix eval --json github:vraelg/kikko#lib.brickCatalog \
  | jq '{foundation: (.foundation.bricks | keys), isolation: (.isolation.bricks | keys), apps: (.isolation.containedApps | keys), appliances: (.appliances | keys)}'
```

### Open Contained Application Catalog (`isolation.containedApps`)

Ancillary applications live strictly in the `isolation` realm as declarative KVM Guest definitions — never bare-metal Host packages:

| Contained App | UID / CID | Scoped `allowUnfree` | Network / Peripherals | Role |
| :--- | :--- | :---: | :--- | :--- |
| **`antigravity`** | `10200` / `200` | **Yes (Guest-only)** | `passt` + RFC1918 cage, `~/Projects` virtiofs, explicit clipboard | Google Antigravity agentic IDE over `AF_VSOCK` `waypipe` |
| **`firefox`** | `10201` / `201` | No | `passt` + RFC1918 cage, mediated PipeWire audio + CTAPHID FIDO2 | Isolated Wayland browser with hardware security keys |
| **`libreoffice`** | `10202` / `202` | No | **Offline** (`IPAddressDeny=any`, zero NIC), `~/Documents` virtiofs | Air-gapped document/spreadsheet suite |
| **`dev-sandbox`** | `10203` / `203` | No | `passt` + RFC1918 cage, `~/workspaces/dev` virtiofs, `Deny`-first URL gate | Isolated terminal/editor (`foot`, `neovim`, `git`, `tmux`) Guest |

### Transparent Appliance Recipes (`appliances.*`)

| Appliance | Default Disko | Foundation Bricks | Isolation Bricks | Default Contained Apps |
| :--- | :--- | :--- | :--- | :--- |
| **`bare`** | `btrfs-luks2` | *(none)* | *(none)* | *(none)* |
| **`server-airlock`** | `ext4-luks2` | `polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `net-dnscrypt-nftables`, `ssh-sftp-airlock` | *(none)* | *(none)* |
| **`laptop-minimal`** | `btrfs-luks2` | `polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `net-dnscrypt-nftables`, `wifi-iwd-impala`, `desktop-hyprland-seatd` | *(none)* | *(none)* |
| **`hypervisor-minimal`** | `btrfs-luks2` | `laptop-minimal` foundation | `vm-isolated-host` | *(none)* |
| **`app-hypervisor`** | `btrfs-luks2` | `laptop-minimal` foundation | `vm-isolated-host`, `vm-gui-wayland`, `vm-app-guests` | `antigravity`, `firefox` |

*(All 5 materialized appliances, all 4 `containedApps` package references, and all 4 Disko LiveUSB recovery mount specs are continuously verified against real Nixpkgs in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).)*

---

## 4. Standalone Disko Storage Bricks & LiveUSB Recovery (`foundation.diskoModules.*`)

Drop any one of these alongside `disko.nixosModules.disko` and set `kikko.disko.disk = "/dev/...";`. Each entry in `flake.lib.brickCatalog.foundation.diskoModules.<name>.recovery` carries verified LiveUSB rescue commands (`disko --mode mount ./disko.nix` plus offline `cryptsetup`/`lvm`/`zpool` + `mount` sequences matching the real NixOS `fileSystems` configuration):

| Flake Output (`diskoModules.*`) | File | LoC | Layout & LiveUSB Unlock |
| :--- | :--- | ---: | :--- |
| **`btrfs-luks2`** | [`bricks/disko/btrfs-luks2.nix`](../bricks/disko/btrfs-luks2.nix) | 128 | 4K LUKS2 (`disk-main-luks` → `crypted-root`) + Btrfs (`--csum xxhash`, `zstd:3`) `@`/`@home`/`@nix`/`@var_log`/`@snapshots` + `0077` ESP (`disk-main-esp`). |
| **`ext4-luks2`** | [`bricks/disko/ext4-luks2.nix`](../bricks/disko/ext4-luks2.nix) | 97 | Minimal 4K LUKS2 (`disk-main-luks` → `crypted-root`) + Ext4 `/` + `0077` ESP (`disk-main-esp`). |
| **`xfs-thin-lvm`** | [`bricks/disko/xfs-thin-lvm.nix`](../bricks/disko/xfs-thin-lvm.nix) | 170 | 4K LUKS2 (`disk-main-luks` → `crypted-root`) + LVM2 `vg0`/`thinpool` (`vgchange -ay vg0`) + XFS `root`/`home`/`nix`/`var_log` LVs + `0077` ESP. |
| **`zfs-native`** | [`bricks/disko/zfs-native.nix`](../bricks/disko/zfs-native.nix) | 150 | Native OpenZFS `rpool` (`zpool import -f -R /mnt -N rpool && zfs load-key rpool`, `aes-256-gcm`, `ashift=12`, `zstd`) `root`/`home`/`nix`/`var/log` + `0077` ESP. |

---

## 5. Standalone Static-PIE Rust Boundary Tools (`flake.packages.<sys>.*`)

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
| **`kikko-vsock-gate`** | 772 | Host `AF_VSOCK` CID-pinned socket/exec gate |
| **`kikko-guest-ipc`** | 1,193 | Guest `AF_VSOCK` IPC helper (URL opener, clipboard bridge, audio proxy, app launch) |
| **`kikko-serial-hub`** | 480 | Multi-client Unix-socket serial console hub for VM `ttyS0` |
| **`kikko-mcast-join`** | 336 | Minimal multicast group join helper for isolated LAN discovery |

---

## 6. Progressive Composition Recipe (`app-hypervisor`: Hardened Host + Isolated Antigravity & Firefox App VMs)

Start from `nix flake init -t github:vraelg/kikko#bare` and layer bricks strictly as your audit confidence grows. Note how `allowUnfree = true` is scoped **exclusively** to the `antigravity` Guest VM while the Host stays 100% free, Polkit-free, and compiler-free:

```nix
# Inside your own bare flake.nix `modules = [ ... ];`:
modules = [
  disko.nixosModules.disko
  kikko.diskoModules.btrfs-luks2
  ./configuration.nix

  # Layer 1 — Core Host hardening (Polkit-free, hidepid=2, PAM, encrypted DNS + nftables, closed SSH):
  kikko.nixosModules.polkit-ban
  kikko.nixosModules.mounts-softpanorama
  kikko.nixosModules.pam-hardening
  kikko.nixosModules.net-dnscrypt-nftables
  kikko.nixosModules.ssh-sftp-airlock

  # Layer 2 — Polkit-free Wi-Fi & Wayland desktop:
  kikko.nixosModules.wifi-iwd-impala
  kikko.nixosModules.desktop-hyprland-seatd

  # Layer 3 — Hardened Linux 6.18.63 LTS kernel + isolated QEMU/KVM + Wayland GUI App VMs:
  kikko.nixosModules.kernel-hardened
  kikko.nixosModules.vm-isolated-host
  kikko.nixosModules.vm-gui-wayland
  kikko.nixosModules.vm-app-guests

  {
    kikko.disko.disk = "/dev/nvme0n1";
    kikko.bricks.mountsSoftpanorama.banInputGroupUsers = [ "admin" ];
    kikko.bricks.wifiIwdImpala.users                   = [ "admin" ];
    kikko.bricks.desktopHyprlandSeatd.users            = [ "admin" ];
    kikko.bricks.vmAppGuests.users                     = [ "admin" ];

    # Required when running unprivileged `virtiofsd --sandbox=namespace` / `passt`:
    kikko.bricks.kernelHardened.allowUnprivilegedUserns = true;

    # Isolated GUI App VMs forwarding Wayland over AF_VSOCK (launch via `kikko-app-launch <name>`):
    kikko.bricks.vmAppGuests.apps = {
      antigravity = {
        uid           = 10200;
        cid           = 200;
        allowUnfree   = true; # Scoped ONLY to this Guest VM — Host stays 100% free!
        sharedDir     = "/home/admin/Projects";
        clipboardMode = "explicit"; # Strips live Wayland clipboard via kikko-wayland-relay --no-clipboard
        command       = "antigravity --enable-wayland-ime";
        packages      = p: [ p.antigravity ];
      };
      firefox = {
        uid           = 10201;
        cid           = 201;
        clipboardMode = "explicit";
        audio         = true;
        fido2         = true;
        urlBroker     = true;
        command       = "firefox";
        packages      = p: [ p.firefox ];
      };
    };
  }
];
```

*(This exact `app-hypervisor` composition — with real `pkgs.antigravity` and `pkgs.firefox` Guest VMs on `templates/bare` — is continuously verified against real Nixpkgs in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).)*
