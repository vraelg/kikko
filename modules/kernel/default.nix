# modules/kernel/default.nix
# =============================================================================
# Kikko Kernel, Bootloader, Stage-1 LUKS2/bcachefs Initrd & Sysctl/Modprobe Module
# =============================================================================
/**
  Kikko Host kernel, GRUB2/Limine bootloader, Stage-1 LUKS2/`bcachefs` initrd,
  and sysctl/modprobe hardening module.

  Exports `config.kikko.kernel` (`options.kikko.kernel`) so Guest and MicroVM
  modules can resolve whittled `hardened-lts` or stock Linux kernel package sets uniformly.

  # Type

  ```nix
  NixOSModule
  ```
*/
{ config, pkgs, lib, kikkoVars, ... }:

let
  inherit (kikkoVars)
    adminUser;

  storageLib  = import ../../lib/storage.nix { inherit lib; };
  kernelsLib  = import ../../lib/kernels.nix { inherit lib; };
  storagePlan = storageLib.resolveStoragePlan kikkoVars;

  cpuVendor          = kikkoVars.cpuVendor or "intel";
  isPortable         = storagePlan.portable or false;
  effectiveCpuVendor = if isPortable then "auto" else cpuVendor;
  grubUser           = kikkoVars.grubUser or adminUser;
  grubPasswordHash = kikkoVars.grubPasswordHash or "";
  serialConsoleCfg =
    (kikkoVars.vmLib.defaultSerialConsoleDict or {
      host = false;
      guests = true;
      hostPort = "ttyS0";
      hostBaud = 115200;
      hostUnit = 0;
    })
    // (if builtins.isAttrs (kikkoVars.serialConsole or null) then kikkoVars.serialConsole else {});
  storageAuthErrors =
    if kikkoVars ? vmLib && (kikkoVars.vmLib ? validateStorageAndAuthConfig) then
      kikkoVars.vmLib.validateStorageAndAuthConfig kikkoVars
    else
      storagePlan.errors;

  hostConfig               = kikkoVars.host or {};
  hostKernelSpecEarly      = hostConfig.kernel or "hardened-lts";
  hostKernelToolchain      = hostConfig.kernelToolchain or "gcc";
  hostEnableHardenedPatchset = hostConfig.enableHardenedPatchset or true;
  hostMemoryAllocator      = hostConfig.memoryAllocator or "graphene-hardened-light";
  hostEnableWebcam         = hostConfig.enableWebcam or false;
  hostEnableIntelMei       = hostConfig.enableIntelMei or false;
  hostEnableKernelRust     = hostConfig.enableKernelRust or false;
  hostSysrqMask            = kikkoVars.sysrqMask or 0;
  hasAnyVm                 =
    ((kikkoVars.normalizedVms or []) ++ (kikkoVars.normalizedAppVms or [])) != []
    || (hostConfig.windowsKvm or false);
  isBalancedHostKernel =
    hostKernelSpecEarly == "balanced"
    || hostKernelSpecEarly == "hardened-balanced";
  isStockHostKernel =
    builtins.isString hostKernelSpecEarly
    && builtins.elem hostKernelSpecEarly [ "6.18" "lts" "6.12" "latest" "mainline" "zen" "xanmod" "rt" ];
  hasVfioPassthrough = lib.any
    (v: ((v.hardware or {}).vfioPci or []) != [])
    ((kikkoVars.normalizedVms or []) ++ (kikkoVars.normalizedAppVms or []));
  airgapHost          = kikkoVars.airgap or false;
  effectiveEnableWifi = (kikkoVars.enableWifi or true) && !airgapHost;
  hostDisableSmt     = hostConfig.disableSmt or false;
  bootMapper         = storagePlan.luksBoot.mapperName or "crypted-boot";
  rootMapper         = storagePlan.luksRoot.mapperName or "crypted-root";
  escapeSystemdUnit  = s: builtins.replaceStrings [ "-" ] [ "\\x2d" ] s;
  bootCryptUnit      = "systemd-cryptsetup@${escapeSystemdUnit bootMapper}.service";
  rootCryptUnit      = "systemd-cryptsetup@${escapeSystemdUnit rootMapper}.service";
  inherit (config.kikko.host) syncAndMirrorBootMetaScript;

  kconfig = import ./kconfig.nix { inherit lib; };
  inherit (kconfig)
    commonHardenedKconfig
    mkHostHardenedKconfig
    mkHostBalancedKconfig
    mkGuestVirtioHardenedKconfig
    guestVirtioHardenedKconfig
    guestVirtioDevFastKconfig
    guestVirtioCanHardenedKconfig
    guestVirtioGpuHardenedKconfig
    guestReHardwareKconfig;
  hostHasOutOfTreeKmods =
    storagePlan.filesystem == "bcachefs"
    || storagePlan.filesystem == "zfs"
    || builtins.elem ((hostConfig.gpu or {}).driver or "auto") [ "nvidia" "nvidia-open" ];
  hostKconfigInput = storagePlan // {
    disableBluetooth   = kikkoVars.disableBluetooth or true;
    disableThunderbolt = kikkoVars.disableThunderbolt or false;
    enableWifi         = effectiveEnableWifi;
    enableWebcam       = hostEnableWebcam;
    enableIntelMei     = hostEnableIntelMei;
    enableKernelRust   = hostEnableKernelRust;
    hasVfioPassthrough = hasVfioPassthrough;
    sysrqMask          = hostSysrqMask;
    hasOutOfTreeKmods  = hostHasOutOfTreeKmods;
  };
  hostHardenedKconfig = mkHostHardenedKconfig hostKconfigInput;
  hostBalancedKconfig = mkHostBalancedKconfig hostKconfigInput;

  falseBin = "${pkgs.coreutils}/bin/false";
  mkBlacklistBlock = mods:
    (lib.concatMapStringsSep "\n" (m: "blacklist ${m}") mods)
    + "\n"
    + (lib.concatMapStringsSep "\n" (m: "install ${m} ${falseBin}") mods);

  # Pure-Nix modprobe hardening configuration (eliminates Import-From-Derivation on `renderedEtcDir`)
  modprobeConfText = lib.concatStringsSep "\n\n" (
    [
      "# disable automatic conntrack ALG helpers & FireWire physical DMA\noptions nf_conntrack nf_conntrack_helper=0\noptions ohci1394 phys_dma=0"
    ]
    ++ lib.optional (!(isBalancedHostKernel || isStockHostKernel))
      ("# disable x86 MSR device exposure on strict-hardened Host\n" + mkBlacklistBlock [ "msr" ])
    ++ lib.optional (!(isBalancedHostKernel || hostEnableWebcam))
      ("# disable USB webcam driver by default\n" + mkBlacklistBlock [ "uvcvideo" ])
    ++ [
      ("# disable floppy drives\n" + mkBlacklistBlock [ "floppy" ])
      ("# disable beeping speakers\n" + mkBlacklistBlock [ "pcspkr" "snd_pcsp" ])
      ("# disable iTCO hardware watchdog"
        + lib.optionalString (!hostEnableIntelMei) " & Intel MEI (CSME management engine interface)"
        + "\n"
        + mkBlacklistBlock (
          [ "iTCO_wdt" ]
          ++ lib.optionals (!hostEnableIntelMei) [ "mei" "mei_me" "mei_hdcp" "mei_pxp" ]
        ))
      ("# disable firewire (DMA attack vector)\n" + mkBlacklistBlock [
        "firewire-core" "firewire_core" "firewire-ohci" "firewire_ohci"
        "firewire-sbp2" "firewire_sbp2" "ohci1394" "sbp2" "dv1394" "raw1394" "video1394"
      ])
    ]
    ++ lib.optional (kikkoVars.disableThunderbolt or false)
      ("# disable thunderbolt (DMA attack vector)\n" + mkBlacklistBlock [ "thunderbolt" ])
    ++ lib.optional (kikkoVars.disableBluetooth or true)
      ("# disable bluetooth\n" + mkBlacklistBlock [
        "bluetooth" "btusb" "btrtl" "btbcm" "btintel" "btmtk" "bnep" "rfcomm" "hidp"
      ])
    ++ lib.optional (!effectiveEnableWifi)
      ("# disable wireless networking (system.enableWifi = false or system.airgap = true)\n" + mkBlacklistBlock [
        "cfg80211" "mac80211" "iwlwifi" "iwlmvm" "iwldvm"
        "rtw88_core" "rtw89_core" "ath9k" "ath10k_core" "ath11k" "ath12k"
        "mt76" "brcmfmac" "b43" "bcm43xx"
      ])
    ++ [
      ("# disable uncommon network protocols\n" + mkBlacklistBlock [
        "dccp" "sctp" "rds" "tipc" "n-hdlc" "ax25" "netrom" "x25" "rose"
        "decnet" "econet" "af_802154" "ipx" "appletalk" "psnap" "p8023" "p8022" "can" "atm"
      ])
      ("# disable uncommon filesystems\n" + mkBlacklistBlock [
        "cifs" "cramfs" "freevxfs" "gfs2" "jffs2" "hfs" "hfsplus" "udf" "vivid"
      ])
    ]
  ) + "\n";

  tryAttr = set: attr:
    if builtins.isAttrs set && (set ? ${attr}) then
      let r = builtins.tryEval set.${attr}; in
      if r.success then r.value else null
    else
      null;

  # Base Linux 6.18 LTS kernel derivation:
  # Upstream Nixpkgs removed `linuxPackages_hardened` (2026-03-18, lack of maintenance),
  # so `resolveBaseHardenedLtsPackages` probes `linux_6_18_hardened` via `tryEval` and
  # resolves to `pkgs.linuxPackages_6_18` (`6.18.63`), onto which
  # `kernelsLib.mkWhittledHardenedLtsPackagesEx` applies Kikko's pinned upstream
  # `anthraxx/linux-hardened` patchset (`v6.18.63-hardened1`) and PlagueOS/KSPP Kconfig
  # hardening & compile-time module whittling (opt-out via `host.enableHardenedPatchset = false`).
  /**
    Base Linux 6.18 LTS kernel package set from `pkgs` (probing `linux_6_18_hardened`
    first via `builtins.tryEval` and resolving to `pkgs.linuxPackages_6_18`, onto
    which Kikko layers pinned `anthraxx/linux-hardened` + PlagueOS/KSPP Kconfig).

    # Type

    ```nix
    AttrSet
    ```
  */
  baseHardenedLtsPackages = kernelsLib.resolveBaseHardenedLtsPackages pkgs;

  /**
    Construct a `linuxPackagesFor` set atop `baseHardenedLtsPackages.kernel`
    overridden with the given `structuredExtraConfig` Kconfig attribute set,
    pinned `anthraxx/linux-hardened` patchset (`host.enableHardenedPatchset = true`),
    and optional `patchKconfigOverrides` (delegated to `lib/kernels.nix` so top-level
    `packages.x86_64-linux.kernel-*` and workstation builds yield byte-identical
    `.drvPath` hashes).

    # Type

    ```nix
    AttrSet -> AttrSet
    ```

    # Inputs

    `structuredExtraConfig`
    : Structured `lib.kernel` Kconfig attribute set (e.g. `hostHardenedKconfig` or `guestVirtioHardenedKconfig`).
  */
  mkWhittledHardenedLtsPackages = structuredExtraConfig:
    kernelsLib.mkWhittledHardenedLtsPackagesEx {
      inherit pkgs structuredExtraConfig;
      enableHardenedPatchset = hostEnableHardenedPatchset;
    };
  mkHostWhittledPackages = structuredExtraConfig: patchKconfigOverrides:
    kernelsLib.mkWhittledHardenedLtsPackagesEx {
      inherit pkgs structuredExtraConfig patchKconfigOverrides;
      toolchain              = hostKernelToolchain;
      enableHardenedPatchset = hostEnableHardenedPatchset;
    };
  mkGuestWhittledPackages = structuredExtraConfig: patchKconfigOverrides:
    kernelsLib.mkWhittledHardenedLtsPackagesEx {
      inherit pkgs structuredExtraConfig patchKconfigOverrides;
      toolchain              = "gcc";
      enableHardenedPatchset = hostEnableHardenedPatchset;
    };

  # 1. Whittled Host Hypervisor Kernel (`hardened-lts` on Host)
  /**
    Whittled Linux LTS (`linux-hardened` / `6.18` LTS) kernel package set built with `hostHardenedKconfig`.

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxPackages_hardened_lts_host = mkHostWhittledPackages hostHardenedKconfig {};

  # 1b. Balanced KSPP Host Hypervisor Kernel (`balanced` / `hardened-balanced`)
  /**
    Balanced KSPP Linux LTS kernel package set built with `hostBalancedKconfig`
    (retaining `DEBUG_FS`, `FTRACE`, `KPROBES`, `PROFILING`, `MAGIC_SYSRQ`, and UVC webcams).

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxPackages_balanced_lts_host = mkHostWhittledPackages hostBalancedKconfig kconfig.linuxHardenedPatchBalancedOverrides;

  # 2. Whittled `virtio`-Only Guest VM Kernel (`hardened-lts` strict App VM / `strictGuestKernel = true`)
  /**
    Whittled `virtio`-only Linux LTS (`linux-hardened` / `6.18` LTS) kernel package set built with `guestVirtioHardenedKconfig`.

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxPackages_hardened_lts_guest = mkGuestWhittledPackages guestVirtioHardenedKconfig kconfig.linuxHardenedPatchGuestStrictOverrides;

  # 2a. Whittled `virtio`-Only Lean Dev-Fast Sandbox Kernel (`strictGuestKernel = false` on dev Sandboxes)
  /**
    Lean `dev-fast` `virtio`-only Linux 6.18 LTS kernel package set built with
    `guestVirtioDevFastKconfig` for passwordless-root developer Sandboxes.

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxPackages_hardened_lts_guest_dev_fast = mkGuestWhittledPackages guestVirtioDevFastKconfig kconfig.linuxHardenedPatchGuestDevFastOverrides;

  # 2b. Whittled `virtio` + SocketCAN Guest VM Kernel (`domains.robotics = true` Guest VMs)
  /**
    Whittled `virtio` + virtual SocketCAN (`vcan`/`can_raw`) Linux LTS kernel package set
    built with `guestVirtioCanHardenedKconfig` selectively for `domains.robotics` VMs.

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxPackages_hardened_lts_guest_can = mkGuestWhittledPackages guestVirtioCanHardenedKconfig kconfig.linuxHardenedPatchGuestStrictOverrides;

  # 3. Whittled `virtio-gpu` Cross-Domain Guest VM Kernel (`gui.accel = "crosvm-gpu"` App VMs)
  /**
    Whittled Linux LTS (`linux-hardened` / `6.18` LTS) kernel package set built with `guestVirtioGpuHardenedKconfig`
    (enabling `DRM_VIRTIO_GPU` for `crosvm` cross-domain Wayland while keeping physical GPU drivers disabled).

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxPackages_hardened_lts_guest_gpu = mkGuestWhittledPackages guestVirtioGpuHardenedKconfig kconfig.linuxHardenedPatchGuestStrictOverrides;

  # 4. Opt-In Hardware Hacking & Exploit-Dev Guest VM Kernel (`kernel = "re-hardware"`)
  /**
    Opt-in `re-hardware` Linux 6.18 LTS Guest kernel package set built with
    `guestReHardwareKconfig` (USB xHCI, USB serial, mac80211, CAN, kprobes,
    ftrace, uprobes, profiling, debugfs, userfaultfd, and `LOCK_DOWN_KERNEL_FORCE_NONE`).

    # Type

    ```nix
    AttrSet
    ```
  */
  linuxPackages_re_hardware_guest = mkGuestWhittledPackages guestReHardwareKconfig kconfig.linuxHardenedPatchGuestReHardwareOverrides;

  # Kernel selector helper (`void-mklive -v` equivalent for Host & Guest VMs):
  # Accepts:
  #   - "hardened-lts" (default): Linux LTS + PlagueOS-style Kconfig
  #     (automatically selects `hostHardenedKconfig` on Host and `guestVirtioHardenedKconfig` on Guest VMs)
  #   - "hardened-lts-host" / "hardened-lts-guest": Explicit Host or Guest whittled Kconfig
  #   - "hardened" / "linux-hardened": Stock nixpkgs `pkgs.linuxPackages_hardened` (falling back to whittled LTS)
  #   - "lts" / "6.18": Stock Linux 6.18 LTS (`pkgs.linuxPackages_6_18`)
  #   - "6.12": Stock Linux 6.12 LTS (`pkgs.linuxPackages_6_12`)
  #   - "latest" / "mainline": `pkgs.linuxPackages_latest`
  #   - "zen" / "xanmod" / "rt"
  #   - Or a custom function `pkgs: ...` / kernelPackages attribute set.
  /**
    Resolve a Kikko kernel specification (`"hardened-lts"`, `"lts"`, `"6.18"`, `"hardened"`,
    `"latest"`, `"zen"`, `pkgs: ...`, or an explicit `linuxPackages` attrset) for
    either `"host"` or `"guest"` role.

    # Type

    ```nix
    String -> (String | (AttrSet -> AttrSet) | AttrSet | null) -> AttrSet
    ```

    # Inputs

    `role`
    : Target role (`"host"` or `"guest"`), selecting `hostHardenedKconfig` vs. `guestVirtioHardenedKconfig` when `kernelSpec` is `"hardened-lts"`.

    `kernelSpec`
    : Kernel selector string, `pkgs -> linuxPackages` function, or `linuxPackages` attrset.
  */
  resolveKernelPackagesFor = role: kernelSpec:
    if kernelSpec == null || kernelSpec == "hardened-lts" || kernelSpec == "default" then
      (if role == "guest-gpu" then linuxPackages_hardened_lts_guest_gpu
       else if role == "guest-can" then linuxPackages_hardened_lts_guest_can
       else if role == "guest" then linuxPackages_hardened_lts_guest
       else linuxPackages_hardened_lts_host)
    else if kernelSpec == "hardened-lts-host" then
      linuxPackages_hardened_lts_host
    else if kernelSpec == "balanced" || kernelSpec == "hardened-balanced" then
      linuxPackages_balanced_lts_host
    else if kernelSpec == "hardened-lts-guest" then
      linuxPackages_hardened_lts_guest
    else if kernelSpec == "hardened-lts-guest-can" then
      linuxPackages_hardened_lts_guest_can
    else if kernelSpec == "hardened-lts-guest-gpu" then
      linuxPackages_hardened_lts_guest_gpu
    else if kernelSpec == "re-hardware" || kernelSpec == "hardened-lts-guest-re-hardware" then
      linuxPackages_re_hardware_guest
    else if kernelSpec == "6.18" || kernelSpec == "lts" then
      pkgs.linuxPackages_6_18 or pkgs.linuxPackages_6_12
    else if kernelSpec == "6.12" then
      pkgs.linuxPackages_6_12
    else if kernelSpec == "latest" || kernelSpec == "mainline" then
      pkgs.linuxPackages_latest
    else if kernelSpec == "hardened" || kernelSpec == "linux-hardened" then
      let h = tryAttr pkgs "linuxPackages_hardened"; in
      if h != null then h
      else (if role == "guest-gpu" then linuxPackages_hardened_lts_guest_gpu
            else if role == "guest-can" then linuxPackages_hardened_lts_guest_can
            else if role == "guest" then linuxPackages_hardened_lts_guest
            else linuxPackages_hardened_lts_host)
    else if kernelSpec == "zen" || kernelSpec == "linux-zen" then
      pkgs.linuxPackages_zen
    else if kernelSpec == "xanmod" || kernelSpec == "linux-xanmod" then
      pkgs.linuxPackages_xanmod_latest or pkgs.linuxPackages_xanmod or pkgs.linuxPackages_6_12
    else if kernelSpec == "rt" || kernelSpec == "linux-rt" then
      pkgs.linuxPackages_rt_latest or pkgs.linuxPackages_6_12
    else if builtins.isString kernelSpec && pkgs ? ${"linuxPackages_${builtins.replaceStrings ["." "-"] ["_" "_"] kernelSpec}"} then
      pkgs.${"linuxPackages_${builtins.replaceStrings ["." "-"] ["_" "_"] kernelSpec}"}
    else if builtins.isFunction kernelSpec then
      kernelSpec pkgs
    else if builtins.isAttrs kernelSpec then
      kernelSpec
    else
      throw "Kikko: Unsupported kernel specification '${toString kernelSpec}'.";

  /**
    Resolve a kernel specification for the Host hypervisor (`resolveKernelPackagesFor "host"`).

    # Type

    ```nix
    (String | (AttrSet -> AttrSet) | AttrSet | null) -> AttrSet
    ```
  */
  resolveHostKernelPackages  = resolveKernelPackagesFor "host";

  /**
    Resolve a kernel specification for a Guest VM (`resolveKernelPackagesFor "guest"`).

    # Type

    ```nix
    (String | (AttrSet -> AttrSet) | AttrSet | null) -> AttrSet
    ```
  */
  resolveGuestKernelPackages = resolveKernelPackagesFor "guest";

  /**
    Resolve a kernel specification for a `domains.robotics` SocketCAN Guest VM (`resolveKernelPackagesFor "guest-can"`).

    # Type

    ```nix
    (String | (AttrSet -> AttrSet) | AttrSet | null) -> AttrSet
    ```
  */
  resolveGuestCanKernelPackages = resolveKernelPackagesFor "guest-can";

  /**
    Resolve a kernel specification for a `virtio-gpu` Cross-Domain App VM (`resolveKernelPackagesFor "guest-gpu"`).

    # Type

    ```nix
    (String | (AttrSet -> AttrSet) | AttrSet | null) -> AttrSet
    ```
  */
  resolveGuestGpuKernelPackages = resolveKernelPackagesFor "guest-gpu";

  /**
    Resolve a Guest VM kernel package set for a normalized `vmSpec`, composing
    orthogonal whittled Kconfig capabilities (`enableCan` for `domains.robotics`,
    `enableGpu` for `gui.accel = "crosvm-gpu"`, `enableWineLdt` for `gui.windows.enable`,
    and `disableIpv6`) cleanly while memoizing the standard headless, CAN, and GPU sets.

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  resolveGuestKernelForSpec = vmSpec:
    let
      kernelSpec    = vmSpec.kernel or "hardened-lts";
      enableCan     = (vmSpec.domains or {}).robotics or false;
      enableGpu     = ((vmSpec.gui or {}).accel or "waypipe") == "crosvm-gpu";
      enableWineLdt = ((vmSpec.gui or {}).windows or {}).enable or false;
      strictGuest   = (vmSpec.isAppVm or false) || (vmSpec.strictGuestKernel or false);
      usesWhittledDefault =
        kernelSpec == null
        || kernelSpec == "hardened-lts"
        || kernelSpec == "default"
        || ((kernelSpec == "hardened" || kernelSpec == "linux-hardened") && (tryAttr pkgs "linuxPackages_hardened" == null));
    in
    if kernelSpec == "re-hardware" || kernelSpec == "hardened-lts-guest-re-hardware" then
      linuxPackages_re_hardware_guest
    else if usesWhittledDefault then
      if !strictGuest && !enableCan && !enableGpu && !enableWineLdt then
        linuxPackages_hardened_lts_guest_dev_fast
      else if strictGuest && !enableCan && !enableGpu && !enableWineLdt then
        linuxPackages_hardened_lts_guest
      else if strictGuest && enableCan && !enableGpu && !enableWineLdt then
        linuxPackages_hardened_lts_guest_can
      else if strictGuest && !enableCan && enableGpu && !enableWineLdt then
        linuxPackages_hardened_lts_guest_gpu
      else
        mkGuestWhittledPackages
          (mkGuestVirtioHardenedKconfig {
            inherit enableCan enableGpu enableWineLdt strictGuest;
          })
          (if strictGuest then kconfig.linuxHardenedPatchGuestStrictOverrides
           else kconfig.linuxHardenedPatchGuestDevFastOverrides)
    else
      resolveKernelPackagesFor
        (if enableGpu then "guest-gpu" else if enableCan then "guest-can" else "guest")
        kernelSpec;

  /**
    Alias for `resolveGuestKernelPackages`.

    # Type

    ```nix
    (String | (AttrSet -> AttrSet) | AttrSet | null) -> AttrSet
    ```
  */
  resolveKernelPackages      = resolveGuestKernelPackages;

  hostKernelSpec = hostConfig.kernel or "hardened-lts";
  rawPinnedKernelPackages = resolveHostKernelPackages hostKernelSpec;
  zfsKmodAttr =
    let z = tryAttr pkgs "zfs"; in
    if builtins.isAttrs z && builtins.isString (z.kernelModuleAttribute or null) then
      z.kernelModuleAttribute
    else
      "zfs_2_4";
  zfsKmodCandidate =
    let c1 = tryAttr rawPinnedKernelPackages zfsKmodAttr; in
    if c1 != null then c1 else tryAttr rawPinnedKernelPackages "zfs";
  zfsNeedsStockLtsFallback =
    storagePlan.filesystem == "zfs"
    && (
      zfsKmodCandidate == null
      || ((zfsKmodCandidate.meta or {}).broken or false)
    );
  /**
    Resolved Linux `kernelPackages` set pinned for the Host hypervisor (`kikkoVars.host.kernel`),
    automatically falling back to `linuxPackages_6_18` when `storage.filesystem == "zfs"` and
    OpenZFS is marked incompatible with the selected hardened kernel in `nixpkgs`.

    # Type

    ```nix
    AttrSet
    ```
  */
  pinnedKernelPackages =
    if zfsNeedsStockLtsFallback then (pkgs.linuxPackages_6_18 or pkgs.linuxPackages_6_12) else rawPinnedKernelPackages;

  # True when using Kikko's whittled Kconfig (`MODULE_SIG = y`, `MODULE_SIG_ALL = y`,
  # `MODULE_SIG_FORCE = n`), where in-tree `.ko` modules are auto-signed and out-of-tree
  # kmods defer Lockdown LSM latch until `kikko-kernel-lockdown.service`.
  isWhittledHardenedKernel =
    !zfsNeedsStockLtsFallback
    && (
      hostKernelSpec == null
      || hostKernelSpec == "hardened-lts"
      || hostKernelSpec == "hardened-lts-host"
      || hostKernelSpec == "balanced"
      || hostKernelSpec == "hardened-balanced"
      || hostKernelSpec == "default"
    );

  # Stock Nixpkgs `linuxPackages_6_18` builds with `CONFIG_SECURITY_LOCKDOWN_LSM=n`, so
  # `/sys/kernel/security/lockdown` does not exist on Phase-1, Stage-2a, or stock-6.18 boots.
  # Only enable fail-closed `kikko-kernel-lockdown.service` when Lockdown LSM is compiled in.
  kernelHasLockdown =
    isWhittledHardenedKernel
    || ((((pinnedKernelPackages.kernel.configfile or {}).structuredConfig or {}).SECURITY_LOCKDOWN_LSM or {}).tristate or "n") == "y"
    || hostKernelSpec == "hardened"
    || hostKernelSpec == "linux-hardened";

  usesHardenedPatchset =
    hostEnableHardenedPatchset
    && (isWhittledHardenedKernel || hostKernelSpec == "hardened" || hostKernelSpec == "linux-hardened");

  # Future-proof detection of in-tree vs. out-of-tree `bcachefs`:
  # Inspects the selected kernel's source tree for `fs/bcachefs` (present in 6.7..6.16,
  # absent in 6.17+ and future LTS releases). When absent from the kernel tree, Kikko
  # automatically pulls in the out-of-tree `config.boot.kernelPackages.bcachefs` module.
  # Pure version-based detection of in-tree (< 6.17) vs. out-of-tree (6.17+) `bcachefs`
  # (avoids Import-From-Derivation against `kernel.src` tarball FODs during pure flake eval).
  hasInTreeBcachefs =
    !(lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.17");

  luksAllCiphers = [ (storagePlan.luksRoot.cipher or "") (storagePlan.luksBoot.cipher or "") ];
  luksAllHashes  = [ (storagePlan.luksRoot.hash   or "") (storagePlan.luksBoot.hash   or "") ];
  extraLuksCryptoModules =
    lib.optional (lib.any (c: lib.hasInfix "essiv" c) luksAllCiphers) "essiv"
    ++ lib.optional (builtins.elem "blake2b-512" luksAllHashes) "blake2b_generic"
    ++ lib.optional (builtins.elem "blake2s-256" luksAllHashes) "blake2s_generic"
    ++ lib.optional (builtins.elem "whirlpool"   luksAllHashes) "wp512"
    ++ lib.optional (builtins.elem "ripemd160"   luksAllHashes) "rmd160";

  extraSysctlOverrides = hostConfig.extraSysctl or {};
  kikkoDefaultSysctl =
    let
      disableIpv6      = kikkoVars.disableIpv6      or true;
      strictOvercommit = kikkoVars.strictOvercommit or false;
      fileMax          = kikkoVars.fileMax          or 2097152;
      sysrqMask        = kikkoVars.sysrqMask        or 0;
      swappiness       = kikkoVars.swappiness       or 100;
      rawDefaults = {
        "dev.tty.ldisc_autoload"                   = 0;
        "fs.suid_dumpable"                         = 0;
        "fs.protected_hardlinks"                   = 1;
        "fs.protected_symlinks"                    = 1;
        "fs.protected_fifos"                       = 2;
        "fs.protected_regular"                     = 2;
        "fs.file-max"                              = fileMax;
        "kernel.kptr_restrict"                    = if isBalancedHostKernel then 1 else 2;
        "kernel.dmesg_restrict"                    = 1;
        "-kernel.io_uring_disabled"                = 2;
        "kernel.printk"                            = "3 3 3 3";
        "kernel.unprivileged_bpf_disabled"         = 1;
        "kernel.perf_cpu_time_max_percent"         = if isBalancedHostKernel then 25 else 1;
        "kernel.perf_event_max_sample_rate"        = if isBalancedHostKernel then 100000 else 1;
        # Prefix with `-` so `systemd-sysctl` succeeds cleanly when PROFILING=n or stock mainline max=2;
        # `anthraxx/linux-hardened` adds level 3 (`SECURITY_PERF_EVENTS_RESTRICT`) blocking all unprivileged perf_event_open.
        "-kernel.perf_event_paranoid"              = if isBalancedHostKernel then 1 else if usesHardenedPatchset then 3 else 2;
        "kernel.yama.ptrace_scope"                 = 1;
        "-kernel.kexec_load_disabled"              = 1;
        "-kernel.sysrq"                            = sysrqMask;
        "-kernel.core_pattern"                     = "|${falseBin}";
        "kernel.core_uses_pid"                     = 1;
        "kernel.pid_max"                           = 4194304;
        "kernel.msgmnb"                            = 65535;
        "kernel.msgmax"                            = 65535;
        "net.core.bpf_jit_harden"                  = 2;
        "-net.core.default_qdisc"                  = "fq";
        "net.core.somaxconn"                       = 8192;
        "net.core.netdev_max_backlog"              = 16384;
        "-net.ipv4.tcp_congestion_control"         = "bbr";
        "net.ipv4.tcp_ecn"                         = 0;
        "net.ipv4.tcp_fastopen"                    = 3;
        "net.ipv4.tcp_syncookies"                  = 1;
        "net.ipv4.tcp_syn_retries"                 = 5;
        "net.ipv4.tcp_synack_retries"              = 3;
        "net.ipv4.tcp_max_syn_backlog"             = 8192;
        "net.ipv4.tcp_rfc1337"                     = 1;
        "net.ipv4.conf.all.rp_filter"              = 1;
        "net.ipv4.conf.default.rp_filter"          = 1;
        "net.ipv4.conf.all.accept_redirects"       = 0;
        "net.ipv4.conf.default.accept_redirects"   = 0;
        "net.ipv4.conf.all.secure_redirects"       = 0;
        "net.ipv4.conf.default.secure_redirects"   = 0;
        "net.ipv4.conf.all.send_redirects"         = 0;
        "net.ipv4.conf.default.send_redirects"     = 0;
        "net.ipv4.conf.all.accept_source_route"    = 0;
        "net.ipv4.conf.default.accept_source_route"= 0;
        "net.ipv4.conf.all.log_martians"           = 1;
        "net.ipv4.conf.default.log_martians"       = 1;
        "net.ipv4.icmp_echo_ignore_broadcasts"     = 1;
        "net.ipv4.icmp_ignore_bogus_error_responses" = 1;
        "net.ipv4.tcp_tw_reuse"                    = 1;
        "net.ipv4.tcp_slow_start_after_idle"       = 0;
        "net.ipv4.tcp_no_metrics_save"             = 1;
        "net.ipv4.tcp_moderate_rcvbuf"             = 1;
        # RFC 7323 timestamps are required for `tcp_tw_reuse = 1`, BBR RTT estimation, and PAWS
        "net.ipv4.tcp_timestamps"                  = 1;
        "net.ipv4.tcp_mtu_probing"                 = 1;
        "net.ipv4.tcp_base_mss"                    = 1024;
        "net.ipv4.tcp_window_scaling"              = 1;
        "vm.mmap_min_addr"                         = 65536;
        "vm.max_map_count"                         = 1048576;
        "vm.mmap_rnd_bits"                         = 32;
        "vm.mmap_rnd_compat_bits"                  = 16;
        "vm.min_free_kbytes"                       = 131072;
        "vm.dirty_background_ratio"                = 5;
        "vm.dirty_ratio"                           = 10;
        "-vm.unprivileged_userfaultfd"             = 0;
        "vm.swappiness"                            = swappiness;
      }
      // lib.optionalAttrs usesHardenedPatchset {
        # `anthraxx/linux-hardened` sysctls (emitted only when the patchset is active so stock
        # 6.18 / opt-out boots stay clean):
        # - `kernel.unprivileged_userns_clone`: locked to `0` on VM-less Hosts (`!hasAnyVm`);
        #   set to `1` on Hosts running VMs because unprivileged `kikko-vm-<uid>` `virtiofsd
        #   --sandbox=namespace` and `passt` helpers call `unshare(CLONE_NEWUSER)` to pivot_root
        #   and isolate themselves without `CAP_SYS_ADMIN` (unprivileged overlayfs mounts stay
        #   compiled out via `CONFIG_OVERLAY_FS_UNPRIVILEGED=n`).
        "-kernel.unprivileged_userns_clone"        = if hasAnyVm then 1 else 0;
        "-kernel.tiocsti_restrict"                 = 1;
        "-kernel.device_sidechannel_restrict"      = 1;
        "-net.ipv4.tcp_simult_connect"             = 0;
      }
      // lib.optionalAttrs disableIpv6 {
        "-net.ipv6.conf.all.disable_ipv6"          = 1;
        "-net.ipv6.conf.default.disable_ipv6"      = 1;
        "-net.ipv6.conf.lo.disable_ipv6"           = 1;
      }
      // lib.optionalAttrs (!disableIpv6) {
        "-net.ipv6.conf.all.accept_redirects"      = 0;
        "-net.ipv6.conf.default.accept_redirects"  = 0;
        "-net.ipv6.conf.all.accept_source_route"   = 0;
        "-net.ipv6.conf.default.accept_source_route" = 0;
        "-net.ipv6.conf.all.max_desync_factor"     = 160;
        "-net.ipv6.conf.default.max_desync_factor" = 160;
      }
      // lib.optionalAttrs strictOvercommit {
        "vm.overcommit_memory"                     = 2;
        "vm.oom_kill_allocating_task"              = 1;
        "vm.overcommit_ratio"                      = 97;
      };
      filteredDefaults =
        lib.filterAttrs (k: _:
          !(extraSysctlOverrides ? ${k})
          && !(extraSysctlOverrides ? ${lib.removePrefix "-" k})
        ) rawDefaults;
      # For every `-`-prefixed optional sysctl (e.g. `-kernel.core_pattern` or
      # `-net.ipv6.conf.all.disable_ipv6`), explicitly suppress the unprefixed
      # NixOS `mkDefault` key (`null`) so `60-nixos.conf` does not emit a second
      # unprefixed entry later in ASCII sort order (which would revert core_pattern
      # or cause `systemd-sysctl.service` to fail when CONFIG_IPV6=n / CONFIG_KEXEC=n).
      suppressedUnprefixed = builtins.listToAttrs (
        lib.concatMap (k:
          if lib.hasPrefix "-" k then
            let plain = lib.removePrefix "-" k; in
            lib.optional (!(extraSysctlOverrides ? ${plain}) && !(filteredDefaults ? ${plain})) {
              name  = plain;
              value = null;
            }
          else
            []
        ) (builtins.attrNames filteredDefaults)
      );
    in
    lib.mapAttrs (_: lib.mkOverride 950) (filteredDefaults // suppressedUnprefixed);
in
{
  /**
    Shared kernel library exports published under `config.kikko.kernel`
    (`commonHardenedKconfig`, `hostHardenedKconfig`, `guestVirtioHardenedKconfig`,
    `linuxPackages_hardened_lts_host`, `linuxPackages_hardened_lts_guest`,
    `resolveKernelPackagesFor`, `resolveHostKernelPackages`,
    `resolveGuestKernelPackages`, `resolveGuestKernelForSpec`,
    `resolveKernelPackages`, and `pinnedKernelPackages`).

    # Type

    ```nix
    AttrSet
    ```
  */
  kikko.kernel = {
    inherit
      mkHostHardenedKconfig
      hostHardenedKconfig
      guestVirtioHardenedKconfig
      guestVirtioCanHardenedKconfig
      guestVirtioGpuHardenedKconfig
      resolveGuestKernelPackages
      resolveGuestCanKernelPackages
      resolveGuestGpuKernelPackages
      resolveGuestKernelForSpec;
  };

  #############################################################################
  # 0. KERNEL, CPU VENDOR & GRUB2 SUPERUSER HASH ASSERTIONS
  #############################################################################
  assertions = [
    {
      assertion = lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.12.4";
      message = "Selected Linux kernel (${config.boot.kernelPackages.kernel.version}) must be >= 6.12.4.";
    }
    {
      assertion = builtins.elem cpuVendor [ "intel" "amd" "auto" ];
      message = "kikko.nix `system.cpuVendor` must be \"intel\", \"amd\", or \"auto\" (got \"${toString cpuVendor}\").";
    }
    {
      # Upstream Limine intentionally implements zero user/superuser password-hash directives
      # (locking interactive editing via `enableEditor = false` + BLAKE2b `enrollConfig = true`),
      # so `system.grubPasswordHash` is required strictly when `storage.boot.loader == "grub"`.
      assertion =
        storagePlan.boot.isLimine
        || (
          (builtins.isString grubPasswordHash)
          && (builtins.match "^grub\\.pbkdf2\\.sha512\\.[0-9]+\\.[0-9A-Fa-f]+\\.[0-9A-Fa-f]+$" grubPasswordHash != null)
        );
      message = ''
        kikko.nix `system.grubPasswordHash` is empty or malformed (required when `storage.boot.loader = "grub"`).
        Generate a GRUB2 PBKDF2-SHA512 bootloader password hash before bootstrapping or rebuilding:
          nix --extra-experimental-features "nix-command flakes" shell nixpkgs#grub2 -c grub-mkpasswd-pbkdf2
        Then paste the `grub.pbkdf2.sha512.10000...` string into `system.grubPasswordHash` in `kikko.nix`
        (or switch to `storage.boot.loader = "limine"` with `boot.encryption = "none"`).
      '';
    }
    {
      assertion = storageAuthErrors == [];
      message = "Kikko pre-bootstrap validation failed in `kikko.nix`:\n  - "
        + lib.concatStringsSep "\n  - " storageAuthErrors;
    }
    {
      assertion = !((kikkoVars.strictOvercommit or false) && lib.hasPrefix "graphene-hardened" hostMemoryAllocator);
      message = "system.strictOvercommit = true (vm.overcommit_memory = 2) is incompatible with host.memoryAllocator = \"${hostMemoryAllocator}\" (GrapheneOS hardened_malloc reserves large PROT_NONE guard arenas). Set host.memoryAllocator = \"scudo\" or \"libc\", or set system.strictOvercommit = false.";
    }
    {
      assertion = !(hostKernelToolchain == "clang-cfi" && hostHasOutOfTreeKmods);
      message = "host.kernelToolchain = \"clang-cfi\" (Clang ThinLTO + CONFIG_CFI KCFI) is incompatible with out-of-tree Host kernel modules (filesystem = \"${storagePlan.filesystem}\", gpu.driver = \"${(hostConfig.gpu or {}).driver or "auto"}\") due to Clang LTO/KCFI ABI mismatches. Pair \"clang-cfi\" with an in-tree filesystem (\"btrfs\", \"ext4\", or \"xfs\") and open-source GPU drivers, or use host.kernelToolchain = \"gcc\".";
    }
    {
      assertion = !(hostKernelToolchain == "clang-cfi" && hostEnableKernelRust);
      message = "host.enableKernelRust = true conflicts with host.kernelToolchain = \"clang-cfi\" (Linux 6.18 CONFIG_RUST requires !LTO when DEBUG_INFO_BTF=y is enabled in Nixpkgs common-config.nix). Choose either host.enableKernelRust = true with host.kernelToolchain = \"gcc\", or host.kernelToolchain = \"clang-cfi\" with host.enableKernelRust = false.";
    }
    {
      assertion = !(hostKernelToolchain == "clang-cfi" && !isWhittledHardenedKernel);
      message = "host.kernelToolchain = \"clang-cfi\" only applies to Kikko's whittled kernels (\"hardened-lts\" or \"balanced\"); kernel \"${toString hostKernelSpec}\" would silently ignore Clang ThinLTO + KCFI. Switch host.kernel to \"hardened-lts\"/\"balanced\" or set host.kernelToolchain = \"gcc\".";
    }
  ];

  #############################################################################
  # 1. BOOTLOADER (`grub` | `limine`), SYSTEMD STAGE-1 INITRD & STORAGE UNLOCK
  #############################################################################
  boot.loader.grub =
    {
      enable = !storagePlan.boot.isLimine;
    }
    // lib.optionalAttrs (!storagePlan.boot.isLimine) {
      # Pin GRUB BIOS stage (`EF02`) strictly to `bootDisk` when `usesSeparateBootDisk = true`
      # so `grub-install` never overwrites LBA 0 of partitionless raw-ciphertext `targetDisk`!
      devices = lib.mkDefault [
        (if storagePlan.usesSeparateBootDisk then storagePlan.bootDisk else storagePlan.targetDisk)
      ];
      configurationLimit    = storagePlan.boot.maxGenerations;
      enableCryptodisk      = storagePlan.boot.hasGrubLuks;
      efiSupport            = true;
      efiInstallAsRemovable = true;
      # Kikko hardening: optional RS-232/IPMI serial terminal + PBKDF2-authenticated GRUB2 superuser
      extraConfig =
        lib.optionalString (serialConsoleCfg.host or false) ''
          serial --unit=${toString serialConsoleCfg.hostUnit} --speed=${toString serialConsoleCfg.hostBaud} --word=8 --parity=no --stop=1
          terminal_input console serial
          terminal_output console serial
        ''
        + ''
          set superusers="${grubUser}"
        ''
        + lib.optionalString (grubPasswordHash != "") ''
          password_pbkdf2 ${grubUser} ${grubPasswordHash}
        '';
      extraInstallCommands = ''
        "${syncAndMirrorBootMetaScript}" || true
      '';
    };

  boot.loader.limine = lib.optionalAttrs storagePlan.boot.isLimine {
    enable                  = true;
    efiSupport              = true;
    efiInstallAsRemovable   = true;
    biosSupport             = storagePlan.boot.limine.biosSupport;
    biosDevice              =
      if storagePlan.boot.limine.biosSupport then
        (if storagePlan.usesSeparateBootDisk then storagePlan.bootDisk else storagePlan.targetDisk)
      else
        "nodev";
    partitionIndex          = if storagePlan.boot.limine.biosSupport then 1 else null;
    maxGenerations          = storagePlan.boot.maxGenerations;
    enableEditor            = storagePlan.boot.limine.enableEditor;
    enrollConfig            = lib.mkDefault storagePlan.boot.limine.enrollConfig;
    panicOnChecksumMismatch = lib.mkDefault storagePlan.boot.limine.panicOnChecksumMismatch;
    secureBoot = {
      enable           = storagePlan.boot.limine.secureBoot;
      autoGenerateKeys = storagePlan.boot.limine.secureBoot;
    };
    style = {
      backdrop = "000000";
      graphicalTerminal = {
        background       = "00000000";
        foreground       = "d0d0d0";
        brightForeground = "ffffff";
        palette          = "000000;808080;a0a0a0;b0b0b0;909090;a8a8a8;c0c0c0;d0d0d0";
        brightPalette    = "505050;989898;b8b8b8;c8c8c8;a8a8a8;c0c0c0;e0e0e0;ffffff";
      };
    };
    extraConfig =
      ''
        interface_branding: Kikko Hypervisor
      ''
      + lib.optionalString (serialConsoleCfg.host or false) ''
        serial: yes
        serial_baudrate: ${toString serialConsoleCfg.hostBaud}
      '';
  };

  boot.loader.efi.efiSysMountPoint = storagePlan.boot.efiMountPoint;
  boot.loader.efi.canTouchEfiVariables = false;

  # Fast, space-efficient Stage-1 zstd compression (`-3 -T0` builds in seconds vs `-19` minutes/GB RAM)
  boot.initrd.compressor     = "zstd";
  boot.initrd.compressorArgs = [ "-3" "-T0" ];

  # Systemd Stage-1 initrd enables declarative `systemd-cryptsetup` (`systemd-cryptenroll`
  # TPM2 / TPM2+PIN / FIDO2 tokens), cycle-free Stage-1 `/boot` mounting for detached LUKS
  # headers (`conflicts = [ "initrd-switch-root.target" ]`), and uniform multi-filesystem early boot.
  boot.initrd.systemd = {
    enable = true;
    # Never drop to an unauthenticated Stage-1 root shell on mount/unlock failure
    emergencyAccess = false;
    tpm2.enable =
      storagePlan.unlock.usesCryptenroll
      && storagePlan.unlock.cryptenroll.method != "fido2";
    # Stage-1 service ordering:
    # - Detached LUKS header uses native `crypttab(5)` `header=/kikko-root-luks.hdr:<dev>`
    #   so `systemd-cryptsetup-generator` mounts/unmounts the header volume transiently
    #   without a persistent Stage-1 `boot.mount` colliding with `initrd-switch-root.target`.
    #   When `/boot` itself is encrypted (`grub-luks1`/`grub-luks2`), order `rootCryptUnit`
    #   strictly after `bootCryptUnit`.
    # - Ensure Stage-1 `zfs-import-<pool>` waits for LUKS unlock before polling the pool.
    services =
      (lib.optionalAttrs (storagePlan.detachedHeader && storagePlan.boot.hasGrubLuks) {
        ${lib.removeSuffix ".service" rootCryptUnit} = {
          overrideStrategy = "asDropin";
          after    = [ bootCryptUnit ];
          requires = [ bootCryptUnit ];
        };
      })
      // (lib.optionalAttrs (storagePlan.filesystem == "zfs" && storagePlan.encryption.hasLuks) {
        "zfs-import-${storagePlan.zfs.poolName}" = {
          after    = [ "cryptsetup.target" ];
          requires = [ "cryptsetup.target" ];
        };
      });
  };

  # Embed /etc/secrets/initrd/luks.key into Stage-1 initrd only when keyfile chaining is active.
  # CRITICAL: Keep the right-hand side as a quoted string ("/etc/...") rather than a
  # Nix path literal so the keyfile is appended at install time and NEVER copied into /nix/store!
  boot.initrd.secrets = lib.optionalAttrs storagePlan.unlock.needsInitrdKeyfile {
    "/etc/secrets/initrd/luks.key" = "/etc/secrets/initrd/luks.key";
  };

  boot.initrd.luks.devices =
    let
      cryptenrollOpts =
        if !storagePlan.unlock.usesCryptenroll then []
        else if storagePlan.unlock.cryptenroll.method == "tpm2" then [ "tpm2-device=auto" ]
        else if storagePlan.unlock.cryptenroll.method == "tpm2+pin" then [ "tpm2-device=auto" "tpm2-pin=yes" ]
        else [ "fido2-device=auto" ];
      bootLuksDev =
        if storagePlan.usesSeparateBootDisk then
          "/dev/disk/by-partlabel/disk-boot-luks_boot"
        else
          "/dev/disk/by-partlabel/disk-main-luks_boot";
      rootLuksDev =
        if storagePlan.detachedHeader then
          storagePlan.targetDisk
        else
          "/dev/disk/by-partlabel/disk-main-luks_root";
      detachedBootDevPath =
        if storagePlan.boot.isLimine then
          "/dev/disk/by-partlabel/disk-boot-esp"
        else if storagePlan.boot.hasGrubLuks then
          "/dev/mapper/${bootMapper}"
        else
          "/dev/disk/by-partlabel/disk-boot-boot";
    in
    (lib.optionalAttrs (!storagePlan.boot.isUnified && storagePlan.boot.hasGrubLuks) {
      ${bootMapper} = {
        device  = lib.mkDefault bootLuksDev;
        keyFile = "/etc/secrets/initrd/luks.key";
      };
    })
    // (lib.optionalAttrs storagePlan.encryption.hasLuks {
      ${rootMapper} =
        {
          device           = lib.mkDefault rootLuksDev;
          bypassWorkqueues = !storagePlan.boot.isUnified;
        }
        // lib.optionalAttrs storagePlan.unlock.enrollsKeyInRoot {
          keyFile = "/etc/secrets/initrd/luks.key";
        }
        // lib.optionalAttrs storagePlan.detachedHeader {
          # Native `crypttab(5)` `header=<relpath>:<device>` syntax lets
          # `systemd-cryptsetup-generator` transiently mount and unmount the header volume.
          header = lib.mkForce "/kikko-root-luks.hdr:${detachedBootDevPath}";
        }
        // lib.optionalAttrs (cryptenrollOpts != []) {
          crypttabExtraOpts = cryptenrollOpts;
        };
    });

  networking = lib.optionalAttrs (storagePlan.filesystem == "zfs" && storagePlan.zfs.hostId != null) {
    hostId = storagePlan.zfs.hostId;
  };
  boot.zfs = lib.optionalAttrs (storagePlan.filesystem == "zfs") {
    forceImportRoot = false;
  };
  services.btrfs.autoScrub = lib.mkIf (storagePlan.filesystem == "btrfs") {
    enable      = true;
    interval    = "monthly";
    fileSystems = [ "/" ];
  };
  environment.etc."lvm/lvm.conf" = lib.mkIf (storagePlan.lvm.enable && storagePlan.lvm.thinPool) {
    text = ''
      activation/thin_pool_autoextend_threshold = 80
      activation/thin_pool_autoextend_percent = 20
    '';
  };

  boot.kernelPackages           = pinnedKernelPackages;
  boot.kernelPatches            = kikkoVars.vmLib.normalizeKernelPatches (hostConfig.kernelPatches or []);
  boot.supportedFilesystems     = [ storagePlan.filesystem ];
  boot.initrd.supportedFilesystems = lib.unique (
    [ storagePlan.filesystem ]
    ++ lib.optional (!storagePlan.boot.isUnified && !storagePlan.boot.isLimine) "ext4"
    ++ lib.optional (storagePlan.detachedHeader && storagePlan.boot.isLimine) "vfat"
  );
  boot.initrd.availableKernelModules =
    lib.optionals isPortable [
      "xhci_pci" "ehci_pci" "ohci_pci" "ahci" "nvme"
      "usb_storage" "uas" "sd_mod" "sr_mod"
      "rtsx_pci_sdmmc" "mmc_block"
      "virtio_pci" "virtio_blk" "virtio_scsi" "vmd"
    ]
    ++ lib.optionals (storagePlan.filesystem == "btrfs") [ "btrfs" "crc32c" "xxhash_generic" "zstd_compress" "zstd_decompress" ]
    ++ lib.optionals storagePlan.lvm.enable [ "dm-mod" ]
    ++ lib.optionals (storagePlan.lvm.enable && storagePlan.lvm.thinPool) [ "dm-snapshot" "dm-thin-pool" ]
    ++ lib.optionals storagePlan.usesSeparateBootDisk [ "uas" "usb_storage" "sd_mod" ]
    ++ lib.optionals (storagePlan.detachedHeader && storagePlan.boot.isLimine) [ "vfat" "nls_cp437" "nls_iso8859-1" ]
    ++ lib.optionals (storagePlan.unlock.usesCryptenroll && storagePlan.unlock.cryptenroll.method == "fido2") [ "usbhid" "hid-generic" ]
    ++ extraLuksCryptoModules;
  # Out-of-tree `bcachefs.ko` on Linux 6.17+ is automatically wired into
  # `boot.extraModulePackages` by NixOS's `tasks/filesystems/bcachefs.nix` via
  # `boot.supportedFilesystems = [ "bcachefs" ]`; eager `initrd.kernelModules` ensures
  # `systemd-modules-load.service` loads `bcachefs` early in Stage 1.
  boot.initrd.kernelModules =
    lib.optional (storagePlan.filesystem == "bcachefs" && !hasInTreeBcachefs) "bcachefs";

  #############################################################################
  # 2. GOMPLATE-RENDERED KIKKO KERNEL HARDENING (CMDLINE, MODPROBE, SYSCTL)
  #############################################################################
  boot.kernelParams =
    [
      "kvm.nx_huge_pages=force"
      "slab_nomerge"
      # Zero freed pages once at free time (omits redundant `init_on_alloc=1` double-zeroing)
      "init_on_free=1"
      "page_alloc.shuffle=1"
      "pti=on"
      "randomize_kstack_offset=on"
      "vsyscall=none"
    ]
    ++ lib.optional (!isBalancedHostKernel) "debugfs=off"
    ++ [
      "efi=disable_early_pci_dma"
      "iommu=force"
      "iommu.passthrough=0"
      "iommu.strict=1"
      "spectre_v2=on"
      "spec_store_bypass_disable=on"
      "tsx=off"
      "random.trust_cpu=off"
      "random.trust_bootloader=off"
      "zswap.enabled=0"
    ]
    ++ (if effectiveCpuVendor == "auto" then [
      "intel_iommu=on"
      "kvm-intel.vmentry_l1d_flush=always"
      "amd_iommu=force_isolation"
    ] else if effectiveCpuVendor == "amd" then [
      "amd_iommu=force_isolation"
    ] else [
      "intel_iommu=on"
      "kvm-intel.vmentry_l1d_flush=always"
    ])
    ++ (if hostDisableSmt then [
      "nosmt=force"
      "l1tf=full,force"
      "mds=full,nosmt"
      "tsx_async_abort=full,nosmt"
    ] else [
      # `l1tf=flush` flushes L1D on VMENTER (paired with `kvm-intel.vmentry_l1d_flush=always`)
      # WITHOUT calling `cpu_smt_disable()` when `host.disableSmt = false`.
      "l1tf=flush"
      "mds=full"
    ])
    # On whittled `"hardened-lts"` / `"balanced"` Hosts WITHOUT out-of-tree kernel modules
    # (in-tree `ext4`/`xfs` + open-source GPU), early `lockdown=confidentiality` /
    # `lockdown=integrity` is safe from nanosecond 0 because all in-tree `.ko` modules
    # are auto-signed (`MODULE_SIG_ALL=y`). When out-of-tree kmods (`bcachefs.ko` on 6.18+,
    # `zfs.ko`, or `nvidia.ko`) or stock prebuilt kernels are active, enable `lockdown` LSM
    # on cmdline and latch post-udev via `kikko-kernel-lockdown.service` after drivers load.
    ++ (if isWhittledHardenedKernel && !hostHasOutOfTreeKmods then [
      (if isBalancedHostKernel then "lockdown=integrity" else "lockdown=confidentiality")
    ] else lib.optional kernelHasLockdown "lsm=landlock,lockdown,yama,integrity,bpf")
    ++ lib.optionals kikkoVars.enableClassicIfnames [ "net.ifnames=0" "biosdevname=0" ]
    ++ lib.optional kikkoVars.disableIpv6 "ipv6.disable=1"
    ++ lib.optionals (serialConsoleCfg.host or false) [
      "console=tty0"
      "console=${serialConsoleCfg.hostPort},${toString serialConsoleCfg.hostBaud}n8"
    ]
    ++ (hostConfig.extraKernelParams or []);

  # Latch `/sys/kernel/security/lockdown` after boot modules & udev trigger complete
  # (`integrity` for `"balanced"`, `confidentiality` otherwise). Only enabled when
  # the selected kernel compiles `CONFIG_SECURITY_LOCKDOWN_LSM=y` (stock Nixpkgs 6.18
  # omits Lockdown LSM, so Phase-1 / Stage-2a / `stock-6.18` hosts never boot degraded).
  systemd.services =
    lib.optionalAttrs kernelHasLockdown {
      kikko-kernel-lockdown =
        let
          targetLockdown = if isBalancedHostKernel then "integrity" else "confidentiality";
        in {
          description = "Enforce Kernel ${targetLockdown} Lockdown Post-Module Load";
          wantedBy = [ "multi-user.target" ];
          after = [
            "systemd-modules-load.service"
            "systemd-udev-trigger.service"
            "local-fs.target"
            "kikko-kvm-autoload.service"
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            if [ ! -e /sys/kernel/security/lockdown ]; then
              echo "kikko-kernel-lockdown: /sys/kernel/security/lockdown absent (CONFIG_SECURITY_LOCKDOWN_LSM disabled)" >&2
              exit 1
            fi
            if grep -q '\[${targetLockdown}\]' /sys/kernel/security/lockdown; then
              exit 0
            fi
            # Wait (bounded) for async udevd workers to finish loading PCI/USB/out-of-tree drivers
            # before latching Lockdown LSM, without depending on deprecated systemd-udev-settle.service.
            ${pkgs.systemd}/bin/udevadm settle --timeout=15 || true
            printf '%s\n' "${targetLockdown}" > /sys/kernel/security/lockdown
            grep -q '\[${targetLockdown}\]' /sys/kernel/security/lockdown
          '';
        };
    } // lib.optionalAttrs storagePlan.boot.isLimine {
    # NixOS's Limine module does not expose `extraInstallCommands`, so mirror `/boot`
    # metadata whenever `limine-install` updates `limine.conf` (triggered by path unit).
    kikko-boot-meta-mirror = {
      description = "Mirror Updated Limine Bootloader Metadata to /var/backups/kikko-boot-meta";
      after = [ "local-fs.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${syncAndMirrorBootMetaScript}";
      };
    };
  };

  systemd.paths = lib.optionalAttrs storagePlan.boot.isLimine {
    kikko-boot-meta-mirror = {
      description = "Watch Limine Bootloader Configuration for Post-Install Metadata Mirroring";
      wantedBy = [ "multi-user.target" ];
      pathConfig = {
        PathChanged = [
          "/boot/limine.conf"
          "/boot/limine/limine.conf"
        ];
        Unit = "kikko-boot-meta-mirror.service";
      };
    };
  };

  # Native NixOS `boot.kernel.sysctl` (`60-nixos.conf` + `systemd-sysctl.service` restartTrigger):
  # Kikko defaults at priority 950 beat NixOS's `mkDefault` (1000) while letting user
  # `host.extraSysctl` (default priority 100) override any parameter cleanly without `mkForce`.
  boot.kernel.sysctl = kikkoDefaultSysctl // extraSysctlOverrides;

  # Pure-Nix modprobe hardening config (copied into Stage-1 initrd and /etc/modprobe.d/nixos.conf; zero IFD)
  boot.extraModprobeConfig = modprobeConfText;
}
