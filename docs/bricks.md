# Kikko Pick-n-Pull Brick & Appliance Catalog

Kikko is organized as a collection of small, independent, auditable NixOS modules and transparent appliance recipes rather than a mandatory framework. Start with a plain 180-line encrypted NixOS flake ([`templates/bare/`](../templates/bare/INSTALL.md)), read one module at a time, and either:

1. **Import it from the flake**: `inputs.kikko.nixosModules.<brick>` (or `inputs.kikko.diskoModules.<layout>`), **or**
2. **Vendor the file into your own repo**: `cp bricks/<brick>.nix ./bricks/` for the 8 fully self-contained bricks (or copy `kernel-hardened.nix` along with its 2 transitive kernel helper files; `vm-gui-wayland` and `vm-app-guests` consume Kikko's static-PIE Rust tools via `inputs.kikko` or a custom `packages.*` override) and delete Kikko from `flake.nix` when you no longer need it.

Every brick uses **only standard NixOS module arguments** (`{ config, lib, pkgs, ... }:`), **zero `kikkoVars`**, **zero `specialArgs`**, **zero external templating engines**, and is verified on a bare `nixpkgs.lib.nixosSystem` in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).

### Normalized `# --- config.h ---` Copy-Paste, Patch & `bodySha256` Verification

