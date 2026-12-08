# Kikko Roadmap — The "Tailwind CSS" of NixOS

**Philosophical North Star**: *Void : Arch :: Kikko : NixOS* (and *runit : systemd*).

Kikko's [`README.md`](../README.md) promises a pick-n-pull junkyard of auditable security, storage, kernel, networking, desktop, and VM containment parts. Previously, those ideas lived behind a monolithic `kikkoVars` god-object (`modules/host/default.nix`, `lib/engine.nix`, `kikko-install.sh`, `kikko-hydrate.janet`) with zero exported `nixosModules` or `templates`.

This roadmap flips the priority order: **deliberately clunky, boring, auditable foundations first; small, orthogonal, stealable Lego bricks second; optional turnkey orchestration last.**

*(The interactive CLI/TUI bootstrapper is intentionally delayed pending an alpha release of [KikkoScript](https://github.com/vraelg/kikkoscript) — see [`docs/kikkoscript-migration.md`](./kikkoscript-migration.md). When `kk` arrives, it will simply generate plain Nix files importing whichever bricks the user selected, closer to `void-installer` than to a stateful provisioning framework.)*

---

## Design Rules for Every Kikko Brick

1. **Single-File Stealability**: Every brick under `./bricks/` stays small (~35–250 lines) so an untrusting human can audit the entire file in minutes and either import `kikko.nixosModules.<brick>` or `cp` the file into their own repository and drop Kikko as a flake input.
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
  - `vm-isolated-host` — Host-side VM containment primitives (static per-VM UIDs, namespace-sandboxed `virtiofsd`, `PrivatePIDs`/`~io_uring_*` QEMU template, `nftables` VM LAN/loopback egress cage)

### Phase 3 — Individual Static-PIE Rust Tools & Standalone Disko Bricks
- Export each of the 7 single-purpose zero-crate `musl` Rust boundary daemons individually under `flake.packages.{x86_64-linux,aarch64-linux}.<tool>` (`kikko-fido2-broker`, `kikko-fido2-guest`, `kikko-wayland-relay`, `kikko-vsock-gate`, `kikko-guest-ipc`, `kikko-serial-hub`, `kikko-mcast-join`) with `allowedReferences = []`.
- Export standalone Disko layout modules (`flake.diskoModules.{btrfs-luks2,ext4-luks2,xfs-thin-lvm,zfs-native}`) under `./bricks/disko/` with plain `options.kikko.disko.*`.

### Phase 4 — Brick Catalog & Reframed Entry Point
- Publish `docs/bricks.md` cataloging every brick, its exact LoC, copy-paste steal path, and step-by-step glomming recipes.
- Lead [`README.md`](../README.md) with the Bare Starter and Lego Brick Catalog, clearly framing `kikko.nix` / `nixosConfigurations.workstation` as an optional **Reference Assembly**.
