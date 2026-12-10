# Kikko Roadmap — Two-Realm Open Catalog & Zero-Cost Bootstrap Core

Kikko separates **how an encrypted, hardened NixOS workstation is bootstrapped and recovered** from **the isolated applications that run on top of it**:

1. **Kikko Bootstrap & Recovery Core (Zero-Cost Abstraction)**:
   - A dedicated LiveUSB CLI bootstrapper (prototyped today in [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) and slated for [KikkoScript `kk`](https://github.com/vraelg/kikkoscript) — see [`docs/kikkoscript-migration.md`](./kikkoscript-migration.md)) that handles the inherently complex bare-metal work: block-device selection (`lsblk`), 4K LUKS2 / Argon2id / TPM2 / detached headers, locked `.#disko` partitioning, LiveUSB recovery, and spelunking the open brick catalog (`flake.lib.brickCatalog`).
   - Like a zero-cost abstraction, all catalog discovery, constraint checking, `# --- config.h ---` patching, `bodySha256` verification, and cross-brick wiring happen at **bootstrap time**. The bootstrapper materializes plain, self-owned NixOS files into `/mnt/etc/nixos/` (`flake.nix`, `flake.lock`, `disko.nix`, `configuration.nix`, `hardware-configuration.nix`, `RECOVERY.md`, `PROVENANCE.json`, plus optional vendored `./bricks/`), runs locked `nix run .#disko` + `nixos-install`, and **does not remain installed on the target Host**.
   - **LiveUSB Recovery**: Because an encrypted machine still needs reliable rescue from a LiveUSB after the installer disappears, every dual-mode Disko layout in `flake.lib.brickCatalog` carries verified LiveUSB recovery specs (locked `nix run .#disko -- --mode mount ./disko.nix` plus offline `cryptsetup`/`lvm`/`zpool` + `mount` + teardown sequences) used to emit `/etc/nixos/RECOVERY.md` + `PROVENANCE.json` and power `kk recover`.

2. **Open Two-Realm Brick Catalog (`flake.lib.brickCatalog`, `schemaVersion = 2`)**:
   - **Realm 1 — `foundation`** (bare-metal Host OS plumbing; zero user applications, zero compilers, zero unfree software):
     - 4 standalone dual-mode Disko storage layouts (`btrfs-luks2`, `ext4-luks2`, `xfs-thin-lvm`, `zfs-native`) with verified LiveUSB recovery metadata.
     - 8 standalone Host OS bricks (`polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `wifi-iwd-impala`, `net-dnscrypt-nftables`, `ssh-sftp-airlock`, `kernel-hardened`, `desktop-hyprland-seatd`).
   - **Realm 2 — `isolation`** (architecturally quarantined VM machinery & Guest-only applications):
     - 3 VM containment bricks (`vm-isolated-host`, `vm-gui-wayland`, `vm-app-guests`).
     - 7 zero-crate static-PIE `musl` Rust boundary tools (`allowedReferences = []`, reproducible `doInstallCheck`).
     - Open **`containedApps`** catalog (`antigravity`, `firefox`, `libreoffice`, `dev-sandbox`, and future community/user entries) strictly quarantined inside KVM Guests with per-Guest `allowUnfreePackages` allowlists.

3. **Legacy Monolithic Reference (`modules/` + `kikko.nix` — Frozen / Salvage-Only)**:
   - The original pre-assembled workstation (`kikko.nix`, `modules/`, `lib/engine.nix`, `guests/`, `resources/` + `gomplate`) is **frozen in place as a passing reference and salvage yard**.
   - All new features, bug fixes, and the future KikkoScript (`kk`) bootstrapper target **only** `templates/bare/`, `bricks/`, `bricks/appliances.nix` (`flake.lib.brickCatalog`), `scripts/kikko-brick.janet`, `lib/kernels.nix`, and the 7 standalone static-PIE Rust tools. Once `kk` proves the brick-native `app-hypervisor` end-to-end on real hardware, the frozen monolith can be cleanly archived or split out.

---

## Design Rules for Every Kikko Brick

1. **Single-File Auditability**: Every brick under `./bricks/` stays focused and readable (55–324 lines for Host foundation bricks; 546–878 lines for full KVM/Wayland/App-VM bricks; 88–115 lines for dual-mode Disko layouts) so a skeptical human can audit the entire file and either import `kikko.nixosModules.<brick>` or vendor (`cp`) it straight into `/etc/nixos/bricks/`.
2. **Normalized `# --- config.h ---` & `bodySha256` Integrity**: Every starter, Disko, and brick file keeps all user-tunable defaults inside a single `# --- config.h ---` ... `# --- /config.h ---` block (`maxBlocksPerFile = 1`, pure single-line Nix literals only) so human edits or CLI patching preserve an offline-verifiable `bodySha256`.
3. **Zero `kikkoVars` / Zero `specialArgs` / Zero `gomplate`**: Bricks accept only standard NixOS module arguments (`{ config, lib, pkgs, ... }:`) and expose plain `options.kikko.bricks.<name>.*` (or `options.kikko.disko.*`).
4. **Strict Realm Separation**: User applications, browsers, IDEs, compilers, and proprietary software (gated by per-Guest `allowUnfreePackages` allowlists) belong strictly in `isolation.containedApps`, never in `foundation`.
5. **Standalone Verification**: Every brick, inline bash script (`shellcheck`), dual-mode Disko recovery mount spec, and materialized appliance must evaluate cleanly on a bare `nixpkgs.lib.nixosSystem` (enforced in [`tests/eval.nix`](../tests/eval.nix) and [`tests/flake-matrix.nix`](../tests/flake-matrix.nix)).

---

## Delivery Status & Next Milestones

### Completed
- **Bare Starter (`flake.templates.bare`)**: [`templates/bare/`](../templates/bare/INSTALL.md) (180 Nix LoC plain NixOS + dual-mode Disko + 88-line 5-section manual install & offline rescue guide).
- **Realm 1 (`foundation`)**: 8 Host OS bricks (all 8 normalized with `# --- config.h ---`) + 4 dual-mode Disko layouts (`btrfs-luks2` includes monthly `autoScrub`, `xfs-thin-lvm` includes `dmeventd` 80%/20% autoextend, `zfs-native` includes `canmount=noauto` + `devNodes`) verified against real `disko/cli.nix` and `nixosSystem`.
- **Realm 2 (`isolation`)**: 3 VM containment bricks (`vm-isolated-host` on `x86_64`/`aarch64` with headless `pkgs.qemu_test`, per-VM `vhost-device-vsock` UDS + root-owned `3770` handoff dir + `SO_PEERCRED` and zero `/dev/vhost-vsock` by default, `vm-gui-wayland` with per-VM isolated `kikko-wp-*` `waypipe --no-gpu` UIDs at `40000+cid` + `--upstream-uid` + frame-0 wire `xdg_toplevel` anti-spoofing + `kikko-gui-clip`, `vm-app-guests` with decoupled `kikko-guest-waypipe` + Guest-local `wayland-clip-proxy` for intra-VM copy/paste under `explicit` mode, unconditional `tmpfs` `/nix/.rw-store`, per-Guest `allowUnfreePackages` allowlists, `sharedDirReadOnly`, and `kikko-uhid`), 7 individual static-PIE `musl` Rust tools (`x86_64-linux` + `aarch64-linux`, `allowedReferences = []`, reproducible ELF checks), and 4 open `containedApps` specs (`antigravity`, `firefox`, `libreoffice`, `dev-sandbox`).
- **Two-Realm Pure-JSON Catalog & Reference CLI (`flake.lib.brickCatalog`, `schemaVersion = 2`)**: [`bricks/appliances.nix`](../bricks/appliances.nix) exporting `bootstrapContract`, `pinnedInputs`, per-file `sha256`/`bodySha256` provenance, `foundation`, `isolation`, `crossBrickRules`, and 5 transparent appliances (`bare`, `server-airlock`, `laptop-minimal`, `hypervisor-minimal`, `app-hypervisor`), paired with the working reference CLI [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) (`list`, `inspect`, `patch`, `emit`, `verify`, `seal`, `--self-test`), all continuously verified against real Nixpkgs in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).

### Next (Pending KikkoScript `kk` Alpha)
- **KikkoScript Bootstrapper (`kk`)**: Port the proven contract from [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) into interactive `kk emit` (dry-run file generation into a directory for inspection), `kk install` (LiveUSB wizard spelunking `flake.lib.brickCatalog`, locking `flake.lock`, running locked `.#disko` + `nixos-install`, sealing `PROVENANCE.json` + `/etc/nixos/RECOVERY.md`, and exiting cleanly without installing itself on the Host), and `kk recover` (LiveUSB LUKS2/LVM/ZFS unlock & remount from `disko.nix` / recovery metadata).
- **Optional Salvage Extractions**: Only if needed on real hardware, extract isolated bricks from the frozen monolith (e.g., `vm-crosvm-gpu` or `hardware-usbguard`) without reintroducing `kikkoVars` or `gomplate`.
