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
    enable                  = true;        # Hardened Linux 6.18 LTS kernel, Lockdown LSM, sysctls, blacklists
    tier                    = "strict";    # "strict" | "balanced" | "stock-6.18"
    toolchain               = "gcc";       # "gcc" | "clang-cfi" (LLVM KCFI; no out-of-tree kmods)
    signingMode             = "ephemeral"; # "ephemeral" | "reproducible-deferred" | "reproducible-external"
    trustedCertFile         = null;        # Public X.509 PEM cert path for "reproducible-external"
    externalModulesSigned   = false;       # True after offline .ko signing with trustedCertFile's key
    enableHardenedPatchset  = true;        # Pinned anthraxx/linux-hardened v6.18.63-hardened1
    filesystem              = "btrfs";     # "btrfs" | "ext4" | "xfs" | "bcachefs" | "zfs"
    enableLvm               = false;       # Retain LVM2 / dm-thin support
    enableWifi              = true;        # Retain Wi-Fi (cfg80211/mac80211) drivers
    enableWebcam            = false;       # Opt-in USB UVC webcam support on strict tier
    enableIntelMei          = false;       # Opt-in Intel MEI (permanently opt-in)
    disableBluetooth        = true;        # Compile out and blacklist Bluetooth drivers
    disableThunderbolt      = false;       # Compile out and blacklist Thunderbolt/USB4 DMA
    disableSmt              = false;       # Disable CPU SMT (nosmt=force, l1tf=full,force)
    disableIpv6             = true;        # ipv6.disable=1 + suppress unprefixed NixOS IPv6 sysctls
    allowUnprivilegedUserns = false;       # kernel.unprivileged_userns_clone=1 (for virtiofsd/passt)
    hasOutOfTreeKmods       = false;       # Defer Lockdown latch post-udev for out-of-tree kmods
  };
  # --- /config.h ---

  cfg        = config.kikko.bricks.kernelHardened;
  mkOpt      = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };
  mkBool     = mkOpt lib.types.bool;
  kconfig    = import ../modules/kernel/kconfig.nix { inherit lib; };
  kernelsLib = import ../lib/kernels.nix { inherit lib; };

  isStrict        = cfg.tier == "strict";
  isBalanced      = cfg.tier == "balanced";
  isStock         = cfg.tier == "stock-6.18";
  usesPatch       = (!isStock) && cfg.enableHardenedPatchset;
  isReproDeferred       = cfg.signingMode == "reproducible-deferred";
  isReproExternal       = cfg.signingMode == "reproducible-external";
  isAarch64             = pkgs.stdenv.hostPlatform.isAarch64;
  hasRealOutOfTreeKmods = cfg.hasOutOfTreeKmods || cfg.filesystem == "bcachefs" || cfg.filesystem == "zfs";
  deferLockdown         = hasRealOutOfTreeKmods || isReproDeferred || (isReproExternal && !cfg.externalModulesSigned);
  targetLockdown        = if isBalanced then "integrity" else "confidentiality";

  kconfigInput = {
    filesystem         = cfg.filesystem;
    lvm                = { enable = cfg.enableLvm; thinPool = cfg.enableLvm; };
    enableWifi         = cfg.enableWifi;
    enableWebcam       = cfg.enableWebcam;
    enableIntelMei     = cfg.enableIntelMei;
    disableBluetooth   = cfg.disableBluetooth;
    disableThunderbolt = cfg.disableThunderbolt;
    hasOutOfTreeKmods  = deferLockdown;
  } // lib.optionalAttrs isAarch64 {
    inherit isAarch64;
  };

  emptySigKeyPatch = {
    name  = "kikko-empty-module-sig-key";
    patch = pkgs.writeText "kikko-empty-module-sig-key.patch" ''
      --- a/certs/Kconfig
      +++ b/certs/Kconfig
      @@ -4,5 +4,5 @@
       config MODULE_SIG_KEY
       	string "File name or PKCS#11 URI of module signing key"
      -	default "certs/signing_key.pem"
      +	default ""
       	depends on MODULE_SIG || (IMA_APPRAISE_MODSIG && MODULES)
       	help
    '';
  };

  signingKconfigOverrides =
    if isReproDeferred then {
      MODULE_SIG_ALL = lib.mkForce lib.kernel.no;
    } else if isReproExternal then {
      MODULE_SIG_ALL      = lib.mkForce lib.kernel.no;
      # Interpolate path (never `toString`) so Nix copies the public PEM into the store
      # and propagates string context into `kernel-intermediate-config` -> `linux` sandbox.
      SYSTEM_TRUSTED_KEYS = lib.mkForce (lib.kernel.freeform "${cfg.trustedCertFile}");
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
        extraKernelPatches = lib.optional (isReproDeferred || isReproExternal) emptySigKeyPatch;
      };

  trustedCertText =
    if isReproExternal && cfg.trustedCertFile != null then builtins.readFile cfg.trustedCertFile else "";

  falseBin = "${pkgs.coreutils}/bin/false";
  mkBlacklist = mods:
    (lib.concatMapStringsSep "\n" (m: "blacklist ${m}") mods)
    + "\n"
    + (lib.concatMapStringsSep "\n" (m: "install ${m} ${falseBin}") mods);
  mkIpv4Conf = attrs:
    lib.concatMapAttrs (k: v: {
      "net.ipv4.conf.all.${k}"     = v;
      "net.ipv4.conf.default.${k}" = v;
    }) attrs;
