# bricks/kernel-hardened.nix
/**
  Standalone Kikko utility brick: Linux 6.18.63 LTS patched with pinned upstream
  `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + PlagueOS/KSPP compile-time
  driver/subsystem whittling + Lockdown LSM + hardened sysctls + modprobe
  blacklists.

  Shares `lib/kernels.nix` and `modules/kernel/kconfig.nix` so default settings
  yield a byte-identical `.drvPath` to `packages.x86_64-linux.kernel-host-btrfs`
  for Nix binary-cache hits — while requiring zero `specialArgs` or custom DSL.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.kernel-hardened ];
  kikko.bricks.kernelHardened = {
    tier       = "strict";   # "strict" | "balanced" | "stock-6.18"
    filesystem = "btrfs";
  };
  ```
*/
{ config, lib, pkgs, ... }:
let
  cfg        = config.kikko.bricks.kernelHardened;
  kconfig    = import ../modules/kernel/kconfig.nix { inherit lib; };
  kernelsLib = import ../lib/kernels.nix { inherit lib; };

  isStrict   = cfg.tier == "strict";
  isBalanced = cfg.tier == "balanced";
  isStock    = cfg.tier == "stock-6.18";
  usesPatch  = (!isStock) && cfg.enableHardenedPatchset;

  kconfigInput = {
    filesystem         = cfg.filesystem;
    lvm                = { enable = cfg.enableLvm; thinPool = cfg.enableLvm; };
    enableWifi         = cfg.enableWifi;
    enableWebcam       = cfg.enableWebcam;
    enableIntelMei     = cfg.enableIntelMei;
    disableBluetooth   = cfg.disableBluetooth;
    disableThunderbolt = cfg.disableThunderbolt;
    hasOutOfTreeKmods  = cfg.hasOutOfTreeKmods || cfg.filesystem == "bcachefs" || cfg.filesystem == "zfs";
  };

  selectedKernelPackages =
    if isStock then
      pkgs.linuxPackages_6_18
    else
      kernelsLib.mkWhittledHardenedLtsPackagesEx {
        inherit pkgs;
        toolchain              = cfg.toolchain;
        enableHardenedPatchset = cfg.enableHardenedPatchset;
        structuredExtraConfig  =
          if isBalanced then kconfig.mkHostBalancedKconfig kconfigInput
          else kconfig.mkHostHardenedKconfig kconfigInput;
        patchKconfigOverrides =
          if isBalanced then kconfig.linuxHardenedPatchBalancedOverrides
          else {};
      };

  falseBin = "${pkgs.coreutils}/bin/false";
  mkBlacklist = mods:
    (lib.concatMapStringsSep "\n" (m: "blacklist ${m}") mods)
    + "\n"
    + (lib.concatMapStringsSep "\n" (m: "install ${m} ${falseBin}") mods);
