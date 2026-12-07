# Custom Linux Kernels, Source-Built Software & Binary-Cache Pipeline

Kikko treats custom Linux kernel compilation and heavy source-built software (`helix-steel`, `herdr`, native Clojure dialects, `system.allowPrebuiltBinaries = false` overlays, and patched packages) as a **pre-build & signed Nix binary-cache workflow** decoupled from LiveUSB bare-metal installation. By default, [`kikko.nix`](../kikko.nix) uses 100% in-tree `storage.filesystem = "btrfs"` (enabling early-boot `LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY` and direct `host.kernelToolchain = "clang-cfi"` opt-in), builds open-source overlays from source (`system.allowPrebuiltBinaries = false`), compiles custom Host kernels with `"gcc"` (preserving seamless compatibility with opt-in out-of-tree `bcachefs`/`zfs`/`nvidia` kmods, with opt-in `host.kernelToolchain = "clang-cfi"` for Clang ThinLTO + KCFI on default `btrfs` / `xfs` / `ext4`), and leaves `helix.enable = false` (opt-in via `vmLib.mixins.helix`) so first-time builds stay fast.

In the normal workflow, you pre-compile once on a workstation or CI builder using [`kikko-kernel`](../resources/bin/kikko-kernel.janet), publish the signed derivations to a USB drive (`file:///...`), LAN/cloud Attic (`attic://...`), Cachix (`cachix://...`), or S3 (`s3://...`) binary cache, and let [`kikko-install`](../resources/bin/kikko-install.sh) substitute them in seconds during bootstrap. If any custom kernel or heavy source-compiled package is **not** cached when you run `nix run .#install`, Step `[0b/9]` catches it **before touching any disks** and asks how to proceed.

---

## 1. Host & Guest Kernel Tiers

Kikko's kernel catalog is defined purely in [`lib/kernels.nix`](../lib/kernels.nix) over [`modules/kernel/kconfig.nix`](../modules/kernel/kconfig.nix) and realized in [`modules/kernel/default.nix`](../modules/kernel/default.nix).

