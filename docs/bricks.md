# Kikko Pick-n-Pull Brick & Appliance Catalog

Kikko is organized as a collection of small, independent, auditable NixOS modules and transparent appliance recipes rather than a mandatory framework. Start with a plain 184-line encrypted NixOS flake ([`templates/bare/`](../templates/bare/INSTALL.md)), read one module at a time, and either:

1. **Import it from the flake**: `inputs.kikko.nixosModules.<brick>` (or `inputs.kikko.diskoModules.<layout>`), **or**
2. **Vendor the file into your own repo**: `cp bricks/<brick>.nix ./bricks/` for the 9 fully self-contained foundation bricks (and standalone `vm-isolated-host` / `vm-gpu-passthrough`, or copy `kernel-hardened.nix` along with its 2 transitive kernel helper files; `vm-gui-wayland`, `vm-patch-airlock`, `vm-app-guests`, and `vm-sys-gui` consume Kikko's static-PIE Rust tools via `inputs.kikko` or a custom `packages.*` override) and delete Kikko from `flake.nix` when you no longer need it.

> [!CAUTION]
> **Blessed Path vs. Higher-TCB VM Consolidation**: Kikko's recommended posture is **physical isolation** — bootstrap a hardened personal host and a separate disposable physical AI development box using the `foundation` bricks (`tty-hardened` lane, zero `inputs.kikko` on disk, afternoon-scannable). The `isolation` realm bricks (`vm-gui-wayland`, `vm-patch-airlock`, `vm-app-guests`, `vm-sys-gui`) pull **~14,900 lines of AI-generated Rust performing `unsafe` FFI over Wayland and CTAPHID/CBOR protocols**; **do not rely on single-machine `hyprland-vms` consolidation when physical separation is feasible.**

Every brick uses **only standard NixOS module arguments** (`{ config, lib, pkgs, ... }:`), **zero `kikkoVars`**, **zero `specialArgs`**, **zero external templating engines**, and is verified on a bare `nixpkgs.lib.nixosSystem` in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).

### Normalized `# --- config.h ---` Copy-Paste, Patch & `bodySha256` Verification

