# Kikko Roadmap — Bare Base & Standalone Bricks

Kikko's [`README.md`](../README.md) promises a pick-n-pull junkyard of auditable security, storage, kernel, networking, desktop, and VM containment parts. Previously, those ideas lived behind a monolithic `kikkoVars` god-object (`modules/host/default.nix`, `lib/engine.nix`, `kikko-install.sh`, `kikko-hydrate.janet`) with zero exported `nixosModules` or `templates`.

This roadmap puts **minimal, manual, auditable foundations first; small, orthogonal, stealable NixOS/Disko modules and static binaries second; and optional turnkey orchestration last.**

*(The interactive CLI/TUI bootstrapper is intentionally delayed pending an alpha release of [KikkoScript](https://github.com/vraelg/kikkoscript) — see [`docs/kikkoscript-migration.md`](./kikkoscript-migration.md). When `kk` arrives, it will simply generate plain Nix files importing whichever modules the user selected rather than acting as a stateful provisioning framework.)*

---

## Design Rules for Every Kikko Brick

1. **Single-File Auditability**: Every brick under `./bricks/` stays focused and readable (~45–230 lines for Host hardening/network/desktop/kernel bricks; ~400–640 lines for full KVM/Wayland/App-VM bricks) so an untrusting human can audit the entire file and either import `kikko.nixosModules.<brick>` or `cp` the file into their own repository.
2. **Zero `kikkoVars` / Zero `specialArgs`**: Bricks take only standard NixOS module arguments (`{ config, lib, pkgs, ... }:`) and expose plain `options.kikko.bricks.<name>.*` (or `options.kikko.disko.*`).
3. **Zero Implicit Coupling**: Importing one brick never silently reconfigures unrelated subsystems. Composition happens explicitly in the user's `imports = [ ... ];`.
4. **Standalone Verification**: Every brick must evaluate cleanly on a bare `nixpkgs.lib.nixosSystem` with zero other Kikko modules imported (enforced in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix)).

---

## Phased Delivery

### Phase 1 — Auditable Bare Starter Boilerplate (`flake.templates.bare`)
- Ship [`templates/bare/`](../templates/bare/INSTALL.md) (`nix flake init -t github:vraelg/kikko#bare`): ~150 lines total across `flake.nix`, `disko.nix`, `configuration.nix`, and a clunky 3-step manual `INSTALL.md` (`lsblk` → `disko` → `nixos-install` → `reboot`).
- Zero `kikkoVars`, zero custom DSL, zero wrapper installers; boots stock Linux `6.18` LTS with 4K LUKS2 + `btrfs`, TTY, `vim`, and `git`.

### Phase 2 — Standalone `flake.nixosModules.*` Utility Bricks (`./bricks/`)
- **Phase 2A (Security, Networking & Kernel)**:
  - `polkit-ban` — disable Polkit + `system.forbiddenDependenciesRegexes = [ "-polkit-" ]` + assertion
  - `mounts-softpanorama` — `/proc` `hidepid=2`, protective `noexec,nosuid,nodev` mount regimen, `input`/`proc` group ban assertions
  - `pam-hardening` — `pam_securetty`, `pam_access`, `pam_wheel`, `pam_faillock`, `pam_faildelay`, `pam_umask`, opt-in `u2f`/`pwquality`
  - `wifi-iwd-impala` — Polkit-free Omarchy-style `iwd` + `impala` + least-privilege `kikko-wifi` D-Bus policy + MAC randomization + `dhcpcd`
  - `net-dnscrypt-nftables` — `dnscrypt-proxy` (`127.0.0.1:53`) + minimal default-deny `nftables` + `chrony` NTS + IPv6 toggle (zero `gomplate`)
  - `ssh-sftp-airlock` — closed-by-default hardened `sshd` + chrooted `sshd-sftp` + >=4096-bit DH moduli
  - `kernel-hardened` — pinned `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + PlagueOS/KSPP Kconfig whittling + Lockdown LSM + sysctls + modprobe blacklists
- **Phase 2B (Desktop & VM Containment)**:
  - `desktop-hyprland-seatd` — Polkit-free `seatd` + Hyprland + PipeWire + monochrome terminal/launcher baseline (zero Hjem/gomplate required)
  - `vm-isolated-host` — Host-side VM containment primitives (static per-VM UIDs, namespace-sandboxed `virtiofsd`, rootless `passt`, `vhost-vsock-pci`, `PrivatePIDs`/`~io_uring_*` QEMU units, `nftables` VM LAN/loopback egress cage)
  - `vm-gui-wayland` — Host-side CID-pinned `AF_VSOCK` Wayland bridge (`kikko-wayland-relay` `--secctx`/`--no-clipboard` + `waypipe client` + `kikko-vsock-gate`, optional PipeWire audio, `kikko-fido2-broker`, and URL gate)
  - `vm-app-guests` — declarative NixOS GUI App VMs (Antigravity, Firefox) built directly from `nixpkgs` with zstd SquashFS `/nix/store`, Wayland-over-`AF_VSOCK`, and per-App scoped `allowUnfree`

### Phase 3 — Individual Static-PIE Rust Tools, Standalone Disko Bricks & Transparent Appliances
- Export each of the 7 single-purpose zero-crate `musl` Rust boundary daemons individually under `flake.packages.{x86_64-linux,aarch64-linux}.<tool>` (`kikko-fido2-broker`, `kikko-fido2-guest`, `kikko-wayland-relay`, `kikko-vsock-gate`, `kikko-guest-ipc`, `kikko-serial-hub`, `kikko-mcast-join`) with `allowedReferences = []`.
- Export standalone Disko layout modules (`flake.diskoModules.{btrfs-luks2,ext4-luks2,xfs-thin-lvm,zfs-native}`) under `./bricks/disko/` with plain `options.kikko.disko.*`.
- Export pure-data **appliance recipes** (`bricks/appliances.nix` -> `flake.lib.brickCatalog`: `bare`, `server-airlock`, `laptop-minimal`, `hypervisor-minimal`, `app-hypervisor`) that external CLI installers expand verbatim into explicit brick `imports` rather than wrapping in opaque meta-modules.

### Phase 4 — Brick Catalog & Reframed Entry Point
- Publish [`docs/bricks.md`](./bricks.md) cataloging every brick, transparent appliance recipe, exact LoC, copy-paste steal path, and step-by-step glomming recipes.
- Lead [`README.md`](../README.md) with the Bare Starter, Brick Catalog, and Transparent Appliances, clearly framing `kikko.nix` / `nixosConfigurations.workstation` as an optional **Reference Assembly**.
