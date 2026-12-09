# Kikko Roadmap — Two-Realm Open Catalog & Zero-Cost Bootstrap Core

Kikko separates **how an encrypted, hardened NixOS workstation is bootstrapped and recovered** from **the isolated applications that run on top of it**:

1. **Kikko Bootstrap & Recovery Core (Zero-Cost Abstraction)**:
   - A dedicated LiveUSB CLI bootstrapper (slated for [KikkoScript `kk`](https://github.com/vraelg/kikkoscript) — see [`docs/kikkoscript-migration.md`](./kikkoscript-migration.md)) that handles the inherently complex bare-metal work: block-device selection (`lsblk`), 4K LUKS2 / Argon2id / TPM2 / detached headers, Disko partitioning, LiveUSB recovery, and spelunking the open brick catalog (`flake.lib.brickCatalog`).
   - Like a zero-cost abstraction, all catalog discovery, constraint checking, and cross-brick wiring happen at **bootstrap time**. The bootstrapper materializes plain, self-owned NixOS files into `/mnt/etc/nixos/` (`flake.nix`, `disko.nix`, `configuration.nix`, `hardware-configuration.nix`, `RECOVERY.md`, plus optional vendored `./bricks/`), runs `disko` + `nixos-install`, and **does not remain installed on the target Host**.
   - **LiveUSB Recovery**: Because an encrypted machine still needs reliable rescue from a LiveUSB after the installer disappears, every Disko layout in `flake.lib.brickCatalog` carries verified LiveUSB recovery specs (`disko --mode mount ./disko.nix` plus offline `cryptsetup`/`lvm`/`zpool` + `mount` commands) used to emit `/etc/nixos/RECOVERY.md` and power `kk recover`.

2. **Open Two-Realm Brick Catalog (`flake.lib.brickCatalog`, `schemaVersion = 2`)**:
   - **Realm 1 — `foundation`** (bare-metal Host OS plumbing; zero user applications, zero compilers, zero unfree software):
     - 4 standalone Disko storage layouts (`btrfs-luks2`, `ext4-luks2`, `xfs-thin-lvm`, `zfs-native`) with verified LiveUSB recovery metadata.
     - 8 standalone Host OS bricks (`polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `wifi-iwd-impala`, `net-dnscrypt-nftables`, `ssh-sftp-airlock`, `kernel-hardened`, `desktop-hyprland-seatd`).
   - **Realm 2 — `isolation`** (architecturally quarantined VM machinery & Guest-only applications):
     - 3 VM containment bricks (`vm-isolated-host`, `vm-gui-wayland`, `vm-app-guests`).
     - 7 zero-crate static-PIE `musl` Rust boundary tools (`allowedReferences = []`).
     - Open **`containedApps`** catalog (`antigravity`, `firefox`, `libreoffice`, `dev-sandbox`, and future community/user entries) strictly quarantined inside KVM Guests with per-Guest scoped `allowUnfree`.

3. **Legacy Monolithic Reference (`modules/` + `kikko.nix` — Frozen / Salvage-Only)**:
   - The original pre-assembled workstation (`kikko.nix`, `modules/`, `lib/engine.nix`, `guests/`, `resources/` + `gomplate`) is **frozen in place as a passing reference and salvage yard**.
   - All new features, bug fixes, and the future KikkoScript (`kk`) bootstrapper target **only** `templates/bare/`, `bricks/`, `bricks/appliances.nix` (`flake.lib.brickCatalog`), `lib/kernels.nix`, and the 7 standalone static-PIE Rust tools. Once `kk` proves the brick-native `app-hypervisor` end-to-end on real hardware, the frozen monolith can be cleanly archived or split out.

---

## Design Rules for Every Kikko Brick

1. **Single-File Auditability**: Every brick under `./bricks/` stays focused and readable (~45–230 lines for Host foundation bricks; ~400–640 lines for full KVM/Wayland/App-VM bricks) so a skeptical human can audit the entire file and either import `kikko.nixosModules.<brick>` or vendor (`cp`) it straight into `/etc/nixos/bricks/`.
2. **Zero `kikkoVars` / Zero `specialArgs` / Zero `gomplate`**: Bricks accept only standard NixOS module arguments (`{ config, lib, pkgs, ... }:`) and expose plain `options.kikko.bricks.<name>.*` (or `options.kikko.disko.*`).
3. **Strict Realm Separation**: User applications, browsers, IDEs, compilers, and proprietary software (`allowUnfree = true`) belong strictly in `isolation.containedApps`, never in `foundation`.
4. **Standalone Verification**: Every brick, Disko recovery mount spec, and materialized appliance must evaluate cleanly on a bare `nixpkgs.lib.nixosSystem` (enforced in [`tests/eval.nix`](../tests/eval.nix) and [`tests/flake-matrix.nix`](../tests/flake-matrix.nix)).

---

## Delivery Status & Next Milestones

### Completed
- **Bare Starter (`flake.templates.bare`)**: [`templates/bare/`](../templates/bare/INSTALL.md) (~179 LoC plain NixOS + Disko + manual 3-step install).
- **Realm 1 (`foundation`)**: 8 Host OS bricks + 4 Disko layouts with verified LiveUSB recovery specs matching real Disko `fileSystems`.
- **Realm 2 (`isolation`)**: 3 VM containment bricks (`vm-isolated-host`, `vm-gui-wayland`, `vm-app-guests` with scoped per-Guest `allowUnfree`), 7 individual static-PIE `musl` Rust tools (`x86_64-linux` + `aarch64-linux`, `allowedReferences = []`), and 4 open `containedApps` specs (`antigravity`, `firefox`, `libreoffice`, `dev-sandbox`).
- **Two-Realm Pure-JSON Catalog (`flake.lib.brickCatalog`, `schemaVersion = 2`)**: [`bricks/appliances.nix`](../bricks/appliances.nix) exporting `bootstrapContract`, `foundation`, `isolation`, `crossBrickRules`, and 5 transparent appliances (`bare`, `server-airlock`, `laptop-minimal`, `hypervisor-minimal`, `app-hypervisor`), all continuously verified against real Nixpkgs in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).

### Next (Pending KikkoScript `kk` Alpha)
- **KikkoScript Bootstrapper (`kk`)**: Implement `kk emit` (dry-run file generation into a directory for inspection), `kk install` (LiveUSB wizard spelunking `flake.lib.brickCatalog`, running Disko + `nixos-install`, emitting `/etc/nixos/RECOVERY.md`, and exiting cleanly without installing itself on the Host), and `kk recover` (LiveUSB LUKS2/LVM/ZFS unlock & remount from `disko.nix` / recovery metadata).
- **Optional Salvage Extractions**: Only if needed on real hardware, extract isolated bricks from the frozen monolith (e.g., `vm-crosvm-gpu` or `storage-btrfs-scrub`) without reintroducing `kikkoVars` or `gomplate`.
