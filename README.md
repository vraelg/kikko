# Kikko

**Kikko** (亀甲 — tortoise-shell armor; following [Archvault](https://github.com/atweiden/archvault) and [Voidvault](https://github.com/atweiden/voidvault)) is a **trust-minimized, afternoon-scannable NixOS bootstrapper** designed for both **hardened personal hosts** and **disposable physical AI development boxes**. Its unprivileged Stage-1 planner runs strictly inside the LiveUSB (or staging) environment, compiling encrypted NixOS storage topologies and standalone hardening bricks into flat, self-owned `/etc/nixos/` files (`~480–1,980` LOC on the blessed path, zero `inputs.kikko`). Save for those plain NixOS configs plus recovery documentation and verification checksums (`RECOVERY.md`, `SHA256SUMS`, `BOOT.sha256`), nothing lands on the target disk beyond stock NixOS — Kikko itself never leaves the LiveUSB environment. Single-machine `hyprland-vms` consolidation is also available, strictly behind explicit higher-TCB disclaimers.

> [!WARNING]
> Running Disko **destroys all partitions and data** on the configured target disk (and separate boot disk, if enabled). Always inspect `lsblk` and `run-install.sh` first.

## Disclaimer & Authorship (Read This First)

Kikko is ultimately a **sophisticated dev-environment setup script** — not much different from a heavily refined dotfiles repository on GitHub, informed by years of daily-driving Linux and two prior CLI/TUI Linux installers written pre-AI and still actively maintained: [Archvault](https://github.com/atweiden/archvault) and [Voidvault](https://github.com/atweiden/voidvault). It started primarily because Omarchy is far too integrated with AI, and because past experience with out-of-the-box Linux meta-distributions (such as ArchBang) pushed toward stock Linux distros customized with purpose-built scripts rather than meta-distros (such as the Omarchy-derived Ryoku for NixOS). In that narrow sense, Kikko is a personal bikeshed.

Unlike Archvault and Voidvault, however, **Kikko was created by Gemini inside Google's Antigravity.** Note the central irony: a project built to isolate AI-assisted software development (including inside Google's Antigravity) was itself written by that AI. That tension is why the CLI/TUI bootstrapper adopts a single **blessed path** aimed at AI trust minimization through obvious, simple solutions — emitting a small, plain NixOS configuration a human can inspect in an afternoon rather than asking anyone to trust opaque tooling. (Only the opt-in higher-TCB `isolation` VM modules and the frozen legacy monolith remain in the repository as secondary reference parts to audit, borrow from, or discard.)

- **AI-Generated Works — Gavriel Aela (`<aela@tuta.com>`)**: A house pen name credited for all AI-generated code, documentation, and even the Git commit messages. None of those artifacts are hand-written by a human.
- **Ideation — Andrew Weidenbaum (`<atweiden@ioiojo.com>`)**: The legal person responsible solely for *acknowledging the existence of the idea* — bringing the idea to a coding agent, staying with it across many rounds of massaging and revision until willing to publish the result, and then typing `git push` and pressing Enter.

---

## Design Posture: Physical Isolation First, "Home Sweet Home" by Default

1. **Blessed Path — Physically Separate Your Personal Box and Your AI Box**: The most defensible way to contain untrusted AI agents is **two physical machines** — a hardened personal host and a disposable physical AI development box, both bootstrapped cleanly via Kikko's `tty-hardened` lane in plain Nix that a single human can read in an afternoon (**zero `inputs.kikko`**, zero custom binaries, zero daemon runtime).
2. **Physical Threat Model ("Home Sweet Home")**: By default, Kikko assumes you physically trust your own desk/home and focuses on strong at-rest encryption (4K LUKS2 Argon2id / native OpenZFS) plus low-complexity, auditable NixOS hardening rather than brittle TPM2/attestation stacks. When you travel or want raw-ciphertext deniability, Kikko natively supports **GRUB encrypted `/boot`** and **detached LUKS2 headers on a separate USB boot key** — without adding extra runtime daemons.
3. **Single-Machine `hyprland-vms` Consolidation (Higher-TCB — Discouraged When Physical Separation Is Feasible)**:

> [!CAUTION]
> **Read before using `hyprland-vms` or any `isolation` brick**: Single-machine KVM + Wayland VM consolidation pulls `inputs.kikko` and **~14,900 lines of AI-generated Rust performing `unsafe` FFI over low-level Wayland and CTAPHID/CBOR protocols** (plus ~4,275 lines of VM NixOS modules). **Do not rely on `hyprland-vms` if you can physically separate your AI development hardware from your personal machine.** Physical separation eliminates an entire class of compositor, hypervisor, and AI-written parser risk at zero TCB cost; `hyprland-vms` exists strictly as an opt-in consolidation fallback for operators who explicitly choose to audit and accept that larger TCB.

---

## What's in This Repo vs. What Lands on Your Disk

This repository is **large** (it contains the storage/planning compiler, standalone Host/VM modules, static-PIE Rust boundary daemons, a booted QEMU/KVM test suite, and a frozen legacy monolith kept for reference). What actually lands in `/etc/nixos/` on your target machine on the blessed path is deliberately small, flat, and afternoon-scannable:

| Surface | Lives Where | Footprint & Dependencies |
| :--- | :--- | :--- |
| **Blessed Path — Hardened TTY / AI Box (`tty-hardened`) & Personal Laptop (`personal-desktop`)** | Target `/etc/nixos/` | **~480–1,980 LOC** plain Nix (`flake.nix`, `disko.nix`, `configuration.nix`, boilerplate-free single-phase `kikko-options.nix`, vendored standalone foundation bricks) + recovery docs & checksums (`RECOVERY.md`, `SHA256SUMS`, `BOOT.sha256`). **Zero `inputs.kikko`**, zero custom binaries, zero Kikko runtime. |
| **Higher-TCB Consolidation (`hyprland-vms` — opt-in, discouraged vs. physical separation)** | Target `/etc/nixos/` | Flat NixOS config + `inputs.kikko` pulling ~4.3k LOC isolation modules and 7 static-PIE `musl` Rust boundary daemons (~14.9k LOC AI-generated Rust with `unsafe` FFI, 1 pinned crate: `libc 0.2.180`, `allowedReferences = []`). |
| **Stage-1 TUI Planner & Storage Compiler** | Repo / LiveUSB only | `scripts/kikko-plan.janet`, `scripts/lib/policy.janet`, `lib/storage.nix`, `lib/disko-builder.nix` (~5.9k LOC). Runs unprivileged (refuses `uid 0`), enforces 16-brick `securityPolicy`, emits your config + `SHA256SUMS` + LiveUSB-only `run-install.sh`, and **never leaves the LiveUSB environment**. |
| **Paranoid Fallback CLI, Tests & Frozen Monolith** | Repo only | `scripts/kikko-brick.janet`, `tests/` (incl. live booted KVM `vm-runtime`), and the frozen `kikko.nix` / `modules/` / `resources/` reference monolith (~65k+ LOC). |

---

## Quickstart (Plan → Inspect → Dumb Execute)

### Primary Path — Unprivileged Stage-1 Planner (`kikko-plan` → `run-install.sh`)

Run the **unprivileged** Stage-1 planner ([`scripts/kikko-plan.janet`](./scripts/kikko-plan.janet), backed by `flake.lib.planContract` and `flake.lib.mkDiskoLayout` — unconditionally refuses `uid 0` like Arch `makepkg` & Void `xbps-src`, zero `sudo`, zero block-device I/O). It compiles Voidvault-grade storage topologies (`btrfs-luks2`, `bcachefs-luks2`, custom-sized `xfs-thin-lvm` [LUKS2], `zfs-native`, **detached LUKS2 headers** on a separate boot disk, GRUB unified LUKS1/split LUKS2, or Limine, single-phase or two-phase hydrate) into flat NixOS files + a readable LiveUSB-only `run-install.sh`, never installing Kikko onto the target disk:

```bash
git clone https://github.com/vraelg/kikko && cd kikko
nix --experimental-features "nix-command flakes" develop .#verify

# Stage 1 (unprivileged): choose 1a) tty-hardened (servers / disposable AI box)
#                         or 1b) personal-desktop (hardened Polkit-free Wayland laptop, zero VMs, zero inputs.kikko)
#                         or 2)  hyprland-vms (higher-TCB single-machine consolidation; see CAUTION above)
janet ./scripts/kikko-plan.janet --out /tmp/kikko-plan
# Optional zero-device / zero-$HOME / zero-network empty-root bubblewrap cage (Linux):
# ./scripts/kikko-plan-sandbox.sh --out /tmp/kikko-plan

# Stage 2 (human inspection gate): verify SHA256SUMS, brick digests, flake.lock pins, 16-brick securityPolicy, zero hidden files/symlinks & read every command before sudo
janet ./scripts/kikko-plan.janet verify /tmp/kikko-plan
# Or inside the read-only empty-root sandbox: ./scripts/kikko-plan-sandbox.sh verify /tmp/kikko-plan
find /tmp/kikko-plan -ls
less /tmp/kikko-plan/run-install.sh /tmp/kikko-plan/kikko-options.nix /tmp/kikko-plan/disko.nix

# Stage 3 (dumb execution — Kikko stays on LiveUSB): zero git needed; partitions with locked .#disko, installs stock NixOS + root-owned /etc/nixos + SHA256SUMS/BOOT.sha256 + RECOVERY.md
sudo /tmp/kikko-plan/run-install.sh
```

Day-2 feature toggles (e.g., enabling IPv6, switching display managers, or opening SSH) stay plain NixOS: edit one line at the top of `/etc/nixos/kikko-options.nix` (vendored `./bricks/*.nix` stay byte-for-byte untouched for `diff -u`) and run `sudo nixos-rebuild switch --flake path:/etc/nixos#<host>` — zero Kikko runtime required.

### Manual Bare Starter Fallback (`templates/bare/`)

Prefer zero planner tooling? Start from the ~184-line encrypted NixOS starter template ([`templates/bare/INSTALL.md`](./templates/bare/INSTALL.md)) and read/copy individual bricks one file at a time (or emit/verify a brick tree offline via [`scripts/kikko-brick.janet`](./scripts/kikko-brick.janet)):

```bash
nix --experimental-features "nix-command flakes" flake init -t github:vraelg/kikko#bare
test -d /sys/firmware/efi/efivars && lsblk -o NAME,SIZE,MODEL,TRAN
vim disko.nix flake.nix configuration.nix          # Edit only `# --- config.h ---`
git init && git add -A && nix --experimental-features "nix-command flakes" flake lock
sudo nix --experimental-features "nix-command flakes" run .#disko -- --mode destroy,format,mount ./disko.nix
sudo nixos-generate-config --no-filesystems --root /mnt && cp /mnt/etc/nixos/hardware-configuration.nix .
# Set `includeHardwareConfig = true;` in configuration.nix, copy repo to /mnt/etc/nixos, then install:
git add -A && sudo mkdir -p /mnt/etc/nixos && sudo cp -a . /mnt/etc/nixos/
sudo nixos-install --flake /mnt/etc/nixos#myhost && sudo nixos-enter --root /mnt -c 'passwd admin'
sync && sudo umount -R /mnt && sudo cryptsetup close crypted-root && sudo reboot
```

Once booted into your encrypted TTY (or before rebooting on Wi-Fi-only laptops — include `wifi-iwd-impala`), either **import** bricks via `inputs.kikko.nixosModules.<brick>` or **copy** standalone foundation files from `./bricks/` straight into `./bricks/` and drop Kikko as a flake input (every brick uses standard `{ config, lib, pkgs, ... }:` arguments — zero `kikkoVars`, zero `specialArgs`, zero templating).

---

## Two Realms at a Glance

- **Foundation (`foundation` — Blessed Afternoon-Scannable Path)** — **10** Host OS bricks (`polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `wifi-iwd-impala`, `net-dnscrypt-nftables`, `ssh-sftp-airlock`, `kernel-hardened` with opt-in `enableVfio`, `desktop-hyprland-seatd` with TTY default + opt-in Polkit-free `tuigreet`/`ly`/`agreety`, opt-in symlink-free `ephemeral-root` with `kikko-persist-diff`/`kikko-persist-passwd`/`kikko-persist-audit`, and opt-in slim `etc-overlay-audit` with immutable EROFS `/etc` + Chimera-style `A`/`M`/`D` `kikko-etc-diff`) + 4 dual-mode Disko layouts (`btrfs-luks2`, `ext4-luks2`, `xfs-thin-lvm` [LUKS2], `zfs-native`) + bespoke zero-`kikkoVars` `flake.lib.mkDiskoLayout` compiler (`bcachefs-luks2`, custom-sized `xfs-thin-lvm` [LUKS2], detached LUKS2 headers, dual-disk `/boot`). Zero user apps, zero compilers, zero unfree software.
- **Isolation (`isolation` — Higher-TCB Opt-In Consolidation; Physical Separation Recommended Instead)** — **6** VM containment bricks (`vm-isolated-host` with headless `pkgs.qemu_test`, per-VM `vhost-device-vsock`, & default read-only `sharedDir` structurally banning writable `/home/*`; `vm-gui-wayland` with isolated `kikko-wp-*` `waypipe --no-gpu` UIDs, privilege-separated `kikko-fido2` UID with per-VM `allowedRpIds`/SAK, XML-generated strict Wayland `--allowlist` + `S_ISREG` FD gating + `--no-fullscreen`, & linear Rust `--scrub-clip`/`--validate-url`; `vm-patch-airlock` pure-data patch/bare-Git export; `vm-app-guests` with Guest-only patched `waypipe 0.11.0 --local-clipboard` & per-Guest `allowUnfreePackages`; `vm-gpu-passthrough` Architecture A Studio/AI VFIO VMs; and `vm-sys-gui` Architecture B headless Dom0 + ephemeral offline `sys-gui` compositor VM), 7 standalone static-PIE `musl` Rust tools (`allowedReferences = []`, single pinned `libc 0.2.180` crate), 4 declarative App Guests (`antigravity`, `firefox`, `libreoffice`, `dev-sandbox`), and 7 transparent appliances.

See **[docs/bricks.md](./docs/bricks.md)** for the full brick catalog and composition recipes, **[docs/sys-gui.md](./docs/sys-gui.md)** for Architecture A & B VFIO passthrough, and **[docs/security-audit-guide.md](./docs/security-audit-guide.md)** for the trust-boundary matrix, Host parser inventory, and invariant ledger.

---

## Verifying

```bash
# Ephemeral reviewer shell (x86_64-linux & aarch64-linux; or `nix profile add .#dev-tools`)
nix --experimental-features "nix-command flakes" develop .#verify

just verify                                           # 5-stage suite (Janet, shellcheck, Rust, nix-parse, nixdoc, eval, docs)
janet ./scripts/verify.janet --flake                  # Full real-Nixpkgs .drvPath & rendered-config matrix
nix build --no-link .#checks.x86_64-linux.vm-runtime  # Booted QEMU/KVM live containment nixosTest (also aarch64-linux)
```

---

## Documentation

- **[docs/bricks.md](./docs/bricks.md)** — Complete brick, Disko, Rust tool & appliance catalog, composition recipes, and residual threat model
- **[docs/sys-gui.md](./docs/sys-gui.md)** — Architecture A Dual-GPU Studio/AI VFIO (`vm-gpu-passthrough`) & Architecture B Headless Dom0 + Ephemeral `sys-gui` (`vm-sys-gui`)
- **[docs/security-audit-guide.md](./docs/security-audit-guide.md)** — Audit scope, trust-boundary UID/socket/sudo matrix, Host parser inventory, and machine-checked invariant ledger
- **[SECURITY.md](./SECURITY.md)** — Vulnerability reporting scope and zero-Kikko stock-CLI release/seal verification
- **[templates/bare/INSTALL.md](./templates/bare/INSTALL.md)** — Manual bare-starter install & zero-network LiveUSB rescue guide
- **[docs/roadmap.md](./docs/roadmap.md)** — Two-realm brick architecture, design rules, and KikkoScript (`kk`) roadmap
- **[docs/kernels.md](./docs/kernels.md)** — Pinned `anthraxx/linux-hardened`, reproducible signing modes, and binary cache matrix
- **[docs/agentic-workflow.md](./docs/agentic-workflow.md)** & **[AGENTS.md](./AGENTS.md)** — Verification harness, hooks, and engineering invariants

*Frozen reference monolith*: [`kikko.nix`](./kikko.nix) (`nixosConfigurations.workstation`) remains CI-verified for reference — see [bootstrap](./docs/bootstrap.md), [VM profiles](./docs/vm-profiles.md), [languages & editor](./docs/languages-and-editor.md), [WireGuard](./docs/wireguard.md), and [KikkoScript migration](./docs/kikkoscript-migration.md).
