# Kikko NixOS Workstation

Declarative NixOS Flake workstation (**Kikko** / 亀甲 — Japanese hexagonal tortoise-shell armor; originally inspired by [voidvault](https://github.com/atweiden/voidvault)) for provisioning x86_64 hardware from a NixOS Minimal LiveUSB with full-disk encryption (including encrypted `/boot`), in-tree `btrfs` on 4K LUKS2 with early-boot Confidentiality Lockdown (zero LVM by default; optional 5-LV Thin-LVM, `bcachefs`, `zfs`, `xfs`, `ext4`), build-time `gomplate`-rendered security hardening configs, zero-crate static-PIE `musl` Rust Host↔Guest boundary daemons, compartmentalized Wayland GUI App VMs (`appVms`), and privilege-separated QEMU/KVM polyglot sandboxes (`vms`, `virtiofs` default / `9p` opt-in).

> [!WARNING]
> Running `nix run .#install` or Disko **irrevocably destroys all partition tables and data** on `storage.targetDisk` in [`kikko.nix`](./kikko.nix) (default `/dev/nvme0n1`). Always verify your target drive with `lsblk` first.

---

## Disclaimer & Authorship (Read This First)

**Kikko is a bikeshed.** Take it no more seriously than the average Vim plugin hosted on GitHub — or even less seriously than that. Treat it as having no more import than a kitchen recipe.

In particular, note the central irony: **this entire NixOS flake was written by Gemini inside Google's Antigravity**, yet its stated purpose is to build a contained, VM-isolated environment for writing AI-generated software inside… Google's Antigravity. In other words, it is AI containment software written — ironically, and seemingly inherently to the detriment of that containment — by that very same AI.

Its real audience is **humans who want to rip through it like a junkyard** — scavenging parts, Kconfig fragments, systemd isolation patterns, NixOS module ideas, or static Rust boundary helpers, and discarding whatever doesn't survive scrutiny.

- **AI-Generated Works — Gavriel Aela (`<aela@tuta.com>`)**: A house pen name credited for all AI-generated code, documentation, and even the Git commit messages. None of those artifacts are hand-written by a human.
- **Ideation — Andrew Weidenbaum (`<atweiden@ioiojo.com>`)**: The legal person responsible solely for *acknowledging the existence of the idea* — bringing the idea to a coding agent, staying with it across many rounds of massaging and revision until willing to publish the result, and then typing `git push` and pressing Enter.

---

## Quick Start

Kikko separates its **NixOS engine** (`./lib`, `./guests`, `./modules`) from your **Single Source of Truth**: **[`kikko.nix`](./kikko.nix)**. You never need to edit `flake.nix` or `configuration.nix` to customize disk layout, Host packages/patches, GUI App VMs, or your Guest VM fleet.

### 1. Configure [`kikko.nix`](./kikko.nix)

```nix
{ lib, pkgs, vmLib, guests, ... }:
let
  inherit (vmLib) installFont patchPkg;

  vmTemplate = {
    extraPackages = with pkgs; [
      htop
      ripgrep
      (patchPkg "httpx" ./patches/custom-pool.patch)
    ];
    provision = [
      (installFont ./fonts/BerkeleyMono.zip { family = "Berkeley Mono"; })
    ];
  };
in
{
  storage = {
    targetDisk        = "/dev/nvme0n1"; # Primary root/pool block device (`bootDisk = null` or distinct `/boot` device)
    rootPartitionSize = "100%";         # Or e.g. "500G" to leave unallocated space
    filesystem        = "btrfs";        # "btrfs" (default) | "bcachefs" | "zfs" | "xfs" | "ext4" (+ optional 5-LV `lvm.enable = true` on ext4/xfs)
    encryption = {
      mode        = "luks";             # "none" | "luks" (default) | "native" (`bcachefs`/`zfs`) | "luks+native"
      luksVersion = "luks2";            # "luks2" (default) | "luks1"
    };
    boot = {
      loader         = "grub";          # "grub" (default) | "limine" (`split` + `encryption = "none"`, `2G` FAT32 `/boot` ESP)
      layout         = "split";         # "split" (default) | "unified" (`ext4`/`xfs` [+LVM] single-LUKS `/boot` + `/`)
      encryption     = "grub-luks1";    # "none" | "grub-luks1" (default) | "grub-luks2"
      maxGenerations = 10;              # Bounded boot menu generations (`limine.maxGenerations` / `grub.configurationLimit`)
    };
    unlock = {
      policy = "two-prompts";           # "none" | "two-prompts" (default) | "single-prompt" | "cryptenroll" (TPM2 / FIDO2)
    };
    tmpNoexec         = true;           # Mount Host `/tmp` `nodev,nosuid,noexec` (toggle live via `kikko-tmp window 15m`)
  };

  system = {
    hostName          = "kikko";
    cpuVendor         = "intel";           # "intel" or "amd" (gates microcode & kvm-intel/kvm-amd)
    grubUser          = "grub";            # GRUB2 superuser username
    grubPasswordHash  = "grub.pbkdf2.sha512.10000..."; # Required for `"grub"`; generate via `grub-mkpasswd-pbkdf2`
    adminPasswordHash = null;              # Optional pre-hashed `mkpasswd -m yescrypt` `$y$...` (skips interactive `passwd`)
    timeZone          = "America/New_York";
    locale           = "en_US.UTF-8";
    gitPager         = "delta";            # "delta" | "comview" | "difftastic" | "diffr" | "diff-so-fancy" | "less"
    consoleKeyMap    = null;              # null = console.useXkbConfig (compiles xkb* for Stage-1 initrd & VTs)
    xkbLayout        = "us";
    xkbOptions       = "caps:backspace";  # Universal CapsLock -> Backspace from LUKS prompt to Hyprland
    inetInterface    = "wlan0";
    sshAutoStart     = false;             # Keep sshd & port 22 closed until opened via `kikko-ssh`
  };

  host = vmLib.defineHost {
    kernel         = "hardened-lts"; # Linux 6.18 LTS + PlagueOS-style Kconfig
    extraPackages  = [];
    packagePatches = {};
    provision      = [];
  };

  appVms = {
    firefox     = guests.app-firefox;
    libreoffice = guests.app-libreoffice;
  };

  # Named VM fleet: every attribute key pins its own disk, workspace, quota, and systemd unit.
  vms = {
    sandbox = guests.sandbox vmTemplate [ "work" "agent" ]; # -> sandbox.work, sandbox.agent (1 SquashFS)
    sys     = guests.systems vmTemplate [ "linux" "embed" ];# -> sys.linux, sys.embed
    win     = guests.windows-dev;                           # -> win
  };
}
```

### 2. Install from a NixOS Minimal LiveUSB

Boot a standard **NixOS Minimal LiveUSB**, connect to Wi-Fi, clone this repository, edit [`kikko.nix`](./kikko.nix), and run the single-step installer:

```bash
# 1. Connect to Wi-Fi
wpa_passphrase "YOUR_SSID" "YOUR_PSK" | sudo tee /etc/wpa_supplicant.conf >/dev/null
sudo systemctl restart wpa_supplicant

# 2. Clone Kikko, generate GRUB2 PBKDF2 hash (and optional `mkpasswd -m yescrypt` user hashes), & edit kikko.nix
git clone https://github.com/your-org/kikko.git /tmp/kikko
cd /tmp/kikko
lsblk -d -o NAME,SIZE,MODEL,TYPE
nix --experimental-features "nix-command flakes" shell nixpkgs#grub2 -c grub-mkpasswd-pbkdf2
# Optional: pre-hash user passwords locally (`adminPasswordHash`, `devPasswordHash`, `sftpPasswordHash`)
nix --experimental-features "nix-command flakes" shell nixpkgs#mkpasswd -c mkpasswd -m yescrypt
vim kikko.nix

# 3. Validate config (pre-Disko Step [0/9]), partition, encrypt, format & install Phase-1 minimal base
#    (Optional 2-phase bootstrap is enabled by default for fast LiveUSB exit; pass `--single-phase` or set `bootstrap.mode = "single-phase"` for a single-pass install)
sudo nix --experimental-features "nix-command flakes" run .#install

# 4. (Two-phase mode only) After rebooting onto your encrypted NVMe, run resumable Phase-2 hydration
#    (Stage 2a Desktop -> 2b Hardened Kernel -> 2c Decoupled Guest VMs -> 2d Final Switch):
sudo kikko-hydrate
```

#### Optional Two-Phase Bootstrap, Preflight Validation, Network-Outage Resilience & Offline LiveISOs

- **Optional Two-Phase Bootstrap (`workstation-phase1` -> `sudo kikko-hydrate`)**: Enabled by default (`bootstrap.mode = "two-phase"`, see **[docs/bootstrap.md](./docs/bootstrap.md)**) and cleanly opt-out via `--single-phase` or `bootstrap.mode = "single-phase"`. In two-phase mode, `nix run .#install` installs a lean, `cache.nixos.org`-backed encrypted base (`workstation-phase1`: final Disko/LUKS/Btrfs/LVM/ZFS/bcachefs/GRUB/Limine layout + stock 6.18 LTS with in-tree `btrfs` and pre-cached out-of-tree `bcachefs` / `zfs_2_4` kmods when selected + Wi-Fi/NIC firmware + `kikko-hydrate`, zero heavy local compilation) and pins `/nix/var/nix/gcroots/kikko-phase1-rescue`. Once booted onto NVMe, `sudo kikko-hydrate` incrementally hydrates Desktop (`workstation-host`), custom Host kernel (`workstation-host-full`), per-profile GC-rooted Guest/App VMs (`/nix/var/nix/gcroots/kikko-vms/*`), and the final `workstation` generation across any network interruptions. Pass `--single-phase` (or set `bootstrap.mode = "single-phase"`) for a classic single-pass LiveUSB install, or build `nix build .#install-iso-phase1` for a compact 100% offline Phase-1 LiveISO.
- **Pre-Disko Validation Gate (Steps `[0/9]` & `[2/9]`)**: Before probing storage modules or touching `storage.targetDisk`, `nix run .#install` evaluates the active target closure (`workstation-phase1` by default, or full `workstation` under `--single-phase`) end-to-end (and re-evaluates after generating [`hardware-configuration.nix`](./hardware-configuration.nix) in Step `[2/9]`). Deterministic schema/assertion errors—such as an empty `system.grubPasswordHash`, invalid `system.cpuVendor`, Polkit activation, or invalid storage/auth options (plus full Guest VM schema under `--single-phase`, or in Phase 2 `kikko-hydrate`)—abort immediately with **zero changes to the target disk**.
- **Pinned Disko & Split Store/Bootloader Boundary (Steps `[3a/3b]` & `[7a/7b]`)**:
  - **Step `[3a/9]` -> `[3b/9]`**: Realizes the locked `inputs.disko` script into `/nix/store` *before* touching `storage.targetDisk` (eliminating unpinned `github:nix-community/disko/latest` network fetches), then runs interactive partitioning/LUKS formatting locally.
  - **Step `[7a/9]` (Pure Network/Cache Store Sync)**: Runs `nix build --store /mnt --keep-going --no-link` inside a link-aware retry supervisor (`bootstrap.*` in [`kikko.nix`](./kikko.nix)), populating `/mnt/nix/store` directly on NVMe with `narinfo-cache-negative-ttl = 0`, `stalled-download-timeout = 20`, `filetransfer-retry-attempts = 6`, automatic Wi-Fi `power_save off`, exponential backoff + `cache.nixos.org` TLS health probing, automatic `--flaky-net` downgrade (`4` HTTP/1.1 connections, `4` jobs) after retry #2, and an interactive `[r]etry / [f]laky-net / [c]ache / [o]ffline / [s]hell / [a]bort` pause prompt if retries exhaust.
  - **Step `[7b/9]` (100% Offline Activation)**: Runs `nixos-install --no-root-passwd --no-channel-copy --option substitute false --system "$BUILT_CLOSURE"` completely offline in seconds once `[7a/9]` finishes, guaranteeing GRUB2/initrd installation is never hit by a network drop.
- **Flaky Links, Local USB/LAN Binary Caches & Custom Offline LiveISO**:
  ```bash
  # Throttle connections immediately on cellular tethering / congested Wi-Fi & retry forever:
  sudo nix --experimental-features "nix-command flakes" run .#install -- --flaky-net --retries infinite

  # Pull from a pre-populated USB directory (`nix copy --to file:///mnt/usb-cache ...`) or LAN cache first:
  sudo nix --experimental-features "nix-command flakes" run .#install -- --cache /mnt/usb-cache

  # Build a custom Kikko LiveISO (`btrfs-progs` + `bcachefs.ko` + `lvm2` + locked `disko` + `grub2` + `kikko-kernel` + `kikko-sync-bundle` + `/root/kikko`),
  # or `install-iso-offline` with the entire Host + Guest VM `/nix/store` closure pre-baked for air-gapped installs:
  nix --experimental-features "nix-command flakes" build .#install-iso
  nix --experimental-features "nix-command flakes" build .#install-iso-offline

  # Portable removable-media install (universal x86_64 initrd, Intel+AMD microcode, dynamic KVM, skips live-host PCI probe & Wi-Fi copy):
  sudo nix --experimental-features "nix-command flakes" run .#install -- --portable --disk /dev/sdX

  # Inspect Kconfig tiers (`strict-hardened`, `balanced`, `stock-6.18`), view algorithmic Kconfig diffs,
  # and pre-build/push custom kernels (`packages.x86_64-linux.kernel-*`) to a USB/LAN/Attic/Cachix binary cache:
  nix --experimental-features "nix-command flakes" run .#kikko-kernel -- recommend
  nix --experimental-features "nix-command flakes" run .#kikko-kernel -- diff strict-hardened balanced
  nix --experimental-features "nix-command flakes" run .#kikko-kernel -- build --cache /mnt/usb-cache
  nix --experimental-features "nix-command flakes" run .#kikko-kernel -- publish-matrix --cache attic://kikko
  ```
- **Resuming Without Re-Wiping (`--resume` / `--skip-disko`)**:
  - **Same LiveUSB session**: `/mnt` and `/mnt/etc/secrets/initrd/luks.key` (`0400`) remain mounted and intact. Re-run with `-- --resume` to skip Steps `[1–3/9]` and continue directly from Step `[4/9]`:
    ```bash
    sudo nix --experimental-features "nix-command flakes" run .#install -- --resume
    ```
  - **After rebooting the LiveUSB** (when partitions were already formatted in Step `[3/9]`): prepare storage modules, unlock `crypted-root` + `crypted-boot`, mount `/mnt` (and `/@nix`, `/@home`, `/@var`, `/@ai-vms`, etc. on default `btrfs`), `/mnt/boot`, and `/mnt/boot/efi`, then run `-- --resume`:
    ```bash
    ./bootstrap-liveusb.sh
    sudo cryptsetup open /dev/disk/by-partlabel/disk-main-luks_root crypted-root
    sudo cryptsetup open /dev/disk/by-partlabel/disk-main-luks_boot crypted-boot
    sudo mkdir -p /mnt
    sudo mount -t btrfs -o subvol=/@,compress=zstd:3,noatime /dev/mapper/crypted-root /mnt
    sudo mount /dev/mapper/crypted-boot /mnt/boot
    sudo mount /dev/disk/by-partlabel/disk-main-esp /mnt/boot/efi
    sudo nix --experimental-features "nix-command flakes" run .#install -- --resume
    ```

<details>
<summary><strong>Manual Step-by-Step LiveUSB Bootstrap (Optional)</strong></summary>

If you prefer to inspect or run each phase of `nix run .#install` manually (for example, to perform an NVMe cryptographic erase beforehand):

```bash
# 1. Verify target disk in kikko.nix and generate hardware-configuration.nix (stripping thunderbolt)
lsblk -d -o NAME,SIZE,MODEL,TYPE
vim kikko.nix
sudo nixos-generate-config --no-filesystems --show-hardware-config \
  | sed 's/"thunderbolt" //g' > ./hardware-configuration.nix

# 2. Load out-of-tree bcachefs.ko on the LiveUSB and generate 4096-byte /tmp/luks.key
chmod +x ./bootstrap-liveusb.sh
./bootstrap-liveusb.sh

# Optional NVMe cryptographic erase (keep 512B LBA format --lbaf=0 for GRUB cryptodisk on /boot;
# crypted-root explicitly formats LUKS2 with --sector-size 4096):
# sudo nvme format /dev/nvme0n1 --lbaf=0 --ses=1

# 3. Partition, encrypt, format & mount via pinned Disko from this flake
sudo nix --experimental-features "nix-command flakes" \
  run .#disko -- \
  --mode destroy,format,mount --flake path:.#workstation

# 4. Stage initrd LUKS keyfile (0400), flake sources & Wi-Fi config
sudo mkdir -p /mnt/etc/secrets/initrd /etc/secrets/initrd /mnt/etc/nixos
sudo cp /tmp/luks.key /mnt/etc/secrets/initrd/luks.key
sudo cp /tmp/luks.key /etc/secrets/initrd/luks.key
sudo chmod 0400 /mnt/etc/secrets/initrd/luks.key /etc/secrets/initrd/luks.key
rm -f /tmp/luks.key

sudo cp -r ./* /mnt/etc/nixos/
sudo install -d -m 0750 /mnt/etc/wpa_supplicant
sudo cp /etc/wpa_supplicant.conf /mnt/etc/wpa_supplicant/imperative.conf
sudo chmod 0660 /mnt/etc/wpa_supplicant/imperative.conf

# 5. Install NixOS, set account passwords & reboot
sudo nixos-install --no-root-passwd --flake /mnt/etc/nixos#workstation
sudo nixos-enter --root /mnt -c 'passwd admin'
sudo nixos-enter --root /mnt -c 'passwd dev'
sudo nixos-enter --root /mnt -c 'passwd sftp'

sudo umount -R /mnt
sudo cryptsetup close crypted-root
sudo cryptsetup close crypted-boot
sudo reboot
```

</details>

---

## Architecture Overview

### Storage & Full-Disk Encryption (`lib/storage.nix`, `modules/storage/disko.nix`)
- **Composable 5-Axis Storage Planner (`lib/storage.nix`)**:
  - Compiles `storage` in `kikko.nix` (plus optional `./kikko-bootstrap.json` TUI overrides via `flake.lib.storage.tuiSchema`) into a single validated `storagePlan` IR before Disko, kernel Kconfig, systemd Stage-1 initrd, or `nix run .#install` ever touch `targetDisk`.
  - **Filesystems & Optional 5-LV LVM**: `btrfs` *(default: 100% in-tree, 4K `--csum xxhash`, 10 Softpanorama subvolumes `/@`, `/@nix`, `/@home`, `/@var`, `/@var-log`, `/@srv`, `/@opt`, `/@root`, `/@ai-vms`, `/@snapshots` with zero self-bind mounts, `chattr +C` on VM state, Linux 6.7+ simple quotas `squota`, monthly `autoScrub`, unlocking early-boot `LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY` & opt-in Clang-KCFI)*, `bcachefs` *(opt-in out-of-tree, 4K blocks, subvolumes)*, `zfs` *(`ashift=12`, datasets, native `projectquota`)*, `xfs` *(`reflink=1,crc=1`, `prjquota`, optional 5-LV `+lvm` / `dm-thin`)*, and `ext4` *(`-O encrypt,project,quota` with kernel `fscrypt` enabled, optional 5-LV `+lvm` / `dm-thin`: `root`, `nix`, `var`, `ai-vms`, `home` — `85%FREE` linear leaving 15% VG reserve, or `90%FREE` dm-thin pool + `dmeventd` autoextend + `lvcreate -s` snapshots in `kikko-ctl`)*.
  - **Encryption & Detached Headers**: `none` *(unencrypted)*, `luks` *(`luks2` default or `luks1`)*, `native` *(`bcachefs` ChaCha20-Poly1305 or `zfs` AES-256-GCM)*, or stacked `luks+native`, plus optional `detachedHeader = true` storing `/boot/kikko-root-luks.hdr` on a distinct `bootDisk` while formatting `targetDisk` as partitionless raw ciphertext.
- **Bootloaders (`grub` | `limine`), Boot Layouts & Unlock Policies (`boot` & `unlock`, systemd Stage-1 Initrd)**:
  - **GRUB2 Split Layout (`boot.loader = "grub"`, `boot.layout = "split"`, `boot.encryption = "grub-luks1"`)**: `bios` (2 MiB `EF02`), `esp` (550 MiB `EF00` `/boot/efi`, `flush`), `luks_boot` (2 GiB `LUKS1-PBKDF2`, 512B sectors, `ext4` `/boot`), and `luks_root` (`LUKS2-Argon2id`, 1 GiB RAM cost, 4096B sectors, 16 MiB aligned `--offset 32768`, `bypassWorkqueues = true`), authenticated via `system.grubPasswordHash`.
  - **Limine KISS Layout (`boot.loader = "limine"`, `boot.layout = "split"`, `boot.encryption = "none"`)**: ~30k LoC upstream `boot.loader.limine` mounting a unified `2G` `flush`-backed FAT32 ESP directly at `/boot` (deduplicating `/boot/nixos/` kernels + `zstd -19` Stage-1 initrds across `maxGenerations = 10`, mirroring `limine.conf` + `EFI/` into `0700` `/var/backups/kikko-boot-meta`), omitting `system.grubPasswordHash` (upstream Limine has zero user/superuser password-hash directives, locking cmdline editing via `limine.enableEditor = false` + BLAKE2b `enrollConfig = true`), and supporting one-toggle `sbctl` Secure Boot (`limine.secureBoot = true`), dual BIOS+UEFI (`limine.biosSupport = true`), and `detachedHeader = true` on `bootDisk`.
  - **Unified Layout (`boot.layout = "unified"` on `btrfs`/`ext4`/`xfs` [+LVM] with `"grub"`)**: Places `/boot` inside `crypted-root` for the simplest single-password GRUB2 `cryptodisk` flow (`luks1` recommended for deterministic header parsing; `luks2` emits a PBKDF2 security-degradation warning; rejected on `bcachefs` since GRUB2 cannot read `bcachefs`).
  - **Unlock Policies (`storage.unlock.policy`)**: `"two-prompts"` *(default triple-password avoidance: GRUB PBKDF2 + Stage-1 Argon2id)*, `"single-prompt"` *(double-password avoidance: 1 prompt)*, `"cryptenroll"` *(`systemd-cryptenroll` TPM2 / `tpm2+pin` / FIDO2 on LUKS2 with unencrypted `/boot`)*, or `"none"`, with `boot.initrd.systemd.emergencyAccess = false`.
- **Multi-Backend VM Checkpoints, Protective Mounts & Quotas**:
  - Signal-masked live QEMU QMP & Cloud-Hypervisor checkpoints dispatch across `btrfs` (`btrfs subvolume snapshot`), `bcachefs` (`BCH_IOCTL_SUBVOLUME_CREATE`), `xfs`/`zfs` (`ioctl(FICLONE)` zero-copy reflinks), `dm-thin` LVM (`lvcreate -s` via `kikko-ctl snapshot`), and `ext4` (`SEEK_DATA`/`SEEK_HOLE` cold sparse checkpoints).
  - Enforces Softpanorama `nodev,nosuid,noexec` / `nodev,nosuid` protective mount flags natively via Btrfs subvolumes (zero self-bind mounts), ZFS datasets, or 5-LV LVM (falling back to bind mounts only on non-subvolume single-FS layouts) and **64 GiB per-VM workspace quotas** (`btrfs qgroup limit` / `setquota -P` / `zfs projectquota` in `kikko-storage-init.service`).

### Kernel & Host Security Hardening (`modules/kernel`, `modules/host`, `lib/kernels.nix`)
- **PlagueOS/KSPP `"hardened-lts"` Kernel (Opt-In Clang-KCFI) & Binary-Cache Pipeline (`kikko-kernel`)**: Defaults to Linux 6.18 LTS (`strict-hardened` tier compiled with `host.kernelToolchain = "gcc"` for seamless compatibility with opt-in out-of-tree `bcachefs`/`zfs`/`nvidia` kmods; opt directly into Clang ThinLTO + KCFI via `host.kernelToolchain = "clang-cfi"` on default in-tree `btrfs` / `xfs` / `ext4`, or choose `host.kernel = "balanced"` / `"6.18"` stock `cache.nixos.org` LTS). Lazy top-level `packages.x86_64-linux.kernel-*` (21 matrix targets: 11 Host + 10 Guest, plus `-bundle` for opt-in out-of-tree `bcachefs`/`zfs` kmods) share exact `flake.lock` hashes with `nixosConfigurations.workstation` for 100% cache hits via `kikko-kernel {recommend|diff|list|build|publish-matrix}`. Host Kconfig enables early-boot `LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY` on in-tree filesystems, strips `debugfs`, `kprobes`, `ftrace`, `kexec`, hibernation, `/dev/mem`, FireWire, Intel MEI (opt-in `host.enableIntelMei`), Rust drivers (opt-in `host.enableKernelRust`), optional Thunderbolt (`system.disableThunderbolt = false` default, opt-out), and optional Wi-Fi (`system.enableWifi = false` / `system.airgap = true`); Guest Kconfig splits cleanly between lean `dev-fast` for dev Sandboxes (`strictGuestKernel = false`), strict VirtIO-only for App VMs (`strictGuestKernel = true`), and opt-in `re-hardware` for hardware/RE labs (`guests.pentest-hw`), all with `boot.initrd.systemd.enable = true` and `emergencyAccess = false`.
- **Per-VM Host UID Isolation, Hardened Allocator, Source-Only & Free-By-Default Posture**: Polkit is banned via build-time assertions (`security.polkit.enable = false`); IPv6 is disabled at runtime (`ipv6.disable=1`, classic `eth0`/`wlan0` naming); `/proc` mounts with `hidepid=2,gid=proc`; `system.isolateVmUids = true` (default) assigns every Sandbox/App/Windows VM its own static Host UID/GID (`<vmUserPrefix><uid>`); `host.memoryAllocator = "graphene-hardened-light"` (default, selectable `"graphene-hardened"` | `"scudo"` | `"libc"`) protects Host userspace heaps; `system.allowPrebuiltBinaries = false` (default) builds open-source overlay tools (`kwt`, `comview`, `clj-pulse`, `zigdoc`, `let-go`) from audited source and keeps binary-only `ante` opt-in; `system.allowUnfree = false` (default) keeps unfree software (`nvidia`, `antigravity`, `burpsuite`, `caido-desktop`, unfree firmware) strictly opt-in; `sudo` enforces `timestamp_timeout=0` (or `system.useDoas = true`); `sftp` is chrooted to `/var/lib/sftp`; `system.machineId = "whonix"` propagates a Whonix-style static `/etc/machine-id` across Host AND Guest Stage-1/Stage-2; `host.minimal = true` (or `vmLib.hostPresets.{minimal,hypervisor}`) drops desktop layers for headless/hypervisor hosts (upgradable in-place without reinstalling — see [docs/bootstrap.md](./docs/bootstrap.md#5-upgrading-a-hostminimal-installation-to-the-full-hyprland-desktop)); `storage.portable = true` / `system.cpuVendor = "auto"` enables universal x86_64 Stage-1 initrd and dual Intel+AMD microcode; and `system.airgap = true` strips radio firmware blobs and pairs with `kikko-sync-bundle` for signed sneakernet USB updates.

### Privilege-Separated Host vs. Polyglot Guest Fleet (`./guests`, `./lib`)
- **Lean Monochrome Hyprland Host Desktop, Pure XDG Hjem & Opt-In Extras**: Runs a Polkit-free monochrome Hyprland session (`vim-preto` 24-step grayscale, `seatd` + PipeWire + `xdg-desktop-portal-hyprland` + `xdg-desktop-portal-gtk`, Hjem-managed `kikko-hyprland-session.target` user services for `swaybg`, `waybar` with calm single-VM `SANDBOX ■` readout, `fnott`, `hypridle`, `hyprsunset`, `cliphist`, and `wob` OSD, plus `kikko-capture` / `satty` / `wf-recorder` / `hyprpicker` / `kikko-keybindings`), standalone **Vim**, **Fish** (Tier-1) + **Bash** (with `nushell`/`elvish` opt-in via `host.extraShells`), pure `$XDG_*` configuration/state (`hjem.users.<user>.files = {}`), lean **Lua + Fennel**, and Host CLI tools—omitting Neovim, Helix, Steel, QuickShell/Qt6, compilers, C headers, `nix-ld`, LSPs, `binfmt_misc`, Wine, and AI agents by default for compartmentalization (opt-in `i18n`, `host.extraShells`, `host.extraPackages`).
- **Named Sandboxes, Ephemeral DispVMs, Hardware Lab & Isolated `/nix/store` Deduplication**: Guest definitions live in [`./guests/catalog.nix`](./guests/catalog.nix) + `./guests/<name>/` (49 blueprints) over `./lib/`, defaulting to **1 lean daily-driver VM (`vms = { sandbox = guests.sandbox; }`)** with AOT-compiled `nfnl` Fennel **Neovim** (`nvim`, `fzf-lua`, `oil.nvim`, stateful `:GeminiToggle`), Apache-2.0 **`gemini-cli`** (plus opt-in `ante`, GUI `guests.app-antigravity`, and opt-in Steel-enabled **Helix** `hx` via `vmLib.mixins.helix`). Supports RAM-only ephemeral DispVMs (`ephemeral = true` / `vmLib.mixins.ephemeral`), loopback `network.devPreviewPorts`, opt-in hardware passthrough (`hardware.{usb,serial,vfioPci}`) + L2 `tap` networking (`guests.pentest-hw`), and zero Host `/nix/store` sharing across `"squashfs"`, `"erofs"`, and closure-reflinked `"hardlink-virtiofs"`. Desktop `appVms` (`app-firefox`, `app-libreoffice`, `app-keepassxc`, opt-in `app-antigravity`) support zero-copy `crosvm-gpu` Wayland, playback-only `AF_VSOCK` PipeWire audio, Fuzzel-mediated CTAPHID FIDO2 proxying, cross-realm `kikko-open` URL brokering, and MIME-aware explicit `kikko-clip` transfers (text + PNG/JPEG/WebP images).
- **Elastic Resource Caps & FHS Compatibility**: Each VM bursts up to 75% Host RAM/CPU inside `ai-sandbox.slice` (`MemoryHigh=70%`, `MemoryMax=75%`, two-tier Guest `zram` + 16 GiB `/var/swapfile`, `virtio-balloon` free-page reporting, and Host+Guest `earlyoom`). The FUSE-free Host keeps `/bin` and `/usr/bin` clean via standard NixOS `/run/current-system/sw/bin`, while Dev Guest VMs enable `services.envfs`.
- **Void & Chimera-Inspired Customization**: Drop files into `./rootfs/` (`rsync -rlptDc` into `/` with checksum diffing and rolling backups), compose `vmTemplate` with `install*` directives (`installFile`, `installBin`, `installFont`, `installService`, ...), or apply patches from `./patches/` via `packagePatches`, `vmLib.patchPkg`, `kernelPatches`, and `install*` `{ patches = [...]; }`.

---

## Repository Structure

```text
.
├── kikko.nix                  # Single Source of Truth (storage, system, host, rootfs, appVms, vms)
├── flake.nix                  # Flake inputs, kikko.nix normalizer & `nix run .#install` app
├── disko-config.nix           # Top-level Disko entrypoint -> `modules/storage/disko.nix`
├── configuration.nix          # Top-level NixOS module importer
├── hardware-configuration.nix # Hardware & Stage-1 initrd kernel modules
├── bootstrap-liveusb.sh       # LiveUSB module loader & conditional `/tmp/luks.key` helper
├── lib/                       # Pure-Nix VM, storage & kernel engine (`common/` corollary)
│   ├── default.nix            # Public `vmLib` entrypoint (`hostPresets.{minimal,hypervisor}`)
│   ├── storage.nix            # 5-axis storage planner, portable mode, LVM/ZFS/LUKS solver & `tuiSchema`
│   ├── kernels.nix            # Kernel tier catalog, Kconfig pitches, algorithmic diff & `kernel-*` matrix
│   ├── engine.nix             # `mkVm`, `group`, `install*`, `patchPkg` & `normalizeFleet`
│   ├── mixins.nix             # Composable capability mixins (`vmLib.mixins.*`)
│   └── templates.nix          # Reusable `vmTemplate` presets (`vmLib.templates.*`)
├── guests/                    # Self-contained Guest VM catalog (`srcpkgs/` corollary; 49 blueprints)
│   ├── default.nix            # Auto-discovers `./guests/<name>/default.nix` + `catalog.nix` + `guests.presets.*`
│   ├── catalog.nix            # 48 composable Sandbox, Hardware/RE (`pentest-hw`), & GUI App VM (`app-*`) definitions
│   └── sandbox/               # Lean daily-driver Guest VM (`default.nix`, `files/`, `patches/`)
├── modules/                   # Modular NixOS Host, Kernel, Guest, App VM & CLI layers
│   ├── kernel/                # Kernel selector, Kconfig whittling (`kconfig.nix`) & LUKS/Btrfs boot
│   ├── host/                  # Host hypervisor, build-time `gomplate.nix`, Btrfs quotas, PipeWire VM audio, docs, Hjem & Hyprland
│   ├── guest/                 # Guest VM synthesis (`mkGuestVmProfile`) & isolated `storeBackend` images
│   ├── microvm/               # Multi-backend GUI App VMs (`qemu-kvm`, `microvm`, `cloud-hypervisor`, `crosvm`)
│   └── cli/                   # `kikko-ctl`, `kikko-clip`, `kikko-broker`, `ai-vm-ctl`, `vmshell`, `vmfind`, `vmgui` & `kikko-doctor`
├── rootfs/                    # Rootfs overlay tree (`rsync -dlptD` into `/` on Host and/or VMs)
├── rust/                      # Zero-crate static-PIE `musl` Rust boundary daemons & Guest IPC (`kikko-wayland-relay`, `kikko-fido2-*`, `kikko-vsock-gate`, `kikko-serial-hub`, `kikko-mcast-join`, `kikko-guest-ipc`)
├── resources/                 # Static-PIE `musl` Host operator CLIs, dotfiles & `<% ... %>` `docs/` templates
├── scripts/                   # Zero-dependency Janet verification & API doc suite (`verify.janet`, `gen-api-docs.janet`)
├── tests/                     # Pure-Nix & mock-module evaluation assertions (`eval.nix`)
├── .agents/                   # Antigravity lifecycle hooks (`hooks.json`) & procedural skills
├── AGENTS.md                  # Agentic engineering constitution, Host/Guest boundaries & test workflow
└── docs/                      # Deep-dive architecture & workflow guides
```

---

## Day-2 Operations

### Non-Disruptive Rebuilds & Lifecycle (`nixos-rebuild switch`)
Running `nixos-rebuild switch` **never** terminates active Guest `tmux`/`nvim`/`ante` sessions or open GUI App VMs (`restartIfChanged = false`). Running VMs whose `profileKey` changed are marked **`ACTIVE*`** (`◈` in Waybar) until you restart them:

```bash
sudo nixos-rebuild switch --flake /etc/nixos#workstation

ai-vm-ctl list                # Inspect VM states (`ACTIVE`, `ACTIVE*`, `inactive`)
ai-vm-ctl restart-updated     # Restart only VMs with staged updates
kikko-app restart-updated     # Restart updated GUI App VMs
```

### Kikko Control Center & Differentiated SSH vs. Strict SFTP Airlock (`kikko-ctl`, `kikko-ssh`, `kikko-sftp`)
By default (`system.sshAutoStart = false`), `sshd.service` does not start at boot and TCP `system.sshPort` stays closed in `nftables` (`@ssh_allowed_ports`). Kikko separates full remote administration (`kikko-ssh` -> `/etc/ssh/sshd_config`) from strict write-only dropbox transfers (`kikko-sftp` -> `/etc/ssh/sshd_config_sftp`):

```bash
kikko-ctl                     # Launch monochrome static-PIE Rust + fzf Kikko Control Center TUI
kikko-sftp up                 # Strict dropbox-only (`AllowUsers sftp` ONLY, `PermitTTY no`; admin SSH rejected)
kikko-sftp window 30m         # Open a self-expiring 30-minute strict SFTP-only dropbox window
kikko-ssh up                  # Full SSH+SFTP (`AllowUsers admin sftp`: admin login/exec + chrooted sftp)
kikko-ssh window 30m          # Open a self-expiring 30-minute full SSH+SFTP window
kikko-ssh status              # Inspect sshd posture (`SSH+SFTP` vs `SFTP-ONLY`), @ssh_allowed_ports & dropbox
kikko-ssh down                # Stop sshd/sshd-sftp and flush @ssh_allowed_ports immediately (`kikko-sftp down` alias)
kikko-lan window localsend 15m # Open timed 15m LocalSend LAN window (`53317/tcp+udp`, kernel auto-expiry)
kikko-lan down all            # Flush `@app_tcp_allowed_ports` & `@app_udp_allowed_ports` immediately
sudo kikko-tmp window 15m     # Temporarily allow `exec` on `/tmp` for `mise`/`cpanm`/`zef` (auto-restores `noexec`)
sudo kikko-tmp down           # Restore `/tmp` `nodev,nosuid,noexec` immediately (`kikko-tmp status` inspects flags)
```

### Fuzzy-Finding, Shells & GUI Forwarding
```bash
# Interactive fzf finder (`Super + Shift + V` in Hyprland runs `vmfind --gui` via fuzzel; `Super + Space` opens `kikko-menu`)
vmfind                        # Alias: `vmf` (filter by role, `ACTIVE*`, `lang:rust`, `git:main`, ...)

# Attach to VirtIO consoles (`hvc0` = unprivileged `dev`, `hvc1` = `admin`; auto-starts & syncs PTY size by default)
vmshell sandbox.work          # Auto-starts VM if stopped and syncs live terminal dimensions via AF_VSOCK
vmshell win --admin           # Attach as `admin` (`--no-start` / `--no-resize` to opt out)

# Launch compartmentalized App VMs or forward Sandbox GUI windows over virtio-vsock
kikko-app firefox             # Starts Firefox App VM (playback-only audio + Fuzzel-mediated FIDO2 proxy)
kikko-clip push --gui         # Explicit Host -> VM clipboard push (`Super + Alt + V` in Hyprland)
kikko-clip pull --gui         # Explicit VM -> Host clipboard pull (`Super + Alt + Shift + V` in Hyprland)
kikko-open https://nixos.org  # Inside Guest: send URL over vsock to Host Fuzzel broker -> `kikko-app firefox`
vmgui win                     # On Host: start Wayland vsock listener for `win`
gui-run ./my-linux-app        # Inside Guest: forward Wayland/X11 window to Host Hyprland
wine-gui ./my-win-app.exe     # Inside Guest: forward Windows PE GUI (or `--headless-shot out.png`)
```

### Instant Copy-on-Write Checkpoints & Rollbacks
```bash
# Workspace instant CoW snapshot (on default Btrfs subvolumes; or `cp -a --reflink=always` on bcachefs/XFS)
sudo btrfs subvolume snapshot -r /home/dev/workspaces/sandbox /home/dev/workspaces/sandbox-pre-ai

# Live hypervisor-quiesced VM OS subvolume checkpoint (or cold when stopped; also via `vmfind` -> G)
ai-vm-ctl checkpoint sandbox pre-ai
kikko-app checkpoint firefox clean-profile
kikko-ctl snapshot list                       # Inspect/manage Btrfs, bcachefs, ZFS, or dm-thin LVM root snapshots
```

### Verifying Quotas, 4K Alignment, Health & Offline System Manuals
```bash
sudo kikko-doctor                             # Full runtime security, 4K alignment, provenance & flake audit
sudo alignment-validator                      # Verify 4096B LBA -> GPT -> LUKS2 -> filesystem alignment
sudo btrfs qgroup show -re /home              # Inspect Btrfs simple quotas (`squota`) vs. 64 GiB workspace caps
sudo btrfs filesystem usage /                 # Inspect compression ratios & subvolume allocation
systemctl list-timers 'btrfs-scrub*'          # Check monthly xxhash data/metadata scrub timers

# Tailored offline documentation (works on Host & inside airgapped Guest VMs; `Super + F1` in Hyprland)
kikko-docs                                 # Interactive fzf + glow picker (guides + RFC 145 Nix API docs)
kikko-docs --html                          # Static zero-JS vim-preto HTML handbook (`app-firefox` on Host; `cha` inside Guest VMs)
man 7 kikko                                # Host manual customized to active kikko.nix options & VM fleet
man 8 kikko-ctl                            # Kikko Control Center & SSH/SFTP airlock manual (`man kikko-sftp`)
man 7 kikko-vm                             # Inside Guest VM: manual scoped to that VM's SquashFS profile
man 1 zellij-send-keys                     # Cross-pane Zellij dispatch CLI & Vim/Neovim/Helix keybindings
tldr kikko-sftp                            # Pre-seeded offline tealdeer cache + custom Kikko tldr pages (`tldr kikko-clip`, `tldr kikko-open`)
```

---

## Verifying & Testing (Reviewers & Contributors)

Kikko ships declarative, Nix-managed testing toolchains in [`flake.nix`](./flake.nix) for both **`x86_64-linux`** and **`aarch64-linux`** developer hosts—all pinned to [`flake.lock`](./flake.lock) and substituted prebuilt from `cache.nixos.org` without touching system packages.

### 1. Ephemeral Reviewer Shell (`nix develop` — Zero Host Mutation)

If you are reviewing a change and only want to run the verification suite without installing anything globally:

```bash
# Lightweight reviewer shell (janet, gomplate, gcc, rustc + cargo static-musl, shellcheck, lua 5.5, nvim, just, jq, git):
nix --extra-experimental-features "nix-command flakes" develop .#verify

# Full local dev + x86_64 VM bootstrap testing shell (adds qemu, swtpm, expect, socat, xorriso, mtools, x86_64 OVMF UEFI/SecureBoot/TPM2):
nix --extra-experimental-features "nix-command flakes" develop
```

*(Or run a one-shot check without entering an interactive shell: `nix --extra-experimental-features "nix-command flakes" develop .#verify --command janet ./scripts/verify.janet`.)*

### 2. Persistent Local Profile (`nix profile add` — Recommended for Active Development)

If you work in this repo regularly (or run Antigravity's [`PreToolUse` / `Stop` hooks](./.agents/hooks.json), which invoke `janet` outside interactive `nix develop` subshells), install a single Nix profile bundle from the repo root:

```bash
# Optional one-time user config so `--extra-experimental-features` is not needed:
mkdir -p ~/.config/nix
printf 'experimental-features = nix-command flakes\n' >> ~/.config/nix/nix.conf

# Verification-only bundle (janet, gomplate, gcc, rustc + cargo static-musl, shellcheck, lua 5.5, just, jq):
nix profile add .#verify-tools

# Full testing bundle (everything above + qemu, swtpm, expect, socat, xorriso, mtools & x86_64 OVMF firmware under ~/.nix-profile/FV/):
nix profile add .#dev-tools
```

Both `verify-tools` and `dev-tools` intentionally omit host desktop utilities (`bash`, `coreutils`, `git`, `nvim`) so installing them into `~/.nix-profile` never shadows your host OS environment, while `devShells.{verify,default}` include them for completely hermetic shells. Inside `nix develop`, `KIKKO_OVMF_DIR`, `KIKKO_OVMF_CODE`, and `KIKKO_OVMF_VARS` are pre-exported pointing to the `x86_64` Secure Boot + TPM 2.0 UEFI firmware images (`FV/OVMF_{CODE,VARS}.fd`).

### 3. Running the Verification Suite

```bash
# Fast 5-stage verification suite (sandbox-safe; checks all .janet, .sh + shellcheck,
# 9 static-PIE Rust musl binaries with -D warnings + cargo test + --self-test, all .nix ASTs,
# RFC 145 nixdoc, 65 pure-Nix/mock assertions in tests/eval.nix, upstream `gomplate` `.tmpl` renders, nvim, helix, hypr, docs):
janet ./scripts/verify.janet
just verify                       # Aliases: `just check`, `just test`

# Real-Nixpkgs flake evaluation matrix (verifies 56 real-Nixpkgs `.drvPath` closures across
# all storage/bootloader/VM/minimal/hypervisor/portable/Nvidia/source-only/ephemeral/pentest-hw/multi-phase topologies,
# Host + dev-fast/strict/re-hardware Guest kernel cache-hit parity, opt-in Clang-KCFI on default Btrfs, ISO images, checks & multi-arch devShells
# in tests/flake-matrix.nix — evaluates natively on both x86_64-linux and aarch64-linux):
janet ./scripts/verify.janet --flake

# Individual verifiers & optional Git pre-commit enforcement:
just check-nixdoc
just check-gomplate
just check-docs
just check-nvim
just check-helix
just check-hypr
just test-eval
just install-git-hook
```

See **[docs/agentic-workflow.md](./docs/agentic-workflow.md)** for a breakdown of what the automated suite guarantees mechanically vs. what human reviewers should focus on.

---

## Documentation

| Guide | Contents |
| :--- | :--- |
| **[docs/bootstrap.md](./docs/bootstrap.md)** | Optional two-phase vs. single-phase bootstrap (`workstation-phase1` -> `kikko-hydrate` Stages 2a/2b/2c/2d vs. `--single-phase`), compact offline `install-iso-phase1`, decoupled per-VM GC-rooting (`/nix/var/nix/gcroots/kikko-vms/`), Phase-1 rescue pinning, in-tree `btrfs` & opt-in out-of-tree Linux 6.18 `bcachefs`/`zfs_2_4` caching, in-place `host.minimal` -> full Hyprland desktop upgrade runbook, and Tier-1 Golden Host Topologies (`lib.goldenHostTopologies`). |
| **[docs/vm-profiles.md](./docs/vm-profiles.md)** | Pure-Nix VM schema, 49 `./guests` blueprints (including `guests.app-antigravity` & `guests.pentest-hw`), ephemeral RAM-only DispVMs (`ephemeral = true`), opt-in hardware passthrough (`hardware.{usb,serial,vfioPci}`) & L2 `tap` networking, 15 VM-isolated `domains.*` stacks, 23 vendored `/usr/share/kikko/templates/webdev` starter projects (including full Rails 8 + SQLite3 + Hotwire), `guests.wine-app` / `guests.ux-wine` & `kikko-win-vm` licensed Windows KVM workflow, bidirectional `kikko-lan` Netlink port airlock, presets, mixins, `./rootfs`, `vmTemplate` + `install*`, and `./patches/`. |
| **[docs/kernels.md](./docs/kernels.md)** | Custom Host (GCC default, opt-in Clang-KCFI on default in-tree `btrfs`) & 10 VirtIO Guest kernel tiers (`dev-fast`, $2^3 = 8$ `strict`, `re-hardware`; 21 total matrix outputs), source-built software bundles (`guest-source-bundle`, `source-overlay-bundle`), `kikko-kernel` pre-build & cache publishing (`file://`, Attic, Cachix, S3), Step `[0b/9]` LiveUSB uncached-build preflight gate (`--bootstrap-fast`), and air-gapped `kikko-sync-bundle` updates. |
| **[docs/languages-and-editor.md](./docs/languages-and-editor.md)** | 48 gated language toolchains (lean `lua`/`fennel` default, 46 opt-in including `zig` + `zigdoc` + `ziglint` and 3 native Clojure dialects: `carp`, `clojuredart`, `letgo`), 41 LSPs with configurable competing providers (`clj-pulse`/`clojure-lsp`, `ty`/`pyright`, `tsgo`/`vtsls`/`tsserver`, `expert`/`elixir-ls`, `ccls`/`clangd`, etc.), configurable CLI Git pagers (`delta`, `comview`, `difftastic`, ...), opt-in multilingual `i18n` fonts/locales/Wayland `fcitx5` IME, AOT `nfnl` Fennel Neovim (`fzf-lua`, `oil.nvim`, `:GeminiToggle`), opt-in Steel-enabled Helix (`hx`, 15 Steel plugins), and `tmux`/`zellij`. |
| **[docs/nix-and-hjem.md](./docs/nix-and-hjem.md)** | NixOS vs. Hjem separation of concerns, zero-clutter pure XDG Base Directory layout, Tier-1 Fish + Bash/Nushell/Elvish multi-shell suite, and Polkit-free `systemd --user` Hyprland desktop architecture. |
| **[docs/cross-compilation.md](./docs/cross-compilation.md)** | Threat model, `gui` vs. `cross` gating, `waypipe` over `AF_VSOCK`, headless PNG capture, MinGW + official Windows 11 MSVC SDK (`cargo-xwin`/`xwin`), Authenticode/MSI packaging, `qemu-user-static` `binfmt_misc`, and per-language cross recipes. |
| **[docs/wireguard.md](./docs/wireguard.md)** | Voidvault-ported Host & Guest WireGuard client/server architecture (`/etc/nftables/wireguard` `$INET_INTERFACE` masquerade, `kikko-ctl wg` / `kikko-wg-server-{up,down}` static-PIE airlock-preserving `nftables` + `dnscrypt-proxy` hooks, and MTU tuning). |
| **[docs/agentic-workflow.md](./docs/agentic-workflow.md)** | Human reviewer guide to Kikko's Janet + pure-Nix verification harness (`scripts/verify.janet`, `tests/eval.nix`), Antigravity `PreToolUse` / `Stop` hooks (`.agents/hooks.json`), guaranteed vs. human-reviewed invariants, and CLI/Git hook controls. |
| **On-Disk Tailored Manuals** | Every build compiles customized `scdoc` man pages (`man 7 kikko`, `man 7 kikko-vm`, `man 5 kikko.nix`), `/usr/share/doc/kikko/{index.md,guides,api,html,tldr}`, and `/root/RECOVERY.md` (`0600`), while `nix run .#install` records `/var/log/kikko-install/` provenance and `/.snapshots/install-baseline`. |
| **Inline RFC 145 `nixdoc`** | Every module and exported function across [`./lib`](./lib), [`./guests`](./guests), and [`./modules`](./modules) carries structured `/** ... */` docstrings compiled offline by [`scripts/gen-api-docs.janet`](./scripts/gen-api-docs.janet). |
