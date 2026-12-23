# Security Policy

## Recommended Posture & Threat-Model Assumptions

- **Physical Isolation First**: Kikko's primary, blessed deliverable is a **trust-minimized, afternoon-scannable NixOS bootstrapper** (`tty-hardened` / `foundation` bricks, zero `inputs.kikko` on disk) intended to provision both **hardened personal hosts** and **disposable physical AI development machines** on separate physical hardware.
- **"Home Sweet Home" Physical Security Default**: By default, Kikko defends powered-off data at rest (4K LUKS2 Argon2id / native OpenZFS) while assuming you physically trust your home/office desk rather than layering complex TPM2 or Secure Boot attestation daemons. For travel or hostile-physical-access scenarios, use **GRUB encrypted `/boot`** or **detached LUKS2 headers on a separate USB boot key** (`flake.lib.mkDiskoLayout` / `kikko-plan.janet`).
- **Higher-TCB Single-Machine Consolidation (`isolation` / `hyprland-vms`)**: Single-machine KVM + Wayland VM consolidation pulls **~14,900 LOC of AI-generated Rust performing `unsafe` FFI over Wayland and CTAPHID/CBOR protocols**. It is **explicitly discouraged** when running AI agents on a separate physical machine is feasible, and is offered only for operators who accept that expanded TCB.

---

## Scope

Security reports should target Kikko's active **two-realm brick architecture**:

- **Bare Encrypted Starter & Bespoke Storage Compiler**: [`templates/bare/`](./templates/bare/INSTALL.md), [`lib/disko-builder.nix`](./lib/disko-builder.nix)
- **Foundation Bricks & Disko Layouts**: [`bricks/`](./bricks/default.nix) (10 foundation bricks), [`bricks/disko/`](./bricks/disko/default.nix)
- **Isolation Bricks**: [`bricks/vm-isolated-host.nix`](./bricks/vm-isolated-host.nix), [`bricks/vm-gui-wayland.nix`](./bricks/vm-gui-wayland.nix), [`bricks/vm-patch-airlock.nix`](./bricks/vm-patch-airlock.nix), [`bricks/vm-app-guests.nix`](./bricks/vm-app-guests.nix), [`bricks/vm-gpu-passthrough.nix`](./bricks/vm-gpu-passthrough.nix), [`bricks/vm-sys-gui.nix`](./bricks/vm-sys-gui.nix)
- **Static-PIE `musl` Rust Boundary Tools**: `rust/bins/{kikko-wayland-relay,kikko-fido2-broker,kikko-vsock-gate,kikko-guest-ipc,kikko-fido2-guest,kikko-serial-hub,kikko-mcast-join}` and `rust/crates/*` built by [`pkgs/ipc-helpers.nix`](./pkgs/ipc-helpers.nix)
- **Catalog, Unprivileged TUI Planner & Audit CLIs**: [`bricks/appliances.nix`](./bricks/appliances.nix), [`scripts/kikko-plan.janet`](./scripts/kikko-plan.janet), [`scripts/kikko-brick.janet`](./scripts/kikko-brick.janet), [`scripts/lib/policy.janet`](./scripts/lib/policy.janet), [`scripts/gen-wl-proto.janet`](./scripts/gen-wl-proto.janet)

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

Kikko supports stock-CLI integrity verification requiring **zero Kikko runtime trust**:

- **Option B Staging & Installed Trees (`kikko-plan.janet` / `run-install.sh`)**: Emits stock `SHA256SUMS` covering every staged/installed file (including `BOOT.sha256` and, under `ephemeral-root`, `PERSIST-STATIC.mtree`), verified offline with stock `sha256sum -c --strict`, `bsdtar --format mtree`, and `kikko-persist-audit`.
- **Signed Sealed Brick Trees (`kikko-brick.janet seal`)**: Adds detached OpenSSH `SHA256SUMS.sig` (`kikko-seal-v1`) + deterministic `baseline.tar`. Verify offline using only stock `ssh-keygen -Y verify`, `sha256sum -c --strict`, `bsdtar --format mtree`, `diff`, and `nix-store --verify --check-contents`.
