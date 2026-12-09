# bricks/appliances.nix
/**
  Pure-data catalog of Kikko's standalone bricks (`nixosModules.*`), Disko
  layouts (`diskoModules.*`), static-PIE Rust tools (`packages.<sys>.*`),
  cross-brick wiring rules, and transparent **appliance recipes** exported as
  `flake.lib.brickCatalog`.

  Appliances are **never opaque NixOS wrapper modules**: every appliance is a
  plain JSON-serializable data record that a CLI installer (or human) expands
  verbatim into explicit `imports = [ kikko.nixosModules.<brick> ... ];` lines
  inside a flat, human-auditable `flake.nix`.

  # Type

  ```nix
  AttrSet
  ```

  # Examples

  ```bash
  nix eval --json github:vraelg/kikko#lib.brickCatalog
  ```
*/
{
  schemaVersion = 1;

  bricks = {
    polkit-ban = {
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
    vm-isolated-host = {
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
      file                 = "bricks/vm-app-guests.nix";
      optionRoot           = "kikko.bricks.vmAppGuests";
      layer                = "vm";
      standaloneCopy       = false;
      requiresBuildOrCache = false;
      userOption           = "kikko.bricks.vmAppGuests.users";
      implies              = [ "vm-isolated-host" "vm-gui-wayland" ];
      conflicts            = [];
      description          = "Declarative NixOS GUI App VMs (Antigravity, Firefox) with immutable SquashFS store, Wayland-over-VSOCK, and per-Guest scoped allowUnfree.";
    };
  };

  diskoModules = {
    btrfs-luks2 = {
      file        = "bricks/disko/btrfs-luks2.nix";
      filesystem  = "btrfs";
      enableLvm   = false;
      description = "4K LUKS2 Argon2id + Btrfs (--csum xxhash, zstd:3) with @, @home, @nix, @var_log, @snapshots.";
    };
    ext4-luks2 = {
      file        = "bricks/disko/ext4-luks2.nix";
      filesystem  = "ext4";
      enableLvm   = false;
      description = "Minimal 4K LUKS2 Argon2id + Ext4 root + 0077 GPT ESP.";
    };
    xfs-thin-lvm = {
      file        = "bricks/disko/xfs-thin-lvm.nix";
      filesystem  = "xfs";
      enableLvm   = true;
      description = "4K LUKS2 Argon2id + LVM2 thin-pool + dmeventd + XFS root/home/nix/var_log LVs.";
    };
    zfs-native = {
      file        = "bricks/disko/zfs-native.nix";
      filesystem  = "zfs";
      enableLvm   = false;
      description = "Native OpenZFS aes-256-gcm (ashift=12, zstd, forceImportRoot=false) with root/home/nix/var/log datasets.";
    };
  };

  rustTools = {
    kikko-fido2-broker  = { role = "Host CTAPHID/CBOR FIDO2 hardware-key broker over AF_VSOCK"; allowedReferences = []; };
    kikko-fido2-guest   = { role = "Guest uhid virtual FIDO2/CTAPHID client over AF_VSOCK"; allowedReferences = []; };
    kikko-wayland-relay = { role = "Host Wayland wp_security_context_v1 / --no-clipboard relay"; allowedReferences = []; };
    kikko-vsock-gate    = { role = "Host CID-pinned AF_VSOCK socket/exec gate"; allowedReferences = []; };
    kikko-guest-ipc     = { role = "Guest AF_VSOCK IPC helper (URL opener, clipboard, audio proxy, app launch)"; allowedReferences = []; };
    kikko-serial-hub    = { role = "Multi-client Unix-socket serial console hub for VM ttyS0"; allowedReferences = []; };
    kikko-mcast-join    = { role = "Minimal multicast group join helper for isolated LAN discovery"; allowedReferences = []; };
  };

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
      description    = "Minimal ~179-line encrypted NixOS starter (stock Linux 6.18 LTS, TTY-only, zero bricks).";
      defaultDisko   = "btrfs-luks2";
      bricks         = [];
      optionalBricks = [ "polkit-ban" "mounts-softpanorama" "pam-hardening" "ssh-sftp-airlock" ];
      userOptions    = [];
      whenBrickEnabled = {};
      exampleApps      = {};
    };

    server-airlock = {
      description  = "Headless hardened encrypted server / jump host (Polkit-free, hidepid=2, PAM, encrypted DNS + nftables, closed SSH/SFTP airlock).";
      defaultDisko = "ext4-luks2";
      bricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "ssh-sftp-airlock"
      ];
      optionalBricks = [ "kernel-hardened" "vm-isolated-host" ];
      userOptions = [
        "kikko.bricks.mountsSoftpanorama.banInputGroupUsers"
        "kikko.bricks.sshSftpAirlock.allowedUsers"
      ];
      whenBrickEnabled = {
        kernel-hardened = {
          "kikko.bricks.kernelHardened.enableWifi" = false;
        };
      };
      exampleApps = {};
    };

    laptop-minimal = {
      description  = "Polkit-free encrypted Wayland daily driver (iwd + impala, seatd + Hyprland + PipeWire, encrypted DNS + nftables, no VMs).";
      defaultDisko = "btrfs-luks2";
      bricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
        "desktop-hyprland-seatd"
      ];
      optionalBricks = [ "ssh-sftp-airlock" "kernel-hardened" ];
      userOptions = [
        "kikko.bricks.mountsSoftpanorama.banInputGroupUsers"
        "kikko.bricks.wifiIwdImpala.users"
        "kikko.bricks.desktopHyprlandSeatd.users"
      ];
      whenBrickEnabled = {};
      exampleApps = {};
    };

    hypervisor-minimal = {
      description  = "Hardened Wayland laptop + privilege-separated QEMU/KVM sandboxes (virtiofsd + static UIDs + RFC1918 egress cage).";
      defaultDisko = "btrfs-luks2";
      bricks = [
        "polkit-ban"
        "mounts-softpanorama"
        "pam-hardening"
        "net-dnscrypt-nftables"
        "wifi-iwd-impala"
        "desktop-hyprland-seatd"
        "vm-isolated-host"
      ];
      optionalBricks = [ "ssh-sftp-airlock" "kernel-hardened" "vm-gui-wayland" "vm-app-guests" ];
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
      exampleApps = {};
    };

    app-hypervisor = {
      description  = "Complete hardened Wayland Host + declarative GUI App VMs (Antigravity, Firefox) over AF_VSOCK waypipe/relay with per-Guest scoped allowUnfree.";
      defaultDisko = "btrfs-luks2";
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
      optionalBricks = [ "ssh-sftp-airlock" "kernel-hardened" ];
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
      exampleApps = {
        antigravity = {
          uid           = 10200;
          cid           = 200;
          allowUnfree   = true;
          clipboardMode = "explicit";
          audio         = false;
          fido2         = false;
          command       = "antigravity --enable-wayland-ime";
          packageAttr   = "antigravity";
          desktopName   = "Antigravity (App VM)";
        };
        firefox = {
          uid           = 10201;
          cid           = 201;
          allowUnfree   = false;
          clipboardMode = "explicit";
          audio         = true;
          fido2         = true;
          command       = "firefox";
          packageAttr   = "firefox";
          desktopName   = "Firefox (App VM)";
        };
      };
    };
  };
}
