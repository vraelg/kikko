# Kikko

**Kikko** (亀甲 — tortoise-shell armor; inspired by [Voidvault](https://github.com/atweiden/voidvault)) is a 180-line bare encrypted NixOS starter paired with standalone, zero-coupling NixOS bricks (`nixosModules.*`), dual-mode Disko layouts (`diskoModules.*`), and static-PIE `musl` Rust boundary tools you can import or copy-paste into your own config.

> [!WARNING]
> Running Disko **destroys all partitions and data** on the configured target disk (`/dev/nvme0n1` by default). Check `lsblk` first.

## Disclaimer & Authorship (Read This First)

**Kikko is a bikeshed.** Take it no more seriously than the average Vim plugin hosted on GitHub — or even less seriously than that. Treat it as having no more import than a kitchen recipe.

In particular, note the central irony: **this entire NixOS flake was written by Gemini inside Google's Antigravity**, yet its stated purpose is to build a contained, VM-isolated environment for writing AI-generated software inside… Google's Antigravity. In other words, it is AI containment software written — ironically, and seemingly inherently to the detriment of that containment — by that very same AI.

Its real audience is **humans who want to rip through it like a junkyard** — scavenging parts, Kconfig fragments, systemd isolation patterns, NixOS module ideas, or static Rust boundary helpers, and discarding whatever doesn't survive scrutiny.

- **AI-Generated Works — Gavriel Aela (`<aela@tuta.com>`)**: A house pen name credited for all AI-generated code, documentation, and even the Git commit messages. None of those artifacts are hand-written by a human.
- **Ideation — Andrew Weidenbaum (`<atweiden@ioiojo.com>`)**: The legal person responsible solely for *acknowledging the existence of the idea* — bringing the idea to a coding agent, staying with it across many rounds of massaging and revision until willing to publish the result, and then typing `git push` and pressing Enter.

---

## Quickstart (Option B: Plan → Inspect → Dumb Execute → Disappear)

### Primary Path — Auditable Monolithic TUI Planner (`kikko-plan` → `run-install.sh`)

Run the **unprivileged** Stage-1 planner ([`scripts/kikko-plan.janet`](./scripts/kikko-plan.janet), backed by `flake.lib.planContract` and `flake.lib.mkDiskoLayout` — zero `sudo`, zero block-device writes). It supports bespoke storage topologies (`btrfs-luks2`, `bcachefs-luks2`, custom-sized `xfs-thin-lvm-luks2`, `zfs-native`, detached headers, Limine Secure Boot, single-phase or two-phase hydrate), emits flat self-owned NixOS files + a ~75-line readable `run-install.sh` into a staging directory, and **never installs itself onto the target disk**:

```bash
git clone https://github.com/vraelg/kikko && cd kikko
nix --experimental-features "nix-command flakes" develop .#verify

# Stage 1 (unprivileged): generate flat NixOS files + RECOVERY.md + run-install.sh into /tmp/kikko-plan-<host>
janet ./scripts/kikko-plan.janet --out /tmp/kikko-plan

# Stage 2 (human inspection gate): verify ZERO hidden files & read every command before invoking sudo
find /tmp/kikko-plan -ls
less /tmp/kikko-plan/run-install.sh /tmp/kikko-plan/disko.nix /tmp/kikko-plan/configuration.nix

# Stage 3 (dumb execution & disappearance): partitions with locked .#disko, installs NixOS, copies /etc/nixos + RECOVERY.md
sudo /tmp/kikko-plan/run-install.sh
```

### Paranoid Fallback — Start Bare & Snap Bricks On Manually

Prefer zero planner tooling at all? Start from the plain 180-line encrypted NixOS starter ([`templates/bare/INSTALL.md`](./templates/bare/INSTALL.md)) and read/copy individual bricks one file at a time (or emit/verify a brick tree offline via [`scripts/kikko-brick.janet`](./scripts/kikko-brick.janet)):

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

Once booted into your encrypted TTY (or before rebooting on Wi-Fi-only laptops — include `wifi-iwd-impala`), either **import** bricks via `inputs.kikko.nixosModules.<brick>` (uncomment `kikko` in `flake.nix`) or **copy** standalone foundation files from `./bricks/` straight into `./bricks/` and drop Kikko as a flake input (every brick uses standard `{ config, lib, pkgs, ... }:` arguments — zero `kikkoVars`, zero `specialArgs`, zero templating):

```nix
# Inside your templates/bare/flake.nix `modules = [ ... ];` (after uncommenting `inputs.kikko`):
modules = [
  disko.nixosModules.disko
  ./disko.nix                                        # Keeps your configured target disk!
  ./configuration.nix
  inputs.kikko.nixosModules.polkit-ban               # Ban Polkit from the Host closure
  inputs.kikko.nixosModules.mounts-softpanorama      # /proc hidepid=2, noexec /tmp & /dev/shm, input/proc guards
  inputs.kikko.nixosModules.pam-hardening            # faillock, securetty, umask 0027, zero-timeout sudo
  inputs.kikko.nixosModules.net-dnscrypt-nftables    # Local encrypted DNS, fail-closed port 53/853 reject, NTS chrony
  inputs.kikko.nixosModules.etc-overlay-audit        # Immutable EROFS /etc overlay + Chimera-style A/M/D kikko-audit
  inputs.kikko.nixosModules.boot-secure-limine       # Limine Secure Boot + panicOnChecksumMismatch + TPM2 helpers
  inputs.kikko.nixosModules.desktop-hyprland-seatd   # Polkit-free seatd + Hyprland (TTY default, opt-in tuigreet/ly/agreety)
  {
    kikko.bricks.desktopHyprlandSeatd.users = [ "admin" ];
  }
];
```

---

## Two Realms at a Glance

- **Foundation (`foundation`)** — **11** Host OS bricks (`polkit-ban`, `mounts-softpanorama`, `etc-overlay-audit` native EROFS `/etc` + Chimera-style `A`/`M`/`D` `kikko-audit` + out-of-band Epoch Checkpoints, `boot-secure-limine` Limine Secure Boot + TPM2 helpers, `pam-hardening`, `wifi-iwd-impala`, `net-dnscrypt-nftables`, `ssh-sftp-airlock`, `kernel-hardened` with opt-in `enableVfio` & auto `EROFS`/`OVERLAY`/`LOOP`, `desktop-hyprland-seatd` with TTY default + opt-in Polkit-free `tuigreet`/`ly`/`agreety`, and opt-in advanced `ephemeral-root`) + 4 dual-mode Disko layouts (`btrfs-luks2`, `ext4-luks2`, `xfs-thin-lvm`, `zfs-native`) + bespoke zero-`kikkoVars` `flake.lib.mkDiskoLayout` compiler (`bcachefs-luks2`, custom-sized `xfs-thin-lvm-luks2`, detached headers, dual-disk `/boot`). Zero user apps, zero compilers, zero unfree software.
- **Isolation (`isolation`)** — **6** VM containment bricks (`vm-isolated-host` with headless `pkgs.qemu_test`, per-VM `vhost-device-vsock`, & default read-only `sharedDir` structurally banning writable `/home/*`; `vm-gui-wayland` with isolated `kikko-wp-*` `waypipe --no-gpu` UIDs, privilege-separated `kikko-fido2` UID with per-VM `allowedRpIds`/SAK, XML-generated strict Wayland `--allowlist` + `S_ISREG` FD gating + `--no-fullscreen`, & linear Rust `--scrub-clip`/`--validate-url`; `vm-patch-airlock` pure-data patch/bare-Git export; `vm-app-guests` with Guest-only patched `waypipe 0.11.0 --local-clipboard` & per-Guest `allowUnfreePackages`; `vm-gpu-passthrough` Architecture A Studio/AI VFIO VMs; and `vm-sys-gui` Architecture B headless Dom0 + ephemeral offline `sys-gui` compositor VM), 7 standalone static-PIE `musl` Rust tools (`allowedReferences = []`, single pinned `libc 0.2.180` crate), 4 declarative App Guests (`antigravity`, `firefox`, `libreoffice`, `dev-sandbox`), and 7 transparent appliances.

See **[docs/bricks.md](./docs/bricks.md)** for the full brick catalog and composition recipes, **[docs/sys-gui.md](./docs/sys-gui.md)** for Architecture A & B VFIO passthrough, and **[docs/security-audit-guide.md](./docs/security-audit-guide.md)** for the trust-boundary matrix, Host parser inventory, and invariant ledger.

---

## Verifying

```bash
# Ephemeral reviewer shell (x86_64-linux & aarch64-linux; or `nix profile add .#dev-tools`)
nix --experimental-features "nix-command flakes" develop .#verify

just verify                                     # 5-stage suite (Janet, shellcheck, Rust, nix-parse, nixdoc, eval, docs)
janet ./scripts/verify.janet --flake            # Full real-Nixpkgs .drvPath & rendered-config matrix
nix build --no-link .#checks.x86_64-linux.vm-runtime # Booted QEMU/KVM live containment nixosTest (also aarch64-linux)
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

*Frozen reference monolith*: [`kikko.nix`](./kikko.nix) (`nixosConfigurations.workstation`) remains CI-verified as a salvage yard — see [bootstrap](./docs/bootstrap.md), [VM profiles](./docs/vm-profiles.md), [languages & editor](./docs/languages-and-editor.md), [WireGuard](./docs/wireguard.md), and [KikkoScript migration](./docs/kikkoscript-migration.md).
