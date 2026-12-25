# Kikko

**Kikko** (亀甲, *tortoise-shell armor*) is an installer that sets up an encrypted, hardened [NixOS](https://nixos.org/) Linux system from a bootable USB stick.

It runs only on the USB stick, asks how you want your computer set up, and writes out a small folder of plain-text configuration files you can read before anything touches your hard drive. After NixOS installs from those files, your computer runs stock NixOS — Kikko never leaves the USB stick (aside from recovery notes and checksums).

Use it for a personal laptop, a server, or a separate throwaway computer for running AI coding tools away from your personal files. It also includes an optional single-computer virtual-machine mode, though using two separate machines is simpler and safer.

## Note

Kikko is a dev-environment setup script — basically an ambitious dotfiles repo, informed by years of daily-driving Linux and two actively maintained pre-AI installers ([Archvault](https://github.com/atweiden/archvault), [Voidvault](https://github.com/atweiden/voidvault)). It exists because Omarchy is too tied up with AI, and past experience with pre-packaged distros (like ArchBang, or Omarchy-derived Ryoku for NixOS) pushed toward stock Linux customized with straightforward scripts. In that narrow sense, it is a bikeshed.

Unlike Archvault and Voidvault, **Kikko was written by Google Gemini inside Antigravity.** The irony — AI containment tooling written by the AI being contained — is why the bootstrapper centers on one obvious path: emitting small, plain NixOS files a human can audit in an afternoon. (The opt-in VM isolation modules and frozen legacy monolith remain in the repo as secondary/reference code.)

- **AI-Generated Works — Gavriel Aela (`<aela@tuta.com>`)**: A house pen name credited for all AI-generated code, documentation, and even the Git commit messages. None of those artifacts are hand-written by a human.
- **Ideation — Andrew Weidenbaum (`<atweiden@ioiojo.com>`)**: The legal person responsible solely for *acknowledging the existence of the idea* — bringing the idea to a coding agent, staying with it across many rounds of massaging and revision until willing to publish the result, and then typing `git push` and pressing Enter.

## Install

> [!WARNING]
> Disko wipes the target disk (and separate boot disk, if configured). Check `lsblk` and read `run-install.sh` first.

From a NixOS LiveUSB (Stage 1 refuses `uid 0` like `makepkg` / `xbps-src`):

```bash
git clone https://github.com/vraelg/kikko && cd kikko
nix --experimental-features "nix-command flakes" develop .#verify

# 1. Plan (unprivileged; optional bwrap cage: ./scripts/kikko-plan-sandbox.sh --out /tmp/kikko-plan)
#    Lanes: 1a) tty-hardened   1b) personal-desktop   2) hyprland-vms (higher-TCB; see below)
janet ./scripts/kikko-plan.janet --out /tmp/kikko-plan

# 2. Verify & inspect before sudo
janet ./scripts/kikko-plan.janet verify /tmp/kikko-plan
less /tmp/kikko-plan/run-install.sh /tmp/kikko-plan/kikko-options.nix /tmp/kikko-plan/disko.nix

# 3. Execute (zero git; installs stock NixOS + root-owned /etc/nixos + RECOVERY.md/SHA256SUMS/BOOT.sha256)
sudo /tmp/kikko-plan/run-install.sh
```

Day-2 toggles: edit `/etc/nixos/kikko-options.nix`, then `sudo nixos-rebuild switch --flake path:/etc/nixos#<host>`.

Zero-planner manual starter (~184 LOC): `nix --experimental-features "nix-command flakes" flake init -t github:vraelg/kikko#bare` ([templates/bare/INSTALL.md](./templates/bare/INSTALL.md)).

## Posture & Layout

- **Physical isolation first**: `tty-hardened` (servers / disposable AI box) and `personal-desktop` (Polkit-free Hyprland + `seatd` + `iwd`) land ~480–1,980 LOC of flat Nix in `/etc/nixos/`, **zero `inputs.kikko`**, zero custom binaries, zero Kikko runtime.
- **"Home sweet home" physical threat model**: strong at-rest encryption, no TPM2/attestation bloat. Optional GRUB encrypted `/boot`, Limine, or detached LUKS2 headers on USB.

> [!CAUTION]
> **`hyprland-vms` / `isolation` bricks are higher-TCB**: they pull `inputs.kikko` plus ~4.3k LOC of VM modules and ~14.9k LOC of AI-written `unsafe` Rust (Wayland/CTAPHID/vsock boundary daemons). Prefer two physical machines when feasible; audit [docs/security-audit-guide.md](./docs/security-audit-guide.md) first if opting in.

| Path | Role |
| :--- | :--- |
| `scripts/kikko-plan.janet`, `scripts/kikko-plan-sandbox.sh`, `scripts/lib/policy.janet` | LiveUSB-only unprivileged planner, 16-brick policy gate, `bwrap` cage |
| `bricks/` (`foundation`, 10 modules) | `polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `wifi-iwd-impala`, `net-dnscrypt-nftables`, `ssh-sftp-airlock`, `kernel-hardened`, `desktop-hyprland-seatd`, opt-in `ephemeral-root`, opt-in EROFS `etc-overlay-audit` |
| `bricks/disko/`, `lib/disko-builder.nix` | `btrfs-luks2`, `ext4-luks2`, `xfs-thin-lvm` (LUKS2), `bcachefs-luks2`, `zfs-native`, detached LUKS2 headers |
| `bricks/` (`isolation`, 6 modules), `rust/` (7 bins) | Opt-in QEMU/KVM + `waypipe` + `fido2` + VFIO (`vm-isolated-host`, `vm-gui-wayland`, `vm-patch-airlock`, `vm-app-guests`, `vm-gpu-passthrough`, `vm-sys-gui`); static-PIE `musl`, 1 pinned crate (`libc 0.2.180`) |
| `templates/bare/`, `scripts/kikko-brick.janet` | Manual ~184 LOC encrypted starter & offline brick CLI |
| `kikko.nix`, `modules/`, `guests/` | Frozen legacy workstation monolith (CI-verified, reference only) |

## Verify

```bash
nix --experimental-features "nix-command flakes" develop .#verify   # or: nix profile add .#dev-tools
just verify                                                         # Janet, shellcheck, Rust, nix-parse, nixdoc, eval, docs
janet ./scripts/verify.janet --flake                                # full Nixpkgs .drvPath & config matrix
nix build --no-link .#checks.x86_64-linux.vm-runtime                # booted QEMU/KVM nixosTest (also aarch64-linux)
```

## Docs

- [docs/bricks.md](./docs/bricks.md) — brick, Disko, Rust tool & appliance catalog
- [docs/sys-gui.md](./docs/sys-gui.md) — VFIO passthrough (Arch A) & ephemeral `sys-gui` (Arch B)
- [docs/security-audit-guide.md](./docs/security-audit-guide.md) — threat boundaries, parser inventory, invariant ledger
- [SECURITY.md](./SECURITY.md) — disclosure & stock-CLI seal verification
- [templates/bare/INSTALL.md](./templates/bare/INSTALL.md) — manual starter & offline LiveUSB rescue
- [docs/roadmap.md](./docs/roadmap.md) — architecture & KikkoScript (`kk`) migration plan
- [docs/kernels.md](./docs/kernels.md) — `linux-hardened`, reproducible signing, cache matrix
- [docs/agentic-workflow.md](./docs/agentic-workflow.md) / [AGENTS.md](./AGENTS.md) — harness, hooks, invariants

*Frozen monolith*: [kikko.nix](./kikko.nix) — [bootstrap](./docs/bootstrap.md), [vm-profiles](./docs/vm-profiles.md), [languages-and-editor](./docs/languages-and-editor.md), [wireguard](./docs/wireguard.md), [kikkoscript-migration](./docs/kikkoscript-migration.md).
