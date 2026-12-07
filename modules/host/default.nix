# modules/host/default.nix
# =============================================================================
# Kikko Host Hypervisor, Hardened Networking, Storage Quotas & Hyprland Desktop
# =============================================================================
/**
  Kikko Host hypervisor orchestrator composing `./gomplate.nix`, `./docs.nix`,
  `./rootfs.nix`, `./i18n.nix`, `./desktop.nix`, `./networking.nix`, and
  `./vms.nix` into a single NixOS module while exporting shared Host/Guest
  builder helpers under `config.kikko.host` (`options.kikko.host`).

  # Type

  ```nix
  NixOSModule
  ```
*/
{ config, pkgs, lib, kikkoVars, ... }:

let
  repoRoot = ../..;
  kikkoCli = config.kikko.cli;

  inherit (kikkoVars)
    adminUser
    devUser
    sftpUser
    hostName
    useDoas
    enableDoasSudoShim
    vmIds
    vmBaseStateDir
    devWorkspacesDir
    sftpChrootDir
    vmCgroupCpuWeight
    vmCgroupMemoryHigh
    vmCgroupMemoryMax
    vmCgroupMemorySwapMax
    vmCgroupTasksMax
    vmSliceMemoryHigh
    vmSliceMemoryMax
    enableWorkspaceQuota
    palette;

  vmLib      = kikkoVars.vmLib or (import (repoRoot + "/lib") { inherit lib pkgs; });
  storageLib = vmLib.storage or (import (repoRoot + "/lib/storage.nix") { inherit lib; });

  # Explicit Guest-default fallbacks (never coupled to `primaryVm` or Host package sets!)
  defaultGuestSpec = vmLib.defaultVmDict;
  languages        = defaultGuestSpec.languages;
  lsp              = defaultGuestSpec.lsp;
  gui              = defaultGuestSpec.gui;
  cross            = defaultGuestSpec.cross;
  helix            = defaultGuestSpec.helix;

  storagePlan = storageLib.resolveStoragePlan kikkoVars;
  rawPamCfg   = if builtins.isAttrs (kikkoVars.pam or null) then kikkoVars.pam else {};
  pamCfg      = vmLib.defaultPamDict // rawPamCfg // {
    pwquality = vmLib.defaultPamDict.pwquality // (if builtins.isAttrs (rawPamCfg.pwquality or null) then rawPamCfg.pwquality else {});
  };
  pwqCfg      = pamCfg.pwquality;
  serialConsoleCfg =
    if builtins.isBool (kikkoVars.serialConsole or null) then
      vmLib.defaultSerialConsoleDict // {
        host   = kikkoVars.serialConsole;
        guests = kikkoVars.serialConsole;
      }
    else
      vmLib.defaultSerialConsoleDict // (kikkoVars.serialConsole or {});

  tmpNoexec           = storagePlan.tmpNoexec;
  isPortable          = storagePlan.portable or false;
  grubUser            = kikkoVars.grubUser          or "grub";
  winVmUser           = kikkoVars.winVmUser         or "kikko-win";
  winVmUid            = kikkoVars.winVmUid          or 20999;
  dnscryptUid         = if winVmUid == 20998 then 20997 else 20998;
  vmUserPrefix        = kikkoVars.vmUserPrefix      or "kikko-vm-";
  vmWsGroup           = if builtins.isString vmUserPrefix then "${vmUserPrefix}ws" else "kikko-vm-ws";
  adminPasswordHash   = kikkoVars.adminPasswordHash or null;
  devPasswordHash     = kikkoVars.devPasswordHash   or null;
  sftpPasswordHash    = kikkoVars.sftpPasswordHash  or null;
  rootPasswordHash    = kikkoVars.rootPasswordHash  or null;
  sshAuthorizedKeys   = kikkoVars.sshAuthorizedKeys or { admin = []; sftp = []; };
  pamPkg              = config.security.pam.package or pkgs.pam;
  cpuVendor           = kikkoVars.cpuVendor         or "intel";
  effectiveCpuVendor  = if isPortable then "auto" else cpuVendor;
  resolvedMachineId   =
    let m = kikkoVars.machineId or null; in
    if m == "whonix" then "b08dfa6083e7567a1921a715000001fb"
    else m;
  sshAutoStart        = kikkoVars.sshAutoStart      or false;
  sshPort             = kikkoVars.sshPort           or 22;
  disableIpv6         = kikkoVars.disableIpv6       or true;
  airgapHost          = kikkoVars.airgap            or false;
  allowUnfree         = kikkoVars.allowUnfree       or false;
  effectiveEnableWifi = (kikkoVars.enableWifi       or true) && !airgapHost;
  isolateVmUids       = kikkoVars.isolateVmUids     or true;
  bootCfg             = kikkoVars.bootstrap         or {};
  bootstrapMode       = bootCfg.mode                or "two-phase";
  bootstrapPhase      = bootCfg.phase               or "full";
  isPhase1            = bootstrapPhase == "phase1";
  customSubstituters  = bootCfg.extraSubstituters   or [];
  customTrustedKeys   = bootCfg.extraTrustedPublicKeys or [];
  ignoreUpstreamSubs  = bootCfg.ignoreUpstreamSubstituters or false;
  persistSubsToHost   = bootCfg.persistSubstitutersToHost or true;
  allowUnsignedSubs   = bootCfg.allowUnsignedSubstituters or false;
  targetDisk          = storagePlan.targetDisk;
  luksRootSectorSize  = storagePlan.luksRootSectorSize;
  hostConfig          = kikkoVars.host              or {};
  hostKernelSpec      = hostConfig.kernel           or "hardened-lts";
  hostMemoryAllocator = hostConfig.memoryAllocator  or "graphene-hardened-light";
  hostUsbGuard        = vmLib.defaultHostDict.usbGuard // (if builtins.isAttrs (hostConfig.usbGuard or null) then hostConfig.usbGuard else {});
  isBalancedHostKernel =
    hostKernelSpec == "balanced"
    || hostKernelSpec == "hardened-balanced";
  isStockHostKernel =
    builtins.isString hostKernelSpec
    && builtins.elem hostKernelSpec [ "6.18" "lts" "6.12" "latest" "mainline" "zen" "xanmod" "rt" ];
  hostMinimal         = hostConfig.minimal          or false;
  hostEnablePolkit    = hostConfig.enablePolkit     or false;
  hostNetworkBackend  = hostConfig.networkBackend   or "wpa_supplicant";
  hostRtkit           = hostConfig.rtkit            or false;
  hostUdisks2         = hostConfig.udisks2          or false;
  hostUsbGuardDbus    = hostUsbGuard.dbus           or false;
  hostExtraShells     = hostConfig.extraShells      or [];
  hostEnableXwayland  = (!hostMinimal) && (hostConfig.enableXwayland or true);
  rawHostGpu          = if builtins.isAttrs (hostConfig.gpu or null) then hostConfig.gpu else {};
  hostGpu             = vmLib.defaultHostDict.gpu // rawHostGpu // {
    prime = vmLib.defaultHostDict.gpu.prime // (if builtins.isAttrs (rawHostGpu.prime or null) then rawHostGpu.prime else {});
  };
  isNvidiaGpu         = hostGpu.driver == "nvidia" || hostGpu.driver == "nvidia-open";
  enableHostGraphics  =
    if hostGpu.driver == "none" then false
    else if hostMinimal then (hostGpu.driver != "auto")
    else true;

  normalizedVms = kikkoVars.normalizedVms or (vmLib.normalizeFleet {
    vmsInput        = kikkoVars.vms or vmLib.presets.classic;
    baseVmDict      = kikkoVars.defaultVm or vmLib.defaultVmDict;
    allowEmpty      = hostMinimal;
    defaultGitPager = kikkoVars.gitPager or "delta";
    inherit vmUserPrefix;
  });

  normalizedAppVms = kikkoVars.normalizedAppVms or (vmLib.normalizeAppVms {
    appVmsInput     = kikkoVars.appVms or {};
    baseVmDict      = kikkoVars.defaultVm or vmLib.defaultVmDict;
    defaultGitPager = kikkoVars.gitPager or "delta";
    inherit (kikkoVars) rootfs;
    inherit vmUserPrefix;
  });

  totalVmCount = builtins.length normalizedVms;
  hasAnyVm     = (normalizedVms ++ normalizedAppVms) != [] || (hostConfig.windowsKvm or false);
  defaultVmId  = if vmIds != [] then builtins.head vmIds else "none";
  vmRangeLabel =
    if totalVmCount == 0 then "none"
    else if totalVmCount == 1 then defaultVmId
    else if totalVmCount <= 4 then lib.concatStringsSep "|" vmIds
    else "${defaultVmId}|...|${lib.last vmIds}";
  nftFamily = "inet";

  hostEnableGuiForwarding =
    (!hostMinimal)
    && hasAnyVm
    && (lib.any (v: v.gui.enable or false) (normalizedVms ++ normalizedAppVms));

  # Radio-stripped firmware symlink farm for permanently air-gapped Hosts (`system.airgap = true`):
  # symlinks GPU (i915/xe/amdgpu/nvidia), wired NIC, and storage firmware directly from
  # `pkgs.linux-firmware` (zero 1 GB store duplication) while omitting all Wi-Fi, Bluetooth,
  # WWAN, and RF regulatory blobs.
  airgapRadioFreeFirmware = pkgs.runCommand "kikko-airgap-firmware" {} ''
    mkdir -p "$out/lib/firmware"
    src="${pkgs.linux-firmware}/lib/firmware"
    if [ -d "$src" ]; then
      for entry in "$src"/*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        base="$(basename "$entry")"
        case "$base" in
          iwlwifi*|ath*|rtw*|rtlwifi*|rtl_bt*|mt76*|brcm*|cypress*|qca*|ti-connectivity*|mrvl*|mwifiex*|libertas*|rt2*|rt3*|rt73*|carl9170*|ar3k*|ar5523*|htc_*|zd1211*|mwl8k*|mwlwifi*|rsi*|wil6210*|wfx*|atmel*|nxp*|regulatory.*)
            continue
            ;;
          intel)
            mkdir -p "$out/lib/firmware/intel"
            for sub in "$entry"/*; do
              [ -e "$sub" ] || [ -L "$sub" ] || continue
              sbase="$(basename "$sub")"
              case "$sbase" in
                ibt*|iwl*) continue ;;
                *) ln -s "$sub" "$out/lib/firmware/intel/$sbase" ;;
              esac
            done
            ;;
          mediatek)
            mkdir -p "$out/lib/firmware/mediatek"
            for sub in "$entry"/*; do
              [ -e "$sub" ] || [ -L "$sub" ] || continue
              sbase="$(basename "$sub")"
              case "$sbase" in
                mt7*|BT*) continue ;;
                *) ln -s "$sub" "$out/lib/firmware/mediatek/$sbase" ;;
              esac
            done
            ;;
          *)
            ln -s "$entry" "$out/lib/firmware/$base"
            ;;
        esac
      done
    fi
  '';

  privCmd = if useDoas then "doas" else "sudo";

  gomplateLib = import ./gomplate.nix {
    inherit
      pkgs
      lib
      repoRoot
      kikkoVars
      storagePlan
      normalizedAppVms
      pamCfg
      serialConsoleCfg
      privCmd
      grubUser
      tmpNoexec
      languages
      lsp
      helix
      gui
      cross;
  };

  docsLib = import ./docs.nix {
    inherit
      pkgs
      lib
      repoRoot
      kikkoVars
      storagePlan
      normalizedVms
      normalizedAppVms
      vmLib
      privCmd
      defaultVmId
      vmRangeLabel
      totalVmCount
      hostEnableGuiForwarding
      hostName
      palette;
    inherit (gomplateLib) gomplateBaseContext renderGomplateTree;
  };

  rootfsLib = import ./rootfs.nix {
    inherit
      config
      pkgs
      lib
      repoRoot
      kikkoVars
      vmLib
      hostConfig
      devUser
      adminUser
      useDoas
      enableDoasSudoShim;
    inherit (docsLib) mkKikkoDocsCli;
  };

  i18nLib = import ./i18n.nix {
    inherit pkgs lib kikkoVars vmLib;
  };

  desktopLib = import ./desktop.nix {
    inherit
      pkgs
      lib
      repoRoot
      kikkoCli
      hostExtraShells
      languages
      lsp
      helix
      gui
      cross
      palette;
    inherit (gomplateLib) mkRenderedDotfilesDir;
    inherit (docsLib) tealdeerOfflineCache;
    inherit (i18nLib) enableInputMethod hostFcitx5Pkg;
  };

  netLib = import ./networking.nix {
    inherit
      pkgs
      lib
      kikkoVars
      pamCfg
      hostName
      sshAutoStart;
    inherit (gomplateLib) renderedEtcDir;
  };

  vmsLib = import ./vms.nix {
    inherit
      pkgs
      lib
      kikkoCli
      storagePlan
      normalizedVms
      normalizedAppVms
      hostConfig
      adminUser
      devUser
      isolateVmUids
      vmWsGroup
      vmBaseStateDir
      devWorkspacesDir
      vmCgroupCpuWeight
      vmCgroupMemoryHigh
      vmCgroupMemoryMax
      vmCgroupMemorySwapMax
      vmCgroupTasksMax
      vmSliceMemoryHigh
      vmSliceMemoryMax
      isPhase1;
  };

  inherit (gomplateLib)
    gomplateBaseContext
    etcGomplateContext
    mkDotfilesGomplateContext
    mkRenderedDotfilesDir
    hardwareReportSummary;

  inherit (docsLib)
    nixdocApiBundle
    tealdeerOfflineCache
    mkDocsGomplateContext
    mkKikkoDocsBundle
    hostDocsBundle
    kikkoDocsCli;

  inherit (rootfsLib)
    resolvePackageListFor
    mkRootfsSyncBundle
    hostRootfsBundle
    hostResolvedExtraPackages
    mkCommonPackages
    commonPackages
    mkGuestMinimalPackages
    mkGuestDevPackages
    minimalHostPackages;

  inherit (i18nLib)
    i18nCfg
    i18nLocales
    i18nFontconfigDefaults
    mkI18nFonts
    hostI18nFonts
    fcitx5InputMethodConfig
    mkI18nHunspellDicts;

  inherit (desktopLib)
    commonMonochromeCliEnv
    commonUserXdgTmpfilesRules
    mkHjemUserConfig;

  inherit (netLib)
    kikkoNftSyncCmd
    dnscryptBaseToml;

  inherit (vmsLib)
    prepareVmClosureStore
    prepareVfsClosureStore
    kikkoVirtiofsSupervisor
    teardownVmHw
    gcVmClosureStoresScript
    syncAndMirrorBootMetaScript;
in
{
  kikko.vars = kikkoVars;

  kikko.host = {
    inherit
      storagePlan
      normalizedVms
      normalizedAppVms
      totalVmCount
      defaultVmId
      vmRangeLabel
      hostEnableGuiForwarding
      privCmd
      gomplateBaseContext
      etcGomplateContext
      mkDotfilesGomplateContext
      mkDocsGomplateContext
      syncAndMirrorBootMetaScript
      mkRenderedDotfilesDir
      nixdocApiBundle
      tealdeerOfflineCache
      mkKikkoDocsBundle
      hostDocsBundle
      kikkoDocsCli
      mkHjemUserConfig
      prepareVmClosureStore
      prepareVfsClosureStore
      kikkoVirtiofsSupervisor
      teardownVmHw
      kikkoNftSyncCmd
      dnscryptBaseToml
      commonUserXdgTmpfilesRules
      resolvePackageListFor
      mkRootfsSyncBundle
      mkCommonPackages
      commonPackages
      mkGuestMinimalPackages
      mkGuestDevPackages
      minimalHostPackages
      commonMonochromeCliEnv
      i18nCfg
      i18nLocales
      i18nFontconfigDefaults
      mkI18nFonts
      mkI18nHunspellDicts;
  };

  # 0. Build-time invariants (Polkit disabled & runtime-closure-banned by default unless `host.enablePolkit = true`;
  #    `lvm2` owns Stage-1 & Stage-2 `dm-*` udev rules + `dmsetup` required by `cryptsetup`)
  security.polkit.enable = if hostEnablePolkit then true else lib.mkForce false;
  system.forbiddenDependenciesRegexes = lib.optional (!hostEnablePolkit) "-polkit-";
  services.lvm = {
    enable           = lib.mkForce (storagePlan.lvm.enable || storagePlan.encryption.hasLuks || storagePlan.boot.hasGrubLuks);
    boot.thin.enable = storagePlan.lvm.enable && storagePlan.lvm.thinPool;
    dmeventd.enable  = storagePlan.lvm.enable && storagePlan.lvm.thinPool;
  };
  boot.initrd.services.lvm.enable = lib.mkForce (
    storagePlan.lvm.enable || storagePlan.encryption.hasLuks || storagePlan.boot.hasGrubLuks
  );

  assertions = [
    {
      assertion = hostEnablePolkit || !config.security.polkit.enable;
      message = "Polkit is forbidden on this system unless host.enablePolkit = true (security.polkit.enable must be false).";
    }
    {
      assertion = hostNetworkBackend != "networkmanager" || hostEnablePolkit;
      message = "host.networkBackend = \"networkmanager\" requires host.enablePolkit = true (use \"wpa_supplicant\" or \"iwd\" for Polkit-free Wi-Fi).";
    }
    {
      assertion = !hostRtkit || hostEnablePolkit;
      message = "host.rtkit = true requires host.enablePolkit = true.";
    }
    {
      assertion = !hostUdisks2 || hostEnablePolkit;
      message = "host.udisks2 = true requires host.enablePolkit = true.";
    }
    {
      assertion = !(hostUsbGuard.enable or false) || !hostUsbGuardDbus || hostEnablePolkit;
      message = "host.usbGuard.dbus = true requires host.enablePolkit = true.";
    }
    {
      assertion =
        let
          u = config.users.users.${devUser} or {};
          procMembers = (config.users.groups.proc or {}).members or [];
        in
        !(builtins.elem "proc" (u.extraGroups or []))
        && (u.group or "") != "proc"
        && !(builtins.elem devUser procMembers);
      message = "Security invariant violated: unprivileged devUser ('${devUser}') must never belong to the 'proc' group (which bypasses /proc hidepid=2 and exposes root/cross-VM process tables).";
    }
    {
      assertion =
        let
          devU = config.users.users.${devUser} or {};
          admU = config.users.users.${adminUser} or {};
          inputMembers = (config.users.groups.input or {}).members or [];
        in
        !(builtins.elem "input" (devU.extraGroups or []))
        && (devU.group or "") != "input"
        && !(builtins.elem devUser inputMembers)
        && !(builtins.elem "input" (admU.extraGroups or []))
        && (admU.group or "") != "input"
        && !(builtins.elem adminUser inputMembers);
      message = "Security invariant violated: Host users ('${devUser}'/'${adminUser}') must never belong to the 'input' group (seatd + 'seat' mediates compositor input; direct /dev/input/event* access enables cross-VT / hyprlock keylogging).";
    }
    {
      assertion =
        let
          baseReserved = [
            "root" adminUser devUser sftpUser
            "proc" "kvm" "wheel" "users" "vmconsole" "fido" "dnscrypt-proxy"
            "seat" "video" "audio" "input" "render" "nobody"
          ];
          matchesPrefUid = s:
            let
              plen = builtins.stringLength vmUserPrefix;
              slen = builtins.stringLength s;
            in
            builtins.isString s
            && slen > plen
            && builtins.substring 0 plen s == vmUserPrefix
            && builtins.match "^[0-9]+$" (builtins.substring plen (slen - plen) s) != null;
        in
        builtins.isString vmUserPrefix
        && builtins.match "^[a-z_][a-z0-9_-]{0,19}$" vmUserPrefix != null
        && !(builtins.elem vmWsGroup baseReserved)
        && !(builtins.any matchesPrefUid [ adminUser devUser sftpUser ]);
      message = "system.vmUserPrefix (${builtins.toJSON vmUserPrefix}) must match ^[a-z_][a-z0-9_-]{0,19}$ and must not collide with reserved system accounts/groups or Host accounts.";
    }
    {
      assertion =
        builtins.isInt winVmUid
        && winVmUid >= 20700
        && winVmUid <= 59999;
      message = "system.winVmUid (${builtins.toJSON winVmUid}) must be an integer in 20700..59999 (disjoint from Nixpkgs <1000, normal users, VM UIDs 10000..20699, and systemd >=60000).";
    }
    {
      assertion =
        let
          plen = if builtins.isString vmUserPrefix then builtins.stringLength vmUserPrefix else 0;
          slen = if builtins.isString winVmUser then builtins.stringLength winVmUser else 0;
          matchesVmPrefixUid =
            builtins.isString vmUserPrefix
            && builtins.isString winVmUser
            && slen > plen
            && builtins.substring 0 plen winVmUser == vmUserPrefix
            && builtins.match "^[0-9]+$" (builtins.substring plen (slen - plen) winVmUser) != null;
          reservedNames = [
            "root" adminUser devUser sftpUser
            "proc" "kvm" "wheel" "users" "vmconsole" "fido" "dnscrypt-proxy" vmWsGroup
            "seat" "video" "audio" "input" "render" "nobody"
          ] ++ map (v: v.vmUser) (normalizedVms ++ normalizedAppVms);
        in
        builtins.isString winVmUser
        && builtins.match "^[a-z_][a-z0-9_-]{0,31}$" winVmUser != null
        && !matchesVmPrefixUid
        && !(builtins.elem winVmUser reservedNames);
      message = "system.winVmUser (${builtins.toJSON winVmUser}) must be a valid POSIX username distinct from root, Host accounts, reserved system groups (proc/kvm/fido/vmconsole/...), and VM UID users.";
    }
    {
      # Security invariant: Guest VMs must NEVER mount Host `/nix/store` directly
      # (only SquashFS, EROFS, or closure-scoped `/nix/.kikko-vm-closures/<profileKey>`).
      assertion =
        let
          allFleetVms = normalizedVms ++ normalizedAppVms;
          validStoreBackend = vm:
            builtins.elem (vm.storeBackend or "squashfs") [ "squashfs" "erofs" "hardlink-virtiofs" ];
          shareTouchesNixStore = s:
            let p = s.hostPath or ""; in
            p == "/nix" || p == "/nix/store" || lib.hasPrefix "/nix/store/" p || lib.hasPrefix "/nix/" p;
        in
        lib.all (vm: validStoreBackend vm && !(builtins.any shareTouchesNixStore (vm.extraShares or []))) allFleetVms;
      message = "Security invariant violated: Guest VMs must never mount Host `/nix/store` (use squashfs, erofs, or closure-scoped hardlink-virtiofs; extraShares must not expose /nix/store).";
    }
    {
      # Force typed `config.kikko.settings` submodule validation during real NixOS builds
      # so type mismatches inside `storage`, `bootstrap`, `system`, `pam`, `serialConsole`,
      # `host`, and `rootfs` fail loudly during `nixos-rebuild`.
      assertion =
        let
          s = (config.kikko or {}).settings or null;
        in
        s == null
        || (
          builtins.isString s.storage.filesystem
          && builtins.isBool s.storage.allowDiscards
          && builtins.isBool s.storage.suspendLock
          && builtins.isInt s.bootstrap.maxRetries
          && builtins.isInt s.system.fileMax
          && builtins.isString s.system.winVmUser
          && builtins.isInt s.system.winVmUid
          && builtins.isString s.system.vmUserPrefix
          && builtins.isBool s.system.randomizeMac
          && builtins.isString s.pam.u2fControl
          && builtins.isInt s.pam.pwquality.minlen
          && builtins.isInt s.serialConsole.hostBaud
          && builtins.isBool s.host.minimal
          && builtins.isString s.host.gpu.driver
          && builtins.isAttrs s.palette
        );
      message = "config.kikko.settings failed typed submodule validation.";
    }
  ];

  warnings =
    let
      slirpVmIds = map (v: v.id) (builtins.filter (v: (v.network.mode or "passt") == "slirp") (normalizedVms ++ normalizedAppVms));
    in
    lib.optional (!isolateVmUids)
      "Security warning: `system.isolateVmUids = false` collapses Host desktop, App VM, Sandbox VM, and Windows VM hypervisors onto shared `${devUser}` UID 1001. Leave `isolateVmUids = true` (default) for kernel DAC boundaries."
    ++ lib.optional (storagePlan.suspendLock && storagePlan.encryption.hasLuks)
      "`storage.suspendLock = true` masks Host S3/s2idle sleep targets (`sleep.target`, `suspend.target`, `hibernate.target`, `hybrid-sleep.target`) so cold-boot LUKS2 keys are never left resident in suspended RAM; use full S5 poweroff instead."
    ++ lib.optional (slirpVmIds != [])
      "Security warning: VM(s) [${lib.concatStringsSep ", " slirpVmIds}] explicitly select legacy `network.mode = \"slirp\"` (in-process QEMU NAT cannot block `10.0.2.2` Host loopback exposure; prefer default `network.mode = \"passt\"`).";

  # 1. Nix binary-cache policy, firmware, microcode, PAM/login.defs hardening, locale & Spleen TTY console
  nix.settings =
    {
      experimental-features = [ "nix-command" "flakes" ];
    }
    // lib.optionalAttrs airgapHost {
      substitute = lib.mkForce false;
    }
    // lib.optionalAttrs (persistSubsToHost && ignoreUpstreamSubs) (
      {
        substituters = lib.mkForce customSubstituters;
      }
      // lib.optionalAttrs (customTrustedKeys != []) {
        trusted-public-keys = lib.mkForce customTrustedKeys;
      }
      // lib.optionalAttrs allowUnsignedSubs {
        require-sigs = lib.mkForce false;
      }
    )
    // lib.optionalAttrs (persistSubsToHost && !ignoreUpstreamSubs && customSubstituters != []) (
      {
        extra-substituters = customSubstituters;
      }
      // lib.optionalAttrs (customTrustedKeys != []) {
        extra-trusted-public-keys = customTrustedKeys;
      }
      // lib.optionalAttrs allowUnsignedSubs {
        require-sigs = lib.mkForce false;
      }
    );

  nixpkgs.config.allowUnfree = allowUnfree;
  nixpkgs.overlays = lib.optional ((hostConfig.packagePatches or {}) != {}) (vmLib.mkPackagePatchesOverlay hostConfig.packagePatches);

  hardware.enableAllFirmware = !airgapHost && !isPhase1 && allowUnfree;
  hardware.enableRedistributableFirmware = !airgapHost;
  hardware.wirelessRegulatoryDatabase =
    if (!airgapHost && hostNetworkBackend == "networkmanager") then true else effectiveEnableWifi;
  hardware.firmware = lib.mkIf airgapHost (
    [ airgapRadioFreeFirmware ]
    ++ lib.optional (!hostMinimal) pkgs.sof-firmware
  );
  hardware.cpu.intel.updateMicrocode = effectiveCpuVendor == "intel" || effectiveCpuVendor == "auto";
  hardware.cpu.amd.updateMicrocode   = effectiveCpuVendor == "amd"   || effectiveCpuVendor == "auto";
  hardware.graphics =
    let
      hwReport = hardwareReportSummary;
      autoNeedsIntelVaapi =
        hostGpu.driver == "auto"
        && (
          if hwReport.hasFacter then
            hwReport.hasIntelGpu
          else
            (effectiveCpuVendor == "intel" || effectiveCpuVendor == "auto")
        );
      autoNeedsAmdVaapi =
        hostGpu.driver == "auto"
        && (
          if hwReport.hasFacter then
            hwReport.hasAmdGpu
          else
            (effectiveCpuVendor == "amd" || effectiveCpuVendor == "auto")
        );
    in
    {
      enable = enableHostGraphics;
      extraPackages = lib.optionals (enableHostGraphics && (hostGpu.hardwareVideoAccel or true)) (
        lib.optionals (
          hostGpu.driver == "intel"
          || autoNeedsIntelVaapi
          || (isNvidiaGpu && (hostGpu.prime.enable or false) && (hostGpu.prime.intelBusId or "") != "")
        ) (with pkgs; [
          intel-media-driver
          vpl-gpu-rt
          intel-vaapi-driver
          libva-vdpau-driver
          libvdpau-va-gl
        ])
        ++ lib.optionals (
          hostGpu.driver == "amd"
          || autoNeedsAmdVaapi
          || (isNvidiaGpu && (hostGpu.prime.enable or false) && (hostGpu.prime.amdgpuBusId or "") != "")
        ) (with pkgs; [
          libva-vdpau-driver
          libvdpau-va-gl
        ])
        ++ lib.optionals isNvidiaGpu (with pkgs; [
          nvidia-vaapi-driver
          libva-vdpau-driver
        ])
      );
    };
  services.xserver.videoDrivers = lib.mkIf isNvidiaGpu [ "nvidia" ];
  hardware.nvidia = lib.mkIf isNvidiaGpu ({
    modesetting.enable     = true;
    open                   = hostGpu.driver == "nvidia-open";
    nvidiaSettings         = hostGpu.nvidiaSettings or false;
    powerManagement.enable = hostGpu.nvidiaPowerManagement or false;
    package                = config.boot.kernelPackages.nvidiaPackages.${hostGpu.nvidiaPackage or "stable"};
  } // lib.optionalAttrs (hostGpu.prime.enable or false) {
    prime = {
      nvidiaBusId = hostGpu.prime.nvidiaBusId;
      offload = {
        enable           = (hostGpu.prime.mode or "offload") == "offload";
        enableOffloadCmd = (hostGpu.prime.mode or "offload") == "offload";
      };
      sync.enable        = (hostGpu.prime.mode or "offload") == "sync";
      reverseSync.enable = (hostGpu.prime.mode or "offload") == "reverse-sync";
    }
    // lib.optionalAttrs ((hostGpu.prime.intelBusId or "") != "") {
      intelBusId = hostGpu.prime.intelBusId;
    }
    // lib.optionalAttrs ((hostGpu.prime.amdgpuBusId or "") != "") {
      amdgpuBusId = hostGpu.prime.amdgpuBusId;
    };
  });
  hardware.bluetooth.enable = !(kikkoVars.disableBluetooth or true);

  systemd.coredump.enable = false;

  security.loginDefs.settings =
    let
      pwHash   = pamCfg.passwordHash or "yescrypt";
      pwRounds = pamCfg.passwordRounds or null;
    in
    {
      ENCRYPT_METHOD = if pwHash == "sha512" then "SHA512" else "YESCRYPT";
      PASS_MAX_DAYS  = pamCfg.passwordMaxDays or 99999;
      PASS_MIN_DAYS  = pamCfg.passwordMinDays or 0;
      PASS_WARN_AGE  = pamCfg.passwordWarnAge or 7;
      UMASK          = pamCfg.umask or "0027";
    }
    // lib.optionalAttrs (pwHash == "yescrypt" && pwRounds != null) {
      YESCRYPT_COST_FACTOR = pwRounds;
    }
    // lib.optionalAttrs (pwHash == "sha512" && pwRounds != null) {
      SHA_CRYPT_MIN_ROUNDS = pwRounds;
      SHA_CRYPT_MAX_ROUNDS = pwRounds;
    };

  security.pam =
    let
      pamServicesCfg = ((config.security or {}).pam or {}).services or {};
      # Anchor pre-auth gates (`pam_securetty`, `pam_faillock preauth`) at NixOS's
      # `faillock` slot (default `10400`), strictly after `rootok`/`wheel` (`10200`/`10300`)
      # and strictly BEFORE `u2f` (`10900`), `unix-early` (`11700`), and `unix` (`12900`).
      pamPreAuthOrder = svcName:
        (((pamServicesCfg.${svcName} or {}).rules or {}).auth or {}).faillock.order or 10400;
      pamUnixAuthOrder = svcName:
        (((pamServicesCfg.${svcName} or {}).rules or {}).auth or {}).unix.order or 12900;
      pamUnixAcctOrder = svcName:
        (((pamServicesCfg.${svcName} or {}).rules or {}).account or {}).unix.order or 10900;
      mkFaillockAuth = svcName:
        lib.optionalAttrs pamCfg.faillockEnable {
          faillock-preauth = {
            enable     = true;
            order      = (pamPreAuthOrder svcName) + 10;
            control    = "required";
            modulePath = "${pamPkg}/lib/security/pam_faillock.so";
            args       = [ "preauth" "silent" "conf=/etc/security/faillock.conf" ];
          };
          faillock-authfail = {
            enable     = true;
            order      = (pamUnixAuthOrder svcName) + 50;
            control    = "[default=die]";
            modulePath = "${pamPkg}/lib/security/pam_faillock.so";
            args       = [ "authfail" "conf=/etc/security/faillock.conf" ];
          };
        };
      mkFaillockAccount = svcName:
        lib.optionalAttrs pamCfg.faillockEnable {
          faillock = {
            enable     = true;
            order      = (pamUnixAcctOrder svcName) - 300;
            control    = "required";
            modulePath = "${pamPkg}/lib/security/pam_faillock.so";
            args       = [ "conf=/etc/security/faillock.conf" ];
          };
        };
      hasDelay = pamCfg.failDelayMicros > 0;
    in {
    loginLimits = [
      { domain = "*"; type = "hard"; item = "core";    value = "0"; }
      { domain = "*"; type = "soft"; item = "core";    value = "0"; }
      { domain = "*"; type = "hard"; item = "nofile";  value = "524288"; }
      { domain = "*"; type = "soft"; item = "memlock"; value = "65536"; }
      { domain = "*"; type = "hard"; item = "memlock"; value = "65536"; }
    ];
    # Configure global U2F defaults without injecting `pam_u2f` globally into all 25 PAM services
    # (`passwd`, `chsh`, `runuser`, etc.); enable selectively on `login`, `sudo`, `doas`, `hyprlock`, `sshd`.
    # Do NOT set `nouserok = true` while keys live in user-writable `~/.config/Yubico/u2f_keys`,
    # otherwise an unprivileged process could delete the keyfile to downgrade mandatory 2FA.
    u2f = {
      enable   = false;
      control  = pamCfg.u2fControl;
      settings = {
        cue = true;
      };
    };
    services = {
      passwd =
        let
          pwHash   = pamCfg.passwordHash or "yescrypt";
          pwRounds = pamCfg.passwordRounds or null;
          pwqOn    = pamCfg.pwqualityEnable or false;
        in
        {
          rules.password = {
            pwquality = lib.mkIf pwqOn {
              enable     = true;
              order      = ((config.security.pam.services.passwd.rules.password.unix.order or 10200) - 500);
              control    = "requisite";
              modulePath = "${lib.getLib pkgs.libpwquality}/lib/security/pam_pwquality.so";
              # Pass all policy options directly in PAM args because Nixpkgs' `libpwquality`
              # compiles `SCONFIGDIR=$out/etc/security` rather than `/etc/security`.
              args       =
                [
                  "try_first_pass"
                  "local_users_only"
                  "retry=${toString (pwqCfg.retry or 3)}"
                  "minlen=${toString (pwqCfg.minlen or 14)}"
                  "minclass=${toString (pwqCfg.minclass or 3)}"
                  "dcredit=${toString (pwqCfg.dcredit or 0)}"
                  "ucredit=${toString (pwqCfg.ucredit or 0)}"
                  "lcredit=${toString (pwqCfg.lcredit or 0)}"
                  "ocredit=${toString (pwqCfg.ocredit or 0)}"
                  "maxrepeat=${toString (pwqCfg.maxrepeat or 3)}"
                  "difok=${toString (pwqCfg.difok or 4)}"
                ]
                ++ lib.optional (pwqCfg.enforceForRoot or true) "enforce_for_root";
            };
            unix.settings = {
              nullok      = lib.mkForce false;
              yescrypt    = lib.mkForce (pwHash == "yescrypt");
              sha512      = lib.mkForce (pwHash == "sha512");
              rounds      = pwRounds;
              use_authtok = lib.mkIf pwqOn true;
            };
          };
        };
      su = {
        requireWheel = pamCfg.wheelOnlySu;
        logFailures  = lib.mkForce false;
        failDelay = {
          enable = hasDelay;
          delay  = pamCfg.failDelayMicros;
        };
        enableUMask = true;
        rules = {
          auth    = mkFaillockAuth "su";
          account = mkFaillockAccount "su";
          session.umask.settings.umask = pamCfg.umask;
        };
      };
      sudo = {
        u2f.enable  = pamCfg.u2fEnable;
        logFailures = lib.mkForce false;
        failDelay = {
          enable = hasDelay;
          delay  = pamCfg.failDelayMicros;
        };
        enableUMask = true;
        rules = {
          auth    = mkFaillockAuth "sudo";
          account = mkFaillockAccount "sudo";
          session.umask.settings.umask = pamCfg.umask;
        };
      };
      hyprlock = {
        u2f.enable  = pamCfg.u2fEnable;
        logFailures = lib.mkForce false;
        failDelay = {
          enable = hasDelay;
          delay  = pamCfg.failDelayMicros;
        };
        rules = {
          auth    = mkFaillockAuth "hyprlock";
          account = mkFaillockAccount "hyprlock";
        };
      };
      login = {
        allowNullPassword = lib.mkForce false;
        u2f.enable        = pamCfg.u2fEnable;
        logFailures       = lib.mkForce false;
        failDelay = {
          enable = hasDelay;
          delay  = pamCfg.failDelayMicros;
        };
        enableUMask = true;
        rules = {
          auth = (mkFaillockAuth "login") // {
            securetty = {
              enable     = pamCfg.denyRootConsole;
              order      = (pamPreAuthOrder "login") - 50;
              control    = "required";
              modulePath = "${pamPkg}/lib/security/pam_securetty.so";
              args       = [ "noconsole" ];
            };
          };
          account = (mkFaillockAccount "login") // {
            access = {
              enable     = true;
              order      = (pamUnixAcctOrder "login") - 500;
              control    = "required";
              modulePath = "${pamPkg}/lib/security/pam_access.so";
              # Explicit `accessfile=` overrides Nixpkgs' compiled `SCONFIGDIR=$out/etc/security`.
              args       = [ "accessfile=/etc/security/access.conf" ];
            };
          };
          session.umask.settings.umask = pamCfg.umask;
        };
      };
    } // lib.optionalAttrs useDoas {
      doas = {
        allowNullPassword = lib.mkForce false;
        sshAgentAuth      = lib.mkForce false;
        u2f.enable        = pamCfg.u2fEnable;
        logFailures       = lib.mkForce false;
        failDelay = {
          enable = hasDelay;
          delay  = pamCfg.failDelayMicros;
        };
        enableUMask = true;
        rules = {
          auth    = mkFaillockAuth "doas";
          account = mkFaillockAccount "doas";
          session.umask.settings.umask = pamCfg.umask;
        };
      };
    } // lib.optionalAttrs pamCfg.sshUsePam {
      sshd =
        let
          sshdUnixOn = kikkoVars.sshPasswordAuth or false;
        in {
          startSession = true;
          unixAuth     = lib.mkForce sshdUnixOn;
          u2f.enable   = pamCfg.u2fEnable;
          logFailures  = lib.mkForce false;
          failDelay = {
            enable = hasDelay;
            delay  = pamCfg.failDelayMicros;
          };
          enableUMask = true;
          rules = {
            auth    = mkFaillockAuth "sshd";
            account = (mkFaillockAccount "sshd") // {
              access = {
                enable     = true;
                order      = (pamUnixAcctOrder "sshd") - 500;
                control    = "required";
                modulePath = "${pamPkg}/lib/security/pam_access.so";
                args       = [ "nodns" "accessfile=/etc/security/access.conf" ];
              };
            };
            session.umask.settings.umask = pamCfg.umask;
          };
        };
    };
  };

  time.timeZone = kikkoVars.timeZone or "America/New_York";
  i18n = {
    defaultLocale = kikkoVars.locale or "en_US.UTF-8";
    extraLocales  = if hostMinimal then [] else i18nLocales;
    inputMethod   = if hostMinimal then { enable = false; } else fcitx5InputMethodConfig;
  };
  services.xserver.xkb = {
    layout  = kikkoVars.xkbLayout or "us";
    variant = kikkoVars.xkbVariant or "";
    options = kikkoVars.xkbOptions or "caps:backspace";
  };
  console = {
    earlySetup = true;
    useXkbConfig = (kikkoVars.consoleKeyMap or null) == null;
    packages = [ pkgs.spleen ];
    font = "spleen-16x32";
  } // lib.optionalAttrs ((kikkoVars.consoleKeyMap or null) != null) {
    keyMap = kikkoVars.consoleKeyMap;
  };

  # 2. ZRAM swap & earlyoom
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50;
    priority = 100;
  };

  services.earlyoom = {
    enable = true;
    freeMemThreshold = 4;
    freeSwapThreshold = 10;
    enableNotifications = false;
    extraArgs = [
      "-g"
      "--avoid" "(^|/)(systemd|Hyprland|hyprlock|seatd|waybar|foot|tmux|zellij|vim|bcachefs|dnscrypt-proxy|chronyd|wpa_supplicant|iwd|NetworkManager|dhcpcd)$"
      "--prefer" "(^|/)(qemu-system-x86_64|cloud-hypervisor|crosvm|nix-daemon|nix|waypipe)$"
    ];
  };

  # 3. Softpanorama & NixOS protective mount regimen
  users.groups =
    {
      proc.gid = 300;
      vmconsole = {};
      fido = {};
      ${sftpUser} = {};
    }
    // lib.optionalAttrs (effectiveEnableWifi && hostNetworkBackend == "iwd") {
      kikko-wifi = {};
    }
    // lib.optionalAttrs (!airgapHost) {
      dnscrypt-proxy.gid = dnscryptUid;
    }
    // lib.optionalAttrs isolateVmUids (
      { ${vmWsGroup} = {}; }
      // builtins.listToAttrs (map (vm: {
        name = vm.vmUser;
        value = { gid = vm.vmUid; };
      }) (normalizedVms ++ normalizedAppVms))
      // lib.optionalAttrs (hostConfig.windowsKvm or false) {
        ${winVmUser}.gid = winVmUid;
      }
    );

  boot.specialFileSystems."/proc" = {
    device = "proc";
    options = [
      "nosuid"
      "nodev"
      "noexec"
      "relatime"
      "hidepid=2"
      "gid=300"
    ];
  };

  boot.specialFileSystems."/dev/shm" = {
    options = [ "nosuid" "nodev" "noexec" ];
  };

  # Mirror static anti-fingerprinting `/etc/machine-id` into Stage-1 systemd initrd so
  # early boot uses the exact same deterministic machine-id before switch-root.
  boot.initrd.systemd.contents = lib.optionalAttrs (resolvedMachineId != null) {
    "/etc/machine-id".text = "${resolvedMachineId}\n";
  };

  fileSystems =
    {
      "/tmp" = {
        device = "tmpfs";
        fsType = "tmpfs";
        options =
          [ "nodev" "nosuid" ]
          ++ lib.optional tmpNoexec "noexec"
          ++ [ "mode=1777" "size=50%" ];
      };
    }
    // (storageLib.mkHostProtectiveFileSystems storagePlan);

  # 4. Hardened networking, Chrony, DNSCrypt-Proxy & Two-Unit SSH/SFTP Airlock
  inherit (netLib) networking;
  services.timesyncd.enable = false;
  services.chrony           = netLib.chronyConfig;
  services.dnscrypt-proxy   = netLib.dnscryptProxyConfig;
  services.openssh          = netLib.opensshConfig;
  # Opt-in USBGuard Host USB authorization daemon (`host.usbGuard.enable = true`;
  # `dbus.enable = false` by default so it stays Polkit-free unless `host.usbGuard.dbus = true`)
  services.usbguard = lib.mkIf (hostUsbGuard.enable or false) (
    {
      enable               = true;
      dbus.enable          = hostUsbGuardDbus;
      presentDevicePolicy  = hostUsbGuard.presentDevicePolicy or "allow";
      implicitPolicyTarget = hostUsbGuard.implicitPolicyTarget or "block";
    }
    // lib.optionalAttrs ((hostUsbGuard.rules or "") != "") {
      rules = hostUsbGuard.rules;
    }
  );
  services.dbus.packages = lib.optionals (effectiveEnableWifi && hostNetworkBackend == "iwd") [
    netLib.iwdDbusPolicyPkg
  ];
  services.udisks2.enable = hostUdisks2;

  # Hardened-Gentoo-inspired system-wide glibc memory allocator (`environment.memoryAllocator.provider`)
  environment.memoryAllocator.provider = hostMemoryAllocator;

  # 5. KVM/VSOCK/FIDO2 udev, Polkit-free seatd, PipeWire playback-only VM socket & Hyprland
  boot.kernelModules =
    lib.optionals hasAnyVm (
      lib.optional (effectiveCpuVendor == "amd") "kvm-amd"
      ++ lib.optional (effectiveCpuVendor == "intel") "kvm-intel"
      ++ [ "vhost-vsock" ]
    )
    ++ lib.optional (lib.any (v: ((v.hardware or {}).vfioPci or []) != []) (normalizedVms ++ normalizedAppVms)) "vfio_pci"
    ++ [ "tcp_bbr" "sch_fq" ];
  services.udev.extraRules =
    let
      hwPassthroughUdevRules =
        lib.concatMapStrings (vm:
          let
            hw       = vm.hardware or { usb = []; serial = []; vfioPci = []; };
            aclUser  = if isolateVmUids then vm.vmUser else devUser;
            usbRules = lib.concatMapStrings (pair:
              let parts = lib.splitString ":" (lib.toLower pair); in
              if builtins.length parts == 2 then
                "ACTION==\"add|change\", SUBSYSTEM==\"usb\", ENV{DEVTYPE}==\"usb_device\", ATTR{idVendor}==\"${builtins.elemAt parts 0}\", ATTR{idProduct}==\"${builtins.elemAt parts 1}\", RUN+=\"${pkgs.acl}/bin/setfacl -m u:${aclUser}:rw $devnode\"\n"
              else ""
            ) (hw.usb or []);
            serRules = lib.concatMapStrings (devPath:
              let base = builtins.baseNameOf devPath; in
              "ACTION==\"add|change\", SUBSYSTEM==\"tty\", KERNEL==\"${base}\", RUN+=\"${pkgs.acl}/bin/setfacl -m u:${aclUser}:rw $devnode\"\n"
            ) (hw.serial or []);
          in
          usbRules + serRules
        ) (normalizedVms ++ normalizedAppVms);
    in
    ''
    ACTION=="add|change", KERNEL=="vhost-vsock", GROUP="kvm", MODE="0660"
    ${lib.optionalString (!isPhase1) ''
    ACTION=="add|change", SUBSYSTEM=="hidraw", KERNEL=="hidraw*", PROGRAM="${pkgs.kikko-ipc-helpers}/bin/kikko-fido2-broker --match-hidraw-rd /sys%p/device/report_descriptor", GROUP="fido", MODE="0660"
    ''}${hwPassthroughUdevRules}# Disable Linux framebuffer TTY cursor blinking (pairs with systemd.tmpfiles.rules for late-bound DRM drivers)
    ACTION=="add|change", SUBSYSTEM=="graphics", KERNEL=="fbcon", ATTR{cursor_blink}="0"
    # Whole-disk block-device I/O schedulers (none for NVMe/SSD; bfq for rotational HDD & SD/MMC)
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/scheduler}="none"
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sd[a-z]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sd[a-z]*", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="mmcblk[0-9]*", ATTR{queue/scheduler}="bfq"
  '';

  services.seatd.enable = !hostMinimal;
  security.rtkit.enable = hostRtkit && !hostMinimal;
  services.pipewire =
    {
      enable = !hostMinimal;
    }
    // lib.optionalAttrs (!hostMinimal) {
      audio.enable = true;
      pulse.enable = true;
      alsa.enable = true;
    wireplumber = {
      enable = true;
      extraScripts."client/find-kikko-vm-access.lua" = ''
        local cutils = require ("common-utils")
        local lutils = require ("linking-utils")
        local log = Log.open_topic ("s-client")

        local kikko_vm_pm = PermissionManager ()
        -- Least-privilege read/execute default (no global write/metadata mutation across Host streams)
        kikko_vm_pm:set_default_permissions (Perm.RX)

        -- Deny microphone / audio capture, duplex streams, monitor taps, devices,
        -- metadata, and camera nodes for playback-only VM sockets
        kikko_vm_pm:add_interest_match_simple (Perm.NONE,
          Interest {
            type = "node",
            Constraint { "media.class", "matches", "Audio/Source*" },
          }
        )
        kikko_vm_pm:add_interest_match_simple (Perm.NONE,
          Interest {
            type = "node",
            Constraint { "media.class", "matches", "Audio/Duplex*" },
          }
        )
        kikko_vm_pm:add_interest_match_simple (Perm.NONE,
          Interest {
            type = "node",
            Constraint { "media.class", "matches", "Stream/Input/Audio*" },
          }
        )
        kikko_vm_pm:add_interest_match_simple (Perm.NONE,
          Interest {
            type = "node",
            Constraint { "media.class", "matches", "Video/Source*" },
          }
        )
        kikko_vm_pm:add_interest_match_simple (Perm.NONE,
          Interest {
            type = "node",
            Constraint { "stream.capture.sink", "=", "true" },
          }
        )
        kikko_vm_pm:add_interest_match_simple (Perm.NONE,
          Interest {
            type = "port",
            Constraint { "port.monitor", "=", "true" },
          }
        )
        kikko_vm_pm:add_interest_match_simple (Perm.NONE,
          Interest {
            type = "device",
          }
        )
        kikko_vm_pm:add_interest_match_simple (Perm.NONE,
          Interest {
            type = "metadata",
          }
        )
        -- Isolate cross-VM / Host audio stream metadata and mute/kill control:
        -- playback-only VMs may control only their own Stream/Output/Audio* nodes.
        kikko_vm_pm:add_interest_match (
          function (_, client, obj)
            local cid = tostring (client ["bound-id"])
            local owner = obj:get_property ("client.id")
            if owner ~= nil and tostring (owner) == cid then
              return Perm.ALL
            end
            return Perm.NONE
          end,
          Interest {
            type = "node",
            Constraint { "media.class", "matches", "Stream/Output/Audio*" },
          }
        )
        -- Hide peer clients while allowing each VM client to see its own bound client object
        kikko_vm_pm:add_interest_match (
          function (_, client, obj)
            if tostring (obj ["bound-id"]) == tostring (client ["bound-id"]) then
              return Perm.ALL
            end
            return Perm.NONE
          end,
          Interest {
            type = "client",
          }
        )
        -- Allow playback routing into Host Audio/Sink nodes without exposing write/metadata control
        kikko_vm_pm:add_interest_match_simple (Perm.R | Perm.X,
          Interest {
            type = "node",
            Constraint { "media.class", "matches", "Audio/Sink*" },
          }
        )

        -- Synchronous policy barrier: reject any capture / monitor-tap link originating from
        -- a playback-only VM client before linking/prepare-link creates the PipeWire link.
        SimpleEventHook {
          name = "linking/block-kikko-vm-capture",
          before = "linking/prepare-link",
          after = {
            "linking/find-default-target",
            "linking/find-best-target",
            "linking/get-filter-from-target",
          },
          interests = {
            EventInterest {
              Constraint { "event.type", "=", "select-target" },
            },
          },
          execute = function (event)
            local _, om, si, si_props, _, target = lutils:unwrap_select_target_event (event)
            if target == nil or si_props == nil then
              return
            end
            if si_props ["item.node.direction"] ~= "input" then
              return
            end
            local node = si:get_associated_proxy ("node")
            if node == nil then
              return
            end
            local cid = node.properties ["client.id"]
            if cid == nil then
              return
            end
            local client = om:lookup {
              type = "client",
              Constraint { "object.id", "=", tostring (cid) },
            }
            if client ~= nil and cutils.get_client_access (client.properties) == "kikko-vm-playback" then
              log:notice (si, "blocking capture/monitor link for playback-only VM client " .. tostring (cid))
              event:set_data ("target", nil)
            end
          end,
        }:register ()

        SimpleEventHook {
          name = "client/find-kikko-vm-access",
          before = "client/find-default-access",
          after = "client/find-config-access",
          interests = {
            EventInterest {
              Constraint { "event.type", "=", "select-access" },
            },
          },
          execute = function (event)
            if event:get_data ("permission-manager") ~= nil then
              return
            end
            local client = event:get_subject ()
            local access = cutils.get_client_access (client.properties)
            if access == "kikko-vm-playback" then
              log:info (client, "Attaching Kikko playback-only PermissionManager (Audio/Source* = Perm.NONE)")
              event:set_data ("effective-access", "kikko-vm-playback")
              event:set_data ("permission-manager", kikko_vm_pm)
            end
          end
        }:register ()

        kikko_vm_pm:activate (Features.ALL, function (_, e)
          if e then
            log:warning ("failed to activate kikko_vm_pm: " .. tostring (e))
          end
        end)
      '';
      extraConfig."20-kikko-vm-playback" = {
        "wireplumber.components" = [
          {
            name = "client/find-kikko-vm-access.lua";
            type = "script/lua";
            provides = "kikko.vm-playback-access";
          }
        ];
        "wireplumber.profiles" = {
          main = {
            "kikko.vm-playback-access" = "required";
          };
        };
      };
    };
    extraConfig.pipewire-pulse."20-kikko-vm-audio" = {
      "pulse.properties" = {
        "server.address" = [
          "unix:native"
          {
            address = "unix:kikko-vm-playback";
            "max-clients" = 32;
            "listen-backlog" = 16;
            "client.access" = "kikko-vm-playback";
          }
        ];
        "pulse.allow-module-loading" = false;
      };
    };
  };

  xdg.portal =
    {
      enable = !hostMinimal;
    }
    // lib.optionalAttrs (!hostMinimal) {
      extraPortals = [
        pkgs.xdg-desktop-portal-hyprland
        pkgs.xdg-desktop-portal-gtk
      ];
      config.common.default = [ "hyprland" "gtk" ];
    };
  programs.hyprland = {
    enable = !hostMinimal;
    withUWSM = false;
    xwayland.enable = hostEnableXwayland;
  };

  fonts.packages =
    if hostMinimal then
      [ pkgs.spleen ]
    else
      (with pkgs; [
        spleen
        jetbrains-mono
        nerd-fonts.jetbrains-mono
        ibm-plex
      ]) ++ hostI18nFonts;
  fonts.fontconfig = {
    defaultFonts = i18nFontconfigDefaults;
    localConf = ''
      <?xml version="1.0"?>
      <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
      <fontconfig>
        <dir>/usr/local/share/fonts</dir>
        <dir>/usr/share/fonts</dir>
      </fontconfig>
    '';
  };

  users.defaultUserShell = pkgs.bashInteractive;
  programs.zsh.enable = false;
  programs.fish.enable = !hostMinimal;
  documentation.man.cache.enable = false;
  environment.shells =
    if hostMinimal then []
    else
      [ pkgs.fish ]
      ++ lib.optional (builtins.elem "nushell" hostExtraShells) pkgs.nushell
      ++ lib.optional (builtins.elem "elvish" hostExtraShells) pkgs.elvish;
  programs.bash.interactiveShellInit = ''
    if [ -r "''${XDG_CONFIG_HOME:-$HOME/.config}/bash/bashrc" ]; then
      . "''${XDG_CONFIG_HOME:-$HOME/.config}/bash/bashrc"
    fi
  '';
  programs.bash.loginShellInit = lib.optionalString (bootstrapPhase != "full") ''
    if [ -t 0 ] && [ -t 1 ]; then
      printf '\n'
      printf '=============================================================================\n'
      printf ' Kikko Multi-Phase Bootstrap: active stage is "%s"\n' "${bootstrapPhase}"
      printf ' Your encrypted persistent disk & networking are ready.\n'
      printf ' Run `%s kikko-hydrate` to install Desktop, Custom Kernels & Guest VMs.\n' "${privCmd}"
      printf ' Inspect status anytime: `kikko-hydrate status`\n'
      printf '=============================================================================\n\n'
    fi
  '';

  # 6. Declarative `/etc` entries (merging `hostRootfsBundle.etcEntries`, `netLib.etcEntries`, PAM, quotas & `ctl.json`)
  environment.etc = lib.mkMerge [
    hostRootfsBundle.etcEntries
    netLib.etcEntries
    {
      "securetty".text =
        if pamCfg.denyRootConsole then ''
          # Direct root console & UART login disabled per Kikko PAM policy (`pam.denyRootConsole = true`).
          # Enforced via `pam_securetty.so noconsole` + `pam_access.so` (`/etc/security/access.conf`).
          # Log in as '${adminUser}' and escalate via `${privCmd}`.
        '' else ''
          tty1
          tty2
          tty3
          tty4
          tty5
          tty6
          ${lib.optionalString (serialConsoleCfg.host or false) (serialConsoleCfg.hostPort or "ttyS0")}
        '';

      "security/access.conf".text = ''
        # Linux-PAM `pam_access.so` Login Access Control
        # Never allow the chrooted SFTP-only dropbox account to open local/TTY sessions
        - : ${sftpUser} : LOCAL
      '' + lib.optionalString pamCfg.denyRootConsole ''
        # Deny direct `root` login across all consoles, TTYs, and remote origins
        - : root : ALL
      '';

      "security/faillock.conf".text = ''
        # Linux-PAM `pam_faillock.so` Brute-Force Lockout Policy
        dir = /run/faillock
        deny = ${toString pamCfg.faillockDeny}
        fail_interval = ${toString pamCfg.faillockIntervalSec}
        unlock_time = ${toString pamCfg.faillockUnlockSec}
        silent
        nodelay
      '';

      "kikko/bootstrap-phase.json" = {
        mode = "0644";
        text = builtins.toJSON {
          schemaVersion  = 1;
          phase          = bootstrapPhase;
          mode           = bootstrapMode;
          isPhase1       = bootstrapPhase == "phase1";
          needsHydration = bootstrapPhase != "full";
          hostName       = kikkoVars.hostName or "kikko";
          filesystem     = storagePlan.filesystem;
          kernel         = if builtins.isString (hostConfig.kernel or null) then hostConfig.kernel else "custom";
          hostMinimal    = hostMinimal;
          hasVms         = hasAnyVm;
          privCmd        = privCmd;
        } + "\n";
      };

      "kikko/ctl.json" = {
        mode = "0644";
        text = builtins.toJSON {
          schemaVersion = 1;
          inherit
            hostName
            privCmd
            sshPort
            disableIpv6
            isolateVmUids
            nftFamily
            tmpNoexec
            enableWorkspaceQuota
            targetDisk
            luksRootSectorSize
            vmBaseStateDir
            devWorkspacesDir
            defaultVmId
            vmRangeLabel
            effectiveCpuVendor;
          dnscryptBaseToml = toString dnscryptBaseToml;
          sshUsePam       = pamCfg.sshUsePam;
          pwqualityEnable = pamCfg.pwqualityEnable or false;
          enableWifi      = effectiveEnableWifi;
          airgap          = airgapHost;
          minimal         = hostMinimal;
          enablePolkit    = hostEnablePolkit;
          networkBackend  = hostNetworkBackend;
          inetInterface   = kikkoVars.inetInterface or "wlan0";
          hasVms          = hasAnyVm;
          gpuDriver       = hostGpu.driver;
          expectedLockdown = if isBalancedHostKernel then "integrity" else "confidentiality";
          staticMachineId = resolvedMachineId != null;
          storage         = storagePlan.ctlSummary;
          sftpUploadDir = "${sftpChrootDir}/upload";
          etcKikkoDir   = "/etc/kikko";
          runDir        = "/run";
          vms = map (vm: {
            inherit (vm) id name description profileKey;
          }) normalizedVms;
          appAliases = map (v: v.shortAlias) normalizedAppVms;
          bins = {
            kikkoCtl   = "/run/current-system/sw/bin/kikko-ctl";
            kikkoDoc   = "/run/current-system/sw/bin/kikko-doctor";
            kikkoDocs  = "/run/current-system/sw/bin/kikko-docs";
            vmshell    = "/run/current-system/sw/bin/vmshell";
            vmfind     = "/run/current-system/sw/bin/vmfind";
            vmgui      = "/run/current-system/sw/bin/vmgui";
            kikkoApp   = "/run/current-system/sw/bin/kikko-app";
            systemctl  = "${pkgs.systemd}/bin/systemctl";
            systemdRun = "${pkgs.systemd}/bin/systemd-run";
            journalctl = "${pkgs.systemd}/bin/journalctl";
            nvme       = "${pkgs.nvme-cli}/bin/nvme";
            janet      = "${pkgs.janet}/bin/janet";
            install    = "${pkgs.coreutils}/bin/install";
            stty       = "${pkgs.coreutils}/bin/stty";
            modprobe   = "${pkgs.kmod}/bin/modprobe";
          } // lib.optionalAttrs (!hostMinimal) {
            fzf        = "${pkgs.fzf}/bin/fzf";
          } // lib.optionalAttrs (!airgapHost) {
            dnscryptProxy = "${pkgs.dnscrypt-proxy}/bin/dnscrypt-proxy";
          } // lib.optionalAttrs (effectiveEnableWifi && hostNetworkBackend == "wpa_supplicant") {
            wpaCli     = "${pkgs.wpa_supplicant}/bin/wpa_cli";
          } // lib.optionalAttrs (effectiveEnableWifi && hostNetworkBackend == "iwd") (
            {
              iwctl    = "${pkgs.iwd}/bin/iwctl";
            } // lib.optionalAttrs (!hostMinimal) {
              impala   = "${pkgs.impala}/bin/impala";
            }
          ) // lib.optionalAttrs (!airgapHost && hostNetworkBackend == "networkmanager") {
            nmcli      = "${pkgs.networkmanager}/bin/nmcli";
            nmtui      = "${pkgs.networkmanager}/bin/nmtui";
          } // lib.optionalAttrs (storagePlan.filesystem == "btrfs") {
            btrfs      = "${pkgs.btrfs-progs}/bin/btrfs";
          } // lib.optionalAttrs (storagePlan.filesystem == "bcachefs") {
            bcachefs   = "${pkgs.bcachefs-tools}/bin/bcachefs";
          } // lib.optionalAttrs (storagePlan.filesystem == "zfs") {
            zfs        = "${pkgs.zfs}/bin/zfs";
            zpool      = "${pkgs.zfs}/bin/zpool";
          } // lib.optionalAttrs storagePlan.lvm.enable (
            let lvmPkg = (config.services.lvm or {}).package or pkgs.lvm2; in {
              lvcreate   = "${lvmPkg}/bin/lvcreate";
              lvremove   = "${lvmPkg}/bin/lvremove";
              lvs        = "${lvmPkg}/bin/lvs";
              lvconvert  = "${lvmPkg}/bin/lvconvert";
            }
          ) // lib.optionalAttrs (storagePlan.filesystem != "zfs" && storagePlan.filesystem != "btrfs") {
            quotaon    = "${pkgs.linuxquota}/bin/quotaon";
          } // lib.optionalAttrs (
            lib.any (v: (v.hypervisor or "qemu-kvm") == "crosvm") normalizedAppVms
            && (pkgs ? crosvm)
            && pkgs.stdenv.hostPlatform.isLinux
          ) {
            crosvm = "${pkgs.crosvm}/bin/crosvm";
          };
        } + "\n";
      };

      "kikko/vm-runtime.json" =
        let
          allFleetVms = normalizedVms ++ normalizedAppVms;
          hasChVm     = lib.any (v: (v.hypervisor or "qemu-kvm") == "cloud-hypervisor") normalizedAppVms;
          hasCrosvmVm = lib.any (v: (v.hypervisor or "qemu-kvm") == "crosvm") normalizedAppVms;
          hasVfsVm    = hasChVm || hasCrosvmVm || lib.any (v: (v.workspaceBackend or "virtiofs") == "virtiofs" || (v.storeBackend or "squashfs") == "hardlink-virtiofs") allFleetVms;
          hasPasstVm  = hasChVm || hasCrosvmVm || (hostConfig.windowsKvm or false) || lib.any (v: (v.network.mode or "passt") == "passt") allFleetVms;
          appAliasMap = builtins.listToAttrs (lib.concatMap (vm: [
            { name = vm.shortAlias; value = vm.appKey; }
            { name = vm.appKey;     value = vm.appKey; }
          ]) normalizedAppVms);
        in
        {
          mode = "0644";
          text = builtins.toJSON {
            schemaVersion = 1;
            inherit
              adminUser
              devUser
              privCmd
              disableIpv6
              isolateVmUids
              vmBaseStateDir
              devWorkspacesDir
              defaultVmId
              vmRangeLabel
              vmIds;
            brokerVsockPort         = vmLib.brokerVsockPort;
            hasCloudHypervisorAppVm = hasChVm;
            filesystem              = storagePlan.filesystem;
            zfsPoolName             = storagePlan.zfs.poolName or "rpool";
            workspaceQuotaMount     = storagePlan.capabilities.workspaceQuotaMount;
            appKeys                 = map (v: v.appKey) normalizedAppVms;
            inherit appAliasMap;
            activeProfileKeys       = lib.unique (map (v: v.profileKey) allFleetVms);
            bins = {
              qemu              = if hasAnyVm then "${pkgs.qemu_kvm}/bin/qemu-system-x86_64" else "";
              cloudHypervisor   = if hasChVm then "${pkgs.cloud-hypervisor}/bin/cloud-hypervisor" else "";
              crosvm            = if hasCrosvmVm then "${pkgs.crosvm}/bin/crosvm" else "";
              virtiofsd         = if hasVfsVm then "${pkgs.virtiofsd}/bin/virtiofsd" else "";
              passt             = if hasPasstVm then "${pkgs.passt}/bin/passt" else "";
              waypipe           = if (!hostMinimal && hasAnyVm) then "${pkgs.waypipe}/bin/waypipe" else "";
              kikkoWaylandRelay = if isPhase1 then "" else "${pkgs.kikko-ipc-helpers}/bin/kikko-wayland-relay";
              kikkoSerialHub    = if isPhase1 then "" else "${pkgs.kikko-ipc-helpers}/bin/kikko-serial-hub";
              kikkoVsockGate    = if isPhase1 then "" else "${pkgs.kikko-ipc-helpers}/bin/kikko-vsock-gate";
              kikkoMcastJoin    = if isPhase1 then "" else "${pkgs.kikko-ipc-helpers}/bin/kikko-mcast-join";
              kikkoFido2Broker  = if isPhase1 then "" else "${pkgs.kikko-ipc-helpers}/bin/kikko-fido2-broker";
              kikkoSysCli       = if isPhase1 then "" else "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli";
              kikkoVmCli        = if isPhase1 then "" else "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli";
              truncate          = "${pkgs.coreutils}/bin/truncate";
              mkfsExt4          = "${pkgs.e2fsprogs}/bin/mkfs.ext4";
              debugfs           = "${pkgs.e2fsprogs}/bin/debugfs";
              ip                = "${pkgs.iproute2}/bin/ip";
              setfacl           = "${pkgs.acl}/bin/setfacl";
              cp                = "${pkgs.coreutils}/bin/cp";
              du                = "${pkgs.coreutils}/bin/du";
              systemctl         = "${pkgs.systemd}/bin/systemctl";
              foot              = if hostMinimal then "" else "${pkgs.foot}/bin/foot";
              fuzzel            = if hostMinimal then "" else "${pkgs.fuzzel}/bin/fuzzel";
              fzf               = if hostMinimal then "" else "${pkgs.fzf}/bin/fzf";
              git               = "${pkgs.git}/bin/git";
              notifySend        = if hostMinimal then "" else "${pkgs.libnotify}/bin/notify-send";
              wlCopy            = if hostMinimal then "" else "${pkgs.wl-clipboard}/bin/wl-copy";
              wlPaste           = if hostMinimal then "" else "${pkgs.wl-clipboard}/bin/wl-paste";
              repquota          = if storagePlan.filesystem == "zfs" || storagePlan.filesystem == "btrfs" then "" else "${pkgs.linuxquota}/bin/repquota";
              btrfs             = if storagePlan.filesystem == "btrfs" then "${pkgs.btrfs-progs}/bin/btrfs" else "";
              zfs               = if storagePlan.filesystem == "zfs" then "${pkgs.zfs}/bin/zfs" else "";
              bash              = "${pkgs.bashInteractive}/bin/bash";
            };
          } + "\n";
        };

      "projid".text =
        "root:0\n"
        + lib.concatMapStringsSep "\n" (
          vm: "${vm.id}:${toString vm.projId}"
        ) normalizedVms
        + lib.optionalString (normalizedAppVms != []) (
          "\n" + lib.concatMapStringsSep "\n" (
            vm: "${vm.appKey}:${toString vm.appProjId}"
          ) normalizedAppVms
        ) + "\n";

      "projects".text =
        lib.concatMapStringsSep "\n" (
          vm: "${toString vm.projId}:${devWorkspacesDir}/${vm.id}"
        ) normalizedVms
        + lib.optionalString (normalizedAppVms != []) (
          "\n" + lib.concatMapStringsSep "\n" (
            vm: "${toString vm.appProjId}:${devWorkspacesDir}/${vm.appKey}"
          ) normalizedAppVms
        ) + "\n";
    }
    (lib.optionalAttrs (pamCfg.pwqualityEnable or false) {
      "security/pwquality.conf".text = ''
        # Linux-PAM `pam_pwquality.so` Password Strength Policy (pam.pwqualityEnable = true)
        minlen = ${toString (pwqCfg.minlen or 14)}
        minclass = ${toString (pwqCfg.minclass or 3)}
        dcredit = ${toString (pwqCfg.dcredit or 0)}
        ucredit = ${toString (pwqCfg.ucredit or 0)}
        lcredit = ${toString (pwqCfg.lcredit or 0)}
        ocredit = ${toString (pwqCfg.ocredit or 0)}
        maxrepeat = ${toString (pwqCfg.maxrepeat or 3)}
        difok = ${toString (pwqCfg.difok or 4)}
      '' + lib.optionalString (pwqCfg.enforceForRoot or true) "enforce_for_root\n";
    })
    (lib.optionalAttrs (resolvedMachineId != null) {
      "machine-id" = {
        mode = "0444";
        text = "${resolvedMachineId}\n";
      };
    })
  ];

  users.users =
    {
      root = {
        shell = pkgs.bashInteractive;
      } // lib.optionalAttrs (rootPasswordHash != null) {
        hashedPassword = rootPasswordHash;
      };

      ${adminUser} = {
        isNormalUser = true;
        uid = 1000;
        description = "System Administrator";
        extraGroups =
          [ "wheel" "kvm" "vmconsole" "fido" "proc" ]
          ++ lib.optionals (!hostMinimal) [ "seat" "video" "audio" "render" ]
          ++ lib.optionals (hostMinimal && enableHostGraphics) [ "video" "render" ]
          ++ lib.optional (effectiveEnableWifi && hostNetworkBackend == "wpa_supplicant") "wpa_supplicant"
          ++ lib.optional (effectiveEnableWifi && hostNetworkBackend == "iwd") "kikko-wifi"
          ++ lib.optional (!airgapHost && hostNetworkBackend == "networkmanager") "networkmanager"
          ++ lib.optionals isolateVmUids (
            (map (vm: vm.vmUser) (normalizedVms ++ normalizedAppVms))
            ++ lib.optional (hostConfig.windowsKvm or false) winVmUser
          );
        shell = pkgs.bashInteractive;
        openssh.authorizedKeys.keys = sshAuthorizedKeys.admin or [];
      } // lib.optionalAttrs (adminPasswordHash != null) {
        hashedPassword = adminPasswordHash;
      };

      ${devUser} = {
        isNormalUser = true;
        uid = 1001;
        description = "Unprivileged Developer Account";
        extraGroups =
          [ "vmconsole" "fido" ]
          ++ lib.optionals (!hostMinimal) [ "seat" "video" "audio" "render" ]
          ++ lib.optional (!hostMinimal && effectiveEnableWifi && hostNetworkBackend == "wpa_supplicant") "wpa_supplicant"
          ++ lib.optional (!hostMinimal && effectiveEnableWifi && hostNetworkBackend == "iwd") "kikko-wifi"
          ++ lib.optional (!hostMinimal && !airgapHost && hostNetworkBackend == "networkmanager") "networkmanager"
          ++ lib.optionals (hostMinimal && enableHostGraphics) [ "video" "render" ]
          ++ lib.optionals isolateVmUids (
            (map (vm: vm.vmUser) (normalizedVms ++ normalizedAppVms))
            ++ lib.optional (hostConfig.windowsKvm or false) winVmUser
          );
        shell = pkgs.bashInteractive;
      } // lib.optionalAttrs (devPasswordHash != null) {
        hashedPassword = devPasswordHash;
      };

      ${sftpUser} = {
        isNormalUser = true;
        uid = 1002;
        group = sftpUser;
        home = "/upload";
        createHome = false;
        description = "Chrooted SFTP-Only Account";
        shell = "${pkgs.shadow}/bin/nologin";
        openssh.authorizedKeys.keys = sshAuthorizedKeys.sftp or [];
      } // lib.optionalAttrs (sftpPasswordHash != null) {
        hashedPassword = sftpPasswordHash;
      };
    }
    // lib.optionalAttrs (!airgapHost) {
      dnscrypt-proxy = {
        isSystemUser = true;
        uid = dnscryptUid;
        group = "dnscrypt-proxy";
        description = "Kikko Static DNSCrypt-Proxy Resolver Account";
      };
    }
    // lib.optionalAttrs isolateVmUids (
      builtins.listToAttrs (map (vm: {
        name = vm.vmUser;
        value = {
          isSystemUser = true;
          uid = vm.vmUid;
          group = vm.vmUser;
          extraGroups =
            [ "kvm" vmWsGroup ]
            ++ lib.optionals ((vm.gui.accel or "waypipe") == "crosvm-gpu") [ "video" "render" ];
          description = "Isolated Kikko hypervisor account for VM ${vm.appKey or vm.id}";
        };
      }) (normalizedVms ++ normalizedAppVms))
      // lib.optionalAttrs (hostConfig.windowsKvm or false) {
        ${winVmUser} = {
          isSystemUser = true;
          uid = winVmUid;
          group = winVmUser;
          extraGroups = [ "kvm" ];
          description = "Isolated Kikko hypervisor account for Windows KVM VMs";
        };
      }
    );

  hjem = {
    clobberByDefault = true;
    users = {
      root         = mkHjemUserConfig { isHost = true; isDesktopUser = false; isMinimalHost = hostMinimal; };
      ${adminUser} = mkHjemUserConfig { isHost = true; isDesktopUser = !hostMinimal; isMinimalHost = hostMinimal; };
      ${devUser}   = mkHjemUserConfig { isHost = true; isDesktopUser = !hostMinimal; isMinimalHost = hostMinimal; };
    };
  };

  systemd.user.tmpfiles.rules =
    commonUserXdgTmpfilesRules
    ++ lib.optionals (!hostMinimal) [
      "d %t/cliphist 0700 - - -"
      "d %h/.local/state/kikko 0700 - - -"
      "d %h/.local/state/kikko/current 0700 - - -"
      "d %h/.local/state/kikko/workspace-layouts 0700 - - -"
      "d %h/.cache/kikko 0700 - - -"
      "d %h/Downloads 0750 - - -"
      "d %h/Documents 0750 - - -"
      "d %h/Pictures 0750 - - -"
      "d %h/Pictures/Screenshots 0750 - - -"
      "d %h/Videos 0750 - - -"
      "d %h/Videos/Screencasts 0750 - - -"
    ];

  security.sudo =
    let
      declaredVmUnits =
        (map (vm: "ai-vm@${vm.id}.service") normalizedVms)
        ++ (map (vm: "kikko-app-vm@${vm.appKey}.service") normalizedAppVms);
      devVmUnitSudoRules = lib.concatMap (
        unit:
        lib.concatMap (
          verb: [
            { command = "${pkgs.systemd}/bin/systemctl ${verb} ${unit}"; options = [ "NOPASSWD" ]; }
            { command = "/run/current-system/sw/bin/systemctl ${verb} ${unit}"; options = [ "NOPASSWD" ]; }
          ]
        ) [ "start" "stop" "restart" ]
      ) declaredVmUnits;
    in
    {
    enable = !useDoas;
    wheelNeedsPassword = true;
    extraConfig = ''
      Defaults timestamp_timeout=0
      Defaults passwd_tries=3
      Defaults use_pty
    '';
    extraRules = [
      {
        groups = [ "wheel" ];
        commands = [
          { command = "/run/current-system/sw/bin/reboot"; options = [ "NOPASSWD" ]; }
          { command = "/run/current-system/sw/bin/shutdown"; options = [ "NOPASSWD" ]; }
          { command = "/run/current-system/sw/bin/poweroff"; options = [ "NOPASSWD" ]; }
          { command = "/run/current-system/sw/bin/halt"; options = [ "NOPASSWD" ]; }
          { command = "/run/current-system/sw/bin/systemctl suspend"; options = [ "NOPASSWD" ]; }
        ];
      }
    ] ++ lib.optional (!hostMinimal) {
      # Allow desktop `devUser` and `adminUser` session power controls and tightly enumerated
      # start/stop/restart strictly for declared Sandbox & App VM systemd units (zero wildcards).
      users = [ devUser adminUser ];
      commands = [
        { command = "/run/current-system/sw/bin/reboot"; options = [ "NOPASSWD" ]; }
        { command = "/run/current-system/sw/bin/shutdown"; options = [ "NOPASSWD" ]; }
        { command = "/run/current-system/sw/bin/poweroff"; options = [ "NOPASSWD" ]; }
        { command = "/run/current-system/sw/bin/halt"; options = [ "NOPASSWD" ]; }
        { command = "/run/current-system/sw/bin/systemctl suspend"; options = [ "NOPASSWD" ]; }
      ] ++ devVmUnitSudoRules;
    };
  };

  security.doas =
    let
      declaredVmUnits =
        (map (vm: "ai-vm@${vm.id}.service") normalizedVms)
        ++ (map (vm: "kikko-app-vm@${vm.appKey}.service") normalizedAppVms);
      devVmUnitDoasRules = lib.concatMap (
        unit:
        lib.concatMap (
          verb: [
            { users = [ devUser adminUser ]; runAs = "root"; noPass = true; cmd = "${pkgs.systemd}/bin/systemctl"; args = [ verb unit ]; }
            { users = [ devUser adminUser ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/systemctl"; args = [ verb unit ]; }
            { users = [ devUser adminUser ]; runAs = "root"; noPass = true; cmd = "systemctl"; args = [ verb unit ]; }
          ]
        ) [ "start" "stop" "restart" ]
      ) declaredVmUnits;
    in
    {
    enable = useDoas;
    wheelNeedsPassword = true;
    extraRules = [
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "reboot";   args = []; }
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/reboot";   args = []; }
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "shutdown"; }
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/shutdown"; }
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "poweroff"; args = []; }
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/poweroff"; args = []; }
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "halt";     args = []; }
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/halt";     args = []; }
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "systemctl"; args = [ "suspend" ]; }
      { groups = [ "wheel" ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/systemctl"; args = [ "suspend" ]; }
    ] ++ lib.optionals (!hostMinimal) ([
      # Allow desktop `devUser` session power controls and strictly enumerated VM unit controls
      # without granting unrestricted `wheel` root or `proc` group membership.
      { users = [ devUser ]; runAs = "root"; noPass = true; cmd = "reboot";   args = []; }
      { users = [ devUser ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/reboot";   args = []; }
      { users = [ devUser ]; runAs = "root"; noPass = true; cmd = "poweroff"; args = []; }
      { users = [ devUser ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/poweroff"; args = []; }
      { users = [ devUser ]; runAs = "root"; noPass = true; cmd = "halt";     args = []; }
      { users = [ devUser ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/halt";     args = []; }
      { users = [ devUser ]; runAs = "root"; noPass = true; cmd = "systemctl"; args = [ "suspend" ]; }
      { users = [ devUser ]; runAs = "root"; noPass = true; cmd = "/run/current-system/sw/bin/systemctl"; args = [ "suspend" ]; }
    ] ++ devVmUnitDoasRules);
  };

  environment.extraInit = ''
    for i in /etc/profile.d/*.sh; do
      if [ -r "$i" ]; then
        . "$i"
      fi
    done
  '';

  # 7. Storage auto-scrub, systemd units (`netLib` + `vmsLib`), tmpfiles & activation scripts
  services.bcachefs.autoScrub = {
    enable =
      storagePlan.filesystem == "bcachefs"
      && lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.14";
    interval = "weekly";
    fileSystems = [ "/" ];
  };

  services.zfs = lib.optionalAttrs (storagePlan.filesystem == "zfs") {
    autoScrub = {
      enable   = true;
      interval = "weekly";
    };
    trim.enable = storagePlan.allowDiscards or false;
  };

  systemd.slices   = vmsLib.systemdSlices;
  systemd.services =
    netLib.systemdServices
    // vmsLib.systemdServices
    // {
      "serial-getty@${serialConsoleCfg.hostPort}".enable = serialConsoleCfg.host;
      # Ensure non-root system daemons that inspect `/proc/<pid>` work cleanly under `hidepid=2,gid=300`
      earlyoom.serviceConfig.SupplementaryGroups       = [ "proc" ];
      systemd-logind.serviceConfig.SupplementaryGroups = [ "proc" ];
      dbus.serviceConfig.SupplementaryGroups           = [ "proc" ];
      dbus-broker.serviceConfig.SupplementaryGroups    = [ "proc" ];
    }
    // lib.optionalAttrs (!isPhase1) {
      kikko-sleep-airlock = {
        description = "Close Kikko Timed Airlocks and Lock Sessions Prior to Sleep";
        wantedBy    = [ "sleep.target" ];
        before      = [ "sleep.target" ];
        unitConfig.StopWhenUnneeded = true;
        serviceConfig.Type = "oneshot";
        script = ''
          ${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli --multicall=kikko-ssh down >/dev/null 2>&1 || true
          ${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli --multicall=kikko-lan down >/dev/null 2>&1 || true
          ${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli --multicall=kikko-tmp lock >/dev/null 2>&1 || true
          ${pkgs.systemd}/bin/loginctl lock-sessions >/dev/null 2>&1 || true
          ${pkgs.coreutils}/bin/sync
        '';
      };
    }
    // lib.optionalAttrs (effectiveCpuVendor == "auto" && hasAnyVm) {
      kikko-kvm-autoload = {
        description = "Load Vendor-Specific KVM Hypervisor Module (cpuVendor = auto / portable)";
        wantedBy    = [ "multi-user.target" ];
        serviceConfig = {
          Type            = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          if ${pkgs.gnugrep}/bin/grep -q 'AuthenticAMD' /proc/cpuinfo 2>/dev/null; then
            ${pkgs.kmod}/bin/modprobe kvm-amd || true
          elif ${pkgs.gnugrep}/bin/grep -q 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then
            ${pkgs.kmod}/bin/modprobe kvm-intel || true
          fi
        '';
      };
    };

  systemd.targets = lib.mkIf (storagePlan.suspendLock && storagePlan.encryption.hasLuks) {
    sleep.enable        = false;
    suspend.enable      = false;
    hibernate.enable    = false;
    hybrid-sleep.enable = false;
  };

  systemd.tmpfiles.rules = [
    "d /.snapshots 0700 root root -"
    "d /root 0700 root root -"
    "d /mnt 0755 root root -"
    "d /srv 0755 root root -"
    "d /run/faillock 0755 root root -"
    "d /var/backups 0700 root root -"
    "d /var/lib/kikko 0755 root root -"
    "d /var/log/kikko-install 0700 root root -"
    "d /nix/var/nix/gcroots/kikko-vms 0755 root root -"
    "d ${sftpChrootDir} 0755 root root -"
    "d ${sftpChrootDir}/upload 0770 ${sftpUser} ${sftpUser} -"
    "d /nix/.kikko-vm-closures 0755 root root -"
    "d /etc/wireguard 0700 root root -"
    "w /sys/class/graphics/fbcon/cursor_blink - - - - 0"
    "d ${vmBaseStateDir} ${if isolateVmUids then "0711" else "0751"} root kvm -"
    "z ${vmBaseStateDir} ${if isolateVmUids then "0711" else "0751"} root kvm -"
    "d ${devWorkspacesDir} 0750 ${devUser} users -"
    "a+ /home/${devUser} - - - - u:${adminUser}:x"
    "a+ ${devWorkspacesDir} - - - - u:${adminUser}:rx"
    "L+ /usr/share/doc/kikko - - - - /run/current-system/sw/share/doc/kikko"
  ]
  ++ lib.optionals (effectiveEnableWifi && hostNetworkBackend == "wpa_supplicant") [
    "d /etc/wpa_supplicant 0750 wpa_supplicant wpa_supplicant -"
    "f /etc/wpa_supplicant/imperative.conf 0660 wpa_supplicant wpa_supplicant -"
    "z /etc/wpa_supplicant 0750 wpa_supplicant wpa_supplicant -"
    "z /etc/wpa_supplicant/imperative.conf 0660 wpa_supplicant wpa_supplicant -"
  ]
  ++ lib.optionals isolateVmUids [
    "a+ /home/${devUser} - - - - g:${vmWsGroup}:x"
    "a+ ${devWorkspacesDir} - - - - g:${vmWsGroup}:x"
  ]
  ++ lib.optionals kikkoVars.enableNftIncludes [
    "d /etc/nftables/includes/constants 0750 root root -"
    "d /etc/nftables/includes/table 0750 root root -"
    "d /etc/nftables/includes/table/${nftFamily}/filter/input 0750 root root -"
    "d /etc/nftables/includes/table/${nftFamily}/filter/forward 0750 root root -"
    "d /etc/nftables/includes/table/${nftFamily}/filter/output 0750 root root -"
  ]
  ++ hostRootfsBundle.tmpfilesRules;

  # Note: `/bin/sh` and `/usr/bin/env` are managed atomically by NixOS (`binsh` / `usrbinenv`);
  # non-atomic `rsync --delete` symlink farms over `/bin` & `/usr/bin` are retired.

  # Syncs mutable `./rootfs` / `host.provision` state paths (`/var`, `/srv`, `/opt`, `/home`, `/root`)
  system.activationScripts.kikkoRootfs = lib.stringAfter [ "users" "groups" "etc" "usrbinenv" ] hostRootfsBundle.syncScript;

  system.activationScripts.kikkoRecoveryDoc = lib.stringAfter [ "users" "groups" "etc" ] ''
    ${pkgs.coreutils}/bin/install -d -m 0700 -o root -g root /root
    ${pkgs.coreutils}/bin/install -m 0600 -o root -g root "${hostDocsBundle}/share/kikko-recovery/RECOVERY.md" /root/RECOVERY.md
  '';

  system.activationScripts.kikkoSyncAndMirrorBootMeta = lib.stringAfter [ "users" "groups" "etc" ] ''
    ${syncAndMirrorBootMetaScript} || true
  '';

  # Prune obsolete `/nix/.kikko-vm-closures/<oldProfileKey>` directories after generation switches
  system.activationScripts.kikkoGcVmClosureStores = lib.stringAfter [ "users" "groups" "etc" ] (
    if isPhase1 then ":" else ''
      ${gcVmClosureStoresScript} || true
    ''
  );

  # When reverting `system.machineId` back to `null` on a live `nixos-rebuild switch`,
  # NixOS `setup-etc.pl` unlinks the previously managed `/etc/machine-id` via `/etc/.clean`.
  # Regenerate a valid persistent `/etc/machine-id` immediately on live hosts (skipped inside
  # `nixos-enter` chroots) so D-Bus/journald never observe a missing machine-id until reboot.
  system.activationScripts.kikkoMachineIdRecovery =
    lib.mkIf (resolvedMachineId == null) (lib.stringAfter [ "etc" ] ''
      if [ ! -s /etc/machine-id ] && [ -z "''${IN_NIXOS_ENTER:-}" ]; then
        ${pkgs.systemd}/bin/systemd-machine-id-setup --root=/ >/dev/null 2>&1 || true
      fi
    '');

  # 8. Host session environment, GnuPG & lean Host hypervisor package base
  programs.bash.completion.enable = true;
  environment.localBinInPath = true;
  environment.pathsToLink = [ "/share/doc/kikko" ];

  environment.sessionVariables =
    commonMonochromeCliEnv
    // {
      EDITOR = "vim";
      VISUAL = "vim";
      XKB_DEFAULT_LAYOUT = kikkoVars.xkbLayout or "us";
      XKB_DEFAULT_VARIANT = kikkoVars.xkbVariant or "";
      XKB_DEFAULT_OPTIONS = kikkoVars.xkbOptions or "caps:backspace";
    }
    // lib.optionalAttrs (!hostMinimal) {
      NIXOS_OZONE_WL  = "1";
      LIBSEAT_BACKEND = "seatd";
    }
    // lib.optionalAttrs (!hostMinimal && isNvidiaGpu && !((hostGpu.prime.enable or false) && (hostGpu.prime.mode or "offload") == "offload")) {
      LIBVA_DRIVER_NAME         = "nvidia";
      __GLX_VENDOR_LIBRARY_NAME = "nvidia";
    }
    // (hostConfig.env or {});

  environment.shellAliases = hostConfig.shellAliases or {};

  programs.gnupg.agent = {
    enable = true;
    enableSSHSupport = true;
    pinentryPackage = pkgs.pinentry-tty;
  };

  environment.systemPackages =
    (if hostMinimal then minimalHostPackages else commonPackages)
    ++ [
      hostDocsBundle
    ]
    ++ lib.optional hasAnyVm pkgs.qemu_kvm
    ++ lib.optionals (!hostMinimal) (with pkgs; [
      acpi
      brightnessctl
      cliphist
      dosfstools
      e2fsprogs
      efibootmgr
      ethtool
      fnott
      foot
      fuzzel
      grim
      hypridle
      hyprlock
      hyprpicker
      hyprsunset
      imv
      libnotify
      lm_sensors
      (if isNvidiaGpu && allowUnfree then nvtopPackages.full
       else if hostGpu.driver == "amd" || (hostGpu.driver == "auto" && effectiveCpuVendor == "amd") then nvtopPackages.amd
       else nvtopPackages.intel)
      pamixer
      parted
      playerctl
      satty
      seatd
      slurp
      smartmontools
      swaybg
      waybar
      wf-recorder
      wl-clipboard
      wlr-randr
      wob
    ])
    ++ lib.optional (!hostMinimal && (isBalancedHostKernel || isStockHostKernel)) pkgs.powertop
    ++ lib.optional (!airgapHost && hostNetworkBackend != "networkmanager") pkgs.dhcpcd
    ++ lib.optionals effectiveEnableWifi (
      [ pkgs.iw ]
      ++ lib.optional (hostNetworkBackend == "wpa_supplicant") pkgs.wpa_supplicant
      ++ lib.optionals (hostNetworkBackend == "iwd") (
        [ pkgs.iwd ] ++ lib.optional (!hostMinimal) pkgs.impala
      )
    )
    ++ lib.optional (storagePlan.filesystem == "btrfs") pkgs.btrfs-progs
    ++ lib.optional (storagePlan.filesystem == "bcachefs") pkgs.bcachefs-tools
    ++ lib.optional (storagePlan.filesystem == "xfs") pkgs.xfsprogs
    ++ lib.optional (storagePlan.filesystem == "zfs") pkgs.zfs
    ++ lib.optional (storagePlan.lvm.enable && storagePlan.lvm.thinPool) pkgs.thin-provisioning-tools
    ++ lib.optional storagePlan.boot.isLimine pkgs.limine
    ++ lib.optional (storagePlan.boot.isLimine && storagePlan.boot.limine.secureBoot) pkgs.sbctl
    ++ lib.optional (pamCfg.u2fEnable or false) pkgs.pam_u2f
    ++ lib.optional (pamCfg.pwqualityEnable or false) pkgs.libpwquality
    ++ hostResolvedExtraPackages;

  system.stateVersion = "26.05";
}
