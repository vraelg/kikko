# bricks/appliances.nix
/**
  Pure-data, two-realm catalog exported as `flake.lib.brickCatalog` (`schemaVersion = 2`)
  for external CLI bootstrappers (prototyped by `scripts/kikko-brick.janet` and
  slated for the KikkoScript `kk` installer) and human auditors.

  Accentuates the architectural boundary between:
  1. **`foundation`**: bare-metal Host OS plumbing — Disko storage layouts with
     exact LiveUSB recovery specs (`disko --mode mount` + offline `cryptsetup`/
     `lvm`/`zpool` + `mount` sequences) and 11 Host hardening/storage/network/desktop/kernel
     bricks (zero user applications, zero compilers, zero unfree software).
  2. **`isolation`**: VM containment machinery (6 VM/Wayland/Airlock/App-VM/GPU-VFIO/sys-gui
     bricks + 7 static-PIE `musl` Rust boundary daemons backed by a single pinned
     `libc` crate) and an open catalog of
     VM-isolated ancillary applications (`containedApps`) quarantined strictly
     inside KVM Guests with explicit per-Guest `allowUnfreePackages` allowlists.

  Every cataloged brick, Disko layout, bare template file, and transitive
  dependency carries deterministic SHA-256 digests (`sha256` and fail-closed
  single-block `bodySha256` redacting `# --- config.h ---` to a fixed sentinel)
  plus `pinnedInputs` parsed directly from `flake.lock`.

  Zero-cost abstraction contract: appliances and catalog entries are **never**
  opaque NixOS wrapper modules. The bootstrapper spelunks this JSON at install
  time, materializes plain self-owned NixOS files (`flake.nix`, `flake.lock`,
  `disko.nix`, `configuration.nix`, `RECOVERY.md`, `PROVENANCE.json`, plus
  optional vendored `./bricks/`) into `/mnt/etc/nixos/`, and disappears from
  the target Host.

  # Type

  ```nix
  AttrSet
  ```

  # Examples

  ```bash
  nix eval --json github:vraelg/kikko#lib.brickCatalog | jq '{foundation: (.foundation.bricks | keys), isolation: (.isolation.bricks | keys), apps: (.isolation.containedApps | keys)}'
  ```
*/
let
  configStartRe   = "[ \t]*# --- config\\.h ---[ \t]*";
  configEndRe     = "[ \t]*# --- /config\\.h ---[ \t]*";
  configSentinel  = "# --- config.h (redacted) ---";

  # Pure-builtins fail-closed redactor for `# --- config.h ---` ... `# --- /config.h ---`.
  # Throws on nested, unmatched, unterminated, or >1 config.h block to prevent
  # dual-marker smuggling when auditing vendored brick logic via `bodySha256`.
  fileProvenance = relPath:
    let
      raw   = builtins.readFile (../. + "/${relPath}");
      lines = builtins.filter builtins.isString (builtins.split "\n" raw);
      step  = state: line:
        let
          isStart = builtins.match configStartRe line != null;
          isEnd   = builtins.match configEndRe line != null;
        in
        if isStart then
          if state.inBlock then
            throw "bricks/appliances.nix: nested # --- config.h --- marker in ${relPath}"
          else if state.blocks >= 1 then
            throw "bricks/appliances.nix: multiple # --- config.h --- blocks in ${relPath} (maxBlocksPerFile = 1)"
          else
            {
              inBlock = true;
              blocks  = state.blocks + 1;
              out     = state.out ++ [ configSentinel ];
            }
        else if isEnd then
          if !state.inBlock then
            throw "bricks/appliances.nix: unmatched # --- /config.h --- marker in ${relPath}"
          else
            state // { inBlock = false; }
        else if state.inBlock then
          state
        else
          state // { out = state.out ++ [ line ]; };
      final = builtins.foldl' step { inBlock = false; blocks = 0; out = []; } lines;
    in
    if final.inBlock then
      throw "bricks/appliances.nix: unterminated # --- config.h --- block in ${relPath}"
    else
      {
        sha256          = builtins.hashString "sha256" raw;
        bodySha256      = builtins.hashString "sha256" (builtins.concatStringsSep "\n" final.out);
        bytes           = builtins.stringLength raw;
        hasConfigHeader = final.blocks == 1;
      };

  hashRelFile = relPath: builtins.hashString "sha256" (builtins.readFile (../. + "/${relPath}"));

  hashRelFiles = relPaths:
    builtins.listToAttrs (map (p: { name = p; value = hashRelFile p; }) relPaths);

  withProvenance = spec:
    let
      prov  = fileProvenance spec.file;
      tList = spec.transitiveFileList or [];
      base  = builtins.removeAttrs spec [ "transitiveFileList" ];
    in
    base // prov // (if tList != [] then { transitiveFiles = hashRelFiles tList; } else { transitiveFiles = {}; });

  flakeLock = builtins.fromJSON (builtins.readFile ../flake.lock);
  extractPinnedInput = name:
    let node = flakeLock.nodes.${name}; in
    {
      owner   = node.locked.owner;
      repo    = node.locked.repo;
      ref     = node.original.ref or null;
      rev     = node.locked.rev;
      narHash = node.locked.narHash;
    };

  pinnedInputs = {
    nixpkgs = extractPinnedInput "nixpkgs";
    disko   = extractPinnedInput "disko";
  };

  cargoLockSha256 = hashRelFile "rust/Cargo.lock";
  rustToolsVer    = "0.3.0";

  bareTemplateFiles = builtins.listToAttrs (map (rel: {
    name  = rel;
    value = fileProvenance rel;
  }) [
    "templates/bare/flake.nix"
    "templates/bare/disko.nix"
    "templates/bare/configuration.nix"
    "templates/bare/INSTALL.md"
  ]);

  foundationBricks = {
    polkit-ban = withProvenance {
      realm                = "foundation";
      file                 = "bricks/polkit-ban.nix";
      optionRoot           = "kikko.bricks.polkitBan";
      layer                = "hardening";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Disable security.polkit and ban -polkit-[0-9] from the Host runtime closure.";
    };
    mounts-softpanorama = withProvenance {
      realm                = "foundation";
      file                 = "bricks/mounts-softpanorama.nix";
      optionRoot           = "kikko.bricks.mountsSoftpanorama";
      layer                = "hardening";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.mountsSoftpanorama.banProcGroupUsers";
      userKnob             = "banProcGroupUsers";
      implies              = [];
      conflicts            = [];
      description          = "Harden /proc (hidepid=2), /dev/shm, /tmp, and /var/tmp (noexec,nosuid,nodev), with fail-closed input and proc group assertions.";
    };
    pam-hardening = withProvenance {
      realm                = "foundation";
      file                 = "bricks/pam-hardening.nix";
      optionRoot           = "kikko.bricks.pamHardening";
      layer                = "hardening";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Configure pam_faillock, pam_faildelay, allowNullPassword=false, pam_securetty, wheel-only su, umask 0027, core=0, sudo use_pty, and yescrypt.";
    };
    wifi-iwd-impala = withProvenance {
      realm                = "foundation";
      file                 = "bricks/wifi-iwd-impala.nix";
      optionRoot           = "kikko.bricks.wifiIwdImpala";
      layer                = "network";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.wifiIwdImpala.users";
      userKnob             = "users";
      implies              = [];
      conflicts            = [];
      description          = "Polkit-free iwd + impala TUI Wi-Fi with least-privilege kikko-wifi D-Bus policy and full per-SSID MAC randomization.";
    };
    net-dnscrypt-nftables = withProvenance {
      realm                = "foundation";
      file                 = "bricks/net-dnscrypt-nftables.nix";
      optionRoot           = "kikko.bricks.netDnscryptNftables";
      layer                = "network";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Local encrypted DNS (dnscrypt-proxy + fail-closed direct port-53 & DoT/DoQ-853 reject), client-only NTS chrony, Ethernet MAC randomization, loopback anti-spoofing, and composable table inet kikko_filter firewall.";
    };
    ssh-sftp-airlock = withProvenance {
      realm                = "foundation";
      file                 = "bricks/ssh-sftp-airlock.nix";
      optionRoot           = "kikko.bricks.sshSftpAirlock";
      layer                = "network";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.sshSftpAirlock.allowedUsers";
      userKnob             = "allowedUsers";
      implies              = [];
      conflicts            = [];
      description          = "Closed-by-default hardened sshd (ML-KEM-768/sntrup761 PQ KEX, AEAD, DisableForwarding) + opt-in sandboxed chrooted SFTP dropbox.";
    };
    kernel-hardened = withProvenance {
      realm                = "foundation";
      file                 = "bricks/kernel-hardened.nix";
      optionRoot           = "kikko.bricks.kernelHardened";
      layer                = "kernel";
      standaloneCopy       = false;
      transitiveFileList   = [ "lib/kernels.nix" "modules/kernel/kconfig.nix" ];
      requiresBuildOrCache = true;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Pinned upstream anthraxx/linux-hardened (v6.18.63-hardened1) + KSPP/PlagueOS Kconfig whittling + security.lsm Lockdown + IOMMU/DMA hardening.";
    };
    desktop-hyprland-seatd = withProvenance {
      realm                = "foundation";
      file                 = "bricks/desktop-hyprland-seatd.nix";
      optionRoot           = "kikko.bricks.desktopHyprlandSeatd";
      layer                = "desktop";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.desktopHyprlandSeatd.users";
      userKnob             = "users";
      implies              = [];
      conflicts            = [];
      description          = "Polkit-free seatd + Hyprland (TTY default via kikko-hyprland with auto-sourced VM borders, plus opt-in Polkit-free/X11-free tuigreet/ly/agreety display managers) + PipeWire (rtkit off) + fnott.";
    };
    etc-overlay-audit = withProvenance {
      realm                = "foundation";
      file                 = "bricks/etc-overlay-audit.nix";
      optionRoot           = "kikko.bricks.etcOverlayAudit";
      layer                = "integrity";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [ "ephemeral-root" ];
      description          = "NixOS 26.05 native EROFS+composefs /etc overlay (immutable ro default with userborn + /var/lib/kikko-nixos bind mount, or mutable /.rw-etc/upper), zstd zram swap, and stock-CLI Chimera-style A/M/D kikko-audit with out-of-band Declarative Rebuild Epoch Checkpoints.";
    };
    boot-secure-limine = withProvenance {
      realm                = "foundation";
      file                 = "bricks/boot-secure-limine.nix";
      optionRoot           = "kikko.bricks.bootSecureLimine";
      layer                = "boot";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Hardened Limine EFI bootloader replacing unsigned GRUB2 with validateChecksums + panicOnChecksumMismatch + enrollConfig + enableEditor=false + sbctl Secure Boot + tpm2-tools/tpm2-totp enrollment helper.";
    };
    ephemeral-root = withProvenance {
      realm                = "foundation";
      file                 = "bricks/ephemeral-root.nix";
      optionRoot           = "kikko.bricks.ephemeralRoot";
      layer                = "storage";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [ "etc-overlay-audit" ];
      description          = "Opt-in advanced filesystem-agnostic ephemeral blank root (bounded tmpfs `/` across btrfs/ext4/xfs/zfs) with strict `/persist/static` vs `/persist/state` separation, `mutableUsers = false` lockout guard, and fail-closed stock-CLI `kikko-persist-audit`.";
    };
  };

  isolationBricks = {
    vm-isolated-host = withProvenance {
      realm                = "isolation";
      file                 = "bricks/vm-isolated-host.nix";
      optionRoot           = "kikko.bricks.vmIsolatedHost";
      layer                = "vm";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.vmIsolatedHost.bridgeUsers";
      userKnob             = "bridgeUsers";
      implies              = [];
      conflicts            = [];
      description          = "Privilege-separated Host KVM/QEMU units (headless qemu_test, -nodefaults, -sandbox, RestrictNamespaces), static UIDs, per-VM vhost-device-vsock UDS + root-owned 3770 bridge + SO_PEERCRED (zero /dev/vhost-vsock default), pre-namespace sharedDir preflight + bounded virtiofsd, rootless passt, and RFC1918/0.0.0.0/8 egress cage.";
    };
    vm-gui-wayland = withProvenance {
      realm                = "isolation";
      file                 = "bricks/vm-gui-wayland.nix";
      optionRoot           = "kikko.bricks.vmGuiWayland";
      layer                = "vm";
      standaloneCopy       = false;
      transitiveFileList   = hostGuiRustFiles;
      requiresBuildOrCache = true;
      userOption           = "kikko.bricks.vmGuiWayland.users";
      userKnob             = "users";
      implies              = [];
      conflicts            = [];
      description          = "Host per-VM UDS/vsock Wayland bridge (isolated kikko-wp-* waypipe --no-gpu UID + kikko-wayland-relay --allowlist --no-fullscreen --secctx --no-gpu --peer-uid + SO_PEERCRED kikko-vsock-gate + linear Rust --scrub-clip/--validate-url + optional audio/FIDO2 with per-VM allowedRpIds/SAK).";
    };
    vm-patch-airlock = withProvenance {
      realm                = "isolation";
      file                 = "bricks/vm-patch-airlock.nix";
      optionRoot           = "kikko.bricks.vmPatchAirlock";
      layer                = "vm";
      standaloneCopy       = false;
      transitiveFileList   = [ "pkgs/ipc-helpers.nix" "rust/Cargo.toml" "rust/Cargo.lock" "rust/bins/kikko-vsock-gate/Cargo.toml" "rust/bins/kikko-vsock-gate/src/main.rs" ] ++ sharedRustCrateFiles;
      requiresBuildOrCache = true;
      userOption           = null;
      userKnob             = null;
      implies              = [ "vm-gui-wayland" ];
      conflicts            = [];
      description          = "Pure-data Guest->Host code airlock (kikko-vm-export-patch through static-PIE Rust --validate-patch + env-isolated XDG delta/diffr viewer, and bare-only kikko-vm-git-fetch) eliminating writable Host sharedDir mounts.";
    };
    vm-app-guests = withProvenance {
      realm                = "isolation";
      file                 = "bricks/vm-app-guests.nix";
      optionRoot           = "kikko.bricks.vmAppGuests";
      layer                = "vm";
      standaloneCopy       = false;
      transitiveFileList   = [ "bricks/vm-isolated-host.nix" "bricks/vm-gui-wayland.nix" "pkgs/waypipe-local-clip.nix" "pkgs/patches/waypipe-local-clipboard.patch" ] ++ appGuestRustFiles;
      requiresBuildOrCache = true;
      userOption           = "kikko.bricks.vmAppGuests.users";
      userKnob             = "users";
      implies              = [ "vm-isolated-host" "vm-gui-wayland" ];
      conflicts            = [];
      description          = "Declarative NixOS GUI App VMs (Antigravity, Firefox, LibreOffice, Dev Sandbox) with immutable SquashFS + volatile tmpfs /nix/.rw-store, decoupled Guest waypipe --local-clipboard (Host waypipe stays stock), per-VM vhost-user vsock, and per-Guest allowUnfreePackages allowlists.";
    };
    vm-gpu-passthrough = withProvenance {
      realm                = "isolation";
      file                 = "bricks/vm-gpu-passthrough.nix";
      optionRoot           = "kikko.bricks.vmGpuPassthrough";
      layer                = "vm";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.vmGpuPassthrough.users";
      userKnob             = "users";
      implies              = [];
      conflicts            = [];
      description          = "Architecture A Dual-GPU Studio & AI-GPU VFIO Passthrough VMs (BDF-only driver_override, IOMMU/reset preflight, exclusive gpuLeaseGroup Conflicts, 3-volume virtio-blk airlock + kikko-vm-deliver, direct DP/HDMI default banning kvmfr.ko, and specialisation.rescue-no-vfio).";
    };
    vm-sys-gui = withProvenance {
      realm                = "isolation";
      file                 = "bricks/vm-sys-gui.nix";
      optionRoot           = "kikko.bricks.vmSysGui";
      layer                = "vm";
      standaloneCopy       = false;
      transitiveFileList   = [ "bricks/desktop-hyprland-seatd.nix" "rust/bins/kikko-vsock-gate/Cargo.toml" "rust/bins/kikko-vsock-gate/src/main.rs" "rust/bins/kikko-wayland-relay/Cargo.toml" "rust/bins/kikko-wayland-relay/src/main.rs" ] ++ sharedRustCrateFiles;
      requiresBuildOrCache = true;
      userOption           = null;
      userKnob             = null;
      implies              = [];
      conflicts            = [ "desktop-hyprland-seatd" "vm-gui-wayland" ];
      description          = "Architecture B Headless Dom0 + Ephemeral Offline sys-gui GPU-Passthrough Compositor VM (two-stage simpledrm->vfio-pci handoff, 45s SYS_GUI_READY watchdog + TTY1 auto-restore, zero-parser 16MiB dom0 star-bridge, reusing desktop-hyprland-seatd inside sys-gui, and specialisation.host-tty-rescue).";
    };
  };

  # Always invoke Disko from the locked local flake input (`packages.${system}.disko`), never floating remote refs.
  # Note: `disko --mode mount` requires access to `./disko.nix` + cached/networked Disko; use offline `unlockSteps` + `mounts` on air-gapped LiveUSBs.
  diskoMountCmd  = "sudo nix --experimental-features 'nix-command flakes' run .#disko -- --mode mount ./disko.nix";
  enterCmd       = "sudo nixos-enter --root /mnt";
  verifyMountCmd = "findmnt -R /mnt";
  espMountOpts   = [ "fmask=0077" "dmask=0077" "nodev" "nosuid" "noexec" "flush" ];
  preflightSteps = [
    "test -d /sys/firmware/efi/efivars && echo UEFI || echo LEGACY-BIOS"
    "lsblk -f"
    "ls -la /dev/disk/by-partlabel/"
  ];

  foundationDiskoModules = {
    btrfs-luks2 = withProvenance {
      realm       = "foundation";
      file        = "bricks/disko/btrfs-luks2.nix";
      filesystem  = "btrfs";
      enableLvm   = false;
      description = "4K LUKS2 Argon2id + Btrfs (--csum xxhash, zstd:3, monthly autoScrub) with @, @home, @nix, @var_log, @snapshots and 1G hardened ESP.";
      recovery = {
        inherit diskoMountCmd enterCmd verifyMountCmd preflightSteps;
        encryption      = "luks2";
        partLabel       = "disk-main-luks";
        mapperName      = "crypted-root";
        espPartLabel    = "disk-main-esp";
        espMountOptions = espMountOpts;
        lvm             = null;
        zpool           = null;
        liveUsbPackages = [ "cryptsetup" "btrfs-progs" ];
        unlockSteps = [
          "sudo cryptsetup open --allow-discards /dev/disk/by-partlabel/disk-main-luks crypted-root"
        ];
        preMountSteps = [
          "sudo mkdir -p /mnt/home /mnt/nix /mnt/var/log /mnt/.snapshots /mnt/boot"
        ];
        mounts = [
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt";            options = [ "subvol=@"          "compress=zstd:3" "noatime" ]; }
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt/home";       options = [ "subvol=@home"      "compress=zstd:3" "noatime" "nodev" "nosuid" ]; }
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt/nix";        options = [ "subvol=@nix"       "compress=zstd:3" "noatime" "nodev" "nosuid" ]; }
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt/var/log";    options = [ "subvol=@var_log"   "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ]; }
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt/.snapshots"; options = [ "subvol=@snapshots" "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ]; }
          { device = "/dev/disk/by-partlabel/disk-main-esp"; fsType = "vfat"; target = "/mnt/boot";     options = espMountOpts; }
        ];
        teardownSteps = [
          "sync"
          "sudo umount -R /mnt"
          "sudo cryptsetup close crypted-root"
        ];
      };
    };

    ext4-luks2 = withProvenance {
      realm       = "foundation";
      file        = "bricks/disko/ext4-luks2.nix";
      filesystem  = "ext4";
      enableLvm   = false;
      description = "Minimal 4K LUKS2 Argon2id + Ext4 root + 1G hardened GPT ESP.";
      recovery = {
        inherit diskoMountCmd enterCmd verifyMountCmd preflightSteps;
        encryption      = "luks2";
        partLabel       = "disk-main-luks";
        mapperName      = "crypted-root";
        espPartLabel    = "disk-main-esp";
        espMountOptions = espMountOpts;
        lvm             = null;
        zpool           = null;
        liveUsbPackages = [ "cryptsetup" "e2fsprogs" ];
        unlockSteps = [
          "sudo cryptsetup open --allow-discards /dev/disk/by-partlabel/disk-main-luks crypted-root"
        ];
        preMountSteps = [
          "sudo mkdir -p /mnt/boot"
        ];
        mounts = [
          { device = "/dev/mapper/crypted-root";          fsType = "ext4"; target = "/mnt";      options = [ "noatime" ]; }
          { device = "/dev/disk/by-partlabel/disk-main-esp"; fsType = "vfat"; target = "/mnt/boot"; options = espMountOpts; }
        ];
        teardownSteps = [
          "sync"
          "sudo umount -R /mnt"
          "sudo cryptsetup close crypted-root"
        ];
      };
    };

    xfs-thin-lvm = withProvenance {
      realm       = "foundation";
      file        = "bricks/disko/xfs-thin-lvm.nix";
      filesystem  = "xfs";
      enableLvm   = true;
      description = "4K LUKS2 Argon2id + LVM2 thin-pool (90%FREE, dmeventd autoextend 80/20) + XFS root/home/nix/var_log LVs + 1G hardened ESP.";
      recovery = {
        inherit diskoMountCmd enterCmd verifyMountCmd preflightSteps;
        encryption      = "luks2";
        partLabel       = "disk-main-luks";
        mapperName      = "crypted-root";
        espPartLabel    = "disk-main-esp";
        espMountOptions = espMountOpts;
        lvm             = { vgName = "vg0"; thinPoolName = "thinpool"; };
        zpool           = null;
        liveUsbPackages = [ "cryptsetup" "lvm2" "thin-provisioning-tools" "xfsprogs" ];
        unlockSteps = [
          "sudo cryptsetup open --allow-discards /dev/disk/by-partlabel/disk-main-luks crypted-root"
          "sudo modprobe dm_thin_pool"
          "sudo vgchange -ay --config 'global/thin_check_executable=\"\"' vg0"
        ];
        preMountSteps = [
          "sudo mkdir -p /mnt/home /mnt/nix /mnt/var/log /mnt/boot"
        ];
        repairHint = "Inspect thin-pool utilization with `sudo lvs -a -o +data_percent,metadata_percent vg0`; note the stock NixOS Minimal LiveUSB omits `thin-provisioning-tools` (why unlock passes `thin_check_executable=\"\"`), so offline `sudo lvconvert --repair vg0/thinpool` requires rescue media with `thin-provisioning-tools` (or `LVM_SYSTEM_DIR` pointing at mounted `/mnt/etc/lvm`).";
        mounts = [
          { device = "/dev/vg0/root";                     fsType = "xfs";  target = "/mnt";         options = [ "noatime" ]; }
          { device = "/dev/vg0/home";                     fsType = "xfs";  target = "/mnt/home";    options = [ "noatime" "nodev" "nosuid" ]; }
          { device = "/dev/vg0/nix";                      fsType = "xfs";  target = "/mnt/nix";     options = [ "noatime" "nodev" "nosuid" ]; }
          { device = "/dev/vg0/var_log";                  fsType = "xfs";  target = "/mnt/var/log"; options = [ "noatime" "nodev" "nosuid" "noexec" ]; }
          { device = "/dev/disk/by-partlabel/disk-main-esp"; fsType = "vfat"; target = "/mnt/boot"; options = espMountOpts; }
        ];
        teardownSteps = [
          "sync"
          "sudo umount -R /mnt"
          "sudo vgchange -an vg0"
          "sudo cryptsetup close crypted-root"
        ];
      };
    };

    zfs-native = withProvenance {
      realm       = "foundation";
      file        = "bricks/disko/zfs-native.nix";
      filesystem  = "zfs";
      enableLvm   = false;
      description = "Native OpenZFS aes-256-gcm (ashift=12, zstd, canmount=noauto, by-partlabel devNodes, forceImportRoot=false) with root/home/nix/var/log datasets + 1G hardened ESP.";
      recovery = {
        inherit diskoMountCmd enterCmd verifyMountCmd preflightSteps;
        encryption      = "zfs-native";
        partLabel       = "disk-main-zfs";
        mapperName      = null;
        espPartLabel    = "disk-main-esp";
        espMountOptions = espMountOpts;
        lvm             = null;
        zpool           = { poolName = "rpool"; };
        liveUsbPackages = [ "zfs" ];
        unlockSteps = [
          "sudo zpool import -f -R /mnt -N -d /dev/disk/by-partlabel rpool"
          "sudo zfs load-key rpool"
        ];
        preMountSteps = [
          "sudo mkdir -p /mnt/home /mnt/nix /mnt/var/log /mnt/boot"
        ];
        bootEscapeHatch = "Set a unique 8-hex zfsHostId distinct from the NixOS Minimal ISO (8425e349) and always run `sudo umount -R /mnt && sudo zpool export rpool` before rebooting from a LiveUSB (boot.zfs.forceImportRoot = false); if boot #1 drops to initrd on hostId mismatch, press 'e' in GRUB and append `zfs_force=1`.";
        mounts = [
          { device = "rpool/root";                        fsType = "zfs";  target = "/mnt";         options = [ "zfsutil" ]; }
          { device = "rpool/home";                        fsType = "zfs";  target = "/mnt/home";    options = [ "zfsutil" ]; }
          { device = "rpool/nix";                         fsType = "zfs";  target = "/mnt/nix";     options = [ "zfsutil" ]; }
          { device = "rpool/var/log";                     fsType = "zfs";  target = "/mnt/var/log"; options = [ "zfsutil" ]; }
          { device = "/dev/disk/by-partlabel/disk-main-esp"; fsType = "vfat"; target = "/mnt/boot"; options = espMountOpts; }
        ];
        teardownSteps = [
          "sync"
          "sudo umount -R /mnt"
          "sudo zpool export rpool"
        ];
      };
    };
  };

  sharedRustCrateFiles = [
    "pkgs/ipc-helpers.nix"
    "rust/Cargo.toml"
    "rust/Cargo.lock"
    "rust/crates/kikko-sys/Cargo.toml"
    "rust/crates/kikko-sys/src/lib.rs"
    "rust/crates/kikko-sys/src/ops.rs"
    "rust/crates/kikko-secbuf/Cargo.toml"
    "rust/crates/kikko-secbuf/src/lib.rs"
    "rust/crates/kikko-json/Cargo.toml"
    "rust/crates/kikko-json/src/lib.rs"
    "rust/crates/kikko-wl-proto/Cargo.toml"
    "rust/crates/kikko-wl-proto/src/lib.rs"
    "rust/crates/kikko-wl-proto/src/generated.rs"
    "scripts/gen-wl-proto.janet"
  ];

  hostGuiRustFiles = sharedRustCrateFiles ++ [
    "rust/bins/kikko-wayland-relay/Cargo.toml"
    "rust/bins/kikko-wayland-relay/src/main.rs"
    "rust/bins/kikko-vsock-gate/Cargo.toml"
    "rust/bins/kikko-vsock-gate/src/main.rs"
    "rust/bins/kikko-fido2-broker/Cargo.toml"
    "rust/bins/kikko-fido2-broker/src/main.rs"
  ];

  appGuestRustFiles = hostGuiRustFiles ++ [
    "rust/bins/kikko-guest-ipc/Cargo.toml"
    "rust/bins/kikko-guest-ipc/src/main.rs"
    "rust/bins/kikko-fido2-guest/Cargo.toml"
    "rust/bins/kikko-fido2-guest/src/main.rs"
  ];

  mkRustTool = packageAttr: extraSources: role: {
    realm             = "isolation";
    inherit packageAttr role cargoLockSha256;
    version           = rustToolsVer;
    allowedReferences = [];
    sourceFiles       = hashRelFiles (sharedRustCrateFiles ++ extraSources);
  };

  isolationRustTools = {
    kikko-fido2-broker  = mkRustTool "kikko-fido2-broker"  [ "rust/bins/kikko-fido2-broker/Cargo.toml"  "rust/bins/kikko-fido2-broker/src/main.rs" ]  "Host CTAPHID/CBOR FIDO2 hardware-key broker (per-VM AF_UNIX SO_PEERCRED + 0x0B/WINK ceremony gate + rpId/perms display + 5s cooldown; AF_VSOCK legacy fallback)";
    kikko-fido2-guest   = mkRustTool "kikko-fido2-guest"   [ "rust/bins/kikko-fido2-guest/Cargo.toml"   "rust/bins/kikko-fido2-guest/src/main.rs" ]   "Guest uhid virtual FIDO2/CTAPHID client over AF_VSOCK";
    kikko-wayland-relay = mkRustTool "kikko-wayland-relay" [ "rust/bins/kikko-wayland-relay/Cargo.toml" "rust/bins/kikko-wayland-relay/src/main.rs" ] "Host Wayland strict --allowlist / --no-fullscreen / wp_security_context_v1 / --no-clipboard / --no-gpu / --peer-uid / 28-FD cap / xdg_toplevel anti-spoofing relay";
    kikko-vsock-gate    = mkRustTool "kikko-vsock-gate"    [ "rust/bins/kikko-vsock-gate/Cargo.toml"    "rust/bins/kikko-vsock-gate/src/main.rs" ]    "Host SO_PEERCRED --listen-unix / --ch-connect / --upstream-uid symlink-safe gate, bounded client & linear --scrub-clip / --validate-url filters";
    kikko-guest-ipc     = mkRustTool "kikko-guest-ipc"     [ "rust/bins/kikko-guest-ipc/Cargo.toml"     "rust/bins/kikko-guest-ipc/src/main.rs" ] "Guest IPC helper (URL opener, PUSH_LEN/LAUNCH_LEN clipboard/launch daemon, and audio proxy)";
    kikko-serial-hub    = mkRustTool "kikko-serial-hub"    [ "rust/bins/kikko-serial-hub/Cargo.toml"    "rust/bins/kikko-serial-hub/src/main.rs" ]    "Multi-client Unix-socket serial console hub for VM ttyS0";
    kikko-mcast-join    = mkRustTool "kikko-mcast-join"    [ "rust/bins/kikko-mcast-join/Cargo.toml"    "rust/bins/kikko-mcast-join/src/main.rs" ]    "Minimal multicast group join helper for isolated LAN discovery";
  };

  containedApps = {
    antigravity = {
      realm               = "isolation";
      category            = "ide";
      trustBadge          = "UNFREE (Guest-only allowlist)";
      clipboardNote       = "Host clipboard stripped (--no-clipboard); Guest waypipe --local-clipboard enables intra-VM Ctrl+C/Ctrl+V and explicit Host<->Guest kikko-gui-clip push/pull.";
      borderColor         = "rgba(cc241dee) rgba(6b1b17aa)";
      uid                 = 10200;
      cid                 = 200;
      allowUnfree         = true;
      allowUnfreePackages = [ "antigravity" ];
      offline             = false;
      ephemeral           = false;
      clipboardMode       = "explicit";
      audio               = false;
      fido2               = false;
      urlBroker           = true;
      memoryMiB           = 6144;
      vcpus               = 4;
      diskSizeGiB         = 32;
      sharedDirDefault    = "/home/<user>/Projects";
      sharedDirReadOnly   = true;
      command             = "antigravity --enable-wayland-ime";
      packages            = [ "antigravity" ];
      desktopName         = "Antigravity (App VM)";
      description         = "Isolated Google Antigravity agentic IDE over per-VM vhost-user vsock + isolated waypipe UID (read-only Host reference share; export changes strictly via vm-patch-airlock; per-Guest allowUnfreePackages allowlist while Host remains 100% free).";
    };
    firefox = {
      realm               = "isolation";
      category            = "browser";
      trustBadge          = "FREE";
      clipboardNote       = "Host clipboard stripped (--no-clipboard); Guest waypipe --local-clipboard enables intra-VM Ctrl+C/Ctrl+V and explicit Host<->Guest kikko-gui-clip push/pull.";
      borderColor         = "rgba(d79921ee) rgba(7c5c19aa)";
      uid                 = 10201;
      cid                 = 201;
      allowUnfree         = false;
      allowUnfreePackages = [];
      offline             = false;
      ephemeral           = false;
      clipboardMode       = "explicit";
      audio               = true;
      fido2               = true;
      urlBroker           = false;
      memoryMiB           = 4096;
      vcpus               = 2;
      diskSizeGiB         = 16;
      sharedDirDefault    = null;
      sharedDirReadOnly   = true;
      command             = "firefox";
      packages            = [ "firefox" ];
      desktopName         = "Firefox (App VM)";
      description         = "Isolated Firefox Wayland browser with user-session PipeWire audio and CTAPHID FIDO2 hardware keys over per-VM vhost-user vsock.";
    };
    libreoffice = {
      realm               = "isolation";
      category            = "office";
      trustBadge          = "FREE • OFFLINE";
      clipboardNote       = "Host clipboard stripped (--no-clipboard); Guest waypipe --local-clipboard enables intra-VM copy/paste and explicit kikko-gui-clip transfer.";
      borderColor         = "rgba(458588ee) rgba(274d50aa)";
      uid                 = 10202;
      cid                 = 202;
      allowUnfree         = false;
      allowUnfreePackages = [];
      offline             = true;
      ephemeral           = false;
      clipboardMode       = "explicit";
      audio               = false;
      fido2               = false;
      urlBroker           = false;
      memoryMiB           = 2048;
      vcpus               = 2;
      diskSizeGiB         = 8;
      sharedDirDefault    = "/home/<user>/Documents";
      sharedDirReadOnly   = true;
      command             = "libreoffice";
      packages            = [ "libreoffice-fresh" ];
      desktopName         = "LibreOffice (Offline App VM)";
      description         = "Air-gapped offline LibreOffice suite (zero NIC, IPAddressDeny=any, read-only virtiofs Documents reference share).";
    };
    dev-sandbox = {
      realm               = "isolation";
      category            = "dev";
      trustBadge          = "FREE";
      clipboardNote       = "Host clipboard stripped (--no-clipboard); Guest waypipe --local-clipboard enables intra-VM copy/paste and explicit kikko-gui-clip transfer.";
      borderColor         = "rgba(689d6aee) rgba(427b58aa)";
      uid                 = 10203;
      cid                 = 203;
      allowUnfree         = false;
      allowUnfreePackages = [];
      offline             = false;
      ephemeral           = false;
      clipboardMode       = "explicit";
      audio               = false;
      fido2               = false;
      urlBroker           = true;
      memoryMiB           = 4096;
      vcpus               = 4;
      diskSizeGiB         = 24;
      sharedDirDefault    = "/home/<user>/workspaces/dev";
      sharedDirReadOnly   = true;
      command             = "foot";
      packages            = [ "foot" "git" "neovim" "ripgrep" "fd" "tmux" ];
      desktopName         = "Dev Sandbox (App VM)";
      description         = "Isolated terminal/editor development Guest forwarding Wayland foot over per-VM vhost-user vsock (read-only reference share; export changes via vm-patch-airlock).";
    };
  };

  allBricksMap = foundationBricks // isolationBricks;

  # Derive `bricks` and `userOptions` automatically from brick metadata so they never drift.
  mkAppliance = spec:
    let
      bricks = (spec.foundationBricks or []) ++ (spec.isolationBricks or []);
      derivedUserOpts = builtins.filter (x: x != null) (map (b: allBricksMap.${b}.userOption or null) bricks);
    in
    spec // {
      inherit bricks;
      userOptions = spec.userOptions or derivedUserOpts;
    };
