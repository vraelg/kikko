# Kikko

**Kikko** (亀甲 — tortoise-shell armor; inspired by [voidvault](https://github.com/atweiden/voidvault)) is a bare 180-line encrypted NixOS starter paired with small, standalone NixOS modules (`nixosModules.*`), dual-mode Disko layouts (`diskoModules.*`), and static-PIE Rust tools you can compose or copy-paste out of the repo — plus an optional full pre-assembled hypervisor workstation (`kikko.nix`).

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

Start with a plain 180-line encrypted NixOS flake (`flake.nix`, `disko.nix`, `configuration.nix` — zero custom DSL, zero wrapper installers) you can audit line-by-line in five minutes:

```bash
# Initialize the bare encrypted NixOS starter (or emit a brick-assembled tree via `janet ./scripts/kikko-brick.janet emit`)
nix --experimental-features "nix-command flakes" flake init -t github:vraelg/kikko#bare

# 1. Confirm UEFI, edit `# --- config.h ---` in disko.nix/flake.nix/configuration.nix, lock & partition with locked `.#disko`:
test -d /sys/firmware/efi/efivars && lsblk -o NAME,SIZE,MODEL,TRAN
git init && git add -A && nix --experimental-features "nix-command flakes" flake lock
sudo nix --experimental-features "nix-command flakes" run .#disko -- --mode destroy,format,mount ./disko.nix

# 2. Generate hardware config, set `includeHardwareConfig = true;`, persist flake to /mnt/etc/nixos, install & cleanly unmount:
sudo nixos-generate-config --no-filesystems --root /mnt
cp /mnt/etc/nixos/hardware-configuration.nix . && vim configuration.nix
git add -A && sudo mkdir -p /mnt/etc/nixos && sudo cp -a . /mnt/etc/nixos/
sudo nixos-install --flake /mnt/etc/nixos#myhost
sudo nixos-enter --root /mnt -c 'passwd admin'
sync && sudo umount -R /mnt && sudo cryptsetup close crypted-root && sudo reboot
```

---

## 2. Pick-n-Pull Brick Catalog (`docs/bricks.md`)

Once you trust the bare base, snap on individual standalone modules (`kikko.nixosModules.*`, `kikko.diskoModules.*`) — or vendor standalone bricks into `./bricks/`, patch their single-line `# --- config.h ---` headers (all 11/11 bricks & 4/4 Disko layouts), verify `bodySha256` with [`scripts/kikko-brick.janet`](./scripts/kikko-brick.janet), and drop Kikko as a flake input:

| Brick / Export | Size | What You Get (Zero `kikkoVars`, Zero `specialArgs`) |
| :--- | ---: | :--- |
| `nixosModules.polkit-ban` | 55 LoC | Disable Polkit, ban `-polkit-[0-9]` from the runtime closure, assert against `rtkit`/`udisks2` |
| `nixosModules.mounts-softpanorama` | 121 LoC | `/proc` `hidepid=2`, `/dev/shm` + `/tmp` + `/var/tmp` `noexec,nosuid,nodev`, symmetrical fail-closed `input`/`proc` group guards |
| `nixosModules.pam-hardening` | 228 LoC | `pam_faillock`, `allowNullPassword = false`, `pam_securetty`, `wheel`-only `su`, `umask 0027`, `core = 0`, zero-timeout `sudo`, opt-in `pwquality` & `/etc/u2f_keys` `u2f` |
| `nixosModules.wifi-iwd-impala` | 135 LoC | Polkit-free `iwd` (full MAC randomization) + `impala` TUI + `kikko-wifi` D-Bus policy + hardened `dhcpcd` |
| `nixosModules.net-dnscrypt-nftables` | 210 LoC | `dnscrypt-proxy` (`127.0.0.1:53`, UID `391`, fail-closed port-53 reject) + loopback-hardened `nftables` + client-only NTS `chrony` + Ethernet MAC policy |
| `nixosModules.ssh-sftp-airlock` | 240 LoC | Closed-by-default hardened `sshd` (ML-KEM-768/sntrup761 PQ KEX, AEAD, `DisableForwarding`) + key-only sandboxed chrooted `sshd-sftp` (`-u 0077`) |
| `nixosModules.kernel-hardened` | 324 LoC | Pinned `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + PlagueOS/KSPP Kconfig (`x86_64`/`aarch64`) + `security.lsm` Lockdown + reproducible signing modes (`reproducible-deferred`/`reproducible-external`) (`enableIntelMei = false`) |
| `nixosModules.desktop-hyprland-seatd` | 250 LoC | Polkit-free `seatd` + `Hyprland` (0.55+ `windowrule`) + `PipeWire` + `hyprlock` PAM + `fnott` + `/etc/kikko/hypr-vm-borders.conf` + `kikko-hyprland` TTY session wrapper (zero display manager) |
| `nixosModules.vm-isolated-host` | 546 LoC | Headless `pkgs.qemu_test` + static per-VM UIDs + per-VM `vhost-device-vsock` UDS/`3770` handoff dir/`SO_PEERCRED` (zero `/dev/vhost-vsock` by default) + pre-namespace `virtiofsd` (`sharedDir` guards + RO option) + rootless `passt` + hardened `x86_64`/`aarch64` QEMU + egress cage |
| `nixosModules.vm-gui-wayland` | 878 LoC | Host per-VM UDS/`AF_VSOCK` Wayland bridge (isolated `kikko-wp-*` `waypipe --no-gpu` UID at `40000+cid` + `kikko-wayland-relay --secctx/--no-gpu/--peer-uid`/frame-0 `xdg` anti-spoof + rate-capped `--upstream-uid` `kikko-vsock-gate` + `PUSH_LEN` `kikko-gui-clip` + audio/FIDO2/strict SSRF URL gate) |
| `nixosModules.vm-app-guests` | 822 LoC | Declarative NixOS GUI App VMs (Antigravity, Firefox, LibreOffice, Dev Sandbox) over per-VM `vhost-user` vsock with zstd SquashFS + unconditional `tmpfs` `/nix/.rw-store`, Guest-local `wayland-clip-proxy` intra-VM clipboard, hardened Guest `security.lsm`/sysctls, `/dev/uhid` isolation, optional RO shares & per-Guest `allowUnfreePackages` |
| `lib.brickCatalog` (`bricks/appliances.nix`) | Pure JSON | Two-realm catalog (`foundation` + offline LiveUSB recovery specs, `isolation` + 4 `containedApps`), `sha256`/`bodySha256` provenance, `pinnedInputs`, & 5 transparent appliances |
| `diskoModules.{btrfs,ext4}-luks2`, `xfs-thin-lvm`, `zfs-native` | 88–115 LoC | Dual-mode CLI+NixOS 4K encrypted Disko layouts (`1G` hardened ESP, Btrfs `autoScrub`, LVM `dmeventd` `80`/`20`, ZFS `canmount=noauto`) |
| `packages.{x86_64,aarch64}-linux.kikko-{fido2-broker,fido2-guest,wayland-relay,vsock-gate,guest-ipc,serial-hub,mcast-join}` | 336–3,126 LoC | 7 zero-crate static-PIE `musl` Rust binaries (`allowedReferences = []`, `--build-id=none`, `GNU_RELRO`/`BIND_NOW` verified) |

See **[docs/bricks.md](./docs/bricks.md)** for full options, `kikko-brick.janet` vendoring/verification commands, transparent appliance recipes, and the residual threat model.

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
templates/bare/    180-line auditable bare NixOS starter (`flake.templates.bare`)
bricks/            11 standalone NixOS bricks (`flake.nixosModules.*`), 4 dual-mode Disko layouts (`flake.diskoModules.*`) & 5 pure-data appliances (`flake.lib.brickCatalog`)
rust/              9 zero-crate static-PIE musl Rust tools (7 exported individually with `allowedReferences = []`)
kikko.nix          Reference assembly config (storage, system, host, rootfs, appVms, vms)
flake.nix          Flake exports (`templates`, `nixosModules`, `diskoModules`, `packages`, `lib`, `nixosConfigurations`)
lib/ & guests/     Pure-Nix VM combinators, kernel/storage planners & 49 Guest/App VM blueprints
modules/ & pkgs/   Reference workstation NixOS modules, overlays & pinned Rust/editor/AI packages
resources/         Gomplate `.tmpl` dotfiles/etc/docs, 16 themes, 23 webdev starters & scripts
scripts/ & tests/  5-stage verifier (`verify.janet`), brick CLI prototype (`kikko-brick.janet`), pure-Nix assertions (`eval.nix`) & real-Nixpkgs flake matrix
docs/              Brick catalog, roadmap, and deep-dive architecture guides
```

---

## Verifying

```bash
# Ephemeral reviewer shell (x86_64-linux & aarch64-linux; or `nix profile add .#dev-tools`)
nix --experimental-features "nix-command flakes" develop .#verify

# Fast 5-stage suite (19 Janet files + `kikko-brick.janet --self-test`, inline brick `shellcheck`, 9 static-PIE Rust builds/tests, nix-parse, nixdoc, 70 eval tests, gomplate, docs)
just verify

# Full real-Nixpkgs matrix (69 `.drvPath` closures: bare starter, 11 bricks, 5 appliances incl. Antigravity/Firefox App VMs, 4 dual-mode Disko layouts, 7 Rust tools, workstation)
janet ./scripts/verify.janet --flake
```

---

## Documentation

| Guide | Topic |
| :--- | :--- |
| **[docs/bricks.md](./docs/bricks.md)** | Full pick-n-pull catalog (`nixosModules.*`, `diskoModules.*`, static-PIE Rust tools), brick composition, vendoring CLI & residual threat model |
| **[docs/roadmap.md](./docs/roadmap.md)** | Bare-starter + standalone-bricks architecture roadmap and KikkoScript sequencing |
| **[docs/kernels.md](./docs/kernels.md)** | Pinned `anthraxx/linux-hardened` (`v6.18.63-hardened1`), `balanced` vs. stock `6.18`, 21-target binary cache |
| **[docs/bootstrap.md](./docs/bootstrap.md)** | Reference workstation two-phase install, `kikko-hydrate`, offline ISOs, golden topologies |
| **[docs/vm-profiles.md](./docs/vm-profiles.md)** | Reference VM schema, 49 blueprints, mixins, DispVMs, hardware passthrough, 15 domains, Windows KVM |
| **[docs/languages-and-editor.md](./docs/languages-and-editor.md)** | 48 languages, 41 LSPs, AOT Fennel Neovim, opt-in Steel Helix, `tmux`/`zellij`, Fish/Bash/Nu/Elvish |
| **[docs/nix-and-hjem.md](./docs/nix-and-hjem.md)** | NixOS vs. Hjem boundaries, pure XDG layout, Hyprland user services, PAM & Softpanorama mounts |
| **[docs/cross-compilation.md](./docs/cross-compilation.md)** | `waypipe` over `AF_VSOCK`, headless screenshots, MinGW/MSVC `cargo-xwin`, Wine, `qemu-user-static` |
| **[docs/wireguard.md](./docs/wireguard.md)** | Host/Guest WireGuard setup, airlock-preserving `nftables` & `dnscrypt-proxy` hooks |
| **[docs/kikkoscript-migration.md](./docs/kikkoscript-migration.md)** | Inventory of all 19 Janet scripts + `kikko-install.sh` slated for KikkoScript (`kk`) replacement |
| **[docs/agentic-workflow.md](./docs/agentic-workflow.md)** | Verification harness, Antigravity hooks (`.agents/hooks.json`), and human review checklist |
| **[AGENTS.md](./AGENTS.md)** | Engineering invariants, standalone brick rules, Host/Guest separation, and mandatory verification |