All **18** cataloged starter, Disko, and module files (3/3 `templates/bare/*.nix`, 4/4 `bricks/disko/*.nix`, and 11/11 `bricks/*.nix`) place every scalar/list default inside a single flat `# --- config.h ---` ... `# --- /config.h ---` table at the top of the file (`maxBlocksPerFile = 1`, pure single-line Nix literals only — zero `pkgs.*`, zero `${...}` interpolation). When vendoring into `/etc/nixos/bricks/`, either a human or the zero-dependency reference CLI ([`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet)) patches only that header while leaving the body byte-identical so `bodySha256` remains verifiable offline — and `./disko.nix` always carries the real target disk when running locked `nix run .#disko -- --mode mount ./disko.nix` from a LiveUSB.

---

## 1. Bare Starter Template (`flake.templates.bare`)

```bash
mkdir my-nixos && cd my-nixos
nix --experimental-features "nix-command flakes" flake init -t github:vraelg/kikko#bare
```

| File | LoC | Contents |
| :--- | ---: | :--- |
| [`templates/bare/flake.nix`](../templates/bare/flake.nix) | 53 | Plain `nixpkgs` (`nixos-26.05`) + `disko`, locked `packages.${system}.disko`, `# --- config.h ---` (`hostName`, `system`, `bricks = []`), commented optional `kikko` input |
| [`templates/bare/disko.nix`](../templates/bare/disko.nix) | 66 | Dual-mode 4K LUKS2 Argon2id + Btrfs (`--csum xxhash`, `@`/`@home`/`@nix`/`@var_log`/`@snapshots`) + `1G` `0077` `flush` GPT ESP |
| [`templates/bare/configuration.nix`](../templates/bare/configuration.nix) | 61 | `# --- config.h ---` (`hostName`, `user`, `timeZone`, `locale`, `includeHardwareConfig = false`), stock Linux `6.18` LTS (`mkDefault`), GRUB2 EFI (`configurationLimit = 10`), TTY-only, `vim`, `git`, `sshd` off |
| [`templates/bare/INSTALL.md`](../templates/bare/INSTALL.md) | 88 | 5-section manual install & offline LiveUSB rescue guide (UEFI preflight → locked `.#disko` → `nixos-install` → offline rescue → snap-on bricks) |

---

## 2. Standalone NixOS Utility Bricks (`flake.nixosModules.*`)

Importing any brick enables its safe defaults (`enable = true` by default); configure it either by patching `# --- config.h ---` in a vendored copy or via plain `kikko.bricks.<camelName>.*` options.

| Flake Output (`nixosModules.*`) | File | LoC | Copy-Paste Standalone? | What It Provides |
| :--- | :--- | ---: | :---: | :--- |
| **`polkit-ban`** | [`bricks/polkit-ban.nix`](../bricks/polkit-ban.nix) | 55 | Yes | Disables `security.polkit`, asserts `rtkit`/`udisks2` stay off, and bans `-polkit-[0-9]` from the runtime closure (`system.forbiddenDependenciesRegexes`). |
| **`mounts-softpanorama`** | [`bricks/mounts-softpanorama.nix`](../bricks/mounts-softpanorama.nix) | 121 | Yes | `/proc` `hidepid=2,gid=proc`, `/dev/shm` + `/tmp` + `/var/tmp` `noexec,nosuid,nodev`, plus symmetrical fail-closed `input` (`allowInputGroupUsers = []`) and `proc` (`allowProcGroupUsers = []`) group-ban assertions. |
| **`pam-hardening`** | [`bricks/pam-hardening.nix`](../bricks/pam-hardening.nix) | 228 | Yes | `allowNullPassword = false`, `pam_faillock` (deduplicated on `su`), `pam_faildelay`, `pam_securetty` (deny root console), `wheel`-only `su`, `umask 0027`, `yescrypt`/`sha512`, `core = 0`, zero-timeout `use_pty` `sudo`, opt-in `pwquality` (`login` + `passwd`) and root-owned `/etc/u2f_keys` `u2f` (`login`/`sudo`/`su`/`hyprlock`). |
| **`wifi-iwd-impala`** | [`bricks/wifi-iwd-impala.nix`](../bricks/wifi-iwd-impala.nix) | 135 | Yes | Polkit-free `iwd` (`AddressRandomizationRange = "full"`, `NameResolvingService = "none"` when `ignoreDhcpDns` + `iwd` DHCP) + `impala` TUI + least-privilege `kikko-wifi` D-Bus group (keeps desktop users out of `wheel`) + hardened `dhcpcd` (`ignoreDhcpDns`, `wait = background`, `setHostname = false`). |
| **`net-dnscrypt-nftables`** | [`bricks/net-dnscrypt-nftables.nix`](../bricks/net-dnscrypt-nftables.nix) | 210 | Yes | Local encrypted DNS (`dnscrypt-proxy` on `127.0.0.1:53`, static UID `391` + fail-closed direct port-53 reject, `systemd-resolved` off by default), client-only NTS `chrony` (`port 0`/`cmdport 0`), Ethernet MAC randomization, loopback anti-spoofing, composable `table inet kikko_filter` firewall, optional IPv6 disable. |
| **`ssh-sftp-airlock`** | [`bricks/ssh-sftp-airlock.nix`](../bricks/ssh-sftp-airlock.nix) | 240 | Yes | Closed-by-default hardened `sshd` (`wantedBy = []`, `mlkem768x25519-sha256` / `sntrup761` PQ KEX, `DisableForwarding`, `UsePAM no`, `AddressFamily`) + opt-in mutually exclusive sandboxed chrooted `sshd-sftp.service` (`-u 0077`, key-only `AuthenticationMethods publickey` + `PasswordAuthentication no`, `DenyUsers`). |
| **`kernel-hardened`** | [`bricks/kernel-hardened.nix`](../bricks/kernel-hardened.nix) | 324 | Needs `lib/kernels.nix` + `modules/kernel/kconfig.nix` | Pinned upstream `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + PlagueOS/KSPP Kconfig whittling (`x86_64-linux` & `aarch64-linux`) + registered `security.lsm` Lockdown (`emergency.target` on failure) + reproducible signing modes (`ephemeral` default, `reproducible-deferred` via `kikko-empty-module-sig-key` patch, `reproducible-external` with `PRIVATE KEY`-rejecting `trustedCertFile` + `externalModulesSigned`) + IOMMU/DMA/coredump hardening + `mei*`/`msr` blacklists (`enableIntelMei = false`); default `x86_64` `.drvPath` matches `packages.x86_64-linux.kernel-host-btrfs`. |
| **`desktop-hyprland-seatd`** | [`bricks/desktop-hyprland-seatd.nix`](../bricks/desktop-hyprland-seatd.nix) | 250 | Yes | Polkit-free `seatd` + `Hyprland` (`withUWSM = false`, zero display manager, XWayland-free package closure, 0.55+ `windowrule` syntax) + `PipeWire` (`rtkit = false`) + `hyprlock` PAM + `fnott` + `/etc/kikko/hypr-vm-borders.conf` trust chrome + `kikko-hyprland` TTY session wrapper + shared monochrome fonts + lean Wayland toolkit (`foot`, `fuzzel`, `waybar`, `swaybg`). |
| **`vm-isolated-host`** | [`bricks/vm-isolated-host.nix`](../bricks/vm-isolated-host.nix) | 546 | Yes | Privilege-separated Host KVM primitives (`x86_64-linux` + `aarch64-linux` with OVMF): headless `pkgs.qemu_test` default, static per-VM locked UIDs, per-VM `vhost-device-vsock` UDS + root-owned `3770 root <vm>` handoff dir + `SO_PEERCRED` (`vsockBackend = "vhost-user"` default — zero `/dev/vhost-vsock` in QEMU!), pre-namespace `kikko-vfs-preflight-*` + bounded `virtiofsd --sandbox=namespace --seccomp=kill` (with eval/runtime `sharedDir` guards, `sharedDirReadOnly`, `ProtectProc=invisible`, `ProtectKernelTunables=true`), hardened rootless `passt`, `-nodefaults`/`-sandbox`/cgroups/`OOMPolicy=kill` QEMU units, and `table inet kikko_vm_egress`. |
| **`vm-gui-wayland`** | [`bricks/vm-gui-wayland.nix`](../bricks/vm-gui-wayland.nix) | 878 | Uses `pkgs/ipc-helpers.nix` (or `packages.*`) | Host-side `SO_PEERCRED` (`--upstream-uid`) per-VM UDS / `AF_VSOCK` GUI bridge: runs each VM's `waypipe --no-gpu client` under its own locked `kikko-wp-*` system UID (`40000+cid`, outside `nixbld`, `isolateWaypipeUid = true` default: `ProtectHome = "tmpfs"`, `DevicePolicy = "closed"`, `PrivateNetwork = true`, zero `extraGroups`, `AssertPathExists`) behind `kikko-wayland-relay` (`--peer-uid` + `--secctx` + `--no-gpu` + `--no-clipboard` + frame-0 wire `xdg_toplevel` title/app_id anti-spoofing) + rate/child-capped `kikko-vsock-gate` + length-prefixed explicit `kikko-gui-clip` (`PUSH_LEN`, `>4 MiB` push guard + recursive C0/C1/ESC/bidi pull sanitization), plus optional PipeWire-Pulse audio, `kikko-fido2-broker` (5s denial cooldown + `0x0B`/WINK touch gate + direct `SO_PEERCRED`), strict FQDN/IPv4/port SSRF-guarded URL gate with `flock` cooldown, dynamic Hyprland 0.55+ borders, and `kikko-gui-bridge`. |
| **`vm-app-guests`** | [`bricks/vm-app-guests.nix`](../bricks/vm-app-guests.nix) | 822 | Composes `vm-isolated-host` + `vm-gui-wayland` | Declarative NixOS GUI App VMs built directly from standard `nixpkgs` (`guestPkgs.nixos` + zstd SquashFS `/nix/store` + unconditional `tmpfs` `/nix/.rw-store`) over isolated per-VM `vhost-user` vsock with **per-Guest `allowUnfreePackages` allowlists** (Host stays 100% free), `sharedDirReadOnly`, hardened Guest kernel cmdline/`security.lsm`/sysctls, locked Guest root (`mutableUsers = false`), isolated `kikko-uhid` FIDO2 daemon user, decoupled `kikko-guest-waypipe` + Guest-local `kikko-guest-wayland-clip` (`wayland-clip-proxy` for intra-VM copy/paste under `clipboardMode = "explicit"`), `kikko-guest-ipc` (`PUSH_LEN`/`LAUNCH_LEN`), Fuzzel `.desktop` launchers, and narrow Polkit-free `kikko-app-launch` (`sudo`/`sudo-rs`/`doas`). |

---

## 3. Two-Realm Pure-JSON Catalog & Transparent Appliances (`flake.lib.brickCatalog`)

[`bricks/appliances.nix`](../bricks/appliances.nix) (`schemaVersion = 2`) splits the catalog into two explicit architectural realms — **`foundation`** (bare-metal Host OS plumbing + Disko layouts with LiveUSB recovery specs) and **`isolation`** (VM containment bricks, static-PIE Rust tools, and an open **`containedApps`** Guest catalog) — plus **`bootstrapContract`** (`zeroCostAbstraction = true`, `installedBootstrapperOnHost = false`, `referenceCli = "scripts/kikko-brick.janet"`, `diskoInvocationPolicy = "locked-flake-input-only"`, `unfreePolicy = "guest-scoped-allowlist-only"`), pinned `flake.lock` provenance (`pinnedInputs`), per-file `sha256` / `bodySha256` digests, and 5 transparent **appliance recipes**.

Appliances are **pure JSON-serializable data manifests** — never opaque NixOS meta-modules. A CLI bootstrapper (prototyped by [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) and slated for KikkoScript `kk`) reads `nix eval --json github:vraelg/kikko#lib.brickCatalog` and materializes flat, self-owned NixOS files (`flake.nix`, `flake.lock`, `disko.nix`, `configuration.nix`, `hardware-configuration.nix`, `RECOVERY.md`, `PROVENANCE.json`, plus optional vendored `./bricks/`) into `/mnt/etc/nixos/`, then disappears from the target Host.

```bash
nix eval --json github:vraelg/kikko#lib.brickCatalog \
  | jq '{foundation: (.foundation.bricks | keys), isolation: (.isolation.bricks | keys), apps: (.isolation.containedApps | keys), appliances: (.appliances | keys)}'
```

### Open Contained Application Catalog (`isolation.containedApps`)

Ancillary applications live strictly in the `isolation` realm as declarative KVM Guest definitions — never bare-metal Host packages:

| Contained App | UID / CID | Scoped Unfree Allowlist | Network / Peripherals | Role |
| :--- | :--- | :---: | :--- | :--- |
| **`antigravity`** | `10200` / `200` | **`[ "antigravity" ]` (Guest-only)** | `passt` + RFC1918 cage, `~/Projects` virtiofs, explicit `kikko-gui-clip`, `Deny`-first URL gate | Google Antigravity agentic IDE over `AF_VSOCK` `waypipe --no-gpu` |
| **`firefox`** | `10201` / `201` | None (100% Free) | `passt` + RFC1918 cage, user-session PipeWire audio + CTAPHID FIDO2 (`kikko-uhid`) | Isolated Wayland browser with hardware security keys |
| **`libreoffice`** | `10202` / `202` | None (100% Free) | **Offline** (`IPAddressDeny=any`, zero NIC), `~/Documents` virtiofs | Air-gapped document/spreadsheet suite |
| **`dev-sandbox`** | `10203` / `203` | None (100% Free) | `passt` + RFC1918 cage, `~/workspaces/dev` virtiofs, `Deny`-first URL gate | Isolated terminal/editor (`foot`, `neovim`, `git`, `tmux`) Guest |

### Transparent Appliance Recipes (`appliances.*`)

| Appliance | Default Disko | Foundation Bricks | Isolation Bricks | Default Contained Apps |
| :--- | :--- | :--- | :--- | :--- |
| **`bare`** | `btrfs-luks2` | *(none)* | *(none)* | *(none)* |
| **`server-airlock`** | `ext4-luks2` | `polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `net-dnscrypt-nftables`, `ssh-sftp-airlock` | *(none)* | *(none)* |
| **`laptop-minimal`** | `btrfs-luks2` | `polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `net-dnscrypt-nftables`, `wifi-iwd-impala`, `desktop-hyprland-seatd` | *(none)* | *(none)* |
| **`hypervisor-minimal`** | `btrfs-luks2` | `laptop-minimal` foundation | `vm-isolated-host` | *(none)* |
| **`app-hypervisor`** | `btrfs-luks2` | `laptop-minimal` foundation | `vm-isolated-host`, `vm-gui-wayland`, `vm-app-guests` | `antigravity`, `firefox` |

*(All 5 materialized appliances, all 4 `containedApps` package references, and all 4 dual-mode Disko LiveUSB recovery mount specs are continuously verified against real Nixpkgs and real `disko/cli.nix` in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).)*

---

## 4. Standalone Dual-Mode Disko Storage Bricks & LiveUSB Recovery (`foundation.diskoModules.*`)

Every Disko layout works in **both** standalone Disko CLI mode (`nix run .#disko -- --mode destroy,format,mount ./disko.nix` / `--mode mount`) and NixOS module mode (`disko.nixosModules.disko` + `kikko.disko.disk = "/dev/...";`). Every layout provisions a `1G` `0077` `nodev,nosuid,noexec,flush` GPT ESP (`disk-main-esp`) with `grub.configurationLimit = 10` and exports verified LiveUSB unlock/mount/teardown steps in `flake.lib.brickCatalog.foundation.diskoModules.<name>.recovery`:

| Flake Output (`diskoModules.*`) | File | LoC | Layout & LiveUSB Unlock |
| :--- | :--- | ---: | :--- |
| **`btrfs-luks2`** | [`bricks/disko/btrfs-luks2.nix`](../bricks/disko/btrfs-luks2.nix) | 106 | 4K LUKS2 (`disk-main-luks` → `crypted-root`) + Btrfs (`--csum xxhash`, `zstd:3`, monthly `autoScrub`) `@`/`@home`/`@nix`/`@var_log`/`@snapshots` + `1G` `0077` `flush` ESP. |
| **`ext4-luks2`** | [`bricks/disko/ext4-luks2.nix`](../bricks/disko/ext4-luks2.nix) | 88 | Minimal 4K LUKS2 (`disk-main-luks` → `crypted-root`) + Ext4 `/` + `1G` `0077` `flush` ESP. |
| **`xfs-thin-lvm`** | [`bricks/disko/xfs-thin-lvm.nix`](../bricks/disko/xfs-thin-lvm.nix) | 115 | 4K LUKS2 (`disk-main-luks` → `crypted-root`) + LVM2 `vg0`/`thinpool` (`90%FREE`, `dmeventd` 80%/20% autoextend, `thin_check_executable=""` for offline rescue, `vgchange -ay vg0`) + XFS `root`/`home`/`nix`/`var_log` LVs + `1G` `0077` `flush` ESP. |
| **`zfs-native`** | [`bricks/disko/zfs-native.nix`](../bricks/disko/zfs-native.nix) | 112 | Native OpenZFS `rpool` (`canmount=noauto`, `devNodes = "/dev/disk/by-partlabel"`, `forceImportRoot = false`, `zfs_force=1` recovery note, `zpool import -f -R /mnt -N rpool && zfs load-key rpool`, `aes-256-gcm`, `ashift=12`, `zstd`) `root`/`home`/`nix`/`var/log` + `1G` `0077` `flush` ESP (`umount -R /mnt && zpool export rpool` teardown). |

---

## 5. Standalone Static-PIE Rust Boundary Tools (`flake.packages.<sys>.*`)

Exported individually for both **`x86_64-linux`** and **`aarch64-linux`** (`v0.3.0`, zero external crates, **`allowedReferences = []`**). Built with `-Wl,--build-id=none`, `CARGO_INCREMENTAL=0`, full path remapping, deterministic `share/kikko/SHA256SUMS`, and post-`remove-references-to` `doInstallCheck` verifying `GNU_RELRO`/`BIND_NOW`/non-exec `GNU_STACK`, zero `/nix/store/` references, and native `--self-test` — usable as standalone static binaries on NixOS, Void, Alpine, or Debian alike:

```bash
nix build github:vraelg/kikko#kikko-fido2-broker
file ./result/bin/kikko-fido2-broker   # static-pie linked, zero shared libraries
```

| Package | Source LoC | Role |
| :--- | ---: | :--- |
| **`kikko-fido2-broker`** | 2,274 | Host CTAPHID/CBOR FIDO2 hardware-key mediator (`SO_PEERCRED`/`AF_VSOCK`, RFC 1035 RP ID prompts, `0x0B`/WINK touch gate, exact `bcnt == 1` CBOR check, 5s denial cooldown) |
| **`kikko-fido2-guest`** | 505 | Guest `uhid` virtual FIDO2/CTAPHID client over `AF_VSOCK` (runs under isolated `kikko-uhid` system user) |
| **`kikko-wayland-relay`** | 1,853 | Host Wayland `wp_security_context_v1` / `--no-clipboard` / `--no-gpu` (DMABUF/DRM/explicit-sync/lease strip) / frame-0 wire `xdg_toplevel` title & `app_id` anti-spoofing relay |
| **`kikko-vsock-gate`** | 1,188 | Host kernel-authenticated `--listen-unix` (`SO_PEERCRED` + `lstat` watchdog) & `--listen` (`AF_VSOCK`) rate/child-capped gate + symlink-safe `--upstream-uid` `SO_PEERCRED` wall-clock/byte-bounded `--connect` / `--ch-connect` |
| **`kikko-guest-ipc`** | 3,126 | Guest `AF_VSOCK` IPC helper (URL opener, length-prefixed `PUSH_LEN` clipboard bridge, Guest-local `wayland-clip-proxy` Wayland clipboard virtualizer, audio proxy, `LAUNCH_LEN` / `waypipe --no-gpu` supervisor) |
| **`kikko-serial-hub`** | 480 | Multi-client Unix-socket serial console hub for VM `ttyS0` |
| **`kikko-mcast-join`** | 336 | Minimal multicast group join helper for isolated LAN discovery |

---

## 6. Progressive Composition Recipe (`app-hypervisor`: Hardened Host + Isolated Antigravity & Firefox App VMs)

Start from `nix flake init -t github:vraelg/kikko#bare` and layer bricks strictly as your audit confidence grows. Note how `allowUnfree = true` requires an explicit **`allowUnfreePackages`** allowlist scoped **exclusively** to the `antigravity` Guest VM while the Host stays 100% free, Polkit-free, and compiler-free. (`mountsSoftpanorama` already fails closed with `allowInputGroupUsers = []`, so no extra `input`-group ban option is needed.) Once booted, start Hyprland from TTY with `kikko-hyprland`, launch App VMs via `kikko-app-launch <name>`, and transfer clipboard data explicitly with `kikko-gui-clip <push|pull> <name>`:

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
    kikko.bricks.wifiIwdImpala.users        = [ "admin" ];
    kikko.bricks.desktopHyprlandSeatd.users = [ "admin" ];
    kikko.bricks.vmAppGuests.users          = [ "admin" ];

    # Required when running unprivileged `virtiofsd --sandbox=namespace` / `passt`:
    kikko.bricks.kernelHardened.allowUnprivilegedUserns = true;

    # Isolated GUI App VMs forwarding Wayland over AF_VSOCK (launch via `kikko-app-launch <name>`):
    kikko.bricks.vmAppGuests.apps = {
      antigravity = {
        uid                 = 10200;
        cid                 = 200;
        allowUnfree         = true;
        allowUnfreePackages = [ "antigravity" ]; # Guest-scoped allowlist — Host stays 100% free!
        sharedDir           = "/home/admin/Projects";
        clipboardMode       = "explicit";        # Strips live Wayland clipboard via kikko-wayland-relay --no-clipboard
        urlBroker           = true;
        command             = "antigravity --enable-wayland-ime";
        packages            = p: [ p.antigravity ];
      };
      firefox = {
        uid           = 10201;
        cid           = 201;
        clipboardMode = "explicit";
        audio         = true;
        fido2         = true;
        urlBroker     = false;
        command       = "firefox";
        packages      = p: [ p.firefox ];
      };
    };
  }
];
```

*(This exact `app-hypervisor` composition — with real `pkgs.antigravity` and `pkgs.firefox` Guest VMs on `templates/bare` — is continuously verified against real Nixpkgs in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).)*

> [!CAUTION]
> **Writable `sharedDir` Workspace Poisoning**: Setting `sharedDir = "/home/admin/Projects"` with write access lets a compromised Guest or AI coding agent plant malicious `.git/hooks/*`, `.git/config` (`core.fsmonitor`, `core.sshCommand`, `core.pager`), `.envrc`, `flake.nix`, `Makefile`, `build.rs`, or editor configs (`.nvim.lua`, `.exrc`, `.vscode/tasks.json`). **Never run Host `git`, `nix`, `direnv`, or editors inside a VM-writable `sharedDir`.** Use `sharedDirReadOnly = true` whenever the Guest only reads files, `chown kikko-vm-<uid>` on dedicated VM share folders so Git's native `safe.directory` check refuses accidental Host `git` invocations, or keep untrusted repositories strictly inside the VM's own disk / DispVM (`ephemeral = true`).

---

## 7. Reference Pick-n-Pull CLI (`scripts/kikko-brick.janet`)

[`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) is the zero-dependency executable specification for the future KikkoScript (`kk`) bootstrapper. It vendors plain NixOS files directly from the catalog, edits only `# --- config.h ---` single-line literals, verifies `bodySha256` byte-for-byte, and emits `PROVENANCE.json` + `RECOVERY.md` without installing anything on the target Host:

```bash
janet ./scripts/kikko-brick.janet list
janet ./scripts/kikko-brick.janet inspect bricks/polkit-ban.nix
janet ./scripts/kikko-brick.janet patch ./disko.nix --set disk='"/dev/nvme0n1"' --in-place
janet ./scripts/kikko-brick.janet emit --out /tmp/my-host --appliance server-airlock --host box --user admin --disk /dev/nvme0n1
janet ./scripts/kikko-brick.janet verify /tmp/my-host
# After locking flake.lock and building on the LiveUSB, seal install-time hashes:
janet ./scripts/kikko-brick.janet seal /tmp/my-host --toplevel /nix/store/...-nixos-system --boot-sha256 <sha256>
janet ./scripts/kikko-brick.janet verify /tmp/my-host --strict-sealed
janet ./scripts/kikko-brick.janet --self-test
```

---

## 8. Residual Threat Model & Explicit Trade-Offs

Kikko prefers naming residual boundaries plainly rather than hiding them behind comforting prose:

1. **Legacy `vsockBackend = "kernel"` CID-claiming hazard (mitigated by default)**: By default (`vsockBackend = "vhost-user"`), headless `pkgs.qemu_test` **never receives `/dev/vhost-vsock`** (`DeviceAllow = [ "/dev/kvm rw" ]` only); each VM runs its own `vhost-device-vsock` daemon with `0700` control sockets, a root-owned `3770 root <vm>` per-VM handoff directory, and symlink-safe kernel `SO_PEERCRED` (`--upstream-uid`) authentication — eliminating cross-VM CID stealing. Only if an operator explicitly opts into legacy `vsockBackend = "kernel"` does Linux's shared `/dev/vhost-vsock` device let a post-QEMU-escape process claim an idle peer VM's CID.
2. **`sharedDir` repository/workspace poisoning**: Giving a Guest VM (e.g., `antigravity` or `dev-sandbox`) read-write `virtiofs` access to `/home/<user>/Projects` allows a compromised Guest or AI agent to plant malicious `.git/hooks/*`, `.git/config` (`core.fsmonitor`, `core.sshCommand`, `core.pager`), `.envrc`, `flake.nix`, `Makefile`, or `build.rs` files — achieving Host user execution the moment the operator runs `git`, `nix`, or `direnv` on the Host inside that folder. Use `sharedDirReadOnly = true` (`BindReadOnlyPaths` + `virtiofsd --readonly` + Guest `ro`) whenever the Guest only needs to read files, keep Host `git` / build commands out of VM-writable directories, or isolate each untrusted repo inside the VM's own disk/DispVM and review diffs via bare clones / patches. (`vm-isolated-host` runs eval checks plus a pre-namespace `kikko-vfs-preflight-*` ancestor-symlink/blocklist check before mounting, but any writable shared project tree remains an intentional content channel.)
3. **Host `allowUnprivilegedUserns = true` when combining `kernel-hardened` + VM bricks**: Rootless `passt` and `virtiofsd --sandbox=namespace` require unprivileged user namespaces on the Host kernel, widening the Host kernel attack surface relative to an air-gapped non-VM Host (`allowUnprivilegedUserns = false`).
4. **Custom kernel module-signing vs. reproducibility (`signingMode`)**: Default `signingMode = "ephemeral"` keeps early-boot Confidentiality Lockdown active from initrd with zero persistent private key, at the cost of non-reproducible kernel/module outputs across independent builders. For **100% bit-reproducible** custom hardened kernels, set `signingMode = "reproducible-deferred"` (zero PKI, `MODULE_SIG_ALL = n`, `kikko-empty-module-sig-key` patch emptying `certs/Kconfig`'s default signing key, deferring Lockdown until `kikko-kernel-lockdown.service` before `systemd-user-sessions.service` — note that once `confidentiality` Lockdown activates, unsigned post-boot/hotplug `modprobe` loads are rejected, so pre-load needed drivers in `boot.kernelModules`) or `signingMode = "reproducible-external"` + `trustedCertFile` (embeds only a verified public X.509 certificate — rejecting `PRIVATE KEY` blobs at eval time — and defaults to `externalModulesSigned = false` so unsigned Stage-1 `dm-crypt` boots via deferred Lockdown until you flip `externalModulesSigned = true` after offline `.ko` signing for early-boot Lockdown).
5. **Unencrypted `1G` EFI System Partition**: GRUB2 UEFI requires an unencrypted FAT32 ESP (`/boot`). Evil-maid tampering against `/boot` is mitigated operationally by sealing `bootAssetSha256` into offline `PROVENANCE.json` / `RECOVERY.md` (`kikko-brick.janet seal`) and checking it on LiveUSB rescue, or pairing with hardware Secure Boot.
6. **Plaintext `dnscrypt-proxy` bootstrap resolvers**: Before the first encrypted stamp resolution, `dnscrypt-proxy` queries its configured `dnscryptBootstrapResolvers` (configurable in `net-dnscrypt-nftables`).
7. **User-session PipeWire audio (`audio = true`)**: Enabling audio for a Guest VM proxies raw `%t/pulse/native` into the Host desktop user's PipeWire-Pulse session (granting mic capture and monitor-source eavesdropping across VMs); keep `audio = false` for untrusted/agent VMs unless a playback-only WirePlumber policy is configured.
8. **Host Wayland compositor TCB (after `waypipe` UID isolation) & intra-VM clipboard**: By default (`isolateWaypipeUid = true`), each VM's Rust `waypipe 0.11+ --no-gpu client` runs in its own locked system account (`kikko-wp-<uid>` at `40000+cid`, outside `30000..31000` `nixbld`, `ProtectHome = "tmpfs"`, `DevicePolicy = "closed"`, `PrivateNetwork = true`, zero `extraGroups`, zero `$HOME`/`fido`/`sudo`) talking strictly to `kikko-wayland-relay` (`--peer-uid` + `--secctx` + `--no-gpu` + `--no-clipboard` + frame-0 wire `xdg_toplevel` title/app_id sanitization). Under `clipboardMode = "explicit"`, Host `kikko-wayland-relay --no-clipboard` stays fail-closed while the Guest runs `kikko-guest-ipc --mode=wayland-clip-proxy` locally so intra-VM `Ctrl+C`/`Ctrl+V` works cleanly across apps inside the same VM without ever touching the Host clipboard; cross-boundary transfers require explicit `kikko-gui-clip push|pull <vm>`. A compromise inside Host `waypipe client` is contained away from `$HOME`, peer VMs, `fido`, and `sudo`, while **Hyprland / Aquamarine / libwayland-server (C/C++)**, `fuzzel`, `fnott`, and the Rust relay/broker binaries still run under the Host desktop user's UID; a compositor RCE compromises the desktop UID (and can Trojan subsequent `sudo` prompts). Closing the compositor TCB itself requires a dedicated GPU-passthrough GUI VM (`sys-gui`).