in
{
  schemaVersion = 2;

  bootstrapContract = {
    architecture                = "option-b-plan-inspect-execute";
    zeroCostAbstraction         = true;
    installedBootstrapperOnHost = false;
    referencePlanner            = "scripts/kikko-plan.janet";
    referenceCli                = "scripts/kikko-brick.janet";
    emitModes                   = [ "vendored" "flake-linked" ];
    defaultEmitMode             = "vendored";
    diskoInvocationPolicy       = "locked-flake-input-only";
    unfreePolicy                = "guest-scoped-allowlist-only";
    bodySha256Scope             = "upstream-logic-drift-detection-only";
    integrityPolicy             = "out-of-band-mtree-checkpoint-and-detached-ssh-sig";
    signatureNamespace          = "kikko-provenance-v1";
    configHeader = {
      startMarker                = "# --- config.h ---";
      endMarker                  = "# --- /config.h ---";
      bindingStyle               = "single-line-nix-literal";
      maxBlocksPerFile           = 1;
      canonicalRedactionSentinel = configSentinel;
    };
    # Complete 17-brick hardened baseline enforced on vendored & flake-linked trees by
    # `kikko-brick.janet emit/verify/seal`. Weakening any knob below (or omitting a required
    # appliance brick) fails closed unless acknowledged via `--ack-downgrade`.
    securityPolicy = {
      polkit-ban = {
        enable = true;
      };
      mounts-softpanorama = {
        enable               = true;
        allowInputGroupUsers = [];
        allowProcGroupUsers  = [];
      };
      pam-hardening = {
        enable          = true;
        denyRootConsole = true;
        wheelOnlySu     = true;
        faillockEnable  = true;
        faillockDeny    = 5;
        umask           = "0027";
        u2fAuthFile     = "/etc/u2f_keys";
      };
      wifi-iwd-impala = {
        enable       = true;
        randomizeMac = true;
      };
      net-dnscrypt-nftables = {
        enable            = true;
        disableIpv6       = true;
        blockDirectDns    = true;
        allowedTcpPorts   = [];
        allowedUdpPorts   = [];
        extraInputRules   = "";
        extraForwardRules = "";
        extraOutputRules  = "";
      };
      ssh-sftp-airlock = {
        enable             = true;
        autoStart          = false;
        passwordAuth       = false;
        enableSftpDropbox  = false;
        sftpAuthorizedKeys = [];
      };
      kernel-hardened = {
        enable                 = true;
        tier                   = "strict";
        enableHardenedPatchset = true;
        enableIntelMei         = false;
      };
      desktop-hyprland-seatd = {
        enable         = true;
        enableXwayland = false;
        enableRtkit    = false;
      };
      etc-overlay-audit = {
        enable  = true;
        mutable = false;
      };
      boot-secure-limine = {
        enable                  = true;
        secureBoot              = true;
        panicOnChecksumMismatch = true;
        enableEditor            = false;
      };
      ephemeral-root = {
        enable           = true;
        persistMachineId = true;
      };
      vm-isolated-host = {
        enable           = true;
        vsockBackend     = "vhost-user";
        blockVmLanEgress = true;
      };
      vm-gui-wayland = {
        enable                   = true;
        isolateWaypipeUid        = true;
        isolateFido2Uid          = true;
        defaultClipboardMode     = "explicit";
        defaultFido2ConfirmTouch = true;
      };
      vm-patch-airlock = {
        enable        = true;
        allowExecMode = false;
      };
      vm-app-guests = {
        enable               = true;
        vsockBackend         = "vhost-user";
        disableIpv6          = true;
        defaultClipboardMode = "explicit";
      };
      vm-gpu-passthrough = {
        enable                = true;
        defaultOffline        = true;
        enableRescueBootEntry = true;
        allowLookingGlass     = false;
        allowUnsafeReset      = false;
      };
      vm-sys-gui = {
        enable                = true;
        enableRescueBootEntry = true;
        allowUnsafeReset      = false;
      };
    };
    substituterPolicy = {
      requireSignedPaths       = true;
      defaultSubstituters      = [ "https://cache.nixos.org" ];
      customKernelCacheWarning = "Default signingMode = \"ephemeral\" generates a build-sandbox signing key (non-reproducible across independent builders); set kernelHardened.signingMode = \"reproducible-deferred\" (zero-PKI post-udev Lockdown) or \"reproducible-external\" (public trustedCertFile + offline module signing) for bit-reproducible custom kernels.";
    };
    inherit pinnedInputs bareTemplateFiles;
    emittedFiles = [
      "flake.nix"
      "flake.lock"
      "disko.nix"
      "configuration.nix"
      "hardware-configuration.nix"
      "RECOVERY.md"
      "PROVENANCE.json"
      "SHA256SUMS"
      "baseline.tar"
    ];
    requiredRecoveryFields = [
      "pinnedInputs"
      "flakeLockSha256"
      "toplevelStorePath"
      "bootAssetSha256"
      "recoveryMdSha256"
      "acceptedDowngrades"
      "vendoredBrickDigests"
      "unlockSteps"
      "mounts"
      "diskoMountCmd"
      "teardownSteps"
      "luksOrZpoolMetadata"
      "guestUnfreeAllowlists"
    ];
    commands = {
      emit    = "Dry-run: spelunk brickCatalog, enforce securityPolicy baseline, and emit plain self-owned NixOS files + PROVENANCE.json + RECOVERY.md without touching disks.";
      install = "Full LiveUSB bootstrap: emit config, lock flake.lock, run locked .#disko destroy/format/mount, generate hardware-configuration.nix, copy to /mnt/etc/nixos, run nixos-install, seal + sign PROVENANCE.json.sig, exit.";
      recover = "LiveUSB rescue: verify detached PROVENANCE.json.sig against out-of-band allowed_signers (namespace kikko-provenance-v1), verify localSha256/flakeLockSha256/recoveryMdSha256/bootAssetSha256, unlock LUKS2/LVM/ZFS, remount under /mnt, then nixos-enter.";
    };
  };

  foundation = {
    description  = "Bare-metal Host OS realm: encrypted Disko storage + LiveUSB recovery specs and Host hardening/network/desktop/kernel bricks (zero user apps, zero compilers, zero unfree software).";
    diskoModules = foundationDiskoModules;
    bricks       = foundationBricks;
  };

  isolation = {
    description   = "VM containment realm: KVM/virtiofsd/passt/Wayland-over-VSOCK containment bricks, static-PIE Rust boundary daemons, and open catalog of VM-isolated ancillary applications.";
    bricks        = isolationBricks;
    rustTools     = isolationRustTools;
    containedApps = containedApps;
  };

  # Flat convenience indexes (union of `foundation` + `isolation`) for simple tooling lookup
  bricks       = foundationBricks // isolationBricks;
  diskoModules = foundationDiskoModules;
  rustTools    = isolationRustTools;

  crossBrickRules = [
    {
      whenAll = [ "vm-isolated-host" "kernel-hardened" ];
      set     = { "kikko.bricks.kernelHardened.allowUnprivilegedUserns" = true; };
      reason  = "Namespace-sandboxed virtiofsd and rootless passt require unprivileged user namespaces on the Host.";
    }
    {
      whenAll = [ "vm-app-guests" "kernel-hardened" ];
      set     = { "kikko.bricks.kernelHardened.allowUnprivilegedUserns" = true; };
      reason  = "App VM virtiofsd and passt bridges require unprivileged user namespaces on the Host.";
    }
    {
      whenAll = [ "vm-gpu-passthrough" "kernel-hardened" ];
      set     = { "kikko.bricks.kernelHardened.enableVfio" = true; };
      reason  = "VFIO PCIe GPU passthrough requires VFIO, VFIO_PCI, and IOMMUFD enabled in the hardened Host kernel (VFIO_NOIOMMU remains disabled).";
    }
    {
      whenAll = [ "vm-sys-gui" "kernel-hardened" ];
      set     = { "kikko.bricks.kernelHardened.enableVfio" = true; };
      reason  = "Architecture B sys-gui GPU passthrough requires VFIO, VFIO_PCI, and IOMMUFD enabled in the hardened Dom0 kernel (VFIO_NOIOMMU remains disabled).";
    }
    {
      whenBrick  = "kernel-hardened";
      alignDisko = {
        filesystemOption = "kikko.bricks.kernelHardened.filesystem";
        enableLvmOption  = "kikko.bricks.kernelHardened.enableLvm";
      };
      reason = "Keep the whittled kernel's built-in root filesystem and LVM2/dm-thin drivers aligned with the selected Disko layout.";
    }
    {
      whenBrick  = "ephemeral-root";
      alignDisko = {
        filesystemOption = "kikko.bricks.ephemeralRoot.layout";
      };
      reason = "Keep ephemeral-root backing mount layout synchronized with the chosen Disko layout (btrfs/ext4/xfs/zfs).";
    }
  ];

  appliances = {
    bare = mkAppliance {
      description          = "Minimal encrypted NixOS starter (stock Linux 6.18 LTS, TTY-only, zero bricks).";
      defaultDisko         = "btrfs-luks2";
      foundationBricks     = [];
      isolationBricks      = [];
      optionalBricks       = [ "polkit-ban" "mounts-softpanorama" "pam-hardening" "ssh-sftp-airlock" ];
      defaultContainedApps = [];
      userOptions          = [];
      whenBrickEnabled     = {};
    };

    server-airlock = mkAppliance {
      description  = "Headless hardened encrypted server / jump host (Polkit-free, hidepid=2, PAM, encrypted DNS + nftables, closed SSH/SFTP airlock).";
      defaultDisko = "ext4-luks2";
      foundationBricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "ssh-sftp-airlock"
      ];
      isolationBricks      = [];
      optionalBricks       = [ "kernel-hardened" "vm-isolated-host" ];
      defaultContainedApps = [];
      whenBrickEnabled = {
        kernel-hardened = {
          "kikko.bricks.kernelHardened.enableWifi" = false;
        };
      };
    };

    laptop-minimal = mkAppliance {
      description  = "Polkit-free encrypted Wayland daily driver (iwd + impala, seatd + Hyprland + PipeWire, encrypted DNS + nftables, no VMs).";
      defaultDisko = "btrfs-luks2";
      foundationBricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
        "desktop-hyprland-seatd"
      ];
      isolationBricks      = [];
      optionalBricks       = [ "ssh-sftp-airlock" "kernel-hardened" ];
      defaultContainedApps = [];
      whenBrickEnabled = {};
    };

    hypervisor-minimal = mkAppliance {
      description  = "Hardened Wayland laptop + privilege-separated QEMU/KVM sandboxes (virtiofsd + static UIDs + per-VM vhost-user vsock + RFC1918 egress cage).";
      defaultDisko = "btrfs-luks2";
      foundationBricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
        "desktop-hyprland-seatd"
      ];
      isolationBricks      = [ "vm-isolated-host" ];
      optionalBricks       = [ "ssh-sftp-airlock" "kernel-hardened" "vm-gui-wayland" "vm-app-guests" ];
      defaultContainedApps = [];
      whenBrickEnabled = {};
    };

    app-hypervisor = mkAppliance {
      description  = "Complete hardened Wayland Host + declarative GUI App VMs (Antigravity, Firefox, LibreOffice, Dev Sandbox) over per-VM vhost-user vsock + isolated waypipe UIDs with per-Guest allowUnfreePackages allowlists.";
      defaultDisko = "btrfs-luks2";
      foundationBricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
        "desktop-hyprland-seatd"
      ];
      isolationBricks = [
        "vm-isolated-host"
        "vm-gui-wayland"
        "vm-patch-airlock"
        "vm-app-guests"
      ];
      optionalBricks       = [ "ssh-sftp-airlock" "kernel-hardened" ];
      defaultContainedApps = [ "antigravity" "firefox" ];
      whenBrickEnabled = {};
    };

    studio-workstation = mkAppliance {
      description  = "Architecture A dual-GPU creative/AI workstation: hardened iGPU Wayland Host + VFIO dGPU Studio/AI VMs (BDF-only driver_override, exclusive lease groups, 3-volume virtio-blk airlock + kikko-vm-deliver, specialisation.rescue-no-vfio).";
      defaultDisko = "btrfs-luks2";
      foundationBricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
        "desktop-hyprland-seatd"
      ];
      isolationBricks = [
        "vm-isolated-host"
        "vm-gpu-passthrough"
      ];
      optionalBricks       = [ "ephemeral-root" "ssh-sftp-airlock" "kernel-hardened" "vm-gui-wayland" "vm-patch-airlock" "vm-app-guests" ];
      defaultContainedApps = [];
      whenBrickEnabled = {};
    };

    headless-sys-gui = mkAppliance {
      description  = "Architecture B Qubes-class Headless Dom0 + Ephemeral Offline sys-gui GPU-Passthrough Compositor VM (zero DRM/Mesa/Wayland/Hyprland on Dom0, two-stage simpledrm->vfio-pci handoff, 45s watchdog, zero-parser star-bridge, specialisation.host-tty-rescue).";
      defaultDisko = "btrfs-luks2";
      foundationBricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
      ];
      isolationBricks = [
        "vm-isolated-host"
        "vm-sys-gui"
      ];
      optionalBricks       = [ "ephemeral-root" "ssh-sftp-airlock" "kernel-hardened" "vm-gpu-passthrough" "vm-patch-airlock" ];
      defaultContainedApps = [];
      whenBrickEnabled = {};
    };
  };
}
