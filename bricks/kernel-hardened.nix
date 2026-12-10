# bricks/kernel-hardened.nix
/**
  Standalone Kikko utility brick: Linux 6.18.63 LTS patched with pinned upstream
  `anthraxx/linux-hardened` (`v6.18.63-hardened1`) + PlagueOS/KSPP compile-time
  driver/subsystem whittling + Lockdown LSM (`security.lsm` + early or post-udev
  fail-closed latch) + IOMMU/DMA/CPU mitigations + coredump disable + hardened
  sysctls + modprobe blacklists.

  Shares `lib/kernels.nix` and `modules/kernel/kconfig.nix` so default settings
  yield a byte-identical `.drvPath` to `packages.x86_64-linux.kernel-host-btrfs`
  for Nix binary-cache hits — while requiring zero `specialArgs` or custom DSL.
  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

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
  # --- config.h ---
  defaults = {
    enable                  = true;        # Enable hardened Linux 6.18 LTS kernel, Lockdown LSM, sysctls, and blacklists
    tier                    = "strict";    # "strict" | "balanced" | "stock-6.18"
    toolchain               = "gcc";       # "gcc" | "clang-cfi" (LLVM KCFI; incompatible with out-of-tree kmods)
    signingMode             = "ephemeral"; # "ephemeral" | "reproducible-deferred" | "reproducible-external"
    enableHardenedPatchset  = true;        # Apply pinned upstream anthraxx/linux-hardened v6.18.63-hardened1
    filesystem              = "btrfs";     # Root FS compiled into whittled kernel ("btrfs"|"ext4"|"xfs"|"bcachefs"|"zfs")
    enableLvm               = false;       # Retain LVM2 / dm-thin kernel support
    enableWifi              = true;        # Retain Wi-Fi (cfg80211/mac80211) kernel drivers
    enableWebcam            = false;       # Opt-in USB UVC webcam support on strict tier
    enableIntelMei          = false;       # Opt-in Intel Management Engine Interface (permanently opt-in)
    disableBluetooth        = true;        # Compile out and blacklist Bluetooth kernel drivers
    disableThunderbolt      = false;       # Compile out and blacklist Thunderbolt/USB4 DMA modules
    disableSmt              = false;       # Disable CPU SMT (nosmt=force, l1tf=full,force)
    disableIpv6             = true;        # Pass ipv6.disable=1 and suppress unprefixed NixOS IPv6 sysctls
    allowUnprivilegedUserns = false;       # Set kernel.unprivileged_userns_clone=1 (needed for virtiofsd/passt)
    hasOutOfTreeKmods       = false;       # Defer Lockdown latch to post-udev service when out-of-tree kmods load
  };
  # --- /config.h ---

  cfg        = config.kikko.bricks.kernelHardened;
  mkOpt      = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };
  kconfig    = import ../modules/kernel/kconfig.nix { inherit lib; };
  kernelsLib = import ../lib/kernels.nix { inherit lib; };

  isStrict        = cfg.tier == "strict";
  isBalanced      = cfg.tier == "balanced";
  isStock         = cfg.tier == "stock-6.18";
  usesPatch       = (!isStock) && cfg.enableHardenedPatchset;
  isReproDeferred       = cfg.signingMode == "reproducible-deferred";
  isReproExternal       = cfg.signingMode == "reproducible-external";
  hasRealOutOfTreeKmods = cfg.hasOutOfTreeKmods || cfg.filesystem == "bcachefs" || cfg.filesystem == "zfs";
  targetLockdown        = if isBalanced then "integrity" else "confidentiality";

  kconfigInput = {
    filesystem         = cfg.filesystem;
    lvm                = { enable = cfg.enableLvm; thinPool = cfg.enableLvm; };
    enableWifi         = cfg.enableWifi;
    enableWebcam       = cfg.enableWebcam;
    enableIntelMei     = cfg.enableIntelMei;
    disableBluetooth   = cfg.disableBluetooth;
    disableThunderbolt = cfg.disableThunderbolt;
    hasOutOfTreeKmods  = hasRealOutOfTreeKmods || isReproDeferred;
  };

  signingKconfigOverrides =
    if isReproDeferred then {
      MODULE_SIG_ALL      = lib.mkForce lib.kernel.no;
      MODULE_SIG_KEY      = lib.mkForce (lib.kernel.freeform "");
      SYSTEM_TRUSTED_KEYS = lib.mkForce (lib.kernel.freeform "");
    } else if isReproExternal then {
      MODULE_SIG_ALL      = lib.mkForce lib.kernel.no;
      MODULE_SIG_KEY      = lib.mkForce (lib.kernel.freeform "");
      SYSTEM_TRUSTED_KEYS = lib.mkForce (lib.kernel.freeform (toString cfg.trustedCertFile));
    } else {};

  selectedKernelPackages =
    if isStock then
      pkgs.linuxPackages_6_18
    else
      kernelsLib.mkWhittledHardenedLtsPackagesEx {
        inherit pkgs;
        toolchain              = cfg.toolchain;
        enableHardenedPatchset = cfg.enableHardenedPatchset;
        structuredExtraConfig  =
          (if isBalanced then kconfig.mkHostBalancedKconfig kconfigInput
           else kconfig.mkHostHardenedKconfig kconfigInput)
          // signingKconfigOverrides;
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
    enable                  = mkOpt lib.types.bool "enable" "Enable Kikko's hardened Linux 6.18 LTS kernel, Lockdown LSM, sysctls, and modprobe blacklists.";
    tier                    = mkOpt (lib.types.enum [ "strict" "balanced" "stock-6.18" ]) "tier" "Kernel tier: `strict` (PlagueOS/KSPP + linux-hardened), `balanced` (+ perf/debugfs/webcams), or `stock-6.18` (100% cache.nixos.org).";
    toolchain               = mkOpt (lib.types.enum [ "gcc" "clang-cfi" ]) "toolchain" "Compiler toolchain for custom kernels (`gcc` default, or opt-in `clang-cfi` LLVM KCFI).";
    signingMode             = mkOpt (lib.types.enum [ "ephemeral" "reproducible-deferred" "reproducible-external" ]) "signingMode" "Module signing mode: `ephemeral` (early-boot Lockdown, sandbox key), `reproducible-deferred` (bit-reproducible, zero PKI, post-udev Lockdown), or `reproducible-external` (bit-reproducible, embeds public `trustedCertFile` for offline signing).";
    trustedCertFile         = lib.mkOption { type = lib.types.nullOr lib.types.path; default = null; description = "Public X.509 PEM certificate embedded into `CONFIG_SYSTEM_TRUSTED_KEYS` when `signingMode = \"reproducible-external\"` (never place a private key in the Nix store)."; };
    enableHardenedPatchset  = mkOpt lib.types.bool "enableHardenedPatchset" "Apply Kikko's pinned upstream `anthraxx/linux-hardened` patchset (`v6.18.63-hardened1`).";
    filesystem              = mkOpt (lib.types.enum [ "btrfs" "ext4" "xfs" "bcachefs" "zfs" ]) "filesystem" "Root filesystem driver compiled into the whittled kernel.";
    enableLvm               = mkOpt lib.types.bool "enableLvm" "Retain LVM2 / dm-thin kernel support.";
    enableWifi              = mkOpt lib.types.bool "enableWifi" "Retain Wi-Fi (`cfg80211`/`mac80211`) kernel drivers.";
    enableWebcam            = mkOpt lib.types.bool "enableWebcam" "Opt-in USB UVC webcam support on the `strict` tier.";
    enableIntelMei          = mkOpt lib.types.bool "enableIntelMei" "Opt-in Intel Management Engine Interface (`INTEL_MEI`) — disabled by default.";
    disableBluetooth        = mkOpt lib.types.bool "disableBluetooth" "Compile out and blacklist Bluetooth kernel drivers.";
    disableThunderbolt      = mkOpt lib.types.bool "disableThunderbolt" "Compile out and blacklist Thunderbolt/USB4 DMA modules.";
    disableSmt              = mkOpt lib.types.bool "disableSmt" "Disable CPU Simultaneous Multi-Threading (`nosmt=force`, `l1tf=full,force`).";
    disableIpv6             = mkOpt lib.types.bool "disableIpv6" "Pass `ipv6.disable=1` at boot and suppress unprefixed NixOS IPv6 sysctls.";
    allowUnprivilegedUserns = mkOpt lib.types.bool "allowUnprivilegedUserns" "Set `kernel.unprivileged_userns_clone=1` when running unprivileged userns helpers (`virtiofsd`/`passt`/browsers); default `false` locks it to `0`.";
    hasOutOfTreeKmods       = mkOpt lib.types.bool "hasOutOfTreeKmods" "Defer Lockdown LSM latching to a post-udev systemd oneshot when out-of-tree kernel modules must load at boot.";
  };

  config = lib.mkIf cfg.enable {
    boot.kernelPackages = selectedKernelPackages;

    # NixOS 26.05 emits `lsm=` from `security.lsm` AFTER raw `boot.kernelParams`;
    # register Lockdown and Integrity via `security.lsm` so they are never clobbered.
    security.lsm = lib.mkIf (!isStock) [ "lockdown" "integrity" ];

    systemd.coredump.enable = lib.mkDefault false;

    boot.kernelParams =
      [
        "slab_nomerge"
        "init_on_free=1"
        "page_alloc.shuffle=1"
        "pti=on"
        "vsyscall=none"
        "randomize_kstack_offset=on"
        "iommu=force"
        "iommu.passthrough=0"
        "iommu.strict=1"
        "efi=disable_early_pci_dma"
        "kvm.nx_huge_pages=force"
        "spectre_v2=on"
        "spec_store_bypass_disable=on"
        "tsx=off"
        "random.trust_cpu=off"
        "random.trust_bootloader=off"
      ]
      ++ lib.optional isStrict "debugfs=off"
      ++ lib.optional cfg.disableIpv6 "ipv6.disable=1"
      ++ lib.optional ((!isStock) && !kconfigInput.hasOutOfTreeKmods) "lockdown=${targetLockdown}"
      ++ (if cfg.disableSmt then [
        "nosmt=force"
        "mds=full,nosmt"
        "tsx_async_abort=full,nosmt"
        "l1tf=full,force"
      ] else [
        "l1tf=flush"
        "mds=full"
      ]);

    systemd.services.kikko-kernel-lockdown = lib.mkIf ((!isStock) && kconfigInput.hasOutOfTreeKmods) {
      description = "Enforce Kernel ${targetLockdown} Lockdown Post-Module Load";
      wantedBy    = [ "multi-user.target" ];
      before      = [ "multi-user.target" ];
      after       = [ "systemd-modules-load.service" "systemd-udev-trigger.service" "local-fs.target" ];
      serviceConfig = {
        Type            = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        if [ ! -e /sys/kernel/security/lockdown ]; then
          echo "kikko-kernel-lockdown: /sys/kernel/security/lockdown absent" >&2
          exit 1
        fi
        # Kernel lockdown is monotonic: `[confidentiality]` already satisfies `integrity`.
        if ${pkgs.gnugrep}/bin/grep -Eq '\[(${targetLockdown}|confidentiality)\]' /sys/kernel/security/lockdown; then
          exit 0
        fi
        if ! ${pkgs.systemd}/bin/udevadm settle --timeout=15; then
          echo "kikko-kernel-lockdown: warning: udevadm settle timed out before latching ${targetLockdown}" >&2
        fi
        printf '%s\n' "${targetLockdown}" > /sys/kernel/security/lockdown
        ${pkgs.gnugrep}/bin/grep -Eq '\[(${targetLockdown}|confidentiality)\]' /sys/kernel/security/lockdown
      '';
    };

    boot.kernel.sysctl =
      {
        "dev.tty.ldisc_autoload"                    = 0;
        "fs.suid_dumpable"                          = 0;
        "fs.protected_hardlinks"                    = 1;
        "fs.protected_symlinks"                     = 1;
        "fs.protected_fifos"                        = 2;
        "fs.protected_regular"                      = 2;
        "-kernel.core_pattern"                      = "|/bin/false";
        "kernel.kptr_restrict"                      = if isBalanced then 1 else 2;
        "kernel.dmesg_restrict"                     = 1;
        "kernel.sysrq"                              = 0;
        "-kernel.io_uring_disabled"                 = 2;
        "kernel.unprivileged_bpf_disabled"          = 1;
        "-kernel.perf_event_paranoid"               = if isBalanced then 1 else if usesPatch then 3 else 2;
        "kernel.yama.ptrace_scope"                  = 1;
        "-kernel.kexec_load_disabled"               = 1;
        "net.core.bpf_jit_harden"                   = 2;
        "net.ipv4.tcp_syncookies"                   = 1;
        "net.ipv4.tcp_rfc1337"                      = 1;
        "net.ipv4.conf.all.rp_filter"               = 1;
        "net.ipv4.conf.default.rp_filter"           = 1;
        "net.ipv4.conf.all.accept_redirects"        = 0;
        "net.ipv4.conf.default.accept_redirects"    = 0;
        "net.ipv4.conf.all.secure_redirects"        = 0;
        "net.ipv4.conf.default.secure_redirects"    = 0;
        "net.ipv4.conf.all.send_redirects"          = 0;
        "net.ipv4.conf.default.send_redirects"      = 0;
        "net.ipv4.conf.all.accept_source_route"     = 0;
        "net.ipv4.conf.default.accept_source_route" = 0;
        "net.ipv4.conf.all.log_martians"            = 1;
        "net.ipv4.conf.default.log_martians"        = 1;
        "vm.mmap_min_addr"                          = 65536;
        "vm.mmap_rnd_bits"                          = 32;
        "vm.mmap_rnd_compat_bits"                   = 16;
        "-vm.unprivileged_userfaultfd"              = 0;
      }
      // lib.optionalAttrs cfg.disableIpv6 {
        # Suppress unprefixed NixOS IPv6 sysctls that fail systemd-sysctl with ENOENT under ipv6.disable=1.
        "net.ipv6.conf.all.disable_ipv6"            = lib.mkForce null;
        "net.ipv6.conf.default.disable_ipv6"        = lib.mkForce null;
        "net.ipv6.conf.default.use_tempaddr"        = lib.mkForce null;
      }
      // lib.optionalAttrs usesPatch {
        "-kernel.unprivileged_userns_clone"         = if cfg.allowUnprivilegedUserns then 1 else 0;
        "-kernel.tiocsti_restrict"                  = 1;
        "-kernel.device_sidechannel_restrict"       = 1;
        "-net.ipv4.tcp_simult_connect"              = 0;
      };

    boot.extraModprobeConfig = lib.concatStringsSep "\n\n" (
      [
        "options nf_conntrack nf_conntrack_helper=0\noptions ohci1394 phys_dma=0"
        (mkBlacklist [ "firewire-core" "firewire-ohci" "firewire-sbp2" "dccp" "sctp" "rds" "tipc" "cramfs" "freevxfs" "jffs2" "hfs" "hfsplus" "udf" ])
      ]
      ++ lib.optional (!cfg.enableIntelMei) (mkBlacklist [ "mei" "mei_me" "mei_hdcp" "mei_pxp" ])
      ++ lib.optional isStrict (mkBlacklist [ "msr" ])
      ++ lib.optional (isStrict && !cfg.enableWebcam) (mkBlacklist [ "uvcvideo" ])
      ++ lib.optional cfg.disableBluetooth (mkBlacklist [ "bluetooth" "btusb" "btrtl" "btbcm" "btintel" "btmtk" ])
      ++ lib.optional cfg.disableThunderbolt (mkBlacklist [ "thunderbolt" ])
    ) + "\n";

    assertions = [
      {
        assertion = cfg.toolchain != "clang-cfi" || !isStock;
        message   = "kikko.bricks.kernelHardened: toolchain = \"clang-cfi\" requires tier = \"strict\" or \"balanced\".";
      }
      {
        assertion = cfg.toolchain != "clang-cfi" || !hasRealOutOfTreeKmods;
        message   = "kikko.bricks.kernelHardened: toolchain = \"clang-cfi\" is incompatible with out-of-tree kernel modules (zfs, bcachefs, or hasOutOfTreeKmods = true).";
      }
      {
        assertion = !isReproExternal || cfg.trustedCertFile != null;
        message   = "kikko.bricks.kernelHardened: signingMode = \"reproducible-external\" requires trustedCertFile (public X.509 PEM certificate).";
      }
    ];
  };
}
