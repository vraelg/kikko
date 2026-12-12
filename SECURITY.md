# Security Policy

## Scope

Security reports should target Kikko's active **two-realm brick architecture**:

- **Bare Encrypted Starter & Bespoke Storage Compiler**: [`templates/bare/`](./templates/bare/INSTALL.md), [`lib/disko-builder.nix`](./lib/disko-builder.nix)
- **Foundation Bricks & Disko Layouts**: [`bricks/`](./bricks/default.nix) (11 foundation bricks incl. `etc-overlay-audit` & `boot-secure-limine`), [`bricks/disko/`](./bricks/disko/default.nix)
- **Isolation Bricks**: [`bricks/vm-isolated-host.nix`](./bricks/vm-isolated-host.nix), [`bricks/vm-gui-wayland.nix`](./bricks/vm-gui-wayland.nix), [`bricks/vm-patch-airlock.nix`](./bricks/vm-patch-airlock.nix), [`bricks/vm-app-guests.nix`](./bricks/vm-app-guests.nix), [`bricks/vm-gpu-passthrough.nix`](./bricks/vm-gpu-passthrough.nix), [`bricks/vm-sys-gui.nix`](./bricks/vm-sys-gui.nix)
- **Static-PIE `musl` Rust Boundary Tools**: `rust/bins/{kikko-wayland-relay,kikko-fido2-broker,kikko-vsock-gate,kikko-guest-ipc,kikko-fido2-guest,kikko-serial-hub,kikko-mcast-join}` and `rust/crates/*` built by [`pkgs/ipc-helpers.nix`](./pkgs/ipc-helpers.nix)
- **Catalog, Unprivileged TUI Planner & Audit CLIs**: [`bricks/appliances.nix`](./bricks/appliances.nix), [`scripts/kikko-plan.janet`](./scripts/kikko-plan.janet), [`scripts/kikko-brick.janet`](./scripts/kikko-brick.janet), [`scripts/gen-wl-proto.janet`](./scripts/gen-wl-proto.janet)

The legacy monolith (`kikko.nix`, `modules/{host,cli,guest,microvm,storage}/`, `lib/engine.nix`, `guests/`, `resources/`) is frozen as a CI-verified reference and is **out of scope** for active security advisories.

See [`docs/security-audit-guide.md`](./docs/security-audit-guide.md) for the complete trust-boundary matrix, Host parser attack-surface inventory, fuzz targets (`rust/fuzz/`), and documented residual trade-offs.

---

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for an unpatched security vulnerability (such as a Guest-to-Host escape, Wayland relay bypass, FIDO2 policy bypass, VFIO/IOMMU isolation flaw, patch-airlock smuggling, or cryptographic seal bypass).

1. Report privately via GitHub Security Advisories (**Security -> Advisories -> Report a vulnerability**) on this repository.
2. Include a minimal reproduction, affected commit SHA (`git rev-parse HEAD`), affected brick or binary, and impact on the trust boundaries listed in [`docs/security-audit-guide.md`](./docs/security-audit-guide.md).
3. We aim to acknowledge reports within **72 hours** and publish a fix plus regression test in [`tests/eval.nix`](./tests/eval.nix) or the relevant Rust binary `--self-test` / fuzzer before disclosure.

---

## Cryptographic Verification of Releases & Sealed Systems

Kikko hosts support two stock-CLI integrity mechanisms requiring **zero Kikko runtime trust**:

1. **Out-of-Band Declarative Rebuild Epoch Checkpoints (`etc-overlay-audit` / `kikko-audit --checkpoint`)**: Writes chained `EPOCH.json` (`prevEpochHash` → `epoch++`), full-tree `NIXOS.mtree` (100% of `/etc/nixos` incl. hidden dotfiles and `.git/`), `BOOT.mtree`, `CHECKPOINT.sha256`, and detached `CHECKPOINT.sha256.sig` (`kikko-checkpoint-v1`) to an **out-of-band** medium, paired with immutable EROFS `/etc` (`system.etc.overlay`) and Chimera-style `A`/`M`/`D` `kikko-audit --system` reporting.
2. **In-Tree Brick Seals (`kikko-brick.janet seal`)**: Emits plain-text `SHA256SUMS` + detached `SHA256SUMS.sig` (`kikko-seal-v1`) + deterministic `baseline.tar`. Verify offline using only stock `ssh-keygen -Y verify`, `sha256sum -c --strict`, `bsdtar --format mtree`, `diff`, and `nix-store --verify --check-contents`.
