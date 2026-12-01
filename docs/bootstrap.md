# Multi-Phase Bootstrap & Post-Install Hydration (`kikko-install` -> `kikko-hydrate`)

Kikko splits bare-metal installation into **two decoupled phases** by default (`bootstrap.mode = "two-phase"` in [`kikko.nix`](../kikko.nix)) so you spend the minimum possible time on a volatile, RAM-backed LiveUSB ("virtual homelessness") before landing on your encrypted, persistent NVMe workstation.

---

## 1. Why Two-Phase Bootstrap?

A full Kikko workstation (`nixosConfigurations.workstation`) composes custom hardened Host & Guest kernels, a full Hyprland desktop, static-PIE `musl` IPC binaries, and up to dozens of polyglot/GUI Guest VM closures. Realizing all of that from a LiveUSB exposes the entire install to Wi-Fi drops, cellular tethering interruptions, LiveUSB `tmpfs` OOMs, and upstream package churn.

In Kikko's two-phase architecture:

| Phase / Stage | Flake Target (`nixosConfigurations.*`) | What Is Installed | Kernel & Cache Posture |
| :--- | :--- | :--- | :--- |
| **Phase 1 (LiveUSB)** | **`workstation-phase1`** | **100% of final disk, LUKS/native encryption, LVM/ZFS/bcachefs, GRUB/Limine + Secure Boot, TPM2/FIDO2 `cryptenroll`, Softpanorama mounts, NIC/Wi-Fi firmware, networking, and `kikko-hydrate`**. Zero GUI, zero Guest VMs, zero `pkgsMusl` C builds. | Stock Linux 6.18 LTS + pre-cached out-of-tree `bcachefs` / `zfs_2_4` from `cache.nixos.org` (**zero heavy local compilation**; or **100% offline** via `install-iso-phase1`). |
| **Stage 2a (On NVMe)** | **`workstation-host`** | Full Host Hyprland desktop, GPU/PRIME/`facter`, PipeWire, Waybar, Foot, themes, `kikko-ctl`, docs (`host.minimal` honored if set). Zero Guest VMs. | Stock Linux 6.18 LTS (`cache.nixos.org`). Fast GUI readiness decoupled from custom kernels and Guest VMs. |
| **Stage 2b (On NVMe)** | **`workstation-host-full`** | Full Host desktop + your custom `hardened-lts` / `balanced` Host kernel and `host.packagePatches`. Still decoupled from Guest VMs. | Substitutes from configured Attic/USB cache or compiles safely on NVMe while Phase-1 and Stage-2a generations remain bootable in GRUB/Limine. |
| **Stage 2c (On NVMe)** | Per-profile Guest/App VM targets | Realizes and GC-roots each unique Sandbox & App VM profile individually into `/nix/var/nix/gcroots/kikko-vms/<profileKey>` (`--keep-going-vms`, resumable across reboots). | Decoupled from Host rebuilds; an upstream failure in one optional VM (e.g., `guests.omni`) never bricks or delays the Host or other VMs. |
| **Stage 2d (On NVMe)** | **`workstation`** | Activates final `nixos-rebuild switch --flake /etc/nixos#workstation` using already-realized `/nix/store` closures. | Offline-safe activation; preserves `/nix/var/nix/gcroots/kikko-phase1-rescue` until explicitly pruned. |

> **Out-of-Tree `bcachefs` & OpenZFS on Linux 6.18 LTS**: Linux 6.18 moved `bcachefs` out-of-tree and NixOS has always shipped OpenZFS out-of-tree. When `storage.filesystem` is `"bcachefs"` or `"zfs"`, NixOS automatically wires `linuxPackages_6_18.bcachefs` (`bcachefs-6.18.x`) or `linuxPackages_6_18.zfs_2_4` (`zfs-kernel-2.4.x`), both of which Hydra pre-builds and caches on `https://cache.nixos.org`.

Every phase target (`workstation-phase1`, `workstation-host`, `workstation-host-full`, `workstation`) is derived mechanically from your single [`kikko.nix`](../kikko.nix) via `vmLib.projectBootstrapPhase` in [`lib/engine.nix`](../lib/engine.nix)—preserving your exact `storagePlan`, LUKS/LVM/ZFS/bootloader layout, PAM/auth hashes, and `bootstrap.extraSubstituters` bit-for-bit with zero duplicated configuration.

---

## 2. Phase 1: Expedited LiveUSB Install (`kikko-install`)

### Standard Online Two-Phase Install (Default)

```bash
cd /tmp/kikko
vim kikko.nix
sudo nix --experimental-features "nix-command flakes" run .#install
```

By default (`bootstrap.mode = "two-phase"` or `--phase1`), [`kikko-install.sh`](../resources/bin/kikko-install.sh):
1. Validates `kikko.nix` (`workstation-phase1`) before touching any block device (Step `[0/9]`).
2. Probes hardware (`hardware-probed.nix` + `hardware-facter.json`), runs pinned Disko on `storage.targetDisk` (`--flake path:.#workstation-phase1`), stages `/etc/secrets/initrd/luks.key`, enrolls TPM2/FIDO2 tokens, and runs the 4K alignment audit (Steps `[1-5/9]`).
3. Copies your **complete** [`kikko.nix`](../kikko.nix) repository to `/mnt/etc/nixos` and preserves Wi-Fi credentials (Step `[6/9]`).
4. Realizes only `workstation-phase1` into `/mnt/nix/store` and runs offline `nixos-install` (Steps `[7a-7b/9]`).
5. Pins `/mnt/nix/var/nix/gcroots/kikko-phase1-rescue` and initializes `/mnt/var/lib/kikko/bootstrap-state.json` (Step `[8/9]`).
6. Prompts for account passwords (Step `[9/9]`) and reboots into your encrypted persistent NVMe system.

