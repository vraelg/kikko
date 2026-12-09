# Kikko

**Kikko** (亀甲 — tortoise-shell armor; inspired by [voidvault](https://github.com/atweiden/voidvault)) is a bare ~179-line encrypted NixOS starter paired with small, standalone NixOS modules (`nixosModules.*`), Disko layouts (`diskoModules.*`), and static-PIE Rust tools you can compose or copy-paste out of the repo — plus an optional full pre-assembled hypervisor workstation (`kikko.nix`).

> [!WARNING]
> Running Disko or `nix run .#install` **destroys all partitions and data** on the configured target disk (`/dev/nvme0n1` by default). Check `lsblk` first.

## Disclaimer & Authorship (Read This First)

**Kikko is a bikeshed.** Take it no more seriously than the average Vim plugin hosted on GitHub — or even less seriously than that. Treat it as having no more import than a kitchen recipe.

In particular, note the central irony: **this entire NixOS flake was written by Gemini inside Google's Antigravity**, yet its stated purpose is to build a contained, VM-isolated environment for writing AI-generated software inside… Google's Antigravity. In other words, it is AI containment software written — ironically, and seemingly inherently to the detriment of that containment — by that very same AI.

Its real audience is **humans who want to rip through it like a junkyard** — scavenging parts, Kconfig fragments, systemd isolation patterns, NixOS module ideas, or static Rust boundary helpers, and discarding whatever doesn't survive scrutiny.

- **AI-Generated Works — Gavriel Aela (`<aela@tuta.com>`)**: A house pen name credited for all AI-generated code, documentation, and even the Git commit messages. None of those artifacts are hand-written by a human.
- **Ideation — Andrew Weidenbaum (`<atweiden@ioiojo.com>`)**: The legal person responsible solely for *acknowledging the existence of the idea* — bringing the idea to a coding agent, staying with it across many rounds of massaging and revision until willing to publish the result, and then typing `git push` and pressing Enter.

---

## 1. Bare Starter (Clunky, Boring, Auditable)

Start with a plain ~179-line encrypted NixOS flake (`flake.nix`, `disko.nix`, `configuration.nix` — zero custom DSL, zero wrapper installers) you can audit line-by-line in five minutes:

```bash
# Initialize the bare encrypted NixOS starter
nix --experimental-features "nix-command flakes" flake init -t github:vraelg/kikko#bare

# 1. Edit disko.nix (set target disk) & configuration.nix, then partition/format/mount:
sudo nix --experimental-features "nix-command flakes" \
  run github:nix-community/disko -- --mode destroy,format,mount ./disko.nix

# 2. Generate hardware config, install stock 6.18 LTS base, and reboot:
sudo nixos-generate-config --no-filesystems --root /mnt
cp /mnt/etc/nixos/hardware-configuration.nix . && git init && git add -A
sudo nixos-install --flake .#myhost && sudo reboot
```

---

## 2. Pick-n-Pull Brick Catalog (`docs/bricks.md`)

Once you trust the bare base, snap on individual standalone modules (`kikko.nixosModules.*`, `kikko.diskoModules.*`) — or literally `cp bricks/<name>.nix` into your own repo and drop Kikko as a flake input:

| Brick / Export | Size | What You Get (Zero `kikkoVars`, Zero `specialArgs`) |
| :--- | ---: | :--- |
| `nixosModules.polkit-ban` | 46 LoC | Disable Polkit + ban `-polkit-` from the runtime closure |
| `nixosModules.mounts-softpanorama` | 125 LoC | `/proc` `hidepid=2`, `/dev/shm` & `/tmp` `noexec,nosuid,nodev`, `input`/`proc` group bans |
| `nixosModules.pam-hardening` | 216 LoC | `pam_faillock`, `pam_securetty`, `wheel`-only `su`, `umask 0027`, opt-in `pwquality`/`u2f` |
| `nixosModules.wifi-iwd-impala` | 118 LoC | Polkit-free Omarchy-style `iwd` + `impala` TUI + `kikko-wifi` D-Bus policy + `dhcpcd` |
| `nixosModules.net-dnscrypt-nftables` | 186 LoC | `dnscrypt-proxy` (`127.0.0.1:53`) + composable `nftables` default-deny + NTS `chrony` |
| `nixosModules.ssh-sftp-airlock` | 202 LoC | Closed-by-default hardened `sshd` + >=4096-bit DH moduli + chrooted `sshd-sftp` |
| `nixosModules.kernel-hardened` | 227 LoC | Pinned `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + PlagueOS/KSPP Kconfig + Lockdown LSM |
| `nixosModules.desktop-hyprland-seatd` | 125 LoC | Polkit-free `seatd` + `Hyprland` + `PipeWire` + lean Wayland toolkit (zero display manager) |
| `nixosModules.vm-isolated-host` | 397 LoC | Static per-VM UIDs + sandboxed `virtiofsd` + rootless `passt` + `PrivatePIDs`/`~io_uring_*` QEMU + VM egress cage |
| `nixosModules.vm-gui-wayland` | 442 LoC | Host `AF_VSOCK` Wayland bridge (`kikko-wayland-relay --no-clipboard` + `waypipe` + `kikko-vsock-gate` + audio/FIDO2/URL gate) |
| `nixosModules.vm-app-guests` | 637 LoC | Declarative NixOS GUI App VMs (Antigravity, Firefox) over `AF_VSOCK` with zstd SquashFS & per-Guest scoped `allowUnfree` |
| `lib.brickCatalog` (`bricks/appliances.nix`) | Pure JSON | Two-realm catalog (`foundation` + LiveUSB recovery specs, `isolation` + 4 `containedApps`) & 5 transparent appliances for zero-cost CLI bootstrap |
| `diskoModules.{btrfs,ext4}-luks2`, `xfs-thin-lvm`, `zfs-native` | 97–170 LoC | Standalone 4K-aligned encrypted Disko partition layouts |
| `packages.{x86_64,aarch64}-linux.kikko-{fido2-broker,fido2-guest,wayland-relay,vsock-gate,guest-ipc,serial-hub,mcast-join}` | 336–2,165 LoC | 7 zero-crate static-PIE `musl` Rust binaries (`allowedReferences = []` — steal onto any Linux distro) |

See **[docs/bricks.md](./docs/bricks.md)** for full options, transparent appliance recipes, and the `app-hypervisor` Antigravity/Firefox example.

---

## 3. Frozen Reference Monolith (`kikko.nix` / `nixosConfigurations.workstation`)

Kept frozen and CI-verified as a salvageable reference showing a full pre-assembled hypervisor workstation (encrypted `btrfs` + 10 Softpanorama subvolumes, `linux-hardened` 6.18.63 + 21-target `kikko-kernel` cache matrix, monochrome `vim-preto` Hyprland + Hjem dotfiles, opt-in Polkit + `vmLib.hostPresets.{omarchyWifi,desktopConvenience}`, and 49 QEMU/KVM Guest & Wayland App VM blueprints with 48 languages, 41 LSPs, AOT Fennel Neovim, opt-in Steel Helix, and `gemini-cli`):

```bash
vim kikko.nix                                                 # Set targetDisk & grubPasswordHash
sudo nix --experimental-features "nix-command flakes" run .#install   # Phase 1 stock-6.18 base
sudo kikko-hydrate                                            # Post-reboot desktop, kernel & VMs
```

*(Day-2 operator commands on the reference assembly: `vmshell sandbox`, `vmfind`, `kikko-app firefox`, `kikko-ctl`, `kikko-docs`, `sudo kikko-doctor`. Future CLI/TUI installer is paused pending [KikkoScript](https://github.com/vraelg/kikkoscript) alpha — see [`docs/roadmap.md`](./docs/roadmap.md) & [`docs/kikkoscript-migration.md`](./docs/kikkoscript-migration.md).)*

---

## Layout

```text
templates/bare/    ~179-line auditable bare NixOS starter (`flake.templates.bare`)
bricks/            11 standalone NixOS bricks (`flake.nixosModules.*`), 4 Disko layouts (`flake.diskoModules.*`) & 5 pure-data appliances (`flake.lib.brickCatalog`)
rust/              9 zero-crate static-PIE musl Rust tools (7 exported individually with `allowedReferences = []`)
kikko.nix          Reference assembly config (storage, system, host, rootfs, appVms, vms)
flake.nix          Flake exports (`templates`, `nixosModules`, `diskoModules`, `packages`, `lib`, `nixosConfigurations`)
lib/ & guests/     Pure-Nix VM combinators, kernel/storage planners & 49 Guest/App VM blueprints
modules/ & pkgs/   Reference workstation NixOS modules, overlays & pinned Rust/editor/AI packages
resources/         Gomplate `.tmpl` dotfiles/etc/docs, 16 themes, 23 webdev starters & scripts
scripts/ & tests/  5-stage verifier (`verify.janet`), pure-Nix assertions (`eval.nix`) & real-Nixpkgs flake matrix
docs/              Brick catalog, roadmap, and deep-dive architecture guides
```

---

## Verifying

```bash
# Ephemeral reviewer shell (x86_64-linux & aarch64-linux; or `nix profile add .#dev-tools`)
nix --experimental-features "nix-command flakes" develop .#verify

# Fast 5-stage suite (Janet, shellcheck, 9 static-PIE Rust builds/tests, nix-parse, nixdoc, 70 eval tests, gomplate, docs)
just verify

# Full real-Nixpkgs matrix (69 `.drvPath` closures: bare starter, 11 bricks, 5 appliances incl. Antigravity/Firefox App VMs, 4 Disko layouts, 7 Rust tools, workstation)
janet ./scripts/verify.janet --flake
```

---

## Documentation

| Guide | Topic |
| :--- | :--- |
| **[docs/bricks.md](./docs/bricks.md)** | Full pick-n-pull catalog (`nixosModules.*`, `diskoModules.*`, static-PIE Rust tools) & glomming recipes |
| **[docs/roadmap.md](./docs/roadmap.md)** | Bare-starter + standalone-bricks architecture roadmap and KikkoScript sequencing |
| **[docs/kernels.md](./docs/kernels.md)** | Pinned `anthraxx/linux-hardened` (`v6.18.63-hardened1`), `balanced` vs. stock `6.18`, 21-target binary cache |
| **[docs/bootstrap.md](./docs/bootstrap.md)** | Reference workstation two-phase install, `kikko-hydrate`, offline ISOs, golden topologies |
| **[docs/vm-profiles.md](./docs/vm-profiles.md)** | Reference VM schema, 49 blueprints, mixins, DispVMs, hardware passthrough, 15 domains, Windows KVM |
| **[docs/languages-and-editor.md](./docs/languages-and-editor.md)** | 48 languages, 41 LSPs, AOT Fennel Neovim, opt-in Steel Helix, `tmux`/`zellij`, Fish/Bash/Nu/Elvish |
| **[docs/nix-and-hjem.md](./docs/nix-and-hjem.md)** | NixOS vs. Hjem boundaries, pure XDG layout, Hyprland user services, PAM & Softpanorama mounts |
| **[docs/cross-compilation.md](./docs/cross-compilation.md)** | `waypipe` over `AF_VSOCK`, headless screenshots, MinGW/MSVC `cargo-xwin`, Wine, `qemu-user-static` |
| **[docs/wireguard.md](./docs/wireguard.md)** | Host/Guest WireGuard setup, airlock-preserving `nftables` & `dnscrypt-proxy` hooks |
| **[docs/kikkoscript-migration.md](./docs/kikkoscript-migration.md)** | Inventory of all 18 Janet scripts + `kikko-install.sh` slated for KikkoScript (`kk`) replacement |
| **[docs/agentic-workflow.md](./docs/agentic-workflow.md)** | Verification harness, Antigravity hooks (`.agents/hooks.json`), and human review checklist |
| **[AGENTS.md](./AGENTS.md)** | Engineering invariants, standalone brick rules, Host/Guest separation, and mandatory verification |