> **Note on `anthraxx/linux-hardened`, Version Lockstep & Bootstrap Caching**:
> Upstream Nixpkgs removed `linuxPackages_hardened` and all `linux_*_hardened` derivations on **2026-03-18**, while upstream [`anthraxx/linux-hardened`](https://github.com/anthraxx/linux-hardened) remains actively maintained on Linux 6.18 LTS. Kikko therefore pins the exact SRI-hashed upstream patch (`linux-hardened-v6.18.63-hardened1.patch` in [`lib/kernels.nix`](../lib/kernels.nix) `hardenedPatchCatalog`) atop `pkgs.linuxPackages_6_18` (`6.18.63` -> `6.18.63-hardened1`), applying all out-of-tree `linux-hardened` mitigations (`SLAB_CANARY`, constructor-slab `init_on_alloc`/`init_on_free`, `SLAB_SANITIZE_VERIFY`, `PAGE_SANITIZE_VERIFY`, `__ro_after_init` on `softirq_vec`/`kmem_cache`/PTE masks, PaX CR4 shadow check, stack/brk/argv ASLR, `perf_event_paranoid=3`, `OVERLAY_FS_UNPRIVILEGED=n`, `TCP_SIMULT_CONNECT_DEFAULT_ON=n`, `deny_new_usb`, and `kernel.unprivileged_userns_clone`: `0` on VM-less Hosts, `1` on Hosts running unprivileged `kikko-vm-<uid>` `virtiofsd --sandbox=namespace` + `passt` helpers) alongside PlagueOS/KSPP Kconfig whittling. If a `nix flake update nixpkgs` advances `linux_6_18` past the pinned version, evaluation fails closed with instructions to add the new `v6.18.x-hardened1` entry — or set `host.enableHardenedPatchset = false` temporarily.
>
> To avoid compiling a custom kernel on a LiveUSB, **Phase 1 (`workstation-phase1`) and Stage 2a (`workstation-host`) automatically boot stock `"6.18"` from `cache.nixos.org`**. Final `workstation` defaults to `"hardened-lts"` — designed to pull pre-compiled binaries from a self-hosted cache populated by `kikko-kernel publish-matrix` (`packages.x86_64-linux.kernel-*`), compile once on NVMe during Stage 2b, or stay 100% cache-backed by setting `host.kernel = "6.18"`.

### Host Kernels (`host.kernel` in [`kikko.nix`](../kikko.nix))

| Selector | Tier | Kconfig Posture | Cache Behavior |
| :--- | :--- | :--- | :--- |
| `"hardened-lts"` *(default; `host.kernelToolchain = "gcc"` default, opt-in `"clang-cfi"`; `host.enableHardenedPatchset = true` default)* | `strict-hardened` | Linux 6.18.63 LTS + pinned upstream `anthraxx/linux-hardened` (`v6.18.63-hardened1`: `SLAB_CANARY`, constructor-slab zeroing, `SLAB_SANITIZE_VERIFY`, `PAGE_SANITIZE_VERIFY`, `__ro_after_init` hardening, PaX CR4 shadow check, stack/brk/argv ASLR, `perf_event_paranoid=3`, `OVERLAY_FS_UNPRIVILEGED=n`, `TCP_SIMULT_CONNECT_DEFAULT_ON=n`, `deny_new_usb`) + PlagueOS/KSPP compile-time hardening & module whittling (retains `IOSCHED_BFQ` for rotational HDD/SD udev rules, gates `l1tf=full,force` strictly on `host.disableSmt`, enables early-boot `LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY` on default in-tree `btrfs`, and supports optional Clang ThinLTO + strict `CONFIG_CFI` KCFI via `"clang-cfi"` on in-tree filesystems); compiles out `debugfs`, `kprobes`, `ftrace`, `kexec`, hibernation, `/dev/mem`, FireWire, Intel MEI (strictly opt-in via `host.enableIntelMei = true`), Rust kernel drivers (opt-in via `host.enableKernelRust = true`), UVC webcams (opt-in via `host.enableWebcam = true`), optional Thunderbolt (`system.disableThunderbolt = false` default, opt-out), and optional Wi-Fi (`system.enableWifi = false` / `system.airgap = true`). | Matches lazy `packages.x86_64-linux.kernel-host-*` (`kernel-host-btrfs` by default; `+ -bundle` for opt-in out-of-tree `bcachefs`/`zfs` kmods) with byte-identical `.drvPath` hashes. |
| `"balanced"` | `balanced` | Retains `anthraxx/linux-hardened` SLUB/page/ASLR/integrity mitigations + KSPP memory/DMA/lockdown hardening while re-enabling `debugfs`, `ftrace`, `kprobes`, `perf` (`SECURITY_PERF_EVENTS_RESTRICT=n`), and UVC webcams (`MEDIA_SUPPORT` / `USB_VIDEO_CLASS`). | Matches `packages.x86_64-linux.kernel-host-balanced-btrfs` (or `kernel-host-balanced-bcachefs` / exact `workstation` build on other filesystems). |
| `"6.18"` / `"lts"` | `stock-6.18` | Unmodified upstream NixOS 6.18 LTS kernel (with in-tree `btrfs` built-in and NixOS out-of-tree `linuxPackages_6_18.bcachefs` / `linuxPackages_6_18.zfs_2_4` kmods attached when selected). | Substitutes directly from `https://cache.nixos.org` (**zero compilation**; also used automatically by Phase-1 bootstrap `workstation-phase1`—see [docs/bootstrap.md](./bootstrap.md)). |

### Guest VM Kernels (`kernel` & `strictGuestKernel` on Sandbox & App VMs)

Guest VMs split into three specialized VirtIO-only kernel tiers (`modules/kernel/kconfig.nix`, all paired with `boot.initrd.systemd.enable = true`):

- **`dev-fast` (`kernel = "hardened-lts"`, `strictGuestKernel = false` — default for Dev Sandboxes like `guests.sandbox`)**: Lean VirtIO-only kernel skipping redundant per-page slab/alloc zeroing and heavy guest-internal mitigations where the KVM hardware boundary already isolates the VM, delivering fast compilation, fast I/O, and sub-second boots (`packages.x86_64-linux.kernel-guest-dev-fast`).
- **`strict` (`kernel = "hardened-lts"`, `strictGuestKernel = true` — default for App VMs and `vmLib.mixins.strictGuestKernel`)**: Full KSPP/PlagueOS whittled VirtIO-only hardening with zero physical GPU, USB, NVMe, SATA, Wi-Fi, Ethernet, or sound drivers, extended by three orthogonal compile-time capability flags:
  - `enableCan`: `domains.robotics = true` (virtual SocketCAN `vcan`/`can_raw`)
  - `enableGpu`: `gui.accel = "crosvm-gpu"` (`DRM_VIRTIO_GPU`, `UDMABUF`, `SYNC_FILE`)
  - `enableWineLdt`: `gui.windows.enable = true` (`MODIFY_LDT_SYSCALL` for legacy 16/32-bit Wine bottles)
- **`re-hardware` (`kernel = "re-hardware"` / `vmLib.mixins.reHardwareKernel` / `guests.pentest-hw`)**: Opt-in hardware-hacking & reverse-engineering Guest kernel re-enabling VirtIO + USB xHCI/CDC-ACM/FTDI/CP210x/CH341/PL2303/HIDRAW, `AF_PACKET`/`BPF`/`DEBUGFS`/`FTRACE`/`KPROBES`/`PERF_EVENTS`, and relaxed debugging sysctls (`kptr_restrict=0`, `yama.ptrace_scope=0`, `perf_event_paranoid=1`, `unprivileged_userfaultfd=1`) strictly inside isolated hardware-lab Guests (`packages.x86_64-linux.kernel-guest-re-hardware`).

All 10 Guest targets (`dev-fast` + $2^3 = 8$ strict combinations + `re-hardware`, out of 21 total Host+Guest matrix outputs: 11 Host + 10 Guest) are exported lazily from [`flake.nix`](../flake.nix) so **every** VM capability combination hits an exact top-level matrix target without evaluating the full workstation closure:

| Lazy Flake Output (`packages.x86_64-linux.*`) | Tier / Capability Bits (`can` / `gpu` / `wine`) | `publish-matrix` Default |
| :--- | :---: | :---: |
| `kernel-guest-dev-fast` | `dev-fast` (`guests.sandbox` & default dev Sandboxes) | Yes (`default`) |
| `kernel-guest` | `strict` `0 / 0 / 0` (standard Waypipe App VMs & `strictGuestKernel`) | Yes (`default`) |
| `kernel-guest-can` | `strict` `1 / 0 / 0` (`guests.robotics`) | Yes (`default`) |
| `kernel-guest-gpu` | `strict` `0 / 1 / 0` (`crosvm-gpu` App VMs) | Yes (`default`) |
| `kernel-guest-wine` | `strict` `0 / 0 / 1` (`guests.windows-gui`) | Yes (`default`) |
| `kernel-guest-re-hardware` | `re-hardware` (`guests.pentest-hw` hardware/RE lab) | `--targets all` / `auto` |
| `kernel-guest-can-wine` | `strict` `1 / 0 / 1` (`guests.omni`) | `--targets all` / `auto` |
| `kernel-guest-can-gpu` | `strict` `1 / 1 / 0` | `--targets all` / `auto` |
| `kernel-guest-gpu-wine` | `strict` `0 / 1 / 1` | `--targets all` / `auto` |
| `kernel-guest-can-gpu-wine` | `strict` `1 / 1 / 1` | `--targets all` / `auto` |

Any Sandbox VM or App VM with custom `kernelPatches` or a custom `kernel = pkgs: ...` function is also discovered automatically via `guests.exactFlakeRefs` (`uniqueVmProfiles.<key>` / `appVmProfiles.<key>`).

---

## 2. Source-Built Software & `system.allowPrebuiltBinaries`

Alongside custom kernels, several Guest/Host packages compile from upstream source rather than substituting from `cache.nixos.org` (`system.allowPrebuiltBinaries = false` is now the default in [`kikko.nix`](../kikko.nix)):

| Lazy Bundle / Target (`packages.x86_64-linux.*`) | Included Source-Compiled Packages | When Required |
| :--- | :--- | :--- |
| **`guest-source-bundle`** | `herdr` (Zig), plus `steel-helix`, `helix-steel`, `hx-nrepl-dylib`, `hx-file-watcher-dylib`, `hx-scooter-dylib` when any VM sets `helix.enable = true` | Any workstation with Sandbox Guest VMs (`helix-steel` is omitted unless `helix.enable = true`). |
| **`source-overlay-bundle`** *(and `*-source`)* | `kwt` (Go 1.27), `comview` (Go), `clj-pulse` (Rust), `zigdoc` (Zig 0.16), `let-go` (Go 1.27) | Default (`system.allowPrebuiltBinaries = false` in [`kikko.nix`](../kikko.nix)). |
| **`carp-source`** | `carp` (Haskell) | Only when a VM enables `languages.carp`. |
| **Patched packages** (`packagePatches`) | Any derivation patched via `host.packagePatches` or VM `packagePatches` | Only when custom `./patches/` overrides are configured. |

Every bundle above is built against the exact same `flake.lock` inputs and overlay as `nixosConfigurations.workstation`, guaranteeing byte-identical `.drvPath` cache hits.

---

## 3. Recommended Pre-Build Workflow (`kikko-kernel`)

Run `kikko-kernel` on any `x86_64-linux` Nix workstation or CI runner **before** booting the LiveUSB:

```bash
# 1. Inspect your kikko.nix: see exact Host kernels, Guest kernels, source bundles,
#    hardening tier pitches, and algorithmic Kconfig diffs:
nix --experimental-features "nix-command flakes" run .#kikko-kernel -- recommend

# 2. Inspect full Kconfig diffs between any two tiers or matrix profiles:
nix --experimental-features "nix-command flakes" run .#kikko-kernel -- diff strict-hardened balanced
nix --experimental-features "nix-command flakes" run .#kikko-kernel -- diff host-btrfs guest

# 3. List all 21 lazy `packages.x86_64-linux.kernel-*` matrix outputs:
nix --experimental-features "nix-command flakes" run .#kikko-kernel -- list

# 4. Pre-build & push ONLY the kernels + heavy source bundles required by your kikko.nix:
#    (Local USB drive / on-disk cache — Nix equivalent of an Arch local pkg repo)
nix --experimental-features "nix-command flakes" run .#kikko-kernel -- \
  build --include-sources --cache /mnt/usb-cache

#    Or pre-build only heavy source-compiled software:
nix --experimental-features "nix-command flakes" run .#kikko-kernel -- \
  build-sources --cache /mnt/usb-cache

#    Or publish to a self-hosted Attic, Cachix, or S3 binary cache with signing:
nix --experimental-features "nix-command flakes" run .#kikko-kernel -- \
  build --include-sources \
  --cache attic://cache.corp.internal/kikko \
  --public-key "kikko-1:..."

# 5. CI / project-hosted matrix publisher (default: 16 core targets; `--targets all`: all 21):
nix --experimental-features "nix-command flakes" run .#kikko-kernel -- \
  publish-matrix --cache attic://cache.corp.internal/kikko --targets default
```

At the end of `build` / `build-sources` / `publish-matrix`, `kikko-kernel` prints copy-pasteable `bootstrap.extraSubstituters` + `bootstrap.extraTrustedPublicKeys` lines for [`kikko.nix`](../kikko.nix) and the exact `nix run .#install -- --cache ...` command.

> **Attic Endpoint Resolution**: Pass `attic://<host>/<cache>`, `attic://https://<host>/<cache>`, or `--substituter-url https://<endpoint>/<cache>`. For shorthand `attic://<server>:<cache>`, `kikko-kernel` automatically reads `[servers.<server>].endpoint` from `~/.config/attic/config.toml` when present.

---

## 4. LiveUSB Bootstrap Preflight Gate (`kikko-install` Step `[0b/9]`)

In Kikko's default **two-phase bootstrap** (`bootstrap.mode = "two-phase"`, see [docs/bootstrap.md](./bootstrap.md)), Phase 1 installs `workstation-phase1` on stock Linux 6.18 LTS (with pre-cached out-of-tree `bcachefs` / `zfs_2_4` and zero Guest VMs), eliminating custom kernel and heavy source builds from the LiveUSB altogether—while `kikko-hydrate` handles Stage 2b/2c on persistent NVMe with interactive cache checks.

When running in **single-phase mode** (`--single-phase` / `bootstrap.mode = "single-phase"`), [`kikko-install.sh`](../resources/bin/kikko-install.sh) runs a fast `nix build --dry-run` probe in **Step `[0b/9]`** against all active custom kernel `.drvPath`s and heavy source-compiled derivations **before mutating any disks**:

- **All artifacts cached** (in a configured `--cache`, `bootstrap.extraSubstituters`, `cache.nixos.org`, or an `install-iso-offline` baked store): proceeds silently with zero friction.
- **One or more uncached kernels or heavy source builds detected**: displays every uncached derivation alongside LiveUSB `MemAvailable` and `/tmp` free MiB, and offers three explicit choices:
  1. **`[1] Abort now (recommended)`** (`--require-cached-builds` / `--on-uncached-build abort`): exits before touching disks and prints the exact `kikko-kernel build [--include-sources]` command to populate a cache first.
  2. **`[2] Fast cache-backed bootstrap fallback`** (`--bootstrap-fast` / `--on-uncached-build fallback`): writes temporary overrides into `kikko-bootstrap.json` (leaving `kikko.nix` untouched) and re-evaluates the closure:
     - `bootstrap.fallbackStockKernels = true` — temporarily substitutes stock `"6.18"` LTS kernels (+ stock `bcachefs`/`zfs` kmods) from `cache.nixos.org`.
     - `bootstrap.fallbackBinaryFriendly = true` — temporarily disables `helix.enable`, omits `herdr` and heavy source Clojure dialects (`carp`), relaxes `allowPrebuiltBinaries = true`, and skips `packagePatches` during initial LiveUSB provisioning.
  3. **`[3] Proceed with local compilation on this LiveUSB`** (`--allow-local-builds` / `--on-uncached-build compile`): explicitly authorizes compiling on the LiveUSB (warning if `< 8192 MiB` RAM or `/tmp` free).

In non-interactive mode (no TTY attached, or `--non-interactive` / `--no-pause`), Step `[0b/9]` fails closed unless `--on-uncached-build fallback` or `--on-uncached-build compile` is passed explicitly.

### Promoting to Full Custom Builds After a Fast Fallback Install

When Option `[2]` (`--bootstrap-fast`) was used, `/var/log/kikko-install/install-manifest.json` records `bootstrap.fallbackStockKernels` / `bootstrap.fallbackBinaryFriendly`. Once booted onto your encrypted NVMe workstation, clear those temporary flags (preserving `root:root 0644` permissions and any `storage.*` overrides in `kikko-bootstrap.json`) and switch to your full `kikko.nix` configuration:

```bash
sudo sh -c 'tmp=$(mktemp /etc/nixos/.kikko-bootstrap.XXXXXX) && jq "del(.bootstrap.fallbackStockKernels, .bootstrap.fallbackBinaryFriendly)" /etc/nixos/kikko-bootstrap.json > "$tmp" && chmod 0644 "$tmp" && mv "$tmp" /etc/nixos/kikko-bootstrap.json'
sudo nixos-rebuild switch --flake /etc/nixos#workstation
```

*(If you enabled `bootstrap.fallbackStockKernels` or `bootstrap.fallbackBinaryFriendly` directly inside `kikko.nix` instead, set them back to `false` there before rebuilding.)*

---

## 5. Offline Air-Gapped USB Updates (`kikko-sync-bundle`)

For permanently air-gapped hosts (`system.airgap = true`), pair pre-built kernels/sources with [`kikko-sync-bundle`](../resources/bin/kikko-sync-bundle.janet) to export, sign (`minisign` or `ssh-keygen -Y`), verify, and apply full workstation closures from sneakernet USB media without network access:

```bash
# On an internet-connected build host:
nix run .#kikko-sync-bundle -- export --dest /mnt/usb-bundle --ssh-sign-key ~/.ssh/kikko_sync_ed25519

# On the air-gapped Kikko workstation (fail-closed signature verification):
sudo kikko-sync-bundle apply --src /mnt/usb-bundle --allowed-signers /etc/kikko/allowed-signers
```
