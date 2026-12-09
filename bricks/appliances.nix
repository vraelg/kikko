# bricks/appliances.nix
/**
  Pure-data, two-realm catalog exported as `flake.lib.brickCatalog` (`schemaVersion = 2`)
  for external CLI bootstrappers (such as the planned KikkoScript `kk` installer)
  and human auditors.

  Accentuates the architectural boundary between:
  1. **`foundation`**: bare-metal Host OS plumbing — Disko storage layouts with
     exact LiveUSB recovery specs (`disko --mode mount` + offline `cryptsetup`/
     `lvm`/`zpool` + `mount` sequences) and 8 Host hardening/network/desktop/kernel
     bricks (zero user applications, zero compilers, zero unfree software).
  2. **`isolation`**: VM containment machinery (3 VM/Wayland/App-VM bricks + 7
     zero-crate static-PIE `musl` Rust boundary daemons) and an open catalog of
     VM-isolated ancillary applications (`containedApps`) quarantined strictly
     inside KVM Guests.

  Zero-cost abstraction contract: appliances and catalog entries are **never**
  opaque NixOS wrapper modules. The bootstrapper spelunks this JSON at install
  time, materializes plain self-owned NixOS files (`flake.nix`, `disko.nix`,
  `configuration.nix`, `RECOVERY.md`, plus optional vendored `./bricks/`) into
  `/mnt/etc/nixos/`, and disappears from the target Host.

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
  foundationBricks = {
    polkit-ban = {
      realm                = "foundation";
      file                 = "bricks/polkit-ban.nix";
      optionRoot           = "kikko.bricks.polkitBan";
      layer                = "hardening";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Disable security.polkit and ban -polkit- from the Host runtime closure.";
    };
    mounts-softpanorama = {
      realm                = "foundation";
      file                 = "bricks/mounts-softpanorama.nix";
      optionRoot           = "kikko.bricks.mountsSoftpanorama";
      layer                = "hardening";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.mountsSoftpanorama.banInputGroupUsers";
      implies              = [];
      conflicts            = [];
      description          = "Harden /proc (hidepid=2), /dev/shm and /tmp (noexec,nosuid,nodev), and assert input/proc group bans.";
    };
    pam-hardening = {
      realm                = "foundation";
      file                 = "bricks/pam-hardening.nix";
      optionRoot           = "kikko.bricks.pamHardening";
      layer                = "hardening";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Configure pam_faillock, pam_faildelay, pam_securetty, wheel-only su, umask 0027, and yescrypt.";
    };
    wifi-iwd-impala = {
      realm                = "foundation";
      file                 = "bricks/wifi-iwd-impala.nix";
      optionRoot           = "kikko.bricks.wifiIwdImpala";
      layer                = "network";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.wifiIwdImpala.users";
      implies              = [];
      conflicts            = [];
      description          = "Polkit-free iwd + impala TUI Wi-Fi with least-privilege kikko-wifi D-Bus policy and MAC randomization.";
    };
    net-dnscrypt-nftables = {
      realm                = "foundation";
      file                 = "bricks/net-dnscrypt-nftables.nix";
      optionRoot           = "kikko.bricks.netDnscryptNftables";
      layer                = "network";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Local encrypted DNS (dnscrypt-proxy), NTS chrony, and composable table inet kikko_filter default-deny firewall.";
    };
    ssh-sftp-airlock = {
      realm                = "foundation";
      file                 = "bricks/ssh-sftp-airlock.nix";
      optionRoot           = "kikko.bricks.sshSftpAirlock";
      layer                = "network";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.sshSftpAirlock.allowedUsers";
      implies              = [];
      conflicts            = [];
      description          = "Closed-by-default hardened sshd (>=4096-bit moduli, modern KEX/AEAD) + opt-in chrooted SFTP dropbox.";
    };
    kernel-hardened = {
      realm                = "foundation";
      file                 = "bricks/kernel-hardened.nix";
      optionRoot           = "kikko.bricks.kernelHardened";
      layer                = "kernel";
      standaloneCopy       = false;
      requiresBuildOrCache = true;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Pinned upstream anthraxx/linux-hardened (v6.18.63-hardened1) + KSPP/PlagueOS Kconfig whittling + Lockdown LSM.";
    };
    desktop-hyprland-seatd = {
      realm                = "foundation";
      file                 = "bricks/desktop-hyprland-seatd.nix";
      optionRoot           = "kikko.bricks.desktopHyprlandSeatd";
      layer                = "desktop";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.desktopHyprlandSeatd.users";
      implies              = [];
      conflicts            = [];
      description          = "Polkit-free seatd + Hyprland (no display manager, no UWSM) + PipeWire (rtkit off) + lean Wayland toolkit.";
    };
  };

  isolationBricks = {
    vm-isolated-host = {
      realm                = "isolation";
      file                 = "bricks/vm-isolated-host.nix";
      optionRoot           = "kikko.bricks.vmIsolatedHost";
      layer                = "vm";
      standaloneCopy       = true;
      requiresBuildOrCache = false;
      userOption           = null;
      implies              = [];
      conflicts            = [];
      description          = "Privilege-separated Host KVM/QEMU units, static UIDs, sandboxed virtiofsd, rootless passt, and RFC1918 egress cage.";
    };
    vm-gui-wayland = {
      realm                = "isolation";
      file                 = "bricks/vm-gui-wayland.nix";
      optionRoot           = "kikko.bricks.vmGuiWayland";
      layer                = "vm";
      standaloneCopy       = false;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.vmGuiWayland.users";
      implies              = [];
      conflicts            = [];
      description          = "Host AF_VSOCK Wayland bridge (waypipe + kikko-wayland-relay --no-clipboard + kikko-vsock-gate + optional audio/FIDO2/URL gate).";
    };
    vm-app-guests = {
      realm                = "isolation";
      file                 = "bricks/vm-app-guests.nix";
      optionRoot           = "kikko.bricks.vmAppGuests";
      layer                = "vm";
      standaloneCopy       = false;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.vmAppGuests.users";
      implies              = [ "vm-isolated-host" "vm-gui-wayland" ];
      conflicts            = [];
      description          = "Declarative NixOS GUI App VMs (Antigravity, Firefox, LibreOffice, Dev Sandbox) with immutable SquashFS store, Wayland-over-VSOCK, and per-Guest scoped allowUnfree.";
    };
  };

  diskoMountCmd = "sudo nix --experimental-features 'nix-command flakes' run github:nix-community/disko -- --mode mount ./disko.nix";
  enterCmd      = "sudo nixos-enter --root /mnt";

  foundationDiskoModules = {
    btrfs-luks2 = {
      realm       = "foundation";
      file        = "bricks/disko/btrfs-luks2.nix";
      filesystem  = "btrfs";
      enableLvm   = false;
      description = "4K LUKS2 Argon2id + Btrfs (--csum xxhash, zstd:3) with @, @home, @nix, @var_log, @snapshots.";
      recovery = {
        inherit diskoMountCmd enterCmd;
        encryption      = "luks2";
        partLabel       = "disk-main-luks";
        mapperName      = "crypted-root";
        espPartLabel    = "disk-main-esp";
        espMountOptions = [ "umask=0077" ];
        lvm             = null;
        zpool           = null;
        liveUsbPackages = [ "cryptsetup" "btrfs-progs" ];
        unlockSteps = [
          "sudo cryptsetup open --allow-discards /dev/disk/by-partlabel/disk-main-luks crypted-root"
        ];
        mounts = [
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt";            options = [ "subvol=@"          "compress=zstd:3" "noatime" ]; }
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt/home";       options = [ "subvol=@home"      "compress=zstd:3" "noatime" "nodev" "nosuid" ]; }
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt/nix";        options = [ "subvol=@nix"       "compress=zstd:3" "noatime" "nodev" "nosuid" ]; }
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt/var/log";    options = [ "subvol=@var_log"   "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ]; }
          { device = "/dev/mapper/crypted-root";          fsType = "btrfs"; target = "/mnt/.snapshots"; options = [ "subvol=@snapshots" "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ]; }
          { device = "/dev/disk/by-partlabel/disk-main-esp"; fsType = "vfat"; target = "/mnt/boot";     options = [ "umask=0077" ]; }
        ];
        teardownSteps = [
          "sudo umount -R /mnt"
          "sudo cryptsetup close crypted-root"
        ];
      };
    };

    ext4-luks2 = {
      realm       = "foundation";
      file        = "bricks/disko/ext4-luks2.nix";
      filesystem  = "ext4";
      enableLvm   = false;
      description = "Minimal 4K LUKS2 Argon2id + Ext4 root + 0077 GPT ESP.";
      recovery = {
        inherit diskoMountCmd enterCmd;
        encryption      = "luks2";
        partLabel       = "disk-main-luks";
        mapperName      = "crypted-root";
        espPartLabel    = "disk-main-esp";
        espMountOptions = [ "umask=0077" ];
        lvm             = null;
        zpool           = null;
        liveUsbPackages = [ "cryptsetup" "e2fsprogs" ];
        unlockSteps = [
          "sudo cryptsetup open --allow-discards /dev/disk/by-partlabel/disk-main-luks crypted-root"
        ];
        mounts = [
          { device = "/dev/mapper/crypted-root";          fsType = "ext4"; target = "/mnt";      options = [ "noatime" ]; }
          { device = "/dev/disk/by-partlabel/disk-main-esp"; fsType = "vfat"; target = "/mnt/boot"; options = [ "umask=0077" ]; }
        ];
        teardownSteps = [
          "sudo umount -R /mnt"
          "sudo cryptsetup close crypted-root"
        ];
      };
    };

    xfs-thin-lvm = {
      realm       = "foundation";
      file        = "bricks/disko/xfs-thin-lvm.nix";
      filesystem  = "xfs";
      enableLvm   = true;
      description = "4K LUKS2 Argon2id + LVM2 thin-pool + dmeventd + XFS root/home/nix/var_log LVs.";
      recovery = {
        inherit diskoMountCmd enterCmd;
        encryption      = "luks2";
        partLabel       = "disk-main-luks";
        mapperName      = "crypted-root";
        espPartLabel    = "disk-main-esp";
        espMountOptions = [ "umask=0077" ];
        lvm             = { vgName = "vg0"; thinPoolName = "thinpool"; };
        zpool           = null;
        liveUsbPackages = [ "cryptsetup" "lvm2" "xfsprogs" ];
        unlockSteps = [
          "sudo cryptsetup open --allow-discards /dev/disk/by-partlabel/disk-main-luks crypted-root"
          "sudo vgchange -ay vg0"
        ];
        mounts = [
          { device = "/dev/vg0/root";                     fsType = "xfs";  target = "/mnt";         options = [ "noatime" ]; }
          { device = "/dev/vg0/home";                     fsType = "xfs";  target = "/mnt/home";    options = [ "noatime" "nodev" "nosuid" ]; }
          { device = "/dev/vg0/nix";                      fsType = "xfs";  target = "/mnt/nix";     options = [ "noatime" "nodev" "nosuid" ]; }
          { device = "/dev/vg0/var_log";                  fsType = "xfs";  target = "/mnt/var/log"; options = [ "noatime" "nodev" "nosuid" "noexec" ]; }
          { device = "/dev/disk/by-partlabel/disk-main-esp"; fsType = "vfat"; target = "/mnt/boot"; options = [ "umask=0077" ]; }
        ];
        teardownSteps = [
          "sudo umount -R /mnt"
          "sudo vgchange -an vg0"
          "sudo cryptsetup close crypted-root"
        ];
      };
    };

    zfs-native = {
      realm       = "foundation";
      file        = "bricks/disko/zfs-native.nix";
      filesystem  = "zfs";
      enableLvm   = false;
      description = "Native OpenZFS aes-256-gcm (ashift=12, zstd, forceImportRoot=false) with root/home/nix/var/log datasets.";
      recovery = {
        inherit diskoMountCmd enterCmd;
        encryption      = "zfs-native";
        partLabel       = "disk-main-zfs";
        mapperName      = null;
        espPartLabel    = "disk-main-esp";
        espMountOptions = [ "umask=0077" ];
        lvm             = null;
        zpool           = { poolName = "rpool"; };
        liveUsbPackages = [ "zfs" ];
        unlockSteps = [
          "sudo zpool import -f -R /mnt -N rpool"
          "sudo zfs load-key rpool"
        ];
        mounts = [
          { device = "rpool/root";                        fsType = "zfs";  target = "/mnt";         options = [ "zfsutil" ]; }
          { device = "rpool/home";                        fsType = "zfs";  target = "/mnt/home";    options = [ "zfsutil" ]; }
          { device = "rpool/nix";                         fsType = "zfs";  target = "/mnt/nix";     options = [ "zfsutil" ]; }
          { device = "rpool/var/log";                     fsType = "zfs";  target = "/mnt/var/log"; options = [ "zfsutil" ]; }
          { device = "/dev/disk/by-partlabel/disk-main-esp"; fsType = "vfat"; target = "/mnt/boot"; options = [ "umask=0077" ]; }
        ];
        teardownSteps = [
          "sudo umount /mnt/boot"
          "sudo zfs unmount -a"
          "sudo zpool export rpool"
        ];
      };
    };
  };

  isolationRustTools = {
    kikko-fido2-broker  = { realm = "isolation"; role = "Host CTAPHID/CBOR FIDO2 hardware-key broker over AF_VSOCK"; allowedReferences = []; };
    kikko-fido2-guest   = { realm = "isolation"; role = "Guest uhid virtual FIDO2/CTAPHID client over AF_VSOCK"; allowedReferences = []; };
    kikko-wayland-relay = { realm = "isolation"; role = "Host Wayland wp_security_context_v1 / --no-clipboard relay"; allowedReferences = []; };
    kikko-vsock-gate    = { realm = "isolation"; role = "Host CID-pinned AF_VSOCK socket/exec gate"; allowedReferences = []; };
    kikko-guest-ipc     = { realm = "isolation"; role = "Guest AF_VSOCK IPC helper (URL opener, clipboard, audio proxy, app launch)"; allowedReferences = []; };
    kikko-serial-hub    = { realm = "isolation"; role = "Multi-client Unix-socket serial console hub for VM ttyS0"; allowedReferences = []; };
    kikko-mcast-join    = { realm = "isolation"; role = "Minimal multicast group join helper for isolated LAN discovery"; allowedReferences = []; };
  };

  containedApps = {
    antigravity = {
      realm            = "isolation";
      category         = "ide";
      trustBadge       = "UNFREE (Guest-only)";
      clipboardNote    = "Explicit via kikko-gui-clip (strips Wayland wl_data_device_manager; switch to shared for live copy/drag-and-drop).";
      uid              = 10200;
      cid              = 200;
      allowUnfree      = true;
      offline          = false;
      ephemeral        = false;
      clipboardMode    = "explicit";
      audio            = false;
      fido2            = false;
      urlBroker        = true;
      memoryMiB        = 6144;
      vcpus            = 4;
      diskSizeGiB      = 32;
      sharedDirDefault = "~/Projects";
      command          = "antigravity --enable-wayland-ime";
      packages         = [ "antigravity" ];
      desktopName      = "Antigravity (App VM)";
      description      = "Isolated Google Antigravity agentic IDE over AF_VSOCK waypipe (per-Guest scoped allowUnfree; Host remains 100% free).";
    };
    firefox = {
      realm            = "isolation";
      category         = "browser";
      trustBadge       = "FREE";
      clipboardNote    = "Explicit via kikko-gui-clip (strips Wayland wl_data_device_manager; switch to shared for live copy/tab-drag).";
      uid              = 10201;
      cid              = 201;
      allowUnfree      = false;
      offline          = false;
      ephemeral        = false;
      clipboardMode    = "explicit";
      audio            = true;
      fido2            = true;
      urlBroker        = false;
      memoryMiB        = 4096;
      vcpus            = 2;
      diskSizeGiB      = 16;
      sharedDirDefault = null;
      command          = "firefox";
      packages         = [ "firefox" ];
      desktopName      = "Firefox (App VM)";
      description      = "Isolated Firefox Wayland browser with mediated PipeWire audio and CTAPHID FIDO2 hardware keys.";
    };
    libreoffice = {
      realm            = "isolation";
      category         = "office";
      trustBadge       = "FREE • OFFLINE";
      clipboardNote    = "Explicit via kikko-gui-clip.";
      uid              = 10202;
      cid              = 202;
      allowUnfree      = false;
      offline          = true;
      ephemeral        = false;
      clipboardMode    = "explicit";
      audio            = false;
      fido2            = false;
      urlBroker        = false;
      memoryMiB        = 2048;
      vcpus            = 2;
      diskSizeGiB      = 8;
      sharedDirDefault = "~/Documents";
      command          = "libreoffice";
      packages         = [ "libreoffice-fresh" ];
      desktopName      = "LibreOffice (Offline App VM)";
      description      = "Air-gapped offline LibreOffice suite (zero NIC, IPAddressDeny=any, sandboxed virtiofs Documents share).";
    };
    dev-sandbox = {
      realm            = "isolation";
      category         = "dev";
      trustBadge       = "FREE";
      clipboardNote    = "Explicit via kikko-gui-clip / Guest kikko-clip copy.";
      uid              = 10203;
      cid              = 203;
      allowUnfree      = false;
      offline          = false;
      ephemeral        = false;
      clipboardMode    = "explicit";
      audio            = false;
      fido2            = false;
      urlBroker        = true;
      memoryMiB        = 4096;
      vcpus            = 4;
      diskSizeGiB      = 24;
      sharedDirDefault = "~/workspaces/dev";
      command          = "foot";
      packages         = [ "foot" "git" "neovim" "ripgrep" "fd" "tmux" ];
      desktopName      = "Dev Sandbox (App VM)";
      description      = "Isolated terminal/editor development Guest forwarding Wayland foot over AF_VSOCK with Deny-first URL gate.";
    };
  };
in
{
  schemaVersion = 2;

  bootstrapContract = {
    zeroCostAbstraction         = true;
    installedBootstrapperOnHost = false;
    emitModes                   = [ "vendored" "flake-linked" ];
    defaultEmitMode             = "vendored";
    emittedFiles = [
      "flake.nix"
      "disko.nix"
      "configuration.nix"
      "hardware-configuration.nix"
      "RECOVERY.md"
    ];
    commands = {
      emit    = "Dry-run: spelunk brickCatalog, prompt user, and emit plain self-owned NixOS files + RECOVERY.md without touching disks.";
      install = "Full LiveUSB bootstrap: emit config, run Disko destroy/format/mount, generate hardware-configuration.nix, run nixos-install, exit.";
      recover = "LiveUSB rescue: unlock LUKS2/LVM/ZFS and remount target under /mnt using disk/recovery metadata or disko --mode mount, then nixos-enter.";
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
      whenBrick  = "kernel-hardened";
      alignDisko = {
        filesystemOption = "kikko.bricks.kernelHardened.filesystem";
        enableLvmOption  = "kikko.bricks.kernelHardened.enableLvm";
      };
      reason = "Keep the whittled kernel's built-in root filesystem and LVM2/dm-thin drivers aligned with the selected Disko layout.";
    }
  ];

  appliances = {
    bare = {
      description          = "Minimal ~179-line encrypted NixOS starter (stock Linux 6.18 LTS, TTY-only, zero bricks).";
      defaultDisko         = "btrfs-luks2";
      foundationBricks     = [];
      isolationBricks      = [];
      bricks               = [];
      optionalBricks       = [ "polkit-ban" "mounts-softpanorama" "pam-hardening" "ssh-sftp-airlock" ];
      defaultContainedApps = [];
      userOptions          = [];
      whenBrickEnabled     = {};
    };

    server-airlock = {
      description  = "Headless hardened encrypted server / jump host (Polkit-free, hidepid=2, PAM, encrypted DNS + nftables, closed SSH/SFTP airlock).";
      defaultDisko = "ext4-luks2";
      foundationBricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "ssh-sftp-airlock"
      ];
      isolationBricks = [];
      bricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "ssh-sftp-airlock"
      ];
      optionalBricks       = [ "kernel-hardened" "vm-isolated-host" ];
      defaultContainedApps = [];
      userOptions = [
        "kikko.bricks.mountsSoftpanorama.banInputGroupUsers"
        "kikko.bricks.sshSftpAirlock.allowedUsers"
      ];
      whenBrickEnabled = {
        kernel-hardened = {
          "kikko.bricks.kernelHardened.enableWifi" = false;
        };
      };
    };

    laptop-minimal = {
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
      isolationBricks = [];
      bricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
        "desktop-hyprland-seatd"
      ];
      optionalBricks       = [ "ssh-sftp-airlock" "kernel-hardened" ];
      defaultContainedApps = [];
      userOptions = [
        "kikko.bricks.mountsSoftpanorama.banInputGroupUsers"
        "kikko.bricks.wifiIwdImpala.users"
        "kikko.bricks.desktopHyprlandSeatd.users"
      ];
      whenBrickEnabled = {};
    };

    hypervisor-minimal = {
      description  = "Hardened Wayland laptop + privilege-separated QEMU/KVM sandboxes (virtiofsd + static UIDs + RFC1918 egress cage).";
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
      ];
      bricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
        "desktop-hyprland-seatd"
        "vm-isolated-host"
      ];
      optionalBricks       = [ "ssh-sftp-airlock" "kernel-hardened" "vm-gui-wayland" "vm-app-guests" ];
      defaultContainedApps = [];
      userOptions = [
        "kikko.bricks.mountsSoftpanorama.banInputGroupUsers"
        "kikko.bricks.wifiIwdImpala.users"
        "kikko.bricks.desktopHyprlandSeatd.users"
      ];
      whenBrickEnabled = {
        kernel-hardened = {
          "kikko.bricks.kernelHardened.allowUnprivilegedUserns" = true;
        };
      };
    };

    app-hypervisor = {
      description  = "Complete hardened Wayland Host + declarative GUI App VMs (Antigravity, Firefox, LibreOffice, Dev Sandbox) over AF_VSOCK waypipe/relay with per-Guest scoped allowUnfree.";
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
        "vm-app-guests"
      ];
      bricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
        "desktop-hyprland-seatd"
        "vm-isolated-host"
        "vm-gui-wayland"
        "vm-app-guests"
      ];
      optionalBricks       = [ "ssh-sftp-airlock" "kernel-hardened" ];
      defaultContainedApps = [ "antigravity" "firefox" ];
      userOptions = [
        "kikko.bricks.mountsSoftpanorama.banInputGroupUsers"
        "kikko.bricks.wifiIwdImpala.users"
        "kikko.bricks.desktopHyprlandSeatd.users"
        "kikko.bricks.vmAppGuests.users"
      ];
      whenBrickEnabled = {
        kernel-hardened = {
          "kikko.bricks.kernelHardened.allowUnprivilegedUserns" = true;
        };
      };
    };
  };
}