in
{
  options.kikko.bricks.kernelHardened = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Enable Kikko's hardened Linux 6.18 LTS kernel, sysctls, and modprobe blacklists.";
    };
    tier = lib.mkOption {
      type        = lib.types.enum [ "strict" "balanced" "stock-6.18" ];
      default     = "strict";
      description = "Kernel tier: `strict` (PlagueOS/KSPP + linux-hardened), `balanced` (+ perf/debugfs/webcams), or `stock-6.18` (100% cache.nixos.org).";
    };
    toolchain = lib.mkOption {
      type        = lib.types.enum [ "gcc" "clang-cfi" ];
      default     = "gcc";
      description = "Compiler toolchain for custom kernels (`gcc` default, or opt-in `clang-cfi` LLVM KCFI).";
    };
    enableHardenedPatchset = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Apply Kikko's pinned upstream `anthraxx/linux-hardened` patchset (`v6.18.63-hardened1`).";
    };
    filesystem = lib.mkOption {
      type        = lib.types.enum [ "btrfs" "ext4" "xfs" "bcachefs" "zfs" ];
      default     = "btrfs";
      description = "Root filesystem driver compiled into the whittled kernel.";
    };
    enableLvm = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Retain LVM2 / dm-thin kernel support.";
    };
    enableWifi = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Retain Wi-Fi (`cfg80211`/`mac80211`) kernel drivers.";
    };
    enableWebcam = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Opt-in USB UVC webcam support on the `strict` tier.";
    };
    enableIntelMei = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Opt-in Intel Management Engine Interface (`INTEL_MEI`) — disabled by default.";
    };
    disableBluetooth = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Compile out and blacklist Bluetooth kernel drivers.";
    };
    disableThunderbolt = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Compile out and blacklist Thunderbolt/USB4 DMA modules.";
    };
    disableSmt = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Disable CPU Simultaneous Multi-Threading (`nosmt=force`, `l1tf=full,force`).";
    };
    disableIpv6 = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Pass `ipv6.disable=1` at boot.";
    };
    allowUnprivilegedUserns = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Set `kernel.unprivileged_userns_clone=1` when running unprivileged userns helpers (`virtiofsd`/`passt`/browsers); default `false` locks it to `0`.";
    };
    hasOutOfTreeKmods = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Defer Lockdown LSM latching when out-of-tree kernel modules (e.g. `nvidia`) must load at boot.";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.kernelPackages = selectedKernelPackages;

    boot.kernelParams =
      [
        "slab_nomerge"
        "init_on_free=1"
        "page_alloc.shuffle=1"
        "pti=on"
        "vsyscall=none"
        "randomize_kstack_offset=on"
      ]
      ++ lib.optional cfg.disableIpv6 "ipv6.disable=1"
      ++ lib.optionals (!isStock) [
        "lsm=landlock,lockdown,yama,integrity,apparmor,bpf"
      ]
      ++ lib.optionals cfg.disableSmt [
        "nosmt=force"
        "mds=full,nosmt"
        "tsx_async_abort=full,nosmt"
        "l1tf=full,force"
      ];

    boot.kernel.sysctl =
      {
        "dev.tty.ldisc_autoload"                   = 0;
        "fs.suid_dumpable"                         = 0;
        "fs.protected_hardlinks"                   = 1;
        "fs.protected_symlinks"                    = 1;
        "fs.protected_fifos"                       = 2;
        "fs.protected_regular"                     = 2;
        "kernel.kptr_restrict"                     = if isBalanced then 1 else 2;
        "kernel.dmesg_restrict"                    = 1;
        "-kernel.io_uring_disabled"                = 2;
        "kernel.unprivileged_bpf_disabled"         = 1;
        "-kernel.perf_event_paranoid"              = if isBalanced then 1 else if usesPatch then 3 else 2;
        "kernel.yama.ptrace_scope"                 = 1;
        "-kernel.kexec_load_disabled"              = 1;
        "net.core.bpf_jit_harden"                  = 2;
        "net.ipv4.tcp_syncookies"                  = 1;
        "net.ipv4.tcp_rfc1337"                     = 1;
        "net.ipv4.conf.all.rp_filter"              = 1;
        "net.ipv4.conf.default.rp_filter"          = 1;
        "net.ipv4.conf.all.accept_redirects"       = 0;
        "net.ipv4.conf.default.accept_redirects"   = 0;
        "net.ipv4.conf.all.send_redirects"         = 0;
        "net.ipv4.conf.default.send_redirects"     = 0;
        "vm.mmap_min_addr"                         = 65536;
        "vm.mmap_rnd_bits"                         = 32;
        "vm.mmap_rnd_compat_bits"                  = 16;
        "-vm.unprivileged_userfaultfd"             = 0;
      }
      // lib.optionalAttrs usesPatch {
        "-kernel.unprivileged_userns_clone"        = if cfg.allowUnprivilegedUserns then 1 else 0;
        "-kernel.tiocsti_restrict"                 = 1;
        "-kernel.device_sidechannel_restrict"      = 1;
        "-net.ipv4.tcp_simult_connect"             = 0;
      };

    boot.extraModprobeConfig = lib.concatStringsSep "\n\n" (
      [
        "options nf_conntrack nf_conntrack_helper=0\noptions ohci1394 phys_dma=0"
        (mkBlacklist [ "firewire-core" "firewire-ohci" "firewire-sbp2" "dccp" "sctp" "rds" "tipc" "cramfs" "freevxfs" "jffs2" "hfs" "hfsplus" "udf" ])
      ]
      ++ lib.optional (isStrict && !cfg.enableWebcam) (mkBlacklist [ "uvcvideo" ])
      ++ lib.optional cfg.disableBluetooth (mkBlacklist [ "bluetooth" "btusb" "btrtl" "btbcm" "btintel" "btmtk" ])
      ++ lib.optional cfg.disableThunderbolt (mkBlacklist [ "thunderbolt" ])
    ) + "\n";

    assertions = [
      {
        assertion = cfg.toolchain != "clang-cfi" || !isStock;
        message   = "kikko.bricks.kernelHardened: toolchain = \"clang-cfi\" requires tier = \"strict\" or \"balanced\".";
      }
    ];
  };
}