### Compact Offline Phase-1 LiveISO (`install-iso-phase1`)

For environments with zero LiveUSB internet access (or unreliable public Wi-Fi before you reach your workstation), pre-build the compact Phase-1 LiveISO—which bakes `workstation-phase1`, pinned `disko`, `kikko-install`, `kikko-hydrate`, and offline assembly tools directly into the ISO SquashFS without embedding 10–25 GiB of desktop & Guest VM closures:

```bash
# On any x86_64-linux Nix host:
nix --experimental-features "nix-command flakes" build .#install-iso-phase1

# On the booted LiveUSB (100% offline Phase 1 -> boots straight into encrypted NVMe):
cd ~/kikko && vim kikko.nix
sudo kikko-install --phase1 --offline
```

*(For 100% air-gapped full single-pass installations including all Guest VMs, [`install-iso-offline`](../modules/iso/default.nix) with `sudo kikko-install --single-phase --offline` remains fully supported.)*

---

## 3. Phase 2: Resumable NVMe Hydration (`kikko-hydrate`)

On first TTY login into your encrypted Phase-1 NVMe system, `/etc/kikko/bootstrap-phase.json` displays a reminder banner. Run [`kikko-hydrate`](../resources/bin/kikko-hydrate.janet) to hydrate the remaining stages with full network-outage retry, `--keep-going`, and state persistence in `/var/lib/kikko/bootstrap-state.json`:

```bash
# Inspect active phase, stage completion, rescue GC root & rooted VM profiles:
kikko-hydrate status

# Resume/execute all remaining Phase-2 stages (2a Desktop -> 2b Hardened Kernel -> 2c VMs -> 2d Switch):
sudo kikko-hydrate

# Flaky link or local/Attic binary cache:
sudo kikko-hydrate --flaky-net --cache /mnt/usb-cache

# Hydrate Host desktop + custom kernel first, deferring Guest VMs until later:
sudo kikko-hydrate --skip-vms

# Materialize Guest/App VMs independently of Host rebuilds (and continue past any single VM failure):
sudo kikko-hydrate vm sandbox,firefox --keep-going-vms
sudo kikko-hydrate sync-vms

# Run an individual stage explicitly:
sudo kikko-hydrate stage host       # Stage 2a: workstation-host (stock 6.18 desktop)
sudo kikko-hydrate stage kernel     # Stage 2b: workstation-host-full (hardened Host kernel)
sudo kikko-hydrate stage vms        # Stage 2c: per-profile Guest/App VM GC-rooting
sudo kikko-hydrate stage activate   # Stage 2d: final nixos-rebuild switch #workstation

# Optional: remove the Phase-1 rescue GC root once full workstation boot is verified:
sudo kikko-hydrate prune-rescue
```

See [docs/kernels.md](./kernels.md) for pre-building custom Host/Guest kernels and heavy source-compiled packages (`kikko-kernel build --include-sources`) into a USB or Attic binary cache prior to Stage 2b/2c.

---

## 4. Single-Phase Escape Hatch (`--single-phase`)

If you prefer the classic single-pass LiveUSB install (e.g., from `install-iso-offline` or a fast wired LAN with a warm Attic cache), pass `--single-phase` (or set `bootstrap.mode = "single-phase"` in [`kikko.nix`](../kikko.nix)):

```bash
sudo nix --experimental-features "nix-command flakes" run .#install -- --single-phase
```

In single-phase mode, Step `[0b/9]` guards against accidental LiveUSB compilation of custom kernels and heavy source-built software (see [docs/kernels.md](./kernels.md#4-liveusb-bootstrap-preflight-gate-kikko-install-step-0b9)).

---

## 5. Tier-1 Golden Host Topologies (`lib.goldenHostTopologies`)

Kikko exposes composable 5-axis storage options compiled through the [`lib/storage.nix`](../lib/storage.nix) `storagePlan` IR. To keep Stage-1 encrypted boot rock-solid, Kikko designates four **Tier-1 Golden Host Topologies** (`flake.lib.goldenHostTopologies` in [`lib/engine.nix`](../lib/engine.nix)):

| Topology ID | Filesystem / LVM | Encryption & Bootloader | Unlock Policy |
| :--- | :--- | :--- | :--- |
| **`bcachefs-luks2-grub`** *(default)* | 4K `bcachefs` (subvolumes + CoW VM snapshots) | LUKS2 `/` + encrypted GRUB LUKS1 `/boot` | `two-prompts` |
| **`bcachefs-luks2-limine`** | 4K `bcachefs` | LUKS2 `/` + Limine Secure Boot FAT32 `/boot` ESP | `single-prompt` (or `cryptenroll`) |
| **`xfs-thinlvm-cryptenroll`** | 4K `xfs` + dm-thin LVM Softpanorama LVs | LUKS2 `/` + Limine split `/boot` | `cryptenroll` (`tpm2+pin`, PCR `0+7`) |
| **`zfs-native-limine`** | OpenZFS 2.4 (`ashift=12`, out-of-tree `zfs_2_4`) | ZFS native AES-256-GCM + Limine split `/boot` | `single-prompt` |

All other valid `storagePlan` permutations (such as `ext4`, thick LVM, unified GRUB `/boot`, detached LUKS headers on a second `bootDisk`, and `storage.portable = true`) remain supported and statically validated through `lib/storage.nix`, [`tests/eval.nix`](../tests/eval.nix), and [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).