All **23** cataloged Nix starter, Disko, and module files (3/3 `templates/bare/*.nix`, 4/4 `bricks/disko/*.nix`, and 16/16 `bricks/*.nix`, plus `INSTALL.md` = 24 cataloged files) place every scalar/list default inside a single flat `# --- config.h ---` ... `# --- /config.h ---` table at the top of the file (`maxBlocksPerFile = 1`, pure single-line Nix literals only — zero `pkgs.*`, zero `${...}` interpolation). When vendoring into `/etc/nixos/bricks/`, either a human or the zero-dependency reference CLI ([`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet)) patches only that header while leaving the body byte-identical so `bodySha256` remains verifiable offline — and `./disko.nix` always carries the real target disk when running locked `nix run .#disko -- --mode mount ./disko.nix` from a LiveUSB.

---

## 1. Bare Starter Template (`flake.templates.bare`)

```bash
mkdir my-nixos && cd my-nixos
nix --experimental-features "nix-command flakes" flake init -t github:vraelg/kikko#bare
```

| File | LoC | Contents |
| :--- | ---: | :--- |
| [`templates/bare/flake.nix`](../templates/bare/flake.nix) | 53 | Plain `nixpkgs` (`nixos-26.05`) + `disko`, locked `packages.${system}.disko`, `# --- config.h ---` (`hostName`, `system`, `bricks = []`), commented optional `kikko` input |
| [`templates/bare/disko.nix`](../templates/bare/disko.nix) | 66 | Dual-mode 4K LUKS2 Argon2id + Btrfs (`--csum xxhash`, `@`/`@home`/`@nix`/`@var_log`/`@snapshots`) + `1G` `0077` `flush` GPT ESP |
| [`templates/bare/configuration.nix`](../templates/bare/configuration.nix) | 65 | `# --- config.h ---` (`hostName`, `user`, `timeZone`, `locale`, `includeHardwareConfig = false`), stock Linux `6.18` LTS (`mkDefault`), GRUB2 EFI (`configurationLimit = 10`), TTY-only, `vim`, `git`, `sshd` off |
| [`templates/bare/INSTALL.md`](../templates/bare/INSTALL.md) | 92 | 5-section manual install & offline LiveUSB rescue guide (UEFI preflight → locked `.#disko` → `nixos-install` → offline rescue → snap-on bricks) |

---

## 2. Standalone NixOS Utility Bricks (`flake.nixosModules.*`)

Importing any brick enables its safe defaults (`enable = true` by default); configure it either by patching `# --- config.h ---` in a vendored copy or via plain `kikko.bricks.<camelName>.*` options.

| Flake Output (`nixosModules.*`) | File | LoC | Copy-Paste Standalone? | What It Provides |
| :--- | :--- | ---: | :---: | :--- |
| **`polkit-ban`** | [`bricks/polkit-ban.nix`](../bricks/polkit-ban.nix) | 55 | Yes | Disables `security.polkit`, asserts `rtkit`/`udisks2` stay off, and bans `-polkit-[0-9]` from the runtime closure (`system.forbiddenDependenciesRegexes`). |
| **`mounts-softpanorama`** | [`bricks/mounts-softpanorama.nix`](../bricks/mounts-softpanorama.nix) | 131 | Yes | `/proc` `hidepid=2,gid=proc` (`procGid = 21`, grants `dbus-broker`/`dbus` `SupplementaryGroups = [ "proc" ]`), `/dev/shm` + `/tmp` `noexec,nosuid,nodev` (opt-in `varTmpNoexecTmpfs`), plus symmetrical fail-closed `input` (`allowInputGroupUsers = []`) and `proc` (`allowProcGroupUsers = []`) group-ban assertions. |
| **`pam-hardening`** | [`bricks/pam-hardening.nix`](../bricks/pam-hardening.nix) | 259 | Yes | `allowNullPassword = false`, `lib.recursiveUpdate`-merged `pam_faillock` / `pam_faildelay` / `pam_securetty` / `pam_pwquality` (order `10050`, safe with `services.homed`), auto-hardens `greetd` & `ly` PAM when enabled, omits `faillock` on unprivileged `hyprlock`, `wheel`-only `su`, `umask 0027`, `yescrypt`/`sha512`, `core = 0`, zero-timeout `use_pty` `sudo`, and root-owned `/etc/u2f_keys` `u2f`. |
| **`wifi-iwd-impala`** | [`bricks/wifi-iwd-impala.nix`](../bricks/wifi-iwd-impala.nix) | 137 | Yes | Polkit-free `iwd` (`AddressRandomizationRange = "full"`, `NameResolvingService = "none"` when `ignoreDhcpDns` + `iwd` DHCP) + `impala` TUI + least-privilege `kikko-wifi` D-Bus group (keeps desktop users out of `wheel`) + hardened `dhcpcd` (`ignoreDhcpDns`, `wait = background`, `setHostname = false`, `denyInterfaces = [ "wl*" ]` when `enableDhcpcd = false`). |
| **`net-dnscrypt-nftables`** | [`bricks/net-dnscrypt-nftables.nix`](../bricks/net-dnscrypt-nftables.nix) | 213 | Yes | Local encrypted DNS (`dnscrypt-proxy` on `127.0.0.1:53`, static UID `391` + fail-closed direct port-53 & DoT/DoQ-853 reject, `systemd-resolved` off by default), client-only NTS `chrony` (`port 0`/`cmdport 0`), Ethernet MAC randomization, loopback anti-spoofing, IPv6 output drop when disabled, and composable `table inet kikko_filter` firewall. |
| **`ssh-sftp-airlock`** | [`bricks/ssh-sftp-airlock.nix`](../bricks/ssh-sftp-airlock.nix) | 240 | Yes | Closed-by-default hardened `sshd` (`wantedBy = []`, `mlkem768x25519-sha256` / `sntrup761` PQ KEX, `DisableForwarding`, `UsePAM yes` preserving pubkey auth for `!`-shadow NixOS accounts, `AddressFamily`) + opt-in mutually exclusive sandboxed chrooted `sshd-sftp.service` (`-u 0077`, key-only, trimmed capabilities & seccomp, `DenyUsers`). |
| **`kernel-hardened`** | [`bricks/kernel-hardened.nix`](../bricks/kernel-hardened.nix) | 337 | Needs `lib/kernels.nix` + `modules/kernel/kconfig.nix` | Pinned upstream `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + PlagueOS/KSPP Kconfig whittling (`x86_64-linux` & `aarch64-linux`, opt-in `enableVfio`) + registered `security.lsm` Lockdown + reproducible signing modes + `intel_iommu=on`/`amd_iommu=force_isolation` + `mei*`/`msr` blacklists (`enableIntelMei = false`); default `x86_64` `.drvPath` matches `packages.x86_64-linux.kernel-host-btrfs`. |
| **`desktop-hyprland-seatd`** | [`bricks/desktop-hyprland-seatd.nix`](../bricks/desktop-hyprland-seatd.nix) | 296 | Yes | Polkit-free `seatd` + `Hyprland` (`withUWSM = false`, XWayland-free package closure, 0.55+ `windowrule` syntax, optional `enableScreenLock`) + customizable minimalist Polkit-free/X11-free `displayManager` (`"none"` TTY default, `"tuigreet"`, `"ly"` with `x11Support = false`, `"agreety"`) + `PipeWire` (`rtkit = false`) + `fnott` + race-free `kikko-hyprland` auto-sourcing `/etc/kikko/hypr-vm-borders.conf` + shared monochrome fonts + lean Wayland toolkit (`foot`, `fuzzel`, `waybar`, `swaybg`). |
| **`ephemeral-root`** | [`bricks/ephemeral-root.nix`](../bricks/ephemeral-root.nix) | 292 | Yes | Opt-in symlink-free filesystem-agnostic ephemeral blank root (bounded RAM `tmpfs` `/` + kernel bind mounts across `btrfs`/`ext4`/`xfs`/`zfs`) with strict `/persist/static` vs `/persist/state` separation, `persistMachineId = true` default, `ssh-sftp-airlock` `hostKeys` synergy, `kikko-persist-diff` (`tmpfs` `/` & `/var/lib/*` inspector), `kikko-persist-passwd` (atomic yescrypt update + manifest refresh), and fail-closed `kikko-persist-audit`. |
| **`etc-overlay-audit`** | [`bricks/etc-overlay-audit.nix`](../bricks/etc-overlay-audit.nix) | 169 | Yes | Opt-in NixOS EROFS + composefs `/etc` overlay (default kernel read-only `mutable = false` with `userborn`, `/var/lib/kikko-nixos` -> `/etc/nixos` bind mount, and `/var/lib/kikko-ssh` host keys — or `mutable = true` writing runtime diffs into `/.rw-etc/upper`, deferring cleanly when composed with `ephemeral-root`) + minimal Chimera-style `A`/`M`/`D` `kikko-etc-diff` drift helper. |
| **`vm-isolated-host`** | [`bricks/vm-isolated-host.nix`](../bricks/vm-isolated-host.nix) | 568 | Yes | Privilege-separated Host KVM primitives (`x86_64-linux` + `aarch64-linux` with OVMF): headless `pkgs.qemu_test` default, static per-VM locked UIDs, per-VM `vhost-device-vsock` UDS + root-owned `3770 root <vm>` handoff dir + `SO_PEERCRED` (`vsockBackend = "vhost-user"` default — zero `/dev/vhost-vsock` in QEMU!), pre-namespace `kikko-vfs-preflight-*` + bounded `virtiofsd --sandbox=namespace --seccomp=kill` (eval/runtime `sharedDir` guards, default `sharedDirReadOnly = true` banning writable `/home/*`, `ProtectProc=invisible`, `ProtectKernelTunables=true`), rootless `passt` with explicit private addressing (`10.0.2.15/24`, optional `fd00::2`), always network-caged `-nodefaults`/`-sandbox`/`PrivatePIDs` QEMU units, and `table inet kikko_vm_egress` (blocking RFC1918, `0.0.0.0/8`, `198.18/15`, `240/4`, NAT64 `64:ff9b::/96`, `fec0::/10`). |
| **`vm-gui-wayland`** | [`bricks/vm-gui-wayland.nix`](../bricks/vm-gui-wayland.nix) | 985 | Uses `pkgs/ipc-helpers.nix` (or `packages.*`) | Host-side `SO_PEERCRED` (`--upstream-uid`) per-VM UDS / `AF_VSOCK` GUI bridge: runs each VM's `waypipe --no-gpu client` under its own locked `kikko-wp-*` system UID (`40000+cid`, outside `nixbld`, `isolateWaypipeUid = true` default) behind `kikko-wayland-relay` (XML-generated `--allowlist` + `S_ISREG` FD gating + `--no-fullscreen --peer-uid --secctx --no-gpu --no-clipboard`, 28-FD `sendmsg` cap, frame-0 wire `xdg_toplevel` anti-spoofing, `PR_SET_NO_NEW_PRIVS`) + linear static-PIE Rust `kikko-vsock-gate --scrub-clip` (`PUSH_LEN` `kikko-gui-clip`) & `--validate-url` (full host+path/query Fuzzel preview + `systemd-run --user --quiet --collect` browser launch), plus optional PipeWire-Pulse audio, privilege-separated `kikko-fido2-broker` (`isolateFido2Uid = true` default: locked `kikko-fido2` UID `20990` as sole `fido` member + fail-closed per-VM `allowedRpIds`/`sakFile` + desktop `kikko-fido2-prompt` server with zero `fido` group), validated Hyprland 0.55+ borders, and `kikko-gui-bridge`. |
| **`vm-patch-airlock`** | [`bricks/vm-patch-airlock.nix`](../bricks/vm-patch-airlock.nix) | 225 | Uses `pkgs/ipc-helpers.nix` | Pure-data Guest->Host code export airlock (`kikko-vm-export-patch` through static-PIE Rust `kikko-vsock-gate --validate-patch` rejecting symlinks, submodules, `.git/`, `.github/`, `.cargo/`, `.agents/`, `.envrc`, control/BiDi escapes + env-isolated XDG `delta`/`diffr`/`diff` preview, and bare-only `kikko-vm-git-fetch`) replacing writable Host `sharedDir` mounts. |
| **`vm-app-guests`** | [`bricks/vm-app-guests.nix`](../bricks/vm-app-guests.nix) | 854 | Composes `vm-isolated-host` + `vm-gui-wayland` | Declarative NixOS GUI App VMs built directly from standard `nixpkgs` (`guestPkgs.nixos` + zstd SquashFS `/nix/store` + unconditional `tmpfs` `/nix/.rw-store`) over isolated per-VM `vhost-user` vsock with **per-Guest `allowUnfreePackages` allowlists** (explicitly blocking Host `allowUnfree`/`allowUnfreePredicate`/`permittedInsecurePackages`/`allowBroken` leakage into free Guests), default read-only `sharedDirReadOnly = true` (banning writable Host `/home/*`), hardened Guest kernel cmdline/`security.lsm`/sysctls, locked Guest root (`mutableUsers = false`), isolated `kikko-uhid` FIDO2 daemon user, decoupled Guest `kikko-guest-waypipe` running patched `waypipe 0.11.0 --local-clipboard` ([`pkgs/waypipe-local-clip.nix`](../pkgs/waypipe-local-clip.nix); Host `waypipe` stays stock Hydra-cached), `kikko-guest-ipc` (`PUSH_LEN`/`LAUNCH_LEN`), `kikko-guest-patch-export`, Fuzzel `.desktop` launchers, and narrow Polkit-free `kikko-app-launch` (`sudo`/`sudo-rs`/`doas`). |
| **`vm-gpu-passthrough`** | [`bricks/vm-gpu-passthrough.nix`](../bricks/vm-gpu-passthrough.nix) | 730 | Yes | Architecture A Dual-GPU Studio & AI-GPU VFIO Passthrough VMs: BDF-only `driver_override = "vfio-pci"` (banning `vfio-pci.ids=`, `pcie_acs_override`, `kvmfr.ko`), fail-closed IOMMU group purity & `flr`/`bus`/`pm` reset preflight (`kikko-vfio-preflight-*` with `StopWhenUnneeded`), exclusive `gpuLeaseGroup` (`Conflicts=` across VM + preflight), 3-volume `virtio-blk` airlock (`root`/`scratch`/`libraryRoImg`/`deliver` + userspace `debugfs` `kikko-vm-deliver` zero kernel ext4 mount), zero `virtio-balloon-pci`, direct DP/HDMI default (opt-in locked-UID `ivshmem-plain`), rootless `passt` (`--no-map-gw --map-host-loopback none` + full IPv4/IPv6 `IPAddressDeny`), `kikko-vfio-audit`, and mandatory `specialisation.rescue-no-vfio` (see [`docs/sys-gui.md`](./sys-gui.md)). |
| **`vm-sys-gui`** | [`bricks/vm-sys-gui.nix`](../bricks/vm-sys-gui.nix) | 913 | Composes `desktop-hyprland-seatd` + `pkgs/ipc-helpers.nix` | Architecture B Qubes-class Headless Dom0 + Ephemeral Offline `sys-gui` GPU-Passthrough Compositor VM: enforces zero Hyprland/X11/`vm-gui-wayland`/DRM on dom0, two-stage `simpledrm` -> `vfio-pci` handoff preserving Stage-1 LUKS2/ZFS passphrase prompts, 45s `SYS_GUI_READY` readiness watchdog (`--connect-host`) auto-restoring Host TTY1 (`modprobe --ignore-install` + `vtcon*`), RAM-only NIC-free `sys-gui` Guest reusing `desktop-hyprland-seatd`, zero-parser 16 MiB dom0 `kikko-vsock-gate --ch-target` star-bridges, dom0-retained FIDO2 policy, and mandatory `specialisation.host-tty-rescue` (see [`docs/sys-gui.md`](./sys-gui.md)). |

---

## 3. Two-Realm Pure-JSON Catalog & Transparent Appliances (`flake.lib.brickCatalog`)

[`bricks/appliances.nix`](../bricks/appliances.nix) (`schemaVersion = 2`) splits the catalog into two explicit architectural realms — **`foundation`** (bare-metal Host OS plumbing + Disko layouts with LiveUSB recovery specs) and **`isolation`** (VM containment bricks, static-PIE Rust tools, and an open **`containedApps`** Guest catalog) — plus **`bootstrapContract`** (`zeroCostAbstraction = true`, `installedBootstrapperOnHost = false`, `referenceCli = "scripts/kikko-brick.janet"`, `diskoInvocationPolicy = "locked-flake-input-only"`, `unfreePolicy = "guest-scoped-allowlist-only"`), pinned `flake.lock` provenance (`pinnedInputs`), per-file `sha256` / `bodySha256` digests, and 7 transparent **appliance recipes**.

Appliances are **pure JSON-serializable data manifests** — never opaque NixOS meta-modules. A CLI bootstrapper (prototyped by [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) and slated for KikkoScript `kk`) reads `nix eval --json github:vraelg/kikko#lib.brickCatalog` and materializes flat, self-owned NixOS files (`flake.nix`, `flake.lock`, `disko.nix`, `configuration.nix`, `hardware-configuration.nix`, `RECOVERY.md`, `PROVENANCE.json`, plus optional vendored `./bricks/`) into `/mnt/etc/nixos/`, then disappears from the target Host.

```bash
nix eval --json github:vraelg/kikko#lib.brickCatalog \
  | jq '{foundation: (.foundation.bricks | keys), isolation: (.isolation.bricks | keys), apps: (.isolation.containedApps | keys), appliances: (.appliances | keys)}'
```

### Open Contained Application Catalog (`isolation.containedApps`)

Ancillary applications live strictly in the `isolation` realm as declarative KVM Guest definitions — never bare-metal Host packages:

| Contained App | UID / CID | Scoped Unfree Allowlist | Network / Peripherals | Role |
| :--- | :--- | :---: | :--- | :--- |
| **`antigravity`** | `10200` / `200` | **`[ "antigravity" ]` (Guest-only)** | `passt` + RFC1918 cage, `~/Projects` virtiofs, explicit `kikko-gui-clip`, `Deny`-first URL gate | Google Antigravity agentic IDE over `AF_VSOCK` `waypipe --no-gpu` |
| **`firefox`** | `10201` / `201` | None (100% Free) | `passt` + RFC1918 cage, user-session PipeWire audio + CTAPHID FIDO2 (`kikko-uhid`) | Isolated Wayland browser with hardware security keys |
| **`libreoffice`** | `10202` / `202` | None (100% Free) | **Offline** (`IPAddressDeny=any`, zero NIC), `~/Documents` virtiofs | Air-gapped document/spreadsheet suite |
| **`dev-sandbox`** | `10203` / `203` | None (100% Free) | `passt` + RFC1918 cage, `~/workspaces/dev` virtiofs, `Deny`-first URL gate | Isolated terminal/editor (`foot`, `neovim`, `git`, `tmux`) Guest |

### Transparent Appliance Recipes (`appliances.*`)

| Appliance | Default Disko | Foundation Bricks | Isolation Bricks | Default Contained Apps |
| :--- | :--- | :--- | :--- | :--- |
| **`bare`** | `btrfs-luks2` | *(none)* | *(none)* | *(none)* |
| **`server-airlock`** | `ext4-luks2` | `polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `net-dnscrypt-nftables`, `ssh-sftp-airlock` | *(none)* | *(none)* |
| **`laptop-minimal`** | `btrfs-luks2` | `polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `net-dnscrypt-nftables`, `wifi-iwd-impala`, `desktop-hyprland-seatd` | *(none)* | *(none)* |
| **`hypervisor-minimal`** | `btrfs-luks2` | `laptop-minimal` foundation | `vm-isolated-host` | *(none)* |
| **`app-hypervisor`** | `btrfs-luks2` | `laptop-minimal` foundation | `vm-isolated-host`, `vm-gui-wayland`, `vm-patch-airlock`, `vm-app-guests` | `antigravity`, `firefox` |
| **`studio-workstation`** | `btrfs-luks2` | `laptop-minimal` foundation | `vm-isolated-host`, `vm-gpu-passthrough` | *(none; VFIO Studio/AI VMs)* |
| **`headless-sys-gui`** | `btrfs-luks2` | `polkit-ban`, `mounts-softpanorama`, `pam-hardening`, `net-dnscrypt-nftables`, `wifi-iwd-impala` *(headless dom0)* | `vm-isolated-host`, `vm-sys-gui` | *(none; bridged App VMs via `sys-gui`)* |

*(All 7 materialized appliances, all 4 `containedApps` package references, and all 4 dual-mode Disko LiveUSB recovery mount specs are continuously verified against real Nixpkgs and real `disko/cli.nix` in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).)*

---

## 4. Standalone Dual-Mode Disko Storage Bricks & LiveUSB Recovery (`foundation.diskoModules.*`)

Every Disko layout works in **both** standalone Disko CLI mode (`nix run .#disko -- --mode destroy,format,mount ./disko.nix` / `--mode mount`) and NixOS module mode (`disko.nixosModules.disko` + `kikko.disko.disk = "/dev/...";`). Every layout provisions a `1G` `0077` `nodev,nosuid,noexec,flush` GPT ESP (`disk-main-esp`) with `grub.configurationLimit = 10` and exports verified LiveUSB unlock/mount/teardown steps in `flake.lib.brickCatalog.foundation.diskoModules.<name>.recovery`:

| Flake Output (`diskoModules.*`) | File | LoC | Layout & LiveUSB Unlock |
| :--- | :--- | ---: | :--- |
| **`btrfs-luks2`** | [`bricks/disko/btrfs-luks2.nix`](../bricks/disko/btrfs-luks2.nix) | 106 | 4K LUKS2 (`disk-main-luks` → `crypted-root`) + Btrfs (`--csum xxhash`, `zstd:3`, monthly `autoScrub`) `@`/`@home`/`@nix`/`@var_log`/`@snapshots` + `1G` `0077` `flush` ESP. |
| **`ext4-luks2`** | [`bricks/disko/ext4-luks2.nix`](../bricks/disko/ext4-luks2.nix) | 88 | Minimal 4K LUKS2 (`disk-main-luks` → `crypted-root`) + Ext4 `/` + `1G` `0077` `flush` ESP. |
| **`xfs-thin-lvm`** | [`bricks/disko/xfs-thin-lvm.nix`](../bricks/disko/xfs-thin-lvm.nix) | 121 | 4K LUKS2 (`disk-main-luks` → `crypted-root`) + LVM2 `vg0`/`thinpool` (`90%FREE`, slash-notation `dmeventd` 80%/20% autoextend, configurable `rootSize`/`homeSize`/`nixSize`/`varLogSize` in `# --- config.h ---`, `thin_check_executable=""` for stock Minimal LiveUSB unlock) + XFS LVs + `1G` `0077` `flush` ESP. *(For bespoke topologies such as `bcachefs-luks2`, detached LUKS2 headers on a separate `bootDisk`, GRUB unified LUKS1, or Limine, use `flake.lib.mkDiskoLayout` or `scripts/kikko-plan.janet`.)* |
| **`zfs-native`** | [`bricks/disko/zfs-native.nix`](../bricks/disko/zfs-native.nix) | 119 | Native OpenZFS `rpool` (`canmount=noauto`, `devNodes = "/dev/disk/by-partlabel"`, `forceImportRoot = false`, default `zfsHostId = "a1b2c3d4"` with eval assertion rejecting Minimal ISO `8425e349`, `zfs_force=1` recovery note, `zpool import -f -R /mnt -N rpool && zfs load-key rpool`, `aes-256-gcm`, `ashift=12`, `zstd`) `root`/`home`/`nix`/`var/log` + `1G` `0077` `flush` ESP (`umount -R /mnt && zpool export rpool` teardown). |

---

## 5. Standalone Static-PIE Rust Boundary Tools (`flake.packages.<sys>.*`)

Exported individually for both **`x86_64-linux`** and **`aarch64-linux`** (`v0.3.0`, single pinned content-addressed `libc 0.2.180` crate via `kikko-cargo-vendor` with zero transitive dependencies, **`allowedReferences = []`**). Built with `-Wl,--build-id=none`, `CARGO_INCREMENTAL=0`, full path remapping, deterministic `share/kikko/SHA256SUMS`, upstream Wayland XML `--check`, compile-time kernel-UAPI C11 `_Static_assert` verification, and post-`remove-references-to` `doInstallCheck` verifying `GNU_RELRO`/`BIND_NOW`/non-exec `GNU_STACK` (fail-closed if absent), zero `/nix/store/` references, and native `--self-test` — usable as standalone static binaries on NixOS, Void, Alpine, or Debian alike:

```bash
nix build github:vraelg/kikko#kikko-fido2-broker
file ./result/bin/kikko-fido2-broker   # static-pie linked, zero shared libraries
```

| Package | Source LoC | Role |
| :--- | ---: | :--- |
| **`kikko-fido2-broker`** | 3,166 | Host privilege-separated CTAPHID/CBOR FIDO2 hardware-key mediator + `--prompt-server` UDS IPC (`PR_SET_NO_NEW_PRIVS`, `SO_PEERCRED`/`AF_VSOCK`, RFC 1035 RP ID + fail-closed `KIKKO_FIDO2_ALLOWED_RPIDS` + suspend-aware Host SAK arming + `ClientPIN` `rpId`/`permissions` prompts, 57-byte PING cap, `0x0B`/WINK touch gate, `fstat`-verified 2s/35s HID lock, `O_NOFOLLOW` 5s denial cooldown, 10k deterministic fuzzer) |
| **`kikko-fido2-guest`** | 505 | Guest `uhid` virtual FIDO2/CTAPHID client over `AF_VSOCK` (runs under isolated `kikko-uhid` system user) |
| **`kikko-wayland-relay`** | 2,359 | Host Wayland XML-generated strict `--allowlist` + `S_ISREG` FD gating + `allowed_globals` bind check / `--no-fullscreen` / `wp_security_context_v1` / `--no-clipboard` / `--no-gpu` / 28-FD `sendmsg` cap / frame-0 wire `xdg_toplevel` title & `app_id` anti-spoofing relay (`PR_SET_NO_NEW_PRIVS`, full ancestor-symlink UDS check, 10k deterministic fuzzer) |
| **`kikko-vsock-gate`** | 2,203 | Host kernel-authenticated `--listen-unix` (`SO_PEERCRED` + full ancestor `lstat`), `--ch-target` zero-parser star-bridge, `--connect-host`, rate/child-capped gate, tracked-child `SIGTERM` reaper, bounded client (non-zero exit `3` on truncation), and linear $O(N)$ `--scrub-clip`, `--validate-url`, & `--validate-patch` airlock filters (10k deterministic fuzzer) |
| **`kikko-guest-ipc`** | 1,331 | Guest `AF_VSOCK` IPC helper (URL opener, length-prefixed `PUSH_LEN` clipboard bridge, audio proxy, `LAUNCH_LEN` / `waypipe --no-gpu` supervisor) |
| **`kikko-serial-hub`** | 480 | Multi-client Unix-socket serial console hub for VM `ttyS0` |
| **`kikko-mcast-join`** | 336 | Minimal multicast group join helper for isolated LAN discovery |

---

## 6. Higher-TCB Consolidation Recipe (`app-hypervisor` — Opt-In Only)

> [!CAUTION]
> **Physical isolation is strongly preferred over this recipe.** Running AI agents on a separate disposable physical box bootstrapped via `tty-hardened` avoids trusting ~14.9k LOC of AI-generated Rust/`unsafe` FFI and a shared Host Wayland compositor. Use the `app-hypervisor` consolidation recipe below only if you explicitly choose to accept that larger TCB.

Start from `nix flake init -t github:vraelg/kikko#bare` and layer bricks strictly as your audit confidence grows. Note how `allowUnfree = true` requires an explicit **`allowUnfreePackages`** allowlist scoped **exclusively** to the `antigravity` Guest VM while the Host stays 100% free, Polkit-free, and compiler-free. (`mountsSoftpanorama` already fails closed with `allowInputGroupUsers = []`, so no extra `input`-group ban option is needed.) Once booted, start Hyprland from TTY with `kikko-hyprland`, launch App VMs via `kikko-app-launch <name>`, and transfer clipboard data explicitly with `kikko-gui-clip <push|pull> <name>`:

```nix
# Inside your own bare flake.nix `modules = [ ... ];`:
modules = [
  disko.nixosModules.disko
  kikko.diskoModules.btrfs-luks2
  ./configuration.nix

  # Layer 1 — Core Host hardening (Polkit-free, hidepid=2, PAM, encrypted DNS + nftables, closed SSH):
  kikko.nixosModules.polkit-ban
  kikko.nixosModules.mounts-softpanorama
  kikko.nixosModules.pam-hardening
  kikko.nixosModules.net-dnscrypt-nftables
  kikko.nixosModules.ssh-sftp-airlock

  # Layer 2 — Polkit-free Wi-Fi & Wayland desktop:
  kikko.nixosModules.wifi-iwd-impala
  kikko.nixosModules.desktop-hyprland-seatd

  # Layer 3 — Hardened Linux 6.18.63 LTS kernel + isolated QEMU/KVM + Wayland GUI App VMs:
  kikko.nixosModules.kernel-hardened
  kikko.nixosModules.vm-isolated-host
  kikko.nixosModules.vm-gui-wayland
  kikko.nixosModules.vm-app-guests

  {
    kikko.disko.disk = "/dev/nvme0n1";
    kikko.bricks.wifiIwdImpala.users        = [ "admin" ];
    kikko.bricks.desktopHyprlandSeatd.users = [ "admin" ];
    kikko.bricks.vmAppGuests.users          = [ "admin" ];

    # Required when running unprivileged `virtiofsd --sandbox=namespace` / `passt`:
    kikko.bricks.kernelHardened.allowUnprivilegedUserns = true;

    # Isolated GUI App VMs forwarding Wayland over AF_VSOCK (launch via `kikko-app-launch <name>`):
    kikko.bricks.vmAppGuests.apps = {
      antigravity = {
        uid                 = 10200;
        cid                 = 200;
        allowUnfree         = true;
        allowUnfreePackages = [ "antigravity" ]; # Guest-scoped allowlist — Host stays 100% free!
        sharedDir           = "/home/admin/Projects";
        clipboardMode       = "explicit";        # Strips live Wayland clipboard via kikko-wayland-relay --no-clipboard
        urlBroker           = true;
        command             = "antigravity --enable-wayland-ime";
        packages            = p: [ p.antigravity ];
      };
      firefox = {
        uid           = 10201;
        cid           = 201;
        clipboardMode = "explicit";
        audio         = true;
        fido2         = true;
        urlBroker     = false;
        command       = "firefox";
        packages      = p: [ p.firefox ];
      };
    };
  }
];
```

*(This exact `app-hypervisor` composition — with real `pkgs.antigravity` and `pkgs.firefox` Guest VMs on `templates/bare` — is continuously verified against real Nixpkgs in [`tests/flake-matrix.nix`](../tests/flake-matrix.nix).)*

> [!IMPORTANT]
> **Why Writable Host `/home/*` `sharedDir` Is Structurally Forbidden**: Giving an untrusted Guest VM or AI coding agent write access to Host `/home/<user>/Projects` lets it plant malicious `.git/hooks/*`, `.git/config` (`core.fsmonitor`, `core.sshCommand`, `core.pager`), `.envrc`, `flake.nix`, `Makefile`, `build.rs`, or editor configs (`.nvim.lua`, `.exrc`, `.vscode/tasks.json`) — delivering instant Host desktop-user code execution the moment you run `git` or `nix` on the Host, without needing a KVM or Wayland exploit. Because this risk is extreme and trivial to trip accidentally, **`vm-isolated-host` and `vm-app-guests` default `sharedDirReadOnly = true` and unconditionally reject writable `sharedDir` under `/home/*` at NixOS eval time**. We deliberately accept the workflow trade-off: keep writable repos on the Guest's own disk (or mount Host references read-only) and pull code out strictly as pure data via [`vm-patch-airlock`](../bricks/vm-patch-airlock.nix) (`kikko-vm-export-patch` through static-PIE Rust `kikko-vsock-gate --validate-patch` -> env-isolated `delta`/`diffr` -> quarantine branch, or bare-only `kikko-vm-git-fetch`). Non-code data dropboxes require explicit `allowUnsafeWritableShare = true` strictly under `/var/lib/kikko-shares/<name>`.

---

## 7. Stage-1 Planner (`scripts/kikko-plan.janet`) & Reference Pick-n-Pull CLI (`scripts/kikko-brick.janet`)

Most operators use the unprivileged Option B Stage-1 planner ([`scripts/kikko-plan.janet`](../scripts/kikko-plan.janet)), which shares [`scripts/lib/policy.janet`](../scripts/lib/policy.janet) with [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) and emits flat, Day-2 toggleable NixOS configs (`kikko-options.nix`, verbatim untouched `./bricks/*.nix`, `SHA256SUMS`, `RECOVERY.md`, and zero-`git` root-owned `run-install.sh`). For operators who prefer zero planner tooling, [`scripts/kikko-brick.janet`](../scripts/kikko-brick.janet) is the zero-dependency paranoid fallback CLI (slated for KikkoScript `kk`). It emits plain NixOS files directly from the catalog in either **`vendored`** mode (foundation appliances + seeded pinned `flake.lock`) or **`flake-linked`** mode (`app-hypervisor` + `kikko-bricks.nix` + `containedApps` + populated `guestUnfreeAllowlists`), enforces the complete 16-brick **`securityPolicy`** baseline (including required-appliance-brick non-omission, `kernel-hardened.tier`, and `ssh-sftp-airlock.sftpAuthorizedKeys`, with strict fail-closed `kikko-bricks.nix` grammar parsing and explicit `--ack-downgrade <brick>:<key>=<val>` recorded in `PROVENANCE.json` & `RECOVERY.md`), edits only `# --- config.h ---` single-line literals, evaluates `hardware-configuration.nix` via sandboxed pure-Nix AST allowlisting (`hardwareConfigSha256`) and rejects untracked `.nix` files, hidden dotfiles, malicious `.git/` hooks/INI/special-files/symlinks, or symlinks in the target tree, verifies `bodySha256` (upstream logic-drift detection) / `recoveryMdSha256` / `linkedBrickDigests` / exact `allowedKeys` / `nodes[root].inputs`-traversed `flake.lock` (`rev` + `narHash`, including `kikko` in `flake-linked` mode), and seals + signs `PROVENANCE.json.sig` via detached OpenSSH `ssh-keygen -Y` (`kikko-provenance-v1`) against full-ancestor-checked out-of-band keys without installing anything on the target Host:

```bash
janet ./scripts/kikko-brick.janet list
janet ./scripts/kikko-brick.janet inspect bricks/polkit-ban.nix
janet ./scripts/kikko-brick.janet patch ./disko.nix --set disk='"/dev/nvme0n1"' --in-place
janet ./scripts/kikko-brick.janet emit --out /tmp/my-host --appliance server-airlock --host box --user admin --disk /dev/nvme0n1
janet ./scripts/kikko-brick.janet emit --out /tmp/my-hv   --appliance app-hypervisor --host hv  --user admin --disk /dev/nvme0n1
janet ./scripts/kikko-brick.janet verify /tmp/my-host
# After locking flake.lock and building on the LiveUSB, seal install-time hashes and sign with an out-of-band SSH/FIDO2 key:
janet ./scripts/kikko-brick.janet seal /tmp/my-host --toplevel /nix/store/...-nixos-system --boot-sha256 <64-lowercase-hex> --sign-key /run/media/usb/kikko_ed25519
janet ./scripts/kikko-brick.janet verify /tmp/my-host --strict-sealed --allowed-signers /run/media/usb/allowed_signers --principal ops --require-signature
janet ./scripts/kikko-brick.janet --self-test
```

---

## 8. Residual Threat Model & Explicit Trade-Offs

Kikko prefers naming residual boundaries plainly rather than hiding them behind comforting prose (see also **[`docs/security-audit-guide.md`](./security-audit-guide.md)** for the tabular UID/socket/sudo trust-boundary matrix and Host parser attack-surface inventory):

1. **Legacy `vsockBackend = "kernel"` CID-claiming hazard (mitigated by default)**: By default (`vsockBackend = "vhost-user"`), headless `pkgs.qemu_test` **never receives `/dev/vhost-vsock`** (`DeviceAllow = [ "/dev/kvm rw" ]` only); each VM runs its own `vhost-device-vsock` daemon with `0700` control sockets, a root-owned `3770 root <vm>` per-VM handoff directory, and symlink-safe kernel `SO_PEERCRED` (`--upstream-uid`) authentication — eliminating cross-VM CID stealing. Only if an operator explicitly opts into legacy `vsockBackend = "kernel"` does Linux's shared `/dev/vhost-vsock` device let a post-QEMU-escape process claim an idle peer VM's CID.
2. **`sharedDir` repository/workspace poisoning**: Giving a Guest VM (e.g., `antigravity` or `dev-sandbox`) read-write `virtiofs` access to `/home/<user>/Projects` allows a compromised Guest or AI agent to plant malicious `.git/hooks/*`, `.git/config` (`core.fsmonitor`, `core.sshCommand`, `core.pager`), `.envrc`, `flake.nix`, `Makefile`, or `build.rs` files — achieving Host user execution the moment the operator runs `git`, `nix`, or `direnv` on the Host inside that folder. Use `sharedDirReadOnly = true` (`BindReadOnlyPaths` + `virtiofsd --readonly` + Guest `ro`) whenever the Guest only needs to read files, keep Host `git` / build commands out of VM-writable directories, or isolate each untrusted repo inside the VM's own disk/DispVM and review diffs via bare clones / patches. (`vm-isolated-host` runs eval checks plus a pre-namespace `kikko-vfs-preflight-*` ancestor-symlink/blocklist check before mounting, but any writable shared project tree remains an intentional content channel.)
3. **Host `allowUnprivilegedUserns = true` when combining `kernel-hardened` + VM bricks**: Rootless `passt` and `virtiofsd --sandbox=namespace` require unprivileged user namespaces on the Host kernel, widening the Host kernel attack surface relative to an air-gapped non-VM Host (`allowUnprivilegedUserns = false`).
4. **Custom kernel module-signing vs. reproducibility (`signingMode`)**: Default `signingMode = "ephemeral"` keeps early-boot Confidentiality Lockdown active from initrd with zero persistent private key, at the cost of non-reproducible kernel/module outputs across independent builders. For **100% bit-reproducible** custom hardened kernels, set `signingMode = "reproducible-deferred"` (zero PKI, `MODULE_SIG_ALL = n`, `kikko-empty-module-sig-key` patch emptying `certs/Kconfig`'s default signing key, deferring Lockdown until `kikko-kernel-lockdown.service` before `systemd-user-sessions.service` — note that once `confidentiality` Lockdown activates, unsigned post-boot/hotplug `modprobe` loads are rejected, so pre-load needed drivers in `boot.kernelModules`) or `signingMode = "reproducible-external"` + `trustedCertFile` (embeds only a verified public X.509 certificate — rejecting `PRIVATE KEY` blobs at eval time — and defaults to `externalModulesSigned = false` so unsigned Stage-1 `dm-crypt` boots via deferred Lockdown until you flip `externalModulesSigned = true` after offline `.ko` signing for early-boot Lockdown).
5. **Unencrypted `1G` EFI System Partition**: GRUB2 UEFI requires an unencrypted FAT32 ESP (`/boot`). Evil-maid tampering against `/boot` is mitigated operationally by sealing `bootAssetSha256` + `recoveryMdSha256` into `PROVENANCE.json` signed with an out-of-band SSH/FIDO2 key (`kikko-brick.janet seal --sign-key` / `verify --strict-sealed --allowed-signers ... --require-signature`) and checking it on LiveUSB rescue, or pairing with hardware Secure Boot.
6. **Plaintext `dnscrypt-proxy` bootstrap resolvers**: Before the first encrypted stamp resolution, `dnscrypt-proxy` queries its configured `dnscryptBootstrapResolvers` (configurable in `net-dnscrypt-nftables`).
7. **User-session PipeWire audio (`audio = true`)**: Enabling audio for a Guest VM proxies raw `%t/pulse/native` into the Host desktop user's PipeWire-Pulse session (granting mic capture and monitor-source eavesdropping across VMs); keep `audio = false` for untrusted/agent VMs unless a playback-only WirePlumber policy is configured.
8. **Host Wayland compositor TCB (after `waypipe` & `kikko-fido2` UID isolation) & intra-VM clipboard**: By default (`isolateWaypipeUid = true`, `isolateFido2Uid = true`), each VM's Rust `waypipe 0.11+ --no-gpu client` runs in its own locked system account (`kikko-wp-<uid>` at `40000+cid`, outside `30000..31000` `nixbld`, `ProtectHome = "tmpfs"`, `DevicePolicy = "closed"`, `PrivateNetwork = true`, zero `extraGroups`) talking strictly to `kikko-wayland-relay` (XML-generated `--allowlist` + `S_ISREG` FD gating + `--peer-uid --secctx --no-gpu --no-clipboard --no-fullscreen`), and `kikko-fido2-broker` runs under its own locked `kikko-fido2` UID (`20990`, sole member of `fido`, `DeviceAllow = [ "char-hidraw rw" ]`) talking to the desktop user's `kikko-fido2-prompt` server over `SO_PEERCRED` UDS — removing `fido` completely from desktop users. Under `clipboardMode = "explicit"`, Host `kikko-wayland-relay --no-clipboard` stays fail-closed while the Guest runs patched `waypipe --local-clipboard` (`pkgs/waypipe-local-clip.nix`; Host `waypipe` stays stock Hydra-cached) so intra-VM `Ctrl+C`/`Ctrl+V` works without touching the Host clipboard; cross-boundary transfers require explicit `kikko-gui-clip push|pull <vm>`. **Hyprland / Aquamarine / libwayland-server (C/C++)**, `fuzzel`, `fnott`, and `kikko-wayland-relay`/`kikko-fido2-prompt` still run under the Host desktop user's UID; a compositor RCE compromises the desktop UID (though no longer raw `/dev/hidraw*`). Closing the compositor TCB itself requires a dedicated GPU-passthrough GUI VM (`sys-gui`).
