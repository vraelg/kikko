# Kikko

A declarative NixOS workstation flake (**Kikko** / 亀甲 — tortoise-shell armor; inspired by [voidvault](https://github.com/atweiden/voidvault)): full-disk encrypted `btrfs` on 4K LUKS2, a lean monochrome Hyprland host, static-PIE Rust Host↔Guest boundary daemons, and privilege-separated QEMU/KVM sandboxes and Wayland App VMs.

> [!WARNING]
> Running `nix run .#install` or Disko **destroys all partitions and data** on `storage.targetDisk` in [`kikko.nix`](./kikko.nix) (`/dev/nvme0n1` by default). Check `lsblk` first.

## Disclaimer & Authorship (Read This First)

**Kikko is a bikeshed.** Take it no more seriously than the average Vim plugin hosted on GitHub — or even less seriously than that. Treat it as having no more import than a kitchen recipe.

In particular, note the central irony: **this entire NixOS flake was written by Gemini inside Google's Antigravity**, yet its stated purpose is to build a contained, VM-isolated environment for writing AI-generated software inside… Google's Antigravity. In other words, it is AI containment software written — ironically, and seemingly inherently to the detriment of that containment — by that very same AI.

Its real audience is **humans who want to rip through it like a junkyard** — scavenging parts, Kconfig fragments, systemd isolation patterns, NixOS module ideas, or static Rust boundary helpers, and discarding whatever doesn't survive scrutiny.

- **AI-Generated Works — Gavriel Aela (`<aela@tuta.com>`)**: A house pen name credited for all AI-generated code, documentation, and even the Git commit messages. None of those artifacts are hand-written by a human.
- **Ideation — Andrew Weidenbaum (`<atweiden@ioiojo.com>`)**: The legal person responsible solely for *acknowledging the existence of the idea* — bringing the idea to a coding agent, staying with it across many rounds of massaging and revision until willing to publish the result, and then typing `git push` and pressing Enter.

---

## Synopsis

All workstation configuration lives in [`kikko.nix`](./kikko.nix) (88 lines of defaults; everything omitted inherits hardened defaults from `./lib/`).

```bash
# 1. From a NixOS Minimal LiveUSB: edit kikko.nix (set targetDisk & grubPasswordHash)
nix --experimental-features "nix-command flakes" shell nixpkgs#grub2 -c grub-mkpasswd-pbkdf2
vim kikko.nix

# 2. Phase 1: partition, encrypt, and install minimal stock-6.18 base onto NVMe
sudo nix --experimental-features "nix-command flakes" run .#install

# 3. After rebooting onto NVMe, hydrate desktop, custom kernel & VMs
sudo kikko-hydrate
```

Day-2 commands once booted:

```bash
vmshell sandbox               # Auto-start & attach to Sandbox VM (live AF_VSOCK PTY resize)
vmfind                        # Fuzzy VM switcher & lifecycle menu (`Super + Shift + V` in Hyprland)
kikko-app firefox             # Launch compartmentalized Firefox App VM over Wayland/vsock
kikko-ctl                     # Control Center TUI (SSH/SFTP/LAN/tmp airlocks, snapshots, Wi-Fi)
kikko-docs                    # Offline Markdown/HTML handbook & RFC 145 API docs (`Super + F1`)
sudo kikko-doctor             # Runtime security, 4K alignment & flake audit
```

---

## What It Is

- **Storage & Encryption** ([`lib/storage.nix`](./lib/storage.nix), [`modules/storage/disko.nix`](./modules/storage/disko.nix)): Defaults to in-tree `btrfs` (`--csum xxhash`, 10 Softpanorama subvolumes, `squota` 64 GiB per-VM caps, `chattr +C` on VM state) on 4K LUKS2 Argon2id + encrypted GRUB2 `/boot` (`two-prompts`). Also supports `bcachefs`, `zfs`, `xfs`, `ext4`, 5-LV Thin-LVM, Limine + `sbctl`, TPM2/FIDO2 `cryptenroll`, and detached LUKS headers.
- **Whittled `linux-hardened` 6.18 LTS Kernels** ([`modules/kernel/`](./modules/kernel/default.nix), [`docs/kernels.md`](./docs/kernels.md)): Applies Kikko's pinned upstream [`anthraxx/linux-hardened`](https://github.com/anthraxx/linux-hardened) patchset (`v6.18.63-hardened1`: `SLAB_CANARY`, constructor-slab zeroing, `SLAB`/`PAGE_SANITIZE_VERIFY`, `__ro_after_init` hardening, PaX CR4 shadow check, stack/brk/argv ASLR, `perf_event_paranoid=3`, `OVERLAY_FS_UNPRIVILEGED=n`, `deny_new_usb`; opt-out escape hatch via `host.enableHardenedPatchset = false`) alongside PlagueOS/KSPP compile-time driver/subsystem whittling (early Confidentiality Lockdown, signed in-tree modules, opt-in `clang-cfi`, opt-in `host.enableIntelMei`, VirtIO-only Guest kernels). Phase 1 and Stage 2a boot stock `"6.18"` from `cache.nixos.org` with zero local kernel build; final `workstation` pairs with `kikko-kernel publish-matrix` binary caches (or compiles once locally / opts into `host.kernel = "6.18"`).
- **Lean Host, Networking & Opt-In Polkit** ([`modules/host/`](./modules/host/default.nix), [`docs/nix-and-hjem.md`](./docs/nix-and-hjem.md)): Monochrome `vim-preto` Hyprland + `seatd` + PipeWire + Hjem pure-XDG dotfiles, standalone Vim, Fish + Bash, `graphene-hardened-light` allocator, and zero compilers/LSPs/AI agents on Host by default. Polkit is disabled and runtime-closure-banned by default (`host.enablePolkit = false` -> `system.forbiddenDependenciesRegexes = [ "-polkit-" ]`). Selectable `host.networkBackend` (`"wpa_supplicant"` default, Polkit-free Omarchy-style `"iwd"` + `impala` via `vmLib.hostPresets.omarchyWifi`, or `"networkmanager"` with `dns = "none"`), plus opt-in Polkit-gated `host.rtkit`, `host.udisks2`, and `host.usbGuard.dbus` (or one-line `vmLib.hostPresets.desktopConvenience`).
- **Isolated Guest Fleet** ([`guests/`](./guests/default.nix), [`docs/vm-profiles.md`](./docs/vm-profiles.md)): Named `vms` + `appVms` with static per-VM Host UIDs (`kikko-vm-<uid>`), dedicated namespace-sandboxed `kikko-virtiofs-{vm,app}@` units (`--sandbox=namespace --seccomp=kill`), isolated per-VMM `/nix/store` views (`PrivatePIDs=true`, `~io_uring_*`), zero Host `/nix/store` sharing (`squashfs`/`erofs`/`hardlink-virtiofs`), 48 gated languages (lean `lua`/`fennel` default), 41 LSPs, 15 domain stacks, AOT Fennel Neovim, opt-in Steel Helix, and Apache-2.0 `gemini-cli` (opt-in `ante`, `app-antigravity`).
- **Static-PIE Rust Boundary Layer** ([`rust/`](./rust/Cargo.toml)): 9 zero-crate `musl` binaries (`allowedReferences = []`) handling `waypipe`/Wayland `secctx`, CTAPHID/CBOR FIDO2 mediation, `AF_VSOCK` URL/clipboard/resize IPC, `NETLINK_NETFILTER` airlocks, pure-Rust `.git/HEAD` inspection, and live QMP/Cloud-Hypervisor checkpoints.
- **Future CLI/TUI Contract**: `nix eval --json .#lib.tuiContract` exports the full storage, kernel, GPU, theme, and Guest catalog schema for external installers (planned in KikkoScript; see [`docs/kikkoscript-migration.md`](./docs/kikkoscript-migration.md)) writing strictly `./kikko-bootstrap.json`.

---

## Layout

```text
kikko.nix          Single Source of Truth (storage, system, host, rootfs, appVms, vms)
flake.nix          Flake inputs, overlays, kernel/ISO targets & `lib.tuiContract`
lib/               Pure-Nix VM combinators, storage planner, kernel catalog & mixins
guests/            49 auto-discovered Sandbox, Hardware/RE & GUI App VM blueprints
modules/           NixOS Host, Kernel, Guest, MicroVM, Storage, ISO, Options & CLI modules
pkgs/              Pinned Rust IPC helpers, editors, AI harnesses & Clojure dialects
rust/              9 zero-crate static-PIE musl Rust boundary daemons & CLIs
resources/         Gomplate `.tmpl` dotfiles/etc/docs, themes, 23 webdev starters & scripts
scripts/ & tests/  5-stage verifier (`verify.janet`), pure-Nix assertions (`eval.nix`) & flake matrix
docs/              Deep-dive architecture & operations guides
```

---

## Verifying

```bash
# Ephemeral reviewer shell (x86_64-linux & aarch64-linux; or `nix profile add .#dev-tools`)
nix --experimental-features "nix-command flakes" develop .#verify

# Fast 5-stage suite (Janet, shellcheck, 9 static-PIE Rust builds/tests, nix-parse, nixdoc, 68 eval tests, gomplate, docs)
just verify

# Full real-Nixpkgs matrix (62 `.drvPath` closures + workstation/Polkit/iwd/desktopConvenience/linux-hardened/TUI guards)
janet ./scripts/verify.janet --flake
```

---

## Documentation

| Guide | Topic |
| :--- | :--- |
| **[docs/bootstrap.md](./docs/bootstrap.md)** | Two-phase vs. single-phase install, `kikko-hydrate`, offline ISOs, `host.minimal` → Hyprland upgrade, golden topologies |
| **[docs/kernels.md](./docs/kernels.md)** | `hardened-lts` vs. `balanced` vs. stock `6.18`, Nixpkgs `linux-hardened` status, 21-target `kikko-kernel` binary cache |
| **[docs/vm-profiles.md](./docs/vm-profiles.md)** | VM schema, 49 blueprints, mixins, DispVMs, hardware passthrough, 15 domains, 23 webdev templates, Windows KVM |
| **[docs/languages-and-editor.md](./docs/languages-and-editor.md)** | 48 languages, 41 LSPs, AOT Fennel Neovim, opt-in Steel Helix, `tmux`/`zellij`, Fish/Bash/Nu/Elvish |
| **[docs/nix-and-hjem.md](./docs/nix-and-hjem.md)** | NixOS vs. Hjem boundaries, pure XDG layout, Hyprland user services, PAM & Softpanorama mounts |
| **[docs/cross-compilation.md](./docs/cross-compilation.md)** | `waypipe` over `AF_VSOCK`, headless screenshots, MinGW/MSVC `cargo-xwin`, Wine, `qemu-user-static` |
| **[docs/wireguard.md](./docs/wireguard.md)** | Host/Guest WireGuard setup, airlock-preserving `nftables` & `dnscrypt-proxy` hooks |
| **[docs/kikkoscript-migration.md](./docs/kikkoscript-migration.md)** | Inventory of all 18 Janet scripts + `kikko-install.sh` slated for KikkoScript (`kk`) replacement |
| **[docs/agentic-workflow.md](./docs/agentic-workflow.md)** | Verification harness, Antigravity hooks (`.agents/hooks.json`), and human review checklist |
| **[AGENTS.md](./AGENTS.md)** | Engineering invariants, Host/Guest separation rules, and mandatory verification commands |
