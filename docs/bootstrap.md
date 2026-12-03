# Multi-Phase Bootstrap, Hydration & Upgrading `host.minimal` to Hyprland

Kikko supports two bare-metal installation workflows configured by `bootstrap.mode` in [`kikko.nix`](../kikko.nix): an **optional two-phase bootstrap** (`bootstrap.mode = "two-phase"`, enabled by default) and a classic **single-phase LiveUSB install** (`--single-phase` or `bootstrap.mode = "single-phase"`).

Two-phase bootstrap splits installation across a minimal encrypted Phase-1 base (`workstation-phase1`) and resumable on-disk Phase-2 hydration (`kikko-hydrate`) so you spend the minimum possible time on a volatile, RAM-backed LiveUSB ("virtual homelessness") before landing on your encrypted, persistent NVMe workstation. Because every Kikko installation shares the same encrypted storage topology and `/etc/nixos/kikko.nix` flake, you can also start with a headless `host.minimal` installation and upgrade in-place to the full monochrome Hyprland desktop at any time without reinstalling (see [Section 5](#5-upgrading-a-hostminimal-installation-to-the-full-hyprland-desktop)).

---

## 1. Two-Phase vs. Single-Phase Bootstrap

A full Kikko workstation (`nixosConfigurations.workstation`) composes custom hardened Host & Guest kernels, a full Hyprland desktop, static-PIE `musl` IPC binaries, and up to dozens of polyglot/GUI Guest VM closures. Realizing all of that from a LiveUSB exposes the entire install to Wi-Fi drops, cellular tethering interruptions, LiveUSB `tmpfs` OOMs, and upstream package churn.

Two-phase bootstrap is **completely optional** — choose the mode that best fits your environment:

| Mode | Activation | Best Fit |
| :--- | :--- | :--- |
| **Two-Phase (`two-phase`, default)** | Default (`bootstrap.mode = "two-phase"` or `--phase1` / `--two-phase`) | Wi-Fi / cellular tethering, compact offline `install-iso-phase1`, minimizing time on a volatile LiveUSB, or isolating custom kernel compilation and optional Guest VM failures onto persistent encrypted NVMe. |
| **Single-Phase (`single-phase`, opt-out)** | `--single-phase` / `--full` CLI flag or `bootstrap.mode = "single-phase"` in [`kikko.nix`](../kikko.nix) | Air-gapped full `install-iso-offline` media, fast wired LAN with a warm Attic/USB binary cache, or single-pass unattended installs where the complete workstation should be active on very first boot. |

In Kikko's two-phase architecture:

| Phase / Stage | Flake Target (`nixosConfigurations.*`) | What Is Installed | Kernel & Cache Posture |
| :--- | :--- | :--- | :--- |
| **Phase 1 (LiveUSB)** | **`workstation-phase1`** | **100% of final disk, LUKS/native encryption, Btrfs/LVM/ZFS/bcachefs, GRUB/Limine + Secure Boot, TPM2/FIDO2 `cryptenroll`, Softpanorama mounts, NIC/Wi-Fi firmware, networking, and `kikko-hydrate`**. Zero GUI, zero Guest VMs, zero `pkgsMusl` C builds. | Stock Linux 6.18 LTS + pre-cached out-of-tree `bcachefs` / `zfs_2_4` from `cache.nixos.org` (**zero heavy local compilation**; or **100% offline** via `install-iso-phase1`). |
| **Stage 2a (On NVMe)** | **`workstation-host`** | Full Host Hyprland desktop, GPU/PRIME/`facter`, PipeWire, Waybar, Foot, themes, `kikko-ctl`, docs (`host.minimal` honored if set). Zero Guest VMs. | Stock Linux 6.18 LTS (`cache.nixos.org`). Fast GUI readiness decoupled from custom kernels and Guest VMs. |
| **Stage 2b (On NVMe)** | **`workstation-host-full`** | Full Host desktop + your custom `hardened-lts` / `balanced` Host kernel and `host.packagePatches`. Still decoupled from Guest VMs. | Substitutes from configured Attic/USB cache or compiles safely on NVMe while Phase-1 and Stage-2a generations remain bootable in GRUB/Limine. |
| **Stage 2c (On NVMe)** | Per-profile Guest/App VM targets | Realizes and GC-roots each unique Sandbox & App VM profile individually into `/nix/var/nix/gcroots/kikko-vms/<profileKey>` (`--keep-going-vms`, resumable across reboots). | Decoupled from Host rebuilds; an upstream failure in one optional VM (e.g., `guests.omni`) never bricks or delays the Host or other VMs. |
| **Stage 2d (On NVMe)** | **`workstation`** | Activates final `nixos-rebuild switch --flake path:/etc/nixos#workstation` using already-realized `/nix/store` closures. | Offline-safe activation; preserves `/nix/var/nix/gcroots/kikko-phase1-rescue` until explicitly pruned. |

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

## 4. Single-Phase Mode (`--single-phase` / `bootstrap.mode = "single-phase"`)

Because two-phase bootstrap is optional, you can opt out at any time for the classic single-pass LiveUSB install (e.g., from `install-iso-offline` or a fast wired LAN with a warm Attic/USB cache). Either pass `--single-phase` (alias `--full`, or `--bootstrap-mode single-phase`) on the command line or set `bootstrap.mode = "single-phase"` in [`kikko.nix`](../kikko.nix):

```bash
# One-off CLI opt-out (overrides `bootstrap.mode = "two-phase"` in kikko.nix):
sudo nix --experimental-features "nix-command flakes" run .#install -- --single-phase

# Conversely, if kikko.nix sets `bootstrap.mode = "single-phase"`, force two-phase for a single run:
sudo nix --experimental-features "nix-command flakes" run .#install -- --two-phase
```

In single-phase mode, Step `[0b/9]` guards against accidental LiveUSB compilation of custom kernels and heavy source-built software (see [docs/kernels.md](./kernels.md#4-liveusb-bootstrap-preflight-gate-kikko-install-step-0b9)).

---

## 5. Upgrading a `host.minimal` Installation to the Full Hyprland Desktop

Because `host.minimal` installations — whether configured inline (`host.minimal = true`) or via `vmLib.hostPresets.minimal` / `vmLib.hostPresets.hypervisor` in [`kikko.nix`](../kikko.nix) — provision the exact same encrypted Disko storage layout, PAM/SSH hardening, and `/etc/nixos` flake repository as a full desktop workstation, **upgrading to the full monochrome Hyprland desktop is a purely declarative in-place switch requiring zero reinstallation or repartitioning**.

### What Changes When Flipping `host.minimal` to `false`

Switching from `host.minimal = true` to `host.minimal = false` cleanly enables the full Host desktop layer in [`modules/host/default.nix`](../modules/host/default.nix), [`modules/host/desktop.nix`](../modules/host/desktop.nix), and [`modules/cli/default.nix`](../modules/cli/default.nix):

- **Polkit-Free Wayland Compositor & Plumbing**: Enables `programs.hyprland` (`withUWSM = false`, optional rootless XWayland controlled by `host.enableXwayland`), `services.seatd`, `services.pipewire` (with playback-only VM audio socket when VMs set `audio.enable = true`), `xdg.portal` (`xdg-desktop-portal-hyprland` + `xdg-desktop-portal-gtk` file chooser), and session variables (`LIBSEAT_BACKEND=seatd`, `NIXOS_OZONE_WL=1`).
- **GPU & Hardware Acceleration**: While `host.minimal = true` keeps graphics disabled under `host.gpu.driver = "auto"`, flipping `host.minimal = false` activates Mesa, DRM, and vendor VA-API/media drivers automatically (using `/etc/nixos/hardware-facter.json` when present, or explicit `host.gpu.driver`).
- **Hjem Desktop Session & Utilities**: Switches `isDesktopUser = true` for `admin` and `dev`, linking `~/.config/hypr/hyprland.lua`, `kikko-hyprland-session.target` (`swaybg`, `waybar`, `fnott`, `hypridle`, `hyprsunset`, `cliphist`, `wob`, `kikko-url-broker`), `foot`, `fuzzel`, `satty`, `wf-recorder`, `zathura`, `imv`, `kikko-menu`, `kikko-theme`, `kikko-hypr`, `kikko-capture`, `kikko-osd`, `kikko-clip`, `vmgui`, `waypipe`, desktop fonts (`jetbrains-mono`, `nerd-fonts.jetbrains-mono`, `ibm-plex`), and optional multilingual `i18n` (`fcitx5` + locales/fonts when `i18n.enable = true`, off by default).
- **Interactive Shells & Device Groups**: Enables `fish` (`programs.fish.enable = true`; default login shell stays `bashInteractive`, with optional `nushell`/`elvish` via `host.extraShells = [ "nushell" "elvish" ]`) and adds `admin` and `dev` to `[ "seat" "video" "audio" "input" "render" ]`.

### Step 1: Update `/etc/nixos/kikko.nix` (and Verify GPU Fact)

Edit `/etc/nixos/kikko.nix` on your running minimal Host:

1. **Remove `hostPresets` or flip `host.minimal = false`**:
   - If you appended `// vmLib.hostPresets.minimal` or `// vmLib.hostPresets.hypervisor` at the bottom of `kikko.nix`, remove that merge (those presets override `host.minimal = true`, `i18n = { enable = false; inputMethod = false; }`, `appVms = {}`, and for `minimal`, `vms = {}`).
   - If you configured `host.minimal = true` inline inside `vmLib.defineHost { ... }`, change it to `minimal = false;`.
2. **Verify `host.gpu.driver` (and optional `hardware-facter.json`)**:
   - If you previously pinned `host.gpu.driver = "none"`, change it back to `"auto"` (or an explicit driver such as `"intel"`, `"amd"`, `"modesetting"`, `"nvidia-open"`, or `"nvidia"` with optional `prime.*`).
   - If `/etc/nixos/hardware-facter.json` is absent (for example, after a `--portable` install or a GPU hardware change), capture it before rebuilding so `"auto"` resolves vendor acceleration cleanly:
     ```bash
     sudo nix --extra-experimental-features "nix-command flakes" \
       run nixpkgs#nixos-facter -- -o /etc/nixos/hardware-facter.json
     sudo chmod 0644 /etc/nixos/hardware-facter.json
     sudo git -C /etc/nixos add -f --intent-to-add hardware-facter.json
     ```
3. **Ensure at least one Sandbox VM is declared in `vms` (and opt into GUI `appVms`)**:
   - `vmLib.normalizeFleet` permits an empty `vms = {}` only when `host.minimal = true` (or on Host-only stage targets `workstation-phase1`, `workstation-host`, and `workstation-host-full`). Full `nixosConfigurations.workstation` requires at least one Sandbox VM in `vms` when `host.minimal = false`.
   - Start with a lightweight single VM (`vms = guests.presets.solo;`) or restore the default fleet (`vms = guests.presets.classic;`), and optionally enable compartmentalized GUI `appVms` (`firefox`, `libreoffice`, etc.).
4. **Review desktop preferences (`i18n`, `host.theme`, `host.enableXwayland`)**:
   - Re-enable `i18n.enable = true` and `i18n.inputMethod = true` if you want multilingual fonts/locales and Wayland `fcitx5` IME (both were disabled by `hostPresets.{minimal,hypervisor}`).
   - Optionally customize `host.theme` (default `"preto"`) and `host.enableXwayland` (default `true`; set `false` for pure Wayland).

Minimal diff example for upgrading from `vmLib.hostPresets.minimal` (or inline `host.minimal = true`):

```nix
  # Inside /etc/nixos/kikko.nix (with any trailing `// vmLib.hostPresets.minimal` removed):
  i18n = {
    enable      = true;
    inputMethod = true;
  };

  host = vmLib.defineHost {
    kernel         = "hardened-lts"; # Or "6.18" to stay on stock cache.nixos.org LTS
    minimal        = false;
    enableXwayland = true;
    theme          = "preto";
    gpu.driver     = "auto";         # Or "intel" | "amd" | "modesetting" | "nvidia-open" | "nvidia"
  };

  appVms = {
    firefox     = guests.app-firefox;
    libreoffice = guests.app-libreoffice;
  };

  # Required: at least one Sandbox VM when `host.minimal = false` on `#workstation`
  vms = guests.presets.solo; # Or `guests.presets.classic` / custom fleet
```

Validate that `/etc/nixos/kikko.nix` evaluates cleanly before fetching or building anything:

```bash
nix --extra-experimental-features "nix-command flakes" \
  eval path:/etc/nixos#nixosConfigurations.workstation.config.system.build.toplevel.drvPath
```

### Step 2: Apply the Upgrade (Staged `kikko-hydrate` vs. Direct Switch)

Choose whichever rollout path matches your connection and binary cache:

#### Option A — Staged, Resumable Upgrade via `kikko-hydrate --force` *(Recommended)*

If your minimal Host was previously hydrated, `/var/lib/kikko/bootstrap-state.json` already marks `hostDesktop` and `activate` as `"done"`. Passing `--force` re-runs the staged pipeline cleanly across network interruptions and lets you enter Hyprland before heavy custom kernels or Guest VMs finish building:

```bash
# Full staged upgrade (2a Stock-6.18 Hyprland -> 2b Hardened Kernel -> 2c Per-VM GC roots -> 2d Switch):
sudo kikko-hydrate --force --keep-going-vms

# Add --flaky-net or a pre-built USB/LAN cache if desired:
sudo kikko-hydrate --force --flaky-net --cache /mnt/usb-cache

# Or land on the full Hyprland desktop FIRST and defer Guest/App VM builds until later:
sudo kikko-hydrate --force --skip-vms
# ...later, once you are inside Hyprland and ready to materialize VMs:
sudo kikko-hydrate stage vms --force --keep-going-vms
sudo kikko-hydrate stage activate --force
```

> **Host-Only Hyprland Without VMs**: If you intentionally want the full Hyprland desktop without realizing any Guest VMs yet, either declare a single VM in `vms` and run `sudo kikko-hydrate --force --skip-vms`, or switch directly to `sudo nixos-rebuild switch --flake path:/etc/nixos#workstation-host-full` (or `#workstation-host` on stock Linux 6.18 LTS), both of which allow `vms = {}`.

#### Option B — Direct Single-Step Switch (`nixos-rebuild switch`)

On a fast wired connection or with a warm Attic/USB cache (see [docs/kernels.md](./kernels.md) for pre-building via `kikko-kernel build --include-sources`), switch straight to the full workstation target in one command:

```bash
sudo nixos-rebuild switch --flake path:/etc/nixos#workstation
```

*(If your Host sets `system.useDoas = true` without `enableDoasSudoShim`, replace `sudo` with `doas`.)*

### Step 3: Refresh Your Session (or Reboot) and Launch Hyprland

Switching adds `admin` and `dev` to the `seat`, `video`, `audio`, and `render` groups (strictly omitting `input` so unprivileged processes cannot sniff `/dev/input/event*` keystrokes behind `seatd`) and exports `LIBSEAT_BACKEND=seatd` and `NIXOS_OZONE_WL=1`. Active TTY shells do **not** inherit newly added groups or session variables:

- **Reboot (`sudo systemctl reboot`)** if you changed `host.gpu.driver` (especially enabling `nvidia`/`nvidia-open` or switching away from `"none"`), enabled GPU firmware, or switched `host.kernel` (e.g., stock `"6.18"` to `"hardened-lts"`).
- **Log out and back in on TTY1** if your kernel and DRM GPU driver were already loaded.

Kikko intentionally runs with zero display manager and zero Polkit. After logging into TTY1 as `admin` or `dev`, start the compositor:

```bash
kikko-hyprland
```

`~/.config/hypr/hyprland.lua` automatically executes `hl.on("hyprland.start", ...)`, running `kikko-theme init`, importing Wayland variables into `systemd --user`, and starting `kikko-hyprland-session.target` (`swaybg`, `waybar`, `fnott`, `hypridle`, `cliphist`, `wob`, `kikko-url-broker`, and `fcitx5` when enabled).

Verify the upgraded desktop and VM fleet from a `foot` terminal (`Super + Return`):

```bash
id                                                     # Confirm seat, video, audio, render groups (and zero proc/input)
systemctl --user status kikko-hyprland-session.target  # Confirm Hjem Wayland session daemons are active
sudo kikko-doctor                                      # Run full security, alignment & desktop health audit
ai-vm-ctl list                                         # Inspect Sandbox VMs
kikko-app list                                         # Inspect GUI App VMs (if configured)
```

### Step 4: Clean Rollback & Reversibility

- **Boot-Time Rollback**: Your previous headless minimal generation remains selectable in GRUB/Limine (`storage.boot.maxGenerations`), and `/nix/var/nix/gcroots/kikko-phase1-rescue` stays pinned until you run `sudo kikko-hydrate prune-rescue`.
- **Declarative Revert**: To return to a stripped-down headless Host at any time, set `host.minimal = true` (or re-append `// vmLib.hostPresets.minimal` / `// vmLib.hostPresets.hypervisor`) in `/etc/nixos/kikko.nix` and run `sudo nixos-rebuild switch --flake path:/etc/nixos#workstation`.

---

## 6. Tier-1 Golden Host Topologies (`lib.goldenHostTopologies`)

Kikko exposes composable 5-axis storage options compiled through the [`lib/storage.nix`](../lib/storage.nix) `storagePlan` IR. To keep Stage-1 encrypted boot rock-solid, Kikko designates four **Tier-1 Golden Host Topologies** (`flake.lib.goldenHostTopologies` in [`lib/engine.nix`](../lib/engine.nix)):

| Topology ID | Filesystem / LVM | Encryption & Bootloader | Unlock Policy |
| :--- | :--- | :--- | :--- |
| **`btrfs-luks2-grub`** *(default)* | 4K in-tree `btrfs` (10 Softpanorama subvolumes, `chattr +C`, `squota`, early-boot Confidentiality Lockdown & Clang-KCFI ready) | LUKS2 `/` + encrypted GRUB LUKS1 `/boot` | `two-prompts` |
| **`btrfs-luks2-limine`** | 4K in-tree `btrfs` | LUKS2 `/` + Limine Secure Boot FAT32 `/boot` ESP | `single-prompt` (or `cryptenroll`) |
| **`xfs-thinlvm-cryptenroll`** | 4K `xfs` + 5-LV dm-thin LVM (`root`, `nix`, `var`, `ai-vms`, `home`; `90%FREE` pool + `dmeventd` + `lvcreate -s`) | LUKS2 `/` + Limine split `/boot` | `cryptenroll` (`tpm2+pin`, PCR `0+7`) |
| **`zfs-native-limine`** | OpenZFS 2.4 (`ashift=12`, out-of-tree `zfs_2_4`) | ZFS native AES-256-GCM + Limine split `/boot` | `single-prompt` |

All other valid `storagePlan` permutations (such as `bcachefs`, `ext4`, thick 5-LV LVM, unified GRUB `/boot`, detached LUKS headers on a second `bootDisk`, and `storage.portable = true`) remain supported and statically validated through `lib/storage.nix`, [`tests/eval.nix`](../tests/eval.nix), and [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).