in
{
  options.kikko.bricks.kernelHardened = {
    enable = mkBool "enable" "Hardened Linux 6.18 LTS kernel, Lockdown LSM, sysctls, blacklists.";
    tier = mkOpt (lib.types.enum [ "strict" "balanced" "stock-6.18" ]) "tier" "Tier: strict | balanced | stock-6.18.";
    toolchain = mkOpt (lib.types.enum [ "gcc" "clang-cfi" ]) "toolchain" "Compiler: gcc | clang-cfi.";
    signingMode = mkOpt (lib.types.enum [ "ephemeral" "reproducible-deferred" "reproducible-external" ]) "signingMode" "Signing: ephemeral | reproducible-deferred | reproducible-external.";
    trustedCertFile = mkOpt (lib.types.nullOr lib.types.path) "trustedCertFile" "Public X.509 PEM cert for SYSTEM_TRUSTED_KEYS (no private keys).";
    externalModulesSigned = mkBool "externalModulesSigned" "Early Lockdown under reproducible-external (needs signedKernelPackages).";
    signedKernelPackages = lib.mkOption { type = lib.types.nullOr lib.types.attrs; default = null; description = "Offline-signed kernelPackages for externalModulesSigned = true."; };
    enableHardenedPatchset = mkBool "enableHardenedPatchset" "Apply anthraxx/linux-hardened v6.18.63-hardened1.";
    filesystem = mkOpt (lib.types.enum [ "btrfs" "ext4" "xfs" "bcachefs" "zfs" ]) "filesystem" "Root filesystem compiled into kernel.";
    enableLvm = mkBool "enableLvm" "Retain LVM2 / dm-thin support.";
    enableWifi = mkBool "enableWifi" "Retain Wi-Fi drivers.";
    enableWebcam = mkBool "enableWebcam" "Opt-in USB UVC webcam on strict tier.";
    enableIntelMei = mkBool "enableIntelMei" "Opt-in Intel MEI (default false).";
    disableBluetooth = mkBool "disableBluetooth" "Strip and blacklist Bluetooth.";
    disableThunderbolt = mkBool "disableThunderbolt" "Strip and blacklist Thunderbolt/USB4.";
    disableSmt = mkBool "disableSmt" "Disable CPU SMT.";
    disableIpv6 = mkBool "disableIpv6" "Pass ipv6.disable=1 and suppress IPv6 sysctls.";
    allowUnprivilegedUserns = mkBool "allowUnprivilegedUserns" "Allow unprivileged userns (for virtiofsd/passt).";
    hasOutOfTreeKmods = mkBool "hasOutOfTreeKmods" "Defer Lockdown post-udev for out-of-tree kmods.";
  };

  config = lib.mkIf cfg.enable {
    boot.kernelPackages =
      if isReproExternal && cfg.externalModulesSigned && cfg.signedKernelPackages != null
      then cfg.signedKernelPackages
      else selectedKernelPackages;

    # NixOS 26.05 emits `lsm=` from `security.lsm` AFTER raw `boot.kernelParams`.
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
      ++ lib.optionals (!isAarch64) [ "intel_iommu=on" "amd_iommu=force_isolation" ]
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

    systemd.services.kikko-kernel-lockdown = lib.mkIf ((!isStock) && deferLockdown) {
      description = "Enforce Kernel ${targetLockdown} Lockdown Post-Module Load";
      wantedBy    = [ "multi-user.target" ];
      before      = [ "systemd-user-sessions.service" "getty.target" "display-manager.service" "greetd.service" "network.target" "sshd.service" "sshd-sftp.service" "multi-user.target" ];
      after       = [ "systemd-modules-load.service" "systemd-udev-trigger.service" "local-fs.target" "zfs.target" ];
      onFailure   = [ "emergency.target" ];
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
        "dev.tty.ldisc_autoload"           = 0;
        "fs.suid_dumpable"                 = 0;
        "fs.protected_hardlinks"           = 1;
        "fs.protected_symlinks"            = 1;
        "fs.protected_fifos"               = 2;
        "fs.protected_regular"             = 2;
        "kernel.kptr_restrict"             = if isBalanced then 1 else 2;
        "kernel.dmesg_restrict"            = 1;
        "-kernel.sysrq"                    = 0;
        "-kernel.io_uring_disabled"        = 2;
        "kernel.unprivileged_bpf_disabled" = 1;
        "-kernel.perf_event_paranoid"      = if isBalanced then 1 else if usesPatch then 3 else 2;
        "kernel.yama.ptrace_scope"         = 1;
        "-kernel.kexec_load_disabled"      = 1;
        "net.core.bpf_jit_harden"          = 2;
        "net.ipv4.tcp_syncookies"          = 1;
        "net.ipv4.tcp_rfc1337"             = 1;
        "vm.mmap_min_addr"                 = 65536;
        "-vm.unprivileged_userfaultfd"     = 0;
        "net.ipv4.conf.*.rp_filter"        = lib.mkForce 1;
      }
      // lib.optionalAttrs (!(config.systemd.coredump.enable or false)) {
        "kernel.core_pattern"  = lib.mkForce null;
        "-kernel.core_pattern" = "|${falseBin}";
      }
      // lib.optionalAttrs (!isAarch64) {
        "-vm.mmap_rnd_bits"        = 32;
        "-vm.mmap_rnd_compat_bits" = 16;
      }
      // mkIpv4Conf {
        rp_filter           = 1;
        accept_redirects    = 0;
        secure_redirects    = 0;
        send_redirects      = 0;
        accept_source_route = 0;
        log_martians        = 1;
      }
      // lib.optionalAttrs cfg.disableIpv6 {
        "net.ipv6.conf.all.disable_ipv6"     = lib.mkForce null;
        "net.ipv6.conf.default.disable_ipv6" = lib.mkForce null;
        "net.ipv6.conf.default.use_tempaddr" = lib.mkForce null;
      }
      // lib.optionalAttrs usesPatch {
        # Suppress unprefixed key so ASCII `-` < `k` sort never lets security.unprivilegedUsernsClone win.
        "kernel.unprivileged_userns_clone"    = lib.mkForce null;
        "-kernel.unprivileged_userns_clone"   = if cfg.allowUnprivilegedUserns then 1 else 0;
        "-kernel.tiocsti_restrict"            = 1;
        "-kernel.device_sidechannel_restrict" = 1;
        "-net.ipv4.tcp_simult_connect"        = 0;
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

    warnings =
      lib.optional (isReproExternal && !cfg.externalModulesSigned)
        "kikko.bricks.kernelHardened: reproducible-external with externalModulesSigned = false defers Lockdown post-udev for unsigned Stage-1 dm-crypt; sign .ko offline and set externalModulesSigned = true for early Lockdown.";

    assertions = [
      {
        assertion = cfg.toolchain != "clang-cfi" || !isStock;
        message   = "kernelHardened: toolchain = clang-cfi requires tier = strict or balanced.";
      }
      {
        assertion = cfg.toolchain != "clang-cfi" || !hasRealOutOfTreeKmods;
        message   = "kernelHardened: clang-cfi is incompatible with out-of-tree kmods (zfs/bcachefs/hasOutOfTreeKmods).";
      }
      {
        assertion = !isReproExternal || cfg.trustedCertFile != null;
        message   = "kernelHardened: reproducible-external requires trustedCertFile (public X.509 PEM cert).";
      }
      {
        assertion = !isReproExternal || cfg.trustedCertFile == null || (
          lib.hasInfix "-----BEGIN CERTIFICATE-----" trustedCertText
          && !(lib.hasInfix "PRIVATE KEY" trustedCertText)
        );
        message   = "kernelHardened: trustedCertFile must be a public X.509 PEM certificate (never a PRIVATE KEY).";
      }
      {
        assertion = !(isReproExternal && cfg.externalModulesSigned) || cfg.signedKernelPackages != null;
        message   = "kernelHardened: externalModulesSigned = true requires signedKernelPackages (offline-signed .ko) so Stage-1 dm-crypt boots under early Lockdown.";
      }
      {
        assertion = !(((config.kikko.bricks or {}).vmIsolatedHost or {}).enable or false) || cfg.allowUnprivilegedUserns;
        message   = "kernelHardened: vm-isolated-host requires allowUnprivilegedUserns = true for virtiofsd/passt user namespaces.";
      }
    ];
  };
}
