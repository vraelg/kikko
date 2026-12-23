# tests/eval.nix
/**
  Fast, offline pure-Nix and mock-module evaluation test suite for Kikko.

  Exercises `lib/{default,engine,mixins,templates}.nix`, all 47 `./guests/`
  blueprints and 11 `guests.presets.*`, `./kikko.nix`, `./modules/kernel/kconfig.nix`,
  and smoke-evaluates `./modules/{cli,host,guest,kernel,microvm}/default.nix`,
  `./configuration.nix`, and `./disko-config.nix` in `< 150 ms` without network
  or `/nix/store` write privileges.

  # Type

  ```nix
  { lib ? AttrSet } -> {
    ok :: Bool,
    total :: Int,
    passed :: Int,
    failed :: [AttrSet],
  }
  ```
*/
{ lib ? import ./mini-lib.nix }:
let
  mockPkgs = import ./mock-pkgs.nix { inherit lib; };
  vmLib    = import ../lib { inherit lib; pkgs = mockPkgs; };
  guests   = vmLib.guests;

  # Evaluate `./kikko.nix` Single Source of Truth
  userConfig = import ../kikko.nix {
    inherit lib vmLib guests;
    pkgs = mockPkgs;
  };

  normalizedDefaultFleet = vmLib.normalizeFleet {
    vmsInput   = userConfig.vms;
    baseVmDict = userConfig.defaultVm;
    inherit (userConfig) rootfs;
  };

  primaryVm = builtins.head normalizedDefaultFleet;
  vmIds     = map (v: v.id) normalizedDefaultFleet;

  normalizedDefaultAppVms = vmLib.normalizeAppVms {
    appVmsInput = userConfig.appVms;
    baseVmDict  = userConfig.defaultVm;
    inherit (userConfig) rootfs;
  };

  # Evaluate all 11 presets in `guests.presets`
  presetNames = builtins.attrNames guests.presets;
  evaluatedPresets = lib.genAttrs presetNames (
    pName:
      let
        fleet = vmLib.normalizeFleet {
          vmsInput   = guests.presets.${pName};
          baseVmDict = guests.sandbox;
        };
      in
      builtins.length fleet
  );

  # Evaluate all 47 individual Guest VM blueprints in `guests`
  blueprintNames = builtins.filter (n: n != "presets" && n != "discoveredGuests") (builtins.attrNames guests);
  evaluatedBlueprints = lib.genAttrs blueprintNames (
    bName:
      let
        fleet = vmLib.normalizeFleet {
          vmsInput   = { test = guests.${bName}; };
          baseVmDict = vmLib.defaultVmDict;
        };
        vm = builtins.head fleet;
      in
      builtins.isString vm.profileKey && builtins.stringLength vm.profileKey > 0
  );

  # Evaluate `./modules/kernel/kconfig.nix`
  kconfig = import ../modules/kernel/kconfig.nix { inherit lib; };

  defaultStoragePlan = vmLib.storage.compileStoragePlan {
    storage          = userConfig.storage;
    sftpChrootDir    = "/var/lib/sftp";
    vmBaseStateDir   = "/var/lib/ai-vms";
    devWorkspacesDir = "/home/dev/workspaces";
  };

  # Build `kikkoVars` matching `flake.nix` to smoke-evaluate NixOS modules
  kikkoVars = {
    adminUser             = userConfig.system.adminUser or "admin";
    devUser               = userConfig.system.devUser or "dev";
    sftpUser              = userConfig.system.sftpUser or "sftp";
    grubUser              = userConfig.system.grubUser or "grub";
    winVmUser             = userConfig.system.winVmUser or "kikko-win";
    vmUserPrefix          = userConfig.system.vmUserPrefix or "kikko-vm-";
    inherit vmLib guests;
    storage               = userConfig.storage;
    storagePlan           = defaultStoragePlan;
    targetDisk            = defaultStoragePlan.targetDisk;
    bootDisk              = defaultStoragePlan.bootDisk;
    espPartitionSize      = defaultStoragePlan.espPartitionSize;
    bootPartitionSize     = defaultStoragePlan.bootPartitionSize;
    rootPartitionSize     = defaultStoragePlan.rootPartitionSize;
    luksBoot              = defaultStoragePlan.luksBoot;
    luksRoot              = defaultStoragePlan.luksRoot;
    luksBootType          = defaultStoragePlan.luksBootType;
    luksRootSectorSize    = defaultStoragePlan.luksRootSectorSize;
    luksRootPayloadOffset = defaultStoragePlan.luksRootPayloadOffset;
    avoidDoublePassword   = defaultStoragePlan.avoidDoublePassword;
    tmpNoexec             = defaultStoragePlan.tmpNoexec;
    enableWorkspaceQuota  = defaultStoragePlan.enableWorkspaceQuota;
    bootstrap = {
      mode                       = "two-phase";
      phase                      = "full";
      maxRetries                 = 8;
      retryInitialDelaySec       = 3;
      retryMaxDelaySec           = 60;
      netProbeTimeoutSec         = 90;
      netProbeUrl                = "https://cache.nixos.org/nix-cache-info";
      fileTransferRetries        = 6;
      stalledDownloadTimeout     = 20;
      connectTimeout             = 5;
      flakyNet                   = false;
      extraSubstituters          = [];
      extraTrustedPublicKeys     = [];
      ignoreUpstreamSubstituters = false;
      persistSubstitutersToHost  = true;
      allowUnsignedSubstituters  = false;
      augment                    = false;
      disableWifiPowerSave       = true;
      pauseOnExhaustion          = true;
      bakeIsoPhase1Store         = false;
      bakeIsoWorkstationStore    = false;
      fallbackStockKernels       = false;
      fallbackBinaryFriendly     = false;
    } // (userConfig.bootstrap or {});
    hostName              = userConfig.system.hostName or "kikko";
    cpuVendor             = userConfig.system.cpuVendor or "intel";
    grubPasswordHash      = userConfig.system.grubPasswordHash or "";
    adminPasswordHash     = userConfig.system.adminPasswordHash or null;
    devPasswordHash       = userConfig.system.devPasswordHash or null;
    sftpPasswordHash      = userConfig.system.sftpPasswordHash or null;
    rootPasswordHash      = userConfig.system.rootPasswordHash or null;
    sshAuthorizedKeys     = userConfig.system.sshAuthorizedKeys or { admin = []; sftp = []; };
    pam                   = vmLib.defaultPamDict // (userConfig.pam or {});
    serialConsole         = vmLib.defaultSerialConsoleDict // (userConfig.serialConsole or {});
    i18n                  = vmLib.defaultI18nDict // (userConfig.i18n or {});
    timeZone              = userConfig.system.timeZone or "America/New_York";
    locale                = userConfig.system.locale or "en_US.UTF-8";
    gitPager              = userConfig.system.gitPager or "delta";
    consoleKeyMap         = userConfig.system.consoleKeyMap or null;
    xkbLayout             = userConfig.system.xkbLayout or "us";
    xkbVariant            = userConfig.system.xkbVariant or "";
    xkbOptions            = userConfig.system.xkbOptions or "caps:backspace";
    inetInterface         = userConfig.system.inetInterface or "wlan0";
    enableWifi            = userConfig.system.enableWifi or true;
    airgap                = userConfig.system.airgap or false;
    allowPrebuiltBinaries = userConfig.system.allowPrebuiltBinaries or false;
    allowUnfree           = userConfig.system.allowUnfree or false;
    sshPort               = userConfig.system.sshPort or 22;
    sshAutoStart          = userConfig.system.sshAutoStart or false;
    sshPasswordAuth       = userConfig.system.sshPasswordAuth or false;
    useDoas               = userConfig.system.useDoas or false;
    enableDoasSudoShim    = userConfig.system.enableDoasSudoShim or true;
    disableIpv6           = userConfig.system.disableIpv6 or true;
    disableThunderbolt    = userConfig.system.disableThunderbolt or false;
    disableBluetooth      = userConfig.system.disableBluetooth or true;
    randomizeMac          = userConfig.system.randomizeMac or true;
    blockVmLanEgress      = userConfig.system.blockVmLanEgress or true;
    winVmUid              = userConfig.system.winVmUid or 20999;
    enableClassicIfnames  = userConfig.system.enableClassicIfnames or true;
    enableNftIncludes     = userConfig.system.enableNftIncludes or false;
    strictOvercommit      = userConfig.system.strictOvercommit or false;
    isolateVmUids         = userConfig.system.isolateVmUids or true;
    fileMax               = userConfig.system.fileMax or 2097152;
    sysrqMask             = userConfig.system.sysrqMask or 0;
    swappiness            = userConfig.system.swappiness or 100;
    vmBaseStateDir        = "/var/lib/ai-vms";
    devWorkspacesDir      = "/home/dev/workspaces";
    sftpChrootDir         = "/var/lib/sftp";
    vmCgroupCpuWeight     = 90;
    vmCgroupMemoryHigh    = "70%";
    vmCgroupMemoryMax     = "75%";
    vmCgroupMemorySwapMax = "4G";
    vmCgroupTasksMax      = 16384;
    vmSliceMemoryHigh     = "75%";
    vmSliceMemoryMax      = "80%";
    host                  = userConfig.host;
    rootfs                = userConfig.rootfs;
    vmTemplate            = userConfig.vmTemplate or {};
    defaultVm             = userConfig.defaultVm;
    appVms                = userConfig.appVms;
    vms                   = userConfig.vms;
    normalizedVms         = normalizedDefaultFleet;
    normalizedAppVms      = normalizedDefaultAppVms;
    inherit vmIds;
    palette = {
      black  = "#000000"; gray01 = "#080808"; gray02 = "#121212"; gray03 = "#1c1c1c";
      gray04 = "#262626"; gray05 = "#303030"; gray06 = "#3a3a3a"; gray07 = "#444444";
      gray08 = "#4e4e4e"; gray09 = "#585858"; gray10 = "#626262"; gray11 = "#6c6c6c";
      gray12 = "#767676"; gray13 = "#808080"; gray14 = "#8a8a8a"; gray15 = "#949494";
      gray16 = "#9e9e9e"; gray17 = "#a8a8a8"; gray18 = "#b2b2b2"; gray19 = "#bcbcbc";
      gray20 = "#c6c6c6"; gray21 = "#d0d0d0"; gray22 = "#dadada"; gray23 = "#e4e4e4";
      white  = "#ffffff";
    };
  };

  mockConfig = {
    security.polkit.enable = false;
    boot.kernelPackages = mockPkgs.linuxPackages_hardened;
    hardware.enableRedistributableFirmware = true;
  };

  mockHjem = {
    nixosModules.default = {};
  };

  optionsMod = import ../modules/options { inherit lib; };

  evalConfig = mockConfig // {
    kikko = {
      vars    = hostMod.kikko.vars;
      kernel  = kernelMod.kikko.kernel;
      host    = hostMod.kikko.host;
      guest   = guestMod.kikko.guest;
      microvm = microvmMod.kikko.microvm;
      cli     = cliMod.kikko.cli;
    };
  };

  cliMod = import ../modules/cli {
    config = evalConfig;
    pkgs   = mockPkgs;
    inherit lib kikkoVars;
  };
  kikkoCli = cliMod.kikko.cli;

  kernelMod = import ../modules/kernel {
    config = evalConfig;
    pkgs   = mockPkgs;
    inherit lib kikkoVars;
  };
  kikkoKernel = kernelMod.kikko.kernel;

  hostMod = import ../modules/host {
    config = evalConfig;
    pkgs   = mockPkgs;
    inherit lib kikkoVars;
  };
  kikkoHost = hostMod.kikko.host;

  guestMod = import ../modules/guest {
    config      = evalConfig;
    pkgs        = mockPkgs;
    modulesPath = "/mock-nixpkgs/nixos/modules";
    hjem        = mockHjem;
    inherit lib kikkoVars;
  };
  kikkoGuest = guestMod.kikko.guest;

  microvmMod = import ../modules/microvm {
    config = evalConfig;
    pkgs   = mockPkgs;
    inherit lib kikkoVars;
  };

  topConfiguration = import ../configuration.nix { inherit kikkoVars; };
  diskoConfig      = import ../disko-config.nix  { inherit lib kikkoVars; pkgs = mockPkgs; };

  mockDiskoPkg = mockPkgs.writeShellScriptBin "disko" "exit 0";
  mockKikkoInstaller = mockPkgs.writeShellScriptBin "kikko-install" "exit 0";
  mockWorkstationSystem = {
    config.system.build = {
      toplevel    = mockPkgs.writeText "mock-workstation-toplevel" "ok";
      diskoScript = mockPkgs.writeText "mock-workstation-disko" "ok";
    };
  };
  isoMod = import ../modules/iso {
    pkgs        = mockPkgs;
    modulesPath = "/mock-nixpkgs/nixos/modules";
    inherit lib kikkoVars;
    kikkoIsoArgs = {
      repoSrc              = "/mock-store/kikko-src";
      diskoPkg             = mockDiskoPkg;
      kikkoInstaller       = mockKikkoInstaller;
      flakeInputStorePaths = [ "/mock-store/nixpkgs-src" "/mock-store/disko-src" ];
      bakeWorkstationStore = false;
      workstationSystem    = mockWorkstationSystem;
    };
  };
  offlineIsoMod = import ../modules/iso {
    pkgs        = mockPkgs;
    modulesPath = "/mock-nixpkgs/nixos/modules";
    inherit lib kikkoVars;
    kikkoIsoArgs = {
      repoSrc              = "/mock-store/kikko-src";
      diskoPkg             = mockDiskoPkg;
      kikkoInstaller       = mockKikkoInstaller;
      flakeInputStorePaths = [ "/mock-store/nixpkgs-src" "/mock-store/disko-src" ];
      bakeWorkstationStore = true;
      workstationSystem    = mockWorkstationSystem;
    };
  };

  # Exercise `mkRootfsSyncBundle` with `installMan` (.scd), `installDir`, `installLink`, and `patches`
  testRootfsBundle = kikkoHost.mkRootfsSyncBundle {
    targetLabel = "test-rootfs";
    targetTags  = [ "test" ];
    directives  = [
      (vmLib.installDir  "/var/cache/kikko-test" { mode = 750; user = "dev"; group = "users"; })
      (vmLib.installLink "/usr/local/bin/vi" "/run/current-system/sw/bin/nvim")
      (vmLib.installMan  "docs/my-tool.1.scd" { text = "my-tool(1)\n"; })
      (vmLib.installFile "etc/custom.conf" { text = "k=v\n"; patches = [ ./eval.nix ]; })
    ];
    vmRootfsOverride = false;
  };

  # Exercise `mkGuestVmProfile` with `packagePatches`
  patchedGuestSpec = builtins.head (vmLib.normalizeFleet {
    vmsInput = {
      patched = guests.minimal {
        packagePatches = {
          waypipe = [ ./eval.nix ];
        };
      };
    };
    baseVmDict = vmLib.defaultVmDict;
  });
  patchedProfile = kikkoGuest.mkGuestVmProfile patchedGuestSpec;

  commonPkgNames = map (p: p.pname or p.name) (kikkoHost.mkCommonPackages mockPkgs);

  hostSystemPkgNames = map (p: p.pname or p.name) hostMod.environment.systemPackages;

  mkVariantSet = vars:
    let
      vCfg = mockConfig // {
        kikko = {
          vars    = vHost.kikko.vars;
          kernel  = vKernel.kikko.kernel;
          host    = vHost.kikko.host;
          guest   = vGuest.kikko.guest;
          microvm = vMicrovm.kikko.microvm;
          cli     = vCli.kikko.cli;
        };
      };
      vCli     = import ../modules/cli     { config = vCfg; pkgs = mockPkgs; inherit lib; kikkoVars = vars; };
      vKernel  = import ../modules/kernel  { config = vCfg; pkgs = mockPkgs; inherit lib; kikkoVars = vars; };
      vHost    = import ../modules/host    { config = vCfg; pkgs = mockPkgs; inherit lib; kikkoVars = vars; };
      vGuest   = import ../modules/guest   { config = vCfg; pkgs = mockPkgs; modulesPath = "/mock-nixpkgs/nixos/modules"; hjem = mockHjem; inherit lib; kikkoVars = vars; };
      vMicrovm = import ../modules/microvm { config = vCfg; pkgs = mockPkgs; inherit lib; kikkoVars = vars; };
    in
    { config = vCfg; cli = vCli; kernel = vKernel; host = vHost; guest = vGuest; microvm = vMicrovm; };

  amdVars = kikkoVars // {
    cpuVendor        = "amd";
    grubPasswordHash = "grub.pbkdf2.sha512.10000.0123456789ABCDEF.FEDCBA9876543210";
    consoleKeyMap    = "dvorak";
  };
  amdVariant   = mkVariantSet amdVars;
  amdKernelMod = amdVariant.kernel;
  amdHostMod   = amdVariant.host;
  rawHwMod = import ../hardware-configuration.nix;
  hwTakesKikkoVars = (builtins.functionArgs rawHwMod) ? kikkoVars;
  intelHwCfg = rawHwMod {
    config = mockConfig;
    pkgs   = mockPkgs;
    inherit lib kikkoVars;
    modulesPath = "/mock-nixpkgs/nixos/modules";
  };
  amdHwCfg = rawHwMod {
    config = mockConfig;
    pkgs   = mockPkgs;
    inherit lib;
    kikkoVars = amdVars;
    modulesPath = "/mock-nixpkgs/nixos/modules";
  };

  # Exercise `modules/microvm` across all 3 hypervisor backends + forwardPorts + extraShares + quotas
  multiBackendAppVmsInput = {
    firefox = guests.app-firefox {
      hypervisor = "qemu-kvm";
      network = {
        mode         = "slirp";
        forwardPorts = [ { host = 18080; guest = 8080; } ];
      };
      extraShares = [
        { hostPath = "/srv/downloads"; guestMountPoint = "/mnt/downloads"; readOnly = false; }
      ];
    };
    libreoffice = guests.app-libreoffice {
      hypervisor        = "microvm";
      workspaceQuotaGiB = 16;
      network = {
        mode         = "passt";
        forwardPorts = [ { host = 18181; guest = 8181; } ];
      };
      extraShares = [
        { hostPath = "/srv/templates"; guestMountPoint = "/mnt/templates"; readOnly = true; }
      ];
    };
    browser-ch = guests.app-firefox {
      hypervisor = "cloud-hypervisor";
      network = {
        mode         = "slirp";
        forwardPorts = [ { host = 19090; guest = 9090; } ];
      };
      extraShares = [
        { hostPath = "/srv/ch-ro"; guestMountPoint = "/mnt/ch-ro"; readOnly = true; }
      ];
    };
    browser-crosvm = guests.app-firefox [
      vmLib.mixins.crosvmGpu
      vmLib.mixins.explicitClipboard
      vmLib.mixins.erofsStore
    ];
    office-fast = guests.app-libreoffice vmLib.mixins.hardlinkVirtiofsStore;
  };
  multiBackendAppVmsNorm = vmLib.normalizeAppVms {
    appVmsInput = multiBackendAppVmsInput;
    baseVmDict  = userConfig.defaultVm;
    inherit (userConfig) rootfs;
  };
  multiMicrovmMod = import ../modules/microvm {
    config = evalConfig;
    pkgs   = mockPkgs;
    inherit lib;
    kikkoVars = kikkoVars // {
      appVms           = multiBackendAppVmsInput;
      normalizedAppVms = multiBackendAppVmsNorm;
    };
  };

  # Patch & directive unit checks
  patchedDrv = vmLib.patchPkg "waypipe" [
    ./eval.nix
    { patch = ./mini-lib.nix; strip = 2; flags = [ "--fuzz=0" ]; }
  ] mockPkgs;

  assertions = {
    # 1. Language & lean Host/Guest Lua+Fennel scripting core invariants
    langKeyCount = {
      expr     = builtins.length vmLib.allLanguageKeys;
      expected = 48;
    };
    lspKeyCount = {
      expr     = builtins.length vmLib.allLspServerKeys;
      expected = 41;
    };
    unbundledLspsOmittedFromServerKeys = {
      expr     = builtins.all (k: !(builtins.elem k vmLib.allLspServerKeys)) [ "ada" "chicken" "haxe" "julia" "sbcl" "v" "jank" "jolt" ];
      expected = true;
    };
    defaultHostSharedCore = {
      expr = {
        inherit (vmLib.defaultVmDict.languages) lua fennel janet perl c rust hyprland;
      };
      expected = {
        lua = true; fennel = true; janet = false; perl = false; c = false; rust = false; hyprland = false;
      };
    };
    mkLangAttrsetHostSharedCore = {
      expr =
        let ls = vmLib.mkLangAttrset [ "c" ]; in
        { inherit (ls) c lua fennel janet perl rust; };
      expected = {
        c = true; lua = true; fennel = true; janet = false; perl = false; rust = false;
      };
    };
    sandboxGuestMatchesDefaultLangs = {
      expr     = guests.sandbox.languages;
      expected = vmLib.defaultVmDict.languages;
    };
    minimalMixinIncludesLeanCore = {
      expr = {
        inherit (vmLib.mixins.minimal.languages) c lua fennel janet perl;
      };
      expected = {
        c = true; lua = true; fennel = true; janet = false; perl = false;
      };
    };
    pragmaticMixinIncludesCoreLanguages = {
      expr = {
        inherit (vmLib.mixins.pragmatic.languages) c cpp rust zig go python javascript lua fennel;
      };
      expected = {
        c = true; cpp = true; rust = true; zig = true; go = true; python = true; javascript = true; lua = true; fennel = true;
      };
    };
    commonPackagesLeanHostCore = {
      expr = {
        noLua    = !(builtins.elem "lua"       commonPkgNames);
        noLua5_5 = !(builtins.elem "lua5_5"    commonPkgNames);
        noLuajit = !(builtins.elem "luajit"    commonPkgNames);
        noFennel = !(builtins.elem "fennel"    commonPkgNames);
        noJanet  = !(builtins.elem "janet"     commonPkgNames);
        noJpm    = !(builtins.elem "jpm"       commonPkgNames);
        noPerl   = !(builtins.elem "perl"      commonPkgNames);
        noRaku   = !(builtins.elem "rakudo"    commonPkgNames);
        noNu     = !(builtins.elem "nushell"   commonPkgNames);
        noElv    = !(builtins.elem "elvish"    commonPkgNames);
      };
      expected = {
        noLua = true; noLua5_5 = true; noLuajit = true; noFennel = true;
        noJanet = true; noJpm = true; noPerl = true; noRaku = true; noNu = true; noElv = true;
      };
    };
    commonFhsCleanWithoutDeprecatedJpm = {
      expr = {
        noLua     = !(builtins.elem "lua" commonPkgNames);
        noJpm     = !(builtins.elem "jpm" commonPkgNames);
        fhsScript = !(hostMod.system.activationScripts ? kikkoHostFhsBin);
        noDeadFhs = !(kikkoHost ? commonFhsCompatTools);
      };
      expected = {
        noLua     = true;
        noJpm     = true;
        fhsScript = true;
        noDeadFhs = true;
      };
    };

    # 2. Fleet normalization, naming, SquashFS profile deduplication & quotas
    defaultFleetCount = {
      expr     = builtins.length normalizedDefaultFleet;
      expected = 1;
    };
    defaultFleetFirstAndLastIds = {
      expr     = [ (builtins.head vmIds) (lib.last vmIds) ];
      expected = [ "sandbox" "sandbox" ];
    };
    defaultFleetDeduplicatesToOneSquashFs = {
      expr     = builtins.length (builtins.attrNames kikkoGuest.uniqueVmProfiles);
      expected = 1;
    };
    projIdsUniqueAndInValidRange = {
      expr =
        let
          pids = map (v: v.projId) normalizedDefaultFleet;
        in
        {
          uniqueCount = builtins.length (lib.unique pids);
          allInRange  = lib.all (p: p >= 1000 && p < 61000) pids;
        };
      expected = {
        uniqueCount = 1;
        allInRange  = true;
      };
    };
    curriedVmFunctorOverrideAndList = {
      expr =
        let
          expanded = vmLib.normalizeFleet {
            vmsInput = {
              dev = guests.minimal { maxRamPercent = 50; } [ "work" "agent" ];
            };
            baseVmDict = vmLib.defaultVmDict;
          };
        in
        map (v: { inherit (v) id maxRamPercent; c = v.languages.c; rust = v.languages.rust; lua = v.languages.lua; fennel = v.languages.fennel; }) expanded;
      expected = [
        { id = "dev.work";  maxRamPercent = 50; c = true; rust = false; lua = true; fennel = true; }
        { id = "dev.agent"; maxRamPercent = 50; c = true; rust = false; lua = true; fennel = true; }
      ];
    };

    # 3. All 47 blueprints and 11 presets evaluate cleanly
    allBlueprintsEvaluate = {
      expr     = lib.all (b: evaluatedBlueprints.${b}) blueprintNames;
      expected = true;
    };
    allPresetsNonEmpty = {
      expr     = lib.all (p: evaluatedPresets.${p} >= 1) presetNames;
      expected = true;
    };

    # 4. Directives (`install*`) & patch helpers (`patchPkg`, `packagePatches`, `kernelPatches`)
    normalizeModeOctal = {
      expr     = [ (vmLib.normalizeMode 755) (vmLib.normalizeMode "644") (vmLib.normalizeMode "0600") ];
      expected = [ "0755" "0644" "0600" ];
    };
    installManAutoDetectsSectionAndScdoc = {
      expr =
        let d = builtins.head (vmLib.parseProvisionDirectives [ (vmLib.installMan "docs/vmfind.1.scd") ]); in
        { inherit (d) target compileScdoc mode; };
      expected = {
        target       = "/usr/local/share/man/man1/vmfind.1.scd";
        compileScdoc = true;
        mode         = "0644";
      };
    };
    patchPkgSplitsStandardAndCustomPatches = {
      expr = {
        standardCount = builtins.length patchedDrv.patches;
        hasPostPatch  = builtins.stringLength (patchedDrv.postPatch or "") > 0;
        recordedCount = builtins.length patchedDrv.passthru._kikkoAppliedPatches;
      };
      expected = {
        standardCount = 1;
        hasPostPatch  = true;
        recordedCount = 2;
      };
    };
    kernelPatchesNormalization = {
      expr =
        let kps = vmLib.normalizeKernelPatches [ ./eval.nix { name = "custom"; patch = ./mini-lib.nix; } ]; in
        map (p: p.name) kps;
      expected = [ "eval.nix" "custom" ];
    };

    # 5. Kernel Kconfig & NixOS module smoke evaluation
    kconfigHostAndGuestNonEmpty = {
      expr     = (builtins.length (builtins.attrNames kconfig.hostHardenedKconfig) > 20)
              && (builtins.length (builtins.attrNames kconfig.guestVirtioHardenedKconfig) > 20);
      expected = true;
    };
    rootfsBundleEvaluatesScdocAndChown = {
      expr     = (testRootfsBundle.etcEntries ? "custom.conf")
              && builtins.length testRootfsBundle.tmpfilesRules >= 2
              && builtins.isString testRootfsBundle.stagedDestTree.installPhase
              && testRootfsBundle.stagedDestTree.installPhase != "";
      expected = true;
    };
    patchedGuestProfileEvaluates = {
      expr = {
        storeImg   = lib.isDerivation patchedProfile.guestStoreImg;
        docsBundle = lib.isDerivation patchedProfile.guestDocsBundle;
      };
      expected = {
        storeImg   = true;
        docsBundle = true;
      };
    };
    tailoredSystemDocsAndDoctorWired = {
      expr = {
        kikkoDocsPkg     = builtins.elem "kikko-docs" commonPkgNames;
        kikkoDocsFhs     = !(hostMod.system.activationScripts ? kikkoHostFhsBin);
        kikkoDocsText    = builtins.isString kikkoHost.kikkoDocsCli.text;
        hostDocsDrv      = lib.isDerivation kikkoHost.hostDocsBundle;
        nixdocApiDrv     = lib.isDerivation kikkoHost.nixdocApiBundle;
        tldrCacheDrv     = lib.isDerivation kikkoHost.tealdeerOfflineCache;
        recoveryScript   = hostMod.system.activationScripts ? kikkoRecoveryDoc;
        docPathLinked    = builtins.elem "/share/doc/kikko" hostMod.environment.pathsToLink;
        installLogTmp    = builtins.elem "d /var/log/kikko-install 0700 root root -" hostMod.systemd.tmpfiles.rules;
        kikkoDoctorDrv   = lib.isDerivation kikkoCli.kikkoDoctorCli;
        kikkoDoctorText  = builtins.isString kikkoCli.kikkoDoctorCli.buildCommand && builtins.isString kikkoCli.alignmentValidatorCli.buildCommand;
        kikkoDoctorInSw  = builtins.elem "kikko-doctor" (map (p: p.pname or p.name) cliMod.environment.systemPackages);
        hjemTealdeerHost = (kikkoHost.mkHjemUserConfig { isHost = true; }).xdg.config.files ? "tealdeer/config.toml";
        hjemTealdeerVm   = (kikkoHost.mkHjemUserConfig { isHost = false; }).xdg.cache.files ? "tealdeer/pages";
      };
      expected = {
        kikkoDocsPkg     = true;
        kikkoDocsFhs     = true;
        kikkoDocsText    = true;
        hostDocsDrv      = true;
        nixdocApiDrv     = true;
        tldrCacheDrv     = true;
        recoveryScript   = true;
        docPathLinked    = true;
        installLogTmp    = true;
        kikkoDoctorDrv   = true;
        kikkoDoctorText  = true;
        kikkoDoctorInSw  = true;
        hjemTealdeerHost = true;
        hjemTealdeerVm   = true;
      };
    };
    modulesSmokeEvaluate = {
      expr =
        let
          checkNamespace = optSet: valSet:
            (builtins.attrNames optSet == builtins.attrNames valSet)
            && builtins.all (k:
              let opt = optSet.${k}; in
              (opt._type or "") == "option"
              && (opt.readOnly or false) == true
              && (opt.internal or false) == true
              && builtins.isString (opt.description or null)
              && (opt.description != "")
              && opt.type.check valSet.${k}
            ) (builtins.attrNames optSet);
        in
        {
          hasCli             = builtins.length cliMod.environment.systemPackages > 5;
          hasHost            = builtins.length hostMod.environment.systemPackages > 20;
          hasKernel          = kernelMod ? boot;
          hasMicrovm         = microvmMod ? systemd;
          hasTopCfg          = builtins.length topConfiguration.imports == 6;
          hasDisko           = diskoConfig ? disko;
          zeroModuleArgs     =
            !(cliMod ? _module)
            && !(hostMod ? _module)
            && !(kernelMod ? _module)
            && !(guestMod ? _module)
            && !(microvmMod ? _module);
          optionsSchemaValid =
            (optionsMod.options.kikko.vars._type or "") == "option"
            && checkNamespace optionsMod.options.kikko.kernel  kernelMod.kikko.kernel
            && checkNamespace optionsMod.options.kikko.host    hostMod.kikko.host
            && checkNamespace optionsMod.options.kikko.guest   guestMod.kikko.guest
            && checkNamespace optionsMod.options.kikko.microvm microvmMod.kikko.microvm
            && checkNamespace optionsMod.options.kikko.cli     cliMod.kikko.cli;
        };
      expected = {
        hasCli             = true;
        hasHost            = true;
        hasKernel          = true;
        hasMicrovm         = true;
        hasTopCfg          = true;
        hasDisko           = true;
        zeroModuleArgs     = true;
        optionsSchemaValid = true;
      };
    };

    # 6. CPU vendor gating, GRUB2 PBKDF2 hash enforcement, CapsLock->Backspace, SSH airlock & App VM backends
    cpuVendorGatingIntelVsAmd = {
      expr =
        let
          amdPkgNames = map (p: p.pname or p.name) amdHostMod.environment.systemPackages;
        in
        {
          intelHwKvm       = if hwTakesKikkoVars then intelHwCfg.boot.kernelModules == [ "kvm-intel" ] else (intelHwCfg ? boot);
          amdHwKvm         = if hwTakesKikkoVars then amdHwCfg.boot.kernelModules == [ "kvm-amd" ] else (amdHwCfg ? boot);
          intelHwMicrocode = if hwTakesKikkoVars then (intelHwCfg.hardware.cpu.intel.updateMicrocode.content && !(intelHwCfg.hardware.cpu.amd.updateMicrocode.content)) else true;
          amdHwMicrocode   = if hwTakesKikkoVars then (amdHwCfg.hardware.cpu.amd.updateMicrocode.content && !(amdHwCfg.hardware.cpu.intel.updateMicrocode.content)) else true;
          intelHostCpu     = hostMod.hardware.cpu.intel.updateMicrocode && !hostMod.hardware.cpu.amd.updateMicrocode;
          amdHostCpu       = amdHostMod.hardware.cpu.amd.updateMicrocode && !amdHostMod.hardware.cpu.intel.updateMicrocode;
          intelHostKvm     = builtins.elem "kvm-intel" hostMod.boot.kernelModules && !(builtins.elem "kvm-amd" hostMod.boot.kernelModules);
          amdHostKvm       = builtins.elem "kvm-amd" amdHostMod.boot.kernelModules && !(builtins.elem "kvm-intel" amdHostMod.boot.kernelModules);
          intelHostPkg     = !(builtins.elem "microcode-intel" hostSystemPkgNames) && !(builtins.elem "microcode-amd" hostSystemPkgNames);
          amdHostPkg       = !(builtins.elem "microcode-amd" amdPkgNames) && !(builtins.elem "microcode-intel" amdPkgNames);
        };
      expected = {
        intelHwKvm       = true;
        amdHwKvm         = true;
        intelHwMicrocode = true;
        amdHwMicrocode   = true;
        intelHostCpu     = true;
        amdHostCpu       = true;
        intelHostKvm     = true;
        amdHostKvm       = true;
        intelHostPkg     = true;
        amdHostPkg       = true;
      };
    };
    grubPasswordHashAssertionEnforced = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          grubAssert = lib.findFirst (a: hasSubstr "grubPasswordHash" (a.message or "")) { assertion = true; } kernelMod.assertions;
        in
        {
          emptyHashFailsAssertion = !grubAssert.assertion;
          validHashPassesAll      = lib.all (a: a.assertion) amdKernelMod.assertions
                                 && lib.all (a: a.assertion) amdHostMod.assertions;
          validHashInGrubExtraCfg = builtins.length (lib.splitString "password_pbkdf2 grub grub.pbkdf2.sha512." amdKernelMod.boot.loader.grub.extraConfig) > 1;
        };
      expected = {
        emptyHashFailsAssertion = true;
        validHashPassesAll      = true;
        validHashInGrubExtraCfg = true;
      };
    };
    universalCapslockBackspaceAndCoredumpHardening = {
      expr = {
        useXkbConfig       = hostMod.console.useXkbConfig;
        noExplicitKeyMap   = !(hostMod.console ? keyMap);
        earlySetup         = hostMod.console.earlySetup;
        xkbOptions         = hostMod.services.xserver.xkb.options;
        sessionXkbOpts     = hostMod.environment.sessionVariables.XKB_DEFAULT_OPTIONS;
        overrideDisablesXkb = !amdHostMod.console.useXkbConfig;
        overrideKeyMap     = amdHostMod.console.keyMap;
        coredumpOff        = !hostMod.systemd.coredump.enable;
      };
      expected = {
        useXkbConfig       = true;
        noExplicitKeyMap   = true;
        earlySetup         = true;
        xkbOptions         = "caps:backspace";
        sessionXkbOpts     = "caps:backspace";
        overrideDisablesXkb = true;
        overrideKeyMap     = "dvorak";
        coredumpOff        = true;
      };
    };
    prunedHostPackagesAndDeclarativeAgentBins = {
      expr = {
        hasBtrfsProgs   = builtins.elem "btrfs-progs" hostSystemPkgNames;
        noBcachefsTools = !(builtins.elem "bcachefs-tools" hostSystemPkgNames);
        noVirtiofsd     = !(builtins.elem "virtiofsd" hostSystemPkgNames);
        noSwtpm         = !(builtins.elem "swtpm" hostSystemPkgNames);
        noOvmf          = !(builtins.elem "OVMF" hostSystemPkgNames);
        noImageMagick   = !(builtins.elem "imagemagick" hostSystemPkgNames);
        noLua5_5        = !(builtins.elem "lua5_5" commonPkgNames);
        noLua55Fallback = !(builtins.elem "lua5.5-compat" commonPkgNames);
        noAnteBootstrap = !(builtins.elem "ante-bootstrap" commonPkgNames);
      };
      expected = {
        hasBtrfsProgs   = true;
        noBcachefsTools = true;
        noVirtiofsd     = true;
        noSwtpm         = true;
        noOvmf          = true;
        noImageMagick   = true;
        noLua5_5        = true;
        noLua55Fallback = true;
        noAnteBootstrap = true;
      };
    };
    sshAirlockAndKikkoCtlWired = {
      expr =
        let
          hasSubstr     = sub: s: builtins.length (lib.splitString sub s) > 1;
          hasRegex      = pat: s: builtins.match ".*${pat}.*" s != null;
          hasRulePrefix = pref: rules: builtins.any (r: builtins.substring 0 (builtins.stringLength pref) r == pref) rules;
          sftpCfgText   = hostMod.environment.etc."ssh/sshd_config_sftp".source.text;
          sshSettings   = hostMod.services.openssh.settings;
          sshExtraCfg   = hostMod.services.openssh.extraConfig;
          ctlBuildCmd   = kikkoCli.kikkoCtlCli.buildCommand or "";
          docBuildCmd   = kikkoCli.kikkoDoctorCli.buildCommand or "";
          alignBuildCmd = kikkoCli.alignmentValidatorCli.buildCommand or "";
          ctlJsonEntry  = hostMod.environment.etc."kikko/ctl.json";
          ctlJsonText   = ctlJsonEntry.text;
          ctlParsed     = builtins.fromJSON ctlJsonText;
        in
        {
          kikkoCtlDrv       = lib.isDerivation kikkoCli.kikkoCtlCli && kikkoCli.aiVmAdminCli == kikkoCli.kikkoCtlCli;
          kikkoCtlInCliSw   = builtins.elem "kikko-ctl" (map (p: p.pname or p.name) cliMod.environment.systemPackages);
          noCtlConfOrJdnEtc = !(hostMod.environment.etc ? "kikko/ctl.conf") && !(hostMod.environment.etc ? "kikko/ctl.jdn") && !(vmLib ? toJdn);
          hasCtlJsonEtc     =
            (hostMod.environment.etc ? "kikko/ctl.json")
            && ctlJsonEntry.mode == "0644"
            && ctlParsed.schemaVersion == 1
            && ctlParsed.sshPort == kikkoVars.sshPort
            && builtins.isList ctlParsed.vms
            && !(ctlParsed.bins ? nft)
            && !(ctlParsed.bins ? date)
            && (ctlParsed.bins ? stty)
            && (ctlParsed.bins ? systemctl);
          hasSshdConfigSsh  = hostMod.services.openssh.enable == true && hostMod.services.openssh.ports == [ kikkoVars.sshPort ];
          hasSshdConfigSftp = hostMod.environment.etc ? "ssh/sshd_config_sftp";
          multicallHasAllFour =
            hasSubstr "kikko-sys-cli" ctlBuildCmd
            && hasSubstr "kikko-sys-cli" docBuildCmd
            && hasSubstr "kikko-sys-cli" alignBuildCmd
            && hasSubstr "bin/kikko-ctl" ctlBuildCmd
            && hasSubstr "bin/kikko-ssh" ctlBuildCmd
            && hasSubstr "bin/kikko-sftp" ctlBuildCmd
            && hasSubstr "bin/ai-vm-ctl" ctlBuildCmd;
          twoUnitDeclarativeAirlock =
            !(hostMod.systemd.services.sshd.serviceConfig ? EnvironmentFile)
            && hostMod.systemd.services.sshd.conflicts == [ "sshd-sftp.service" ]
            && !(hostMod.systemd.services.sshd.serviceConfig ? ExecStart)
            && hostMod.systemd.services.sshd.serviceConfig.ExecStartPre.priority == 1500
            && hasSubstr "-+" hostMod.systemd.services.sshd.serviceConfig.ExecStartPost
            && hasSubstr "--mode=nft-sync open" hostMod.systemd.services.sshd.serviceConfig.ExecStartPost
            && hasSubstr "--mode=nft-sync close" hostMod.systemd.services.sshd.serviceConfig.ExecStopPost
            && (hostMod.systemd.services ? sshd-sftp)
            && hostMod.systemd.services.sshd-sftp.conflicts == [ "sshd.service" ]
            && hostMod.systemd.services.sshd-sftp.wantedBy == []
            && hasSubstr "/etc/ssh/sshd_config_sftp" hostMod.systemd.services.sshd-sftp.serviceConfig.ExecStart
            && hasSubstr "-+" hostMod.systemd.services.sshd-sftp.serviceConfig.ExecStartPost
            && hasSubstr "--mode=nft-sync open" hostMod.systemd.services.sshd-sftp.serviceConfig.ExecStartPost
            && hasSubstr "--mode=nft-sync close" hostMod.systemd.services.sshd-sftp.serviceConfig.ExecStopPost
            && hasSubstr "-+" (builtins.head hostMod.systemd.services.nftables.serviceConfig.ExecStart.content)
            && hasSubstr "--mode=nft-sync sync" (builtins.head hostMod.systemd.services.nftables.serviceConfig.ExecStart.content);
          strictSftpDropboxOnly =
            sshSettings.AllowUsers == [ kikkoVars.adminUser kikkoVars.sftpUser ]
            && sshSettings.PermitTTY == true
            && hasSubstr "Match User ${kikkoVars.sftpUser}" sshExtraCfg
            && hasSubstr "AllowUsers ${kikkoVars.sftpUser}" sftpCfgText
            && !(hasSubstr kikkoVars.adminUser (builtins.elemAt (lib.splitString "AllowUsers" sftpCfgText) 1))
            && hasSubstr "PermitTTY no" sftpCfgText
            && hasSubstr "PermitUserRC no" sftpCfgText
            && hasSubstr "ChrootDirectory ${kikkoVars.sftpChrootDir}" sftpCfgText
            && hasSubstr "ForceCommand internal-sftp -d /upload -P symlink,hardlink,rmdir,remove,rename,posix-rename" sftpCfgText;
          sftpFhsAndTldrWired =
            !(hostMod.system.activationScripts ? kikkoHostFhsBin)
            && !(hasRulePrefix "L+ /bin/" hostMod.systemd.tmpfiles.rules)
            && !(hasRulePrefix "L+ /usr/bin/" hostMod.systemd.tmpfiles.rules)
            && hasSubstr "bin/kikko-sftp" ctlBuildCmd
            && builtins.pathExists ../resources/docs/tldr/custom-pages/kikko-sftp.page.md.tmpl;
          sshdDefaultOff    = hostMod.systemd.services.sshd.wantedBy.content == [];
          openFirewallOff   = !hostMod.services.openssh.openFirewall;
        };
      expected = {
        kikkoCtlDrv               = true;
        kikkoCtlInCliSw           = true;
        noCtlConfOrJdnEtc         = true;
        hasCtlJsonEtc             = true;
        hasSshdConfigSsh          = true;
        hasSshdConfigSftp         = true;
        multicallHasAllFour       = true;
        twoUnitDeclarativeAirlock = true;
        strictSftpDropboxOnly     = true;
        sftpFhsAndTldrWired       = true;
        sshdDefaultOff            = true;
        openFirewallOff           = true;
      };
    };
    nvimHeadlessCheckDerivationWired = {
      expr     = lib.isDerivation (kikkoGuest.mkCompiledNvimConfigForVm primaryVm);
      expected = true;
    };
    multiBackendAppVmsWired = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          etc       = multiMicrovmMod.environment.etc;
          ffText    = etc."kikko/app-vms/app-firefox.json".text;
          loText    = etc."kikko/app-vms/app-libreoffice.json".text;
          chText    = etc."kikko/app-vms/app-browser-ch.json".text;
          quotaSvc   = multiMicrovmMod.systemd.services.kikko-app-vm-storage.content.script;
          appSvc     = multiMicrovmMod.systemd.services."kikko-app-vm@".content.serviceConfig;
          ffAppSvc   = multiMicrovmMod.systemd.services."kikko-app-vm@app-firefox".serviceConfig;
          loAppSvc   = multiMicrovmMod.systemd.services."kikko-app-vm@app-libreoffice".serviceConfig;
          chAppSvc   = multiMicrovmMod.systemd.services."kikko-app-vm@app-browser-ch".serviceConfig;
          ffVfsSvc   = multiMicrovmMod.systemd.services."kikko-virtiofs-app@app-firefox".serviceConfig;
          loVfsSvc   = multiMicrovmMod.systemd.services."kikko-virtiofs-app@app-libreoffice".serviceConfig;
          chVfsSvc   = multiMicrovmMod.systemd.services."kikko-virtiofs-app@app-browser-ch".serviceConfig;
        in
        {
          hasQemuConf    = hasSubstr "\"hypervisor\":\"qemu-kvm\"" ffText && hasSubstr "hostfwd=tcp:127.0.0.1:18080-:8080" ffText;
          hasMicrovmConf = hasSubstr "\"hypervisor\":\"microvm\"" loText && hasSubstr "kikko_share_0" loText && hasSubstr "stream,id=net0,server=off,addr.type=unix,addr.path=/run/kikko-app-app-libreoffice/passt.sock" loText && hasSubstr "127.0.0.1/18181:8181" loText;
          hasChConf      = hasSubstr "\"hypervisor\":\"cloud-hypervisor\"" chText && hasSubstr "127.0.0.1/19090:9090" chText && hasSubstr "\"tag\":\"kikko_share_0\"" chText && hasSubstr "\"hostPath\":\"/srv/ch-ro\"" chText;
          hasQuotaScript = hasSubstr "btrfs qgroup limit \"16G\"" quotaSvc;
          hasRwBindPath  =
            builtins.elem "-/srv/downloads" ffVfsSvc.BindPaths
            && !(builtins.elem "-/srv/downloads" (ffAppSvc.BindPaths or []))
            && !(builtins.elem "-/srv/downloads" (loVfsSvc.BindPaths or []))
            && !(builtins.elem "-/srv/downloads" appSvc.BindPaths);
          hasRoBindPath  =
            builtins.elem "-/srv/templates" loVfsSvc.BindReadOnlyPaths
            && builtins.elem "-/srv/ch-ro" chVfsSvc.BindReadOnlyPaths
            && !(builtins.elem "-/srv/templates" (loAppSvc.BindReadOnlyPaths or []))
            && !(builtins.elem "-/srv/ch-ro" (chAppSvc.BindReadOnlyPaths or []))
            && !(builtins.elem "-/srv/templates" (appSvc.BindReadOnlyPaths or []))
            && !(builtins.elem "-/srv/ch-ro" (appSvc.BindReadOnlyPaths or []));
        };
      expected = {
        hasQemuConf    = true;
        hasMicrovmConf = true;
        hasChConf      = true;
        hasQuotaScript = true;
        hasRwBindPath  = true;
        hasRoBindPath  = true;
      };
    };
    bootstrapResilienceAndLiveIsoModule = {
      expr =
        let
          isoPkgNames = map (p: p.pname or p.name) isoMod.environment.systemPackages;
          stdStore    = map toString isoMod.isoImage.storeContents;
          offStore    = map toString offlineIsoMod.isoImage.storeContents;
          topPath     = toString mockWorkstationSystem.config.system.build.toplevel;
          diskoPath   = toString mockWorkstationSystem.config.system.build.diskoScript;
        in
        {
          defaultMaxRetries   = kikkoVars.bootstrap.maxRetries == 8;
          defaultStalledSec   = kikkoVars.bootstrap.stalledDownloadTimeout == 20;
          defaultPauseOnExh   = kikkoVars.bootstrap.pauseOnExhaustion == true;
          isoBcachefsEnabled  = isoMod.boot.supportedFilesystems.bcachefs == true;
          isoZfsEnabled       = isoMod.boot.supportedFilesystems.zfs.content == true;
          isoUseXkb           = isoMod.console.useXkbConfig == true && isoMod.services.xserver.xkb.options == "caps:backspace";
          isoHasCoreTools     = builtins.elem "kikko-install" isoPkgNames && builtins.elem "disko" isoPkgNames && builtins.elem "bcachefs-tools" isoPkgNames && builtins.elem "grub2" isoPkgNames && builtins.elem "zfs" isoPkgNames;
          stdHasFlakeInputs   = builtins.elem "/mock-store/nixpkgs-src" stdStore && !(builtins.elem topPath stdStore);
          offlineEmbedsSystem = builtins.elem topPath offStore && builtins.elem diskoPath offStore && offlineIsoMod.isoImage.volumeID == "KIKKO_OFFLINE_X86_64";
        };
      expected = {
        defaultMaxRetries   = true;
        defaultStalledSec   = true;
        defaultPauseOnExh   = true;
        isoBcachefsEnabled  = true;
        isoZfsEnabled       = true;
        isoUseXkb           = true;
        isoHasCoreTools     = true;
        stdHasFlakeInputs   = true;
        offlineEmbedsSystem = true;
      };
    };
    schemaCompletenessAndShimRemoval = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          # 1. Force full 51-language / 50-LSP / 15-domain `guests.omni` Guest NixOS evaluation against
          #    `mockPkgs` (where `pkgs.nodePackages` and EOL Electron packages are nixos-26.05 `throw` aliases)
          omniSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = {
              omni = guests.omni {
                network = {
                  mode         = "passt";
                  forwardPorts = [ { host = 15432; guest = 5432; } ];
                };
                extraShares = [
                  { hostPath = "/srv/omni-rw"; guestMountPoint = "/mnt/rw"; readOnly = false; }
                  { hostPath = "/srv/omni-ro"; guestMountPoint = "/mnt/ro"; readOnly = true; }
                ];
              };
            };
            baseVmDict = vmLib.defaultVmDict;
          });
          omniProfile = kikkoGuest.mkGuestVmProfile omniSpec;

          # 2. Exercise `lsp.treesitter = false` vs `true` on `mkNvimPluginPack` & `mkGuestVmProfile`
          noTsSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { nots = guests.minimal { lsp.treesitter = false; }; };
            baseVmDict = vmLib.defaultVmDict;
          });
          noTsProfile = kikkoGuest.mkGuestVmProfile noTsSpec;
          tsNames     = map (e: e.name) kikkoGuest.nvimPluginPack.entries;
          noTsNames   = map (e: e.name) (kikkoGuest.mkNvimPluginPack { enableTreesitter = false; }).entries;

          # 3. Exercise `defineHost`, `enableNftIncludes`, `passt` Sandbox VM, `BindPaths`, and `doas`/`sudo` FHS links
          customHostVars = kikkoVars // {
            useDoas            = true;
            enableDoasSudoShim = false;
            enableNftIncludes  = true;
            normalizedVms      = [ omniSpec ];
            vmIds              = [ "omni" ];
            primaryVm          = omniSpec;
            host = vmLib.defineHost {
              env            = { KIKKO_CUSTOM_HOST = "1"; };
              shellAliases   = { ll = "ls -la"; };
              bootScript     = "echo host-boot";
              userInitScript = "echo host-user";
            };
          };
          customEvalConfig = mockConfig // {
            kikko = evalConfig.kikko // {
              host  = customHostMod.kikko.host;
              cli   = customCliMod.kikko.cli;
              guest = evalConfig.kikko.guest // {
                uniqueVmProfiles = { ${omniSpec.profileKey} = omniProfile; };
              };
            };
          };
          customCliMod = import ../modules/cli {
            config    = customEvalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = customHostVars;
          };
          customHostMod = import ../modules/host {
            config    = customEvalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = customHostVars;
          };
          omniSlotText  = customCliMod.environment.etc."kikko/vms/omni.json".text;
          aiVmSvcCfg    = customHostMod.systemd.services."ai-vm@".serviceConfig;
          omniVmDropin  = customCliMod.systemd.services."ai-vm@omni";
          defaultRules  = hostMod.systemd.tmpfiles.rules;
          doasRules     = customHostMod.systemd.tmpfiles.rules;
          hasRulePrefix = pref: rules: builtins.any (r: builtins.substring 0 (builtins.stringLength pref) r == pref) rules;
        in
        {
          omniEvaluatesWithoutNodePackages = lib.isDerivation omniProfile.guestToplevel && lib.isDerivation noTsProfile.guestToplevel && lib.isDerivation (kikkoGuest.mkCompiledNvimConfigForVm noTsSpec);
          tsPackGatingWorks                =
            builtins.elem "nvim-treesitter" tsNames
            && builtins.elem "nvim-treesitter-context" tsNames
            && builtins.elem "vim-preto" noTsNames
            && !(builtins.elem "nvim-treesitter" noTsNames)
            && !(builtins.elem "nvim-treesitter-context" noTsNames);
          defineHostRejectsGuestKeys       = !(builtins.tryEval (vmLib.defineHost { languages = {}; })).success;
          defineHostRejectsVmFunctor       = !(builtins.tryEval (vmLib.defineHost guests.sandbox)).success;
          hostHooksAndEnvWired             =
            customHostMod.environment.sessionVariables.KIKKO_CUSTOM_HOST == "1"
            && customHostMod.environment.shellAliases.ll == "ls -la"
            && customHostMod.systemd.services.kikko-host-boot-hook.content.script == "echo host-boot"
            && customHostMod.systemd.services.kikko-host-user-hook.content.script == "echo host-user";
          nftIncludesDirsCreated           =
            builtins.elem "d /etc/nftables/includes/constants 0750 root root -" doasRules
            && builtins.elem "d /etc/nftables/includes/table/inet/filter/input 0750 root root -" doasRules
            && customHostMod.systemd.services.nftables.preStart.condition;
          aiVmOptionalBindPaths            =
            let
              omniVfsDropin = customCliMod.systemd.services."kikko-virtiofs-vm@omni";
            in
            omniVmDropin.overrideStrategy == "asDropin"
            && omniVfsDropin.overrideStrategy == "asDropin"
            && builtins.elem "-/srv/omni-rw" omniVfsDropin.serviceConfig.BindPaths
            && builtins.elem "-/srv/omni-ro" omniVfsDropin.serviceConfig.BindReadOnlyPaths
            && !(builtins.elem "-/srv/omni-rw" (omniVmDropin.serviceConfig.BindPaths or []))
            && !(builtins.elem "-/srv/omni-ro" (omniVmDropin.serviceConfig.BindReadOnlyPaths or []))
            && !(builtins.elem "-/srv/omni-rw" aiVmSvcCfg.BindPaths)
            && !(builtins.elem "-/srv/omni-ro" (aiVmSvcCfg.BindReadOnlyPaths or []));
          sandboxVmPasstWired              =
            hasSubstr "\"netMode\":\"passt\"" omniSlotText
            && hasSubstr "\"fwdTcp\":\"5432\"" omniSlotText
            && hasSubstr "kikko\\.fwd_tcp=" omniProfile.guestConfig.networking.firewall.extraCommands
            && hasSubstr "stream,id=net0,server=off,addr.type=unix,addr.path=/run/ai-vm-omni/passt.sock" omniSlotText
            && hasSubstr "127.0.0.1/15432:5432" omniSlotText
            && guests.app-syncthing.appCommand == "syncthingtray --windowed --wait"
            && builtins.length guests.app-localsend.network.forwardPorts == 2;
          fhsNoDanglingDoasOrSudo          =
            !(hasRulePrefix "L+ /bin/" defaultRules)
            && !(hasRulePrefix "L+ /bin/" doasRules)
            && !(hostMod.system.activationScripts ? kikkoHostFhsBin)
            && !(customHostMod.system.activationScripts ? kikkoHostFhsBin);
        };
      expected = {
        omniEvaluatesWithoutNodePackages = true;
        tsPackGatingWorks                = true;
        defineHostRejectsGuestKeys       = true;
        defineHostRejectsVmFunctor       = true;
        hostHooksAndEnvWired             = true;
        nftIncludesDirsCreated           = true;
        aiVmOptionalBindPaths            = true;
        sandboxVmPasstWired              = true;
        fhsNoDanglingDoasOrSudo          = true;
      };
    };

    # 7. Guest Steel-enabled Helix (`hx`) alongside Neovim, Lisp/Janet structural editing, & strict Host separation
    helixSteelAndLispEditorIntegration = {
      expr =
        let
          hasRulePrefix = pref: rules: builtins.any (r: builtins.substring 0 (builtins.stringLength pref) r == pref) rules;

          lispVimSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { lispvim = guests.lisp [ vmLib.mixins.helixVimMode ]; };
            baseVmDict = vmLib.defaultVmDict;
          });
          lispVimProfile = kikkoGuest.mkGuestVmProfile lispVimSpec;
          lispVimCfg     = lispVimProfile.guestConfig;
          lispVimPkgNames = map (p: p.pname or p.name) lispVimCfg.environment.systemPackages;
          lispVimRules   = lispVimCfg.systemd.tmpfiles.rules;
          lispVimHjem    = lispVimCfg.hjem.users.${kikkoVars.devUser}.xdg.config.files;

          noHelixSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { nohx = guests.lisp [ vmLib.mixins.noHelix ]; };
            baseVmDict = vmLib.defaultVmDict;
          });
          noHelixProfile  = kikkoGuest.mkGuestVmProfile noHelixSpec;
          noHelixCfg      = noHelixProfile.guestConfig;
          noHelixPkgNames = map (p: p.pname or p.name) noHelixCfg.environment.systemPackages;
          noHelixRules    = noHelixCfg.systemd.tmpfiles.rules;
          noHelixHjem     = noHelixCfg.hjem.users.${kikkoVars.devUser}.xdg.config.files;

          hostHjem  = (kikkoHost.mkHjemUserConfig { isHost = true; }).xdg.config.files;
          hostRules = hostMod.systemd.tmpfiles.rules;
        in
        {
          defaultHelixSchemaAndSandboxParity =
            vmLib.defaultVmDict.helix == { enable = false; vimMode = false; }
            && guests.sandbox.helix == vmLib.defaultVmDict.helix;
          hostStrictlyVimOnly =
            hostMod.environment.sessionVariables.EDITOR == "vim"
            && !(builtins.elem "helix-steel" hostSystemPkgNames)
            && !(builtins.elem "steel-helix" hostSystemPkgNames)
            && !(builtins.elem "neovim" hostSystemPkgNames)
            && !(hasRulePrefix "L+ /bin/hx " hostRules)
            && !(hostHjem ? "helix/config.toml")
            && !(hostHjem ? "helix/init.scm");
          guestIncludesHelixAlongsideNeovim =
            builtins.elem "helix-steel" lispVimPkgNames
            && builtins.elem "steel-helix" lispVimPkgNames
            && builtins.elem "neovim" lispVimPkgNames
            && builtins.elem "parinfer-rust" lispVimPkgNames
            && builtins.elem "scooter" lispVimPkgNames
            && builtins.elem "silicon" lispVimPkgNames
            && builtins.elem "codesnap" lispVimPkgNames
            && builtins.elem "cljfmt" lispVimPkgNames
            && builtins.elem "fnlfmt" lispVimPkgNames
            && builtins.elem "janet-spork" lispVimPkgNames
            && builtins.elem "nrepl-janet" lispVimPkgNames
            && builtins.elem "janet-lsp" lispVimPkgNames
            && lispVimCfg.services.envfs.enable
            && !(hasRulePrefix "L+ /bin/" lispVimRules);
          steelHomeAndWritablePluginDirWired =
            lispVimCfg.environment.sessionVariables.STEEL_HOME == "$HOME/.local/share/steel"
            && (lispVimCfg.environment.sessionVariables ? JANET_PATH)
            && hasRulePrefix "L+ /home/${kikkoVars.devUser}/.local/share/steel/cogs/nrepl.hx " lispVimRules
            && hasRulePrefix "L+ /home/${kikkoVars.devUser}/.local/share/steel/cogs/paredit.hx " lispVimRules
            && hasRulePrefix "L+ /home/${kikkoVars.devUser}/.local/share/steel/cogs/matte.hx " lispVimRules
            && hasRulePrefix "L+ /home/${kikkoVars.devUser}/.local/share/steel/cogs/extend-sibling.hx " lispVimRules
            && !(hasRulePrefix "L+ /home/${kikkoVars.devUser}/.local/share/steel/cogs/zen-mode " lispVimRules)
            && hasRulePrefix "L+ /home/${kikkoVars.devUser}/.local/share/steel/cogs/smith.hx " lispVimRules
            && hasRulePrefix "L+ /home/${kikkoVars.devUser}/.local/share/steel/native/libsteel_nrepl.so " lispVimRules
            && hasRulePrefix "L+ /home/${kikkoVars.devUser}/.local/share/steel/native/libhelix_file_watcher.so " lispVimRules
            && hasRulePrefix "L+ /home/${kikkoVars.devUser}/.local/share/steel/native/libscooter_hx.so " lispVimRules
            && (lispVimHjem ? "helix/config.toml")
            && (lispVimHjem ? "helix/languages.toml")
            && (lispVimHjem ? "helix/helix.scm")
            && (lispVimHjem ? "helix/init.scm")
            && (lispVimHjem ? "helix/themes/preto.toml")
            && !(lispVimHjem ? "helix");
          helixMixinsAndProfileDeduplicationWork =
            lispVimSpec.helix.vimMode == true
            && noHelixSpec.helix.enable == false
            && lispVimSpec.profileKey != noHelixSpec.profileKey
            && lib.isDerivation (kikkoGuest.mkRenderedHelixConfigForVm lispVimSpec)
            && !(builtins.elem "helix-steel" noHelixPkgNames)
            && !(builtins.elem "steel-helix" noHelixPkgNames)
            && builtins.elem "neovim" noHelixPkgNames
            && !(hasRulePrefix "L+ /bin/hx " noHelixRules)
            && !(noHelixCfg.environment.sessionVariables ? STEEL_HOME)
            && !(noHelixHjem ? "helix/config.toml");
        };
      expected = {
        defaultHelixSchemaAndSandboxParity     = true;
        hostStrictlyVimOnly                    = true;
        guestIncludesHelixAlongsideNeovim      = true;
        steelHomeAndWritablePluginDirWired     = true;
        helixMixinsAndProfileDeduplicationWork = true;
      };
    };
    xdgHjemShellsAndDesktopPolish = {
      expr =
        let
          hostAdminHjem = hostMod.hjem.users.${kikkoVars.adminUser};
          hostRootHjem  = hostMod.hjem.users.root;
          sandboxSpec   = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { sandbox = guests.sandbox; };
            baseVmDict = vmLib.defaultVmDict;
          });
          sandboxCfg    = (kikkoGuest.mkGuestVmProfile sandboxSpec).guestConfig;
          guestDevHjem  = sandboxCfg.hjem.users.${kikkoVars.devUser};
          commonPkgNames = map (p: p.pname or p.name) kikkoHost.commonPackages;
          cliPkgNames    = map (p: p.pname or p.name) cliMod.environment.systemPackages;
          requiredXdgConfigs = [
            "vim/vimrc"
            "vim/colors/preto.vim"
            "tmux/tmux.conf"
            "zellij/config.kdl"
            "fish/config.fish"
            "bash/bashrc"
            "bash/aliases.sh"
            "readline/inputrc"
            "bat/config"
            "bottom/bottom.toml"
            "dust/config.toml"
            "eza/theme.yml"
            "fd/ignore"
            "fzf/fzfrc"
            "git/config"
            "glow/glow.yml"
            "glow/preto.json"
            "procs/config.toml"
            "ripgrep/ripgreprc"
            "tealdeer/config.toml"
            "wget/wgetrc"
          ];
          requiredXdgEnvKeys = [
            "XDG_CONFIG_HOME"
            "XDG_DATA_HOME"
            "XDG_STATE_HOME"
            "XDG_CACHE_HOME"
            "HISTFILE"
            "LESSHISTFILE"
            "INPUTRC"
            "WGETRC"
            "RIPGREP_CONFIG_PATH"
            "BAT_CONFIG_PATH"
            "EZA_CONFIG_DIR"
            "FZF_DEFAULT_OPTS_FILE"
            "ZELLIJ_CONFIG_DIR"
            "SQLITE_HISTORY"
          ];
          requiredUserServices = [
            "swaybg"
            "waybar"
            "fnott"
            "hypridle"
            "hyprsunset"
            "cliphist-text"
            "cliphist-image"
            "kikko-url-broker"
            "wob"
          ];
          zellijKdlTmpl = builtins.readFile ../resources/dotfiles/zellij/config.kdl.tmpl;
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
        in
        {
          zeroLegacyHomeClutter =
            hostAdminHjem.files == {}
            && hostRootHjem.files == {}
            && guestDevHjem.files == {}
            && (guestDevHjem.xdg.config.files ? "nvim")
            && (guestDevHjem.xdg.data.files ? "nvim/nix-plugins")
            && !(hostAdminHjem.xdg.config.files ? "nvim")
            && !(hostAdminHjem.xdg ? data && hostAdminHjem.xdg.data.files ? "nvim/nix-plugins");
          xdgEditorsMultiplexersAndCliTools =
            lib.all (k: hostAdminHjem.xdg.config.files ? ${k} && guestDevHjem.xdg.config.files ? ${k}) requiredXdgConfigs
            && lib.all (k: kikkoHost.commonMonochromeCliEnv ? ${k}) requiredXdgEnvKeys
            && (sandboxCfg.environment.sessionVariables ? CARGO_HOME)
            && (sandboxCfg.environment.sessionVariables ? GOPATH)
            && (sandboxCfg.environment.sessionVariables ? NPM_CONFIG_USERCONFIG);
          fourShellSuiteWithFishTierOne =
            hostMod.programs.fish.enable
            && sandboxCfg.programs.fish.enable
            && !hostMod.documentation.man.cache.enable
            && !sandboxCfg.documentation.man.cache.enable
            && builtins.elem "fish" commonPkgNames
            && builtins.elem "zellij-send-keys" commonPkgNames
            && !(builtins.elem "zoxide" commonPkgNames)
            && builtins.length hostMod.environment.shells == 1
            && builtins.length sandboxCfg.environment.shells == 3
            && lib.isDerivation kikkoCli.kikkoVmCompletions;
          hostDesktopSystemdAndPolkitFreeServices =
            (hostAdminHjem.systemd.targets ? kikko-hyprland-session)
            && (hostAdminHjem.systemd.sockets ? wob)
            && (hostAdminHjem.systemd.services ? kikko-theme-init)
            && lib.all (s: hostAdminHjem.systemd.services ? ${s}) requiredUserServices
            && (hostAdminHjem.xdg.mime-apps.default-applications ? "image/png")
            && !(hostAdminHjem.xdg.mime-apps.default-applications ? "application/pdf")
            && !(hostAdminHjem.xdg.config.files ? "zathura/zathurarc")
            && (hostAdminHjem.xdg.config.files ? "hypr/hyprland.lua")
            && !(hostAdminHjem.xdg.config.files ? "hypr/hyprland.conf")
            && !(hostRootHjem ? systemd)
            && !(hostRootHjem.xdg.config.files ? "hypr/hyprland.lua")
            && !(guestDevHjem ? systemd)
            && hostMod.services.pipewire.enable
            && !hostMod.security.rtkit.enable
            && hostMod.xdg.portal.enable
            && !hostMod.security.polkit.enable.content
            && vmLib.defaultHostDict.theme == "preto"
            && builtins.pathExists ../resources/dotfiles/hypr/hyprland.lua.tmpl
            && !(builtins.pathExists ../resources/dotfiles/hypr/hyprland.conf.tmpl)
            && builtins.pathExists ../resources/bin/kikko-theme.janet
            && builtins.pathExists ../resources/bin/kikko-menu.janet
            && builtins.pathExists ../resources/themes/preto/colors.toml
            && builtins.pathExists ../resources/themes/tokyo-night/colors.toml
            && lib.all (c: builtins.elem c cliPkgNames) [
              "kikko-capture"
              "kikko-osd"
              "kikko-nightlight"
              "kikko-caffeine"
              "kikko-keybindings"
              "kikko-menu"
              "kikko-theme"
              "kikko-hypr"
            ];
          zellijPermissionsPreSeededAndManTldrWired =
            builtins.elem "d %h/.cache/zellij 0700 - - -" kikkoHost.commonUserXdgTmpfilesRules
            && builtins.elem "d %h/.local/state/zellij-send-keys 0700 - - -" kikkoHost.commonUserXdgTmpfilesRules
            && !(hostAdminHjem.xdg.config.files ? "zellij/plugins/zellij-send-keys.wasm")
            && !(guestDevHjem.xdg.config.files ? "zellij/plugins/zellij-send-keys.wasm")
            && !(hostMod.system.activationScripts ? kikkoZellijPermissions)
            && !(sandboxCfg.system.activationScripts ? kikkoZellijPermissions)
            && !(hasSubstr "load_plugins" zellijKdlTmpl)
            && hasSubstr "Run \"zellij-send-keys\" \"pick\"" zellijKdlTmpl
            && builtins.pathExists ../rust/bins/kikko-sys-cli/src/zellij.rs
            && builtins.pathExists ../resources/docs/man/zellij-send-keys.1.scd.tmpl
            && builtins.pathExists ../resources/docs/tldr/custom-pages/zellij-send-keys.page.md
            && lib.isDerivation kikkoHost.hostDocsBundle
            && lib.isDerivation (kikkoHost.mkKikkoDocsBundle { isHost = false; profileTag = "test-guest"; });
        };
      expected = {
        zeroLegacyHomeClutter                     = true;
        xdgEditorsMultiplexersAndCliTools         = true;
        fourShellSuiteWithFishTierOne             = true;
        hostDesktopSystemdAndPolkitFreeServices   = true;
        zellijPermissionsPreSeededAndManTldrWired = true;
      };
    };

    mediatedPeripheralsCrosvmGpuAndIsolatedStoreBackends = {
      expr =
        let
          hasRegex      = pat: s: builtins.match ".*${pat}.*" s != null;
          hasRulePrefix = pref: rules: builtins.any (r: builtins.substring 0 (builtins.stringLength pref) r == pref) rules;

          sandboxSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { sandbox = guests.sandbox; };
            baseVmDict = vmLib.defaultVmDict;
          });
          sandboxProf = kikkoGuest.mkGuestVmProfile sandboxSpec;
          sandboxCfg  = sandboxProf.guestConfig;

          virtiofsSandboxSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { fast = guests.sandbox vmLib.mixins.hardlinkVirtiofsStore; };
            baseVmDict = vmLib.defaultVmDict;
          });
          virtiofsSandboxProf = kikkoGuest.mkGuestVmProfile virtiofsSandboxSpec;
          virtiofsSandboxCfg  = virtiofsSandboxProf.guestConfig;

          crosvmSpec = builtins.elemAt (builtins.filter (v: v.shortAlias == "browser-crosvm") multiBackendAppVmsNorm) 0;
          crosvmProf = kikkoGuest.mkGuestVmProfile crosvmSpec;
          crosvmCfg  = crosvmProf.guestConfig;
          crosvmPkgs = map (p: p.pname or p.name) crosvmCfg.environment.systemPackages;

          ffDefaultSpec = builtins.elemAt (builtins.filter (v: v.shortAlias == "firefox") multiBackendAppVmsNorm) 0;
          ffDefaultCfg  = (kikkoGuest.mkGuestVmProfile ffDefaultSpec).guestConfig;

          vmLaunchSrc        = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          sandboxSvc         = hostMod.systemd.services."ai-vm@".serviceConfig;
          crosvmConfText     = multiMicrovmMod.environment.etc."kikko/app-vms/app-browser-crosvm.json".text;
          fastOfficeConf     = multiMicrovmMod.environment.etc."kikko/app-vms/app-office-fast.json".text;
          defaultAppSvc      = microvmMod.systemd.services."kikko-app-vm@".content.serviceConfig;
          multiAppSvc        = multiMicrovmMod.systemd.services."kikko-app-vm@".content.serviceConfig;
          crosvmAppDropin    = multiMicrovmMod.systemd.services."kikko-app-vm@app-browser-crosvm";

          pwPulseDropin = hostMod.services.pipewire.extraConfig.pipewire-pulse."20-kikko-vm-audio";
          wpLuaScript   = hostMod.services.pipewire.wireplumber.extraScripts."client/find-kikko-vm-access.lua";
          cliPkgNames   = map (p: p.pname or p.name) cliMod.environment.systemPackages;
          hostPkgNames  = map (p: p.pname or p.name) hostMod.environment.systemPackages;
        in
        {
          zeroHostNixStoreSharing =
            !sandboxCfg.virtualisation.mountHostNixStore
            && !crosvmCfg.virtualisation.mountHostNixStore
            && !virtiofsSandboxCfg.virtualisation.mountHostNixStore
            && hasRegex "kikko-vm-cli" kikkoCli.startAiVmInstance.buildCommand
            && hasRegex "kikko-vm-cli" multiMicrovmMod.kikko.microvm.startKikkoAppVmInstance.buildCommand
            && hasRegex "kikko-vm-cli" hostMod.kikko.host.prepareVmClosureStore.buildCommand
            && !(hasRegex "--shared-dir=/nix/store" vmLaunchSrc)
            && !(hasRegex ":/nix/store:" vmLaunchSrc)
            && hasRegex "/nix/\\.kikko-vm-closures" vmLaunchSrc
            && hasRegex "FICLONE" vmLaunchSrc
            && hasRegex "flock_lock_file" vmLaunchSrc
            && hasRegex "nix-path-registration" vmLaunchSrc
            && hasRegex "regInfo=/nix/store/nix-path-registration" vmLaunchSrc
            && !(sandboxSvc ? BindReadOnlyPaths)
            && !(defaultAppSvc ? BindReadOnlyPaths)
            && lib.any (lib.hasPrefix "-/nix/.kikko-vm-closures/") multiMicrovmMod.systemd.services."kikko-virtiofs-app@app-office-fast".serviceConfig.BindReadOnlyPaths
            && !(lib.any (lib.hasPrefix "-/nix/.kikko-vm-closures/") multiMicrovmMod.systemd.services."kikko-app-vm@app-office-fast".serviceConfig.BindReadOnlyPaths)
            && sandboxSvc.DevicePolicy == "closed"
            && defaultAppSvc.DevicePolicy == "closed"
            && sandboxSvc.TemporaryFileSystem == "/run:mode=0755"
            && defaultAppSvc.TemporaryFileSystem == "/run:mode=0755"
            && sandboxCfg.fileSystems."/nix/.ro-store".fsType == "squashfs"
            && crosvmCfg.fileSystems."/nix/.ro-store".fsType == "erofs"
            && virtiofsSandboxCfg.fileSystems."/nix/.ro-store".fsType == "virtiofs"
            && hasRegex "\"storeBackend\":\"hardlink-virtiofs\"" fastOfficeConf;

          crosvmGpuIsolationAndKernelSplit =
            crosvmSpec.hypervisor == "crosvm"
            && crosvmSpec.gui.accel == "crosvm-gpu"
            && crosvmSpec.gui.clipboard == "explicit"
            && crosvmSpec.storeBackend == "erofs"
            && kconfig.guestVirtioHardenedKconfig.DRM == (lib.mkForce lib.kernel.no)
            && kconfig.guestVirtioHardenedKconfig.SOUND == (lib.mkForce lib.kernel.no)
            && kconfig.guestVirtioHardenedKconfig.USB_SUPPORT == (lib.mkForce lib.kernel.no)
            && kconfig.guestVirtioHardenedKconfig.USB == (lib.mkForce (lib.kernel.option lib.kernel.no))
            && kconfig.guestVirtioGpuHardenedKconfig.DRM == lib.kernel.module
            && kconfig.guestVirtioGpuHardenedKconfig.DRM_VIRTIO_GPU == lib.kernel.module
            && kconfig.guestVirtioGpuHardenedKconfig.DRM_AMDGPU == (lib.mkForce lib.kernel.no)
            && kconfig.guestVirtioGpuHardenedKconfig.DRM_I915 == (lib.mkForce lib.kernel.no)
            && builtins.elem "wayland-proxy-virtwl" crosvmPkgs
            && crosvmCfg.systemd.services.kikko-virtwl-proxy.condition
            && !sandboxCfg.systemd.services.kikko-virtwl-proxy.condition
            && hasRegex "\"hypervisor\":\"crosvm\"" crosvmConfText
            && hasRegex "\"guiAccel\":\"crosvm-gpu\"" crosvmConfText
            && hasRegex "context-types=cross-domain:virgl2" vmLaunchSrc
            && hasRegex "--wayland-sock" vmLaunchSrc
            && !(builtins.elem "-/dev/dri" defaultAppSvc.BindPaths)
            && !(builtins.elem "render" defaultAppSvc.SupplementaryGroups)
            && !(builtins.elem "char-drm rw" defaultAppSvc.DeviceAllow)
            && !(builtins.elem "-/dev/dri" multiAppSvc.BindPaths)
            && crosvmAppDropin.overrideStrategy == "asDropin"
            && builtins.elem "-/dev/dri" crosvmAppDropin.serviceConfig.BindPaths
            && builtins.elem "render" crosvmAppDropin.serviceConfig.SupplementaryGroups
            && builtins.elem "char-drm rw" crosvmAppDropin.serviceConfig.DeviceAllow
            && builtins.elem "/dev/udmabuf rw" crosvmAppDropin.serviceConfig.DeviceAllow
            && builtins.pathExists ../rust/bins/kikko-serial-hub/src/main.rs
            && builtins.pathExists ../rust/bins/kikko-wayland-relay/src/main.rs;

          mediatedPlaybackOnlyAudioWired =
            !sandboxSpec.audio.enable
            && ffDefaultSpec.audio.enable
            && !ffDefaultSpec.audio.mic
            && ffDefaultCfg.systemd.services.kikko-guest-audio.condition
            && !sandboxCfg.systemd.services.kikko-guest-audio.condition
            && pwPulseDropin."pulse.properties"."pulse.allow-module-loading" == false
            && builtins.length pwPulseDropin."pulse.properties"."server.address" == 2
            && hasRegex "Audio/Source\\*" wpLuaScript
            && hasRegex "Video/Source\\*" wpLuaScript
            && hasRegex "Perm\\.NONE" wpLuaScript;

          mediatedCtaphidFido2ProxyWired =
            !sandboxSpec.fido2.enable
            && ffDefaultSpec.fido2.enable
            && ffDefaultSpec.fido2.confirmTouch
            && ffDefaultCfg.systemd.services.kikko-guest-fido2.condition
            && !sandboxCfg.systemd.services.kikko-guest-fido2.condition
            && ffDefaultCfg.users.groups.fido.condition
            && !sandboxCfg.users.groups.fido.condition
            && ffDefaultCfg.services.udev.extraRules.condition
            && hasRegex "static_node=uhid" ffDefaultCfg.services.udev.extraRules.content
            && (hostMod.users.groups ? fido)
            && hasRegex "kikko-fido2-broker --match-hidraw-rd /sys%p/device/report_descriptor" hostMod.services.udev.extraRules
            && hasRegex "kikko-ipc-helpers" hostMod.services.udev.extraRules
            && !(builtins.elem "kikko-ipc-helpers" hostPkgNames)
            && builtins.pathExists ../rust/bins/kikko-fido2-guest/src/main.rs
            && builtins.pathExists ../rust/bins/kikko-fido2-broker/src/main.rs
            && builtins.pathExists ../rust/bins/kikko-vsock-gate/src/main.rs
            && !(builtins.pathExists ../resources/c/kikko-fido2-broker-main.c)
            && !(builtins.pathExists ../resources/bin/kikko-fido2-broker.janet)
            && !(builtins.pathExists ../resources/bin/kikko-fido2-broker.pl)
            && !(builtins.pathExists ../resources/bin/kikko-wayland-relay.lua);

          urlAndClipboardBrokersWired =
            sandboxCfg.environment.sessionVariables.BROWSER == "kikko-open"
            && !(ffDefaultCfg.environment.sessionVariables ? BROWSER)
            && (sandboxCfg.systemd.services ? kikko-guest-clip)
            && hostMod.hjem.users.dev.systemd.services.kikko-url-broker.serviceConfig.KillMode == "process"
            && builtins.elem "kikko-broker" cliPkgNames
            && builtins.elem "kikko-clip" cliPkgNames
            && !(hostMod.system.activationScripts ? kikkoHostFhsBin)
            && sandboxCfg.services.envfs.enable
            && builtins.pathExists ../resources/docs/tldr/custom-pages/kikko-clip.page.md.tmpl
            && builtins.pathExists ../resources/docs/tldr/custom-pages/kikko-open.page.md;
        };
      expected = {
        zeroHostNixStoreSharing          = true;
        crosvmGpuIsolationAndKernelSplit = true;
        mediatedPlaybackOnlyAudioWired   = true;
        mediatedCtaphidFido2ProxyWired   = true;
        urlAndClipboardBrokersWired      = true;
      };
    };

    clojureDialectsLanguagesDomainsAndWebdevTemplates = {
      expr =
        let
          hasSubstr     = sub: s: builtins.length (lib.splitString sub s) > 1;
          hasRegex      = pat: s: builtins.match ".*${pat}.*" s != null;
          hasRulePrefix = pref: rules: builtins.any (r: builtins.substring 0 (builtins.stringLength pref) r == pref) rules;

          sandboxSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { sandbox = guests.sandbox; };
            baseVmDict = vmLib.defaultVmDict;
          });
          sandboxCfg = (kikkoGuest.mkGuestVmProfile sandboxSpec).guestConfig;

          cljSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { clj = guests.clojure; };
            baseVmDict = vmLib.defaultVmDict;
          });
          cljCfg  = (kikkoGuest.mkGuestVmProfile cljSpec).guestConfig;
          cljPkgs = map (p: p.pname or p.name) cljCfg.environment.systemPackages;

          webdevSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { webdev = guests.webdev; };
            baseVmDict = vmLib.defaultVmDict;
          });
          webdevCfg  = (kikkoGuest.mkGuestVmProfile webdevSpec).guestConfig;
          webdevPkgs = map (p: p.pname or p.name) webdevCfg.environment.systemPackages;

          pentestSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { pentest = guests.pentest; };
            baseVmDict = vmLib.defaultVmDict;
          });
          pentestCfg  = (kikkoGuest.mkGuestVmProfile pentestSpec).guestConfig;
          pentestPkgs = map (p: p.pname or p.name) pentestCfg.environment.systemPackages;

          remoteSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { remote = guests.remote; };
            baseVmDict = vmLib.defaultVmDict;
          });
          remoteCfg  = (kikkoGuest.mkGuestVmProfile remoteSpec).guestConfig;
          remotePkgs = map (p: p.pname or p.name) remoteCfg.environment.systemPackages;

          aiSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { ai = guests.ai; };
            baseVmDict = vmLib.defaultVmDict;
          });
          aiCfg  = (kikkoGuest.mkGuestVmProfile aiSpec).guestConfig;
          aiPkgs = map (p: p.pname or p.name) aiCfg.environment.systemPackages;

          expectedWebdevStacks = [
            "aspnet-core" "jaspr" "phoenix" "falco" "wisp" "hugo"
            "spring-boot" "vertx" "astro" "nextjs" "genie" "lapis"
            "dream" "mojolicious" "laravel" "django" "fastapi" "rails"
            "axum" "actix-web" "play" "zio-http" "vapor"
          ];
          newLangKeys = [ "carp" "clojuredart" "html" "letgo" "php" ];
        in
        {
          newLanguagesAndLspsRegisteredAndDefaultFalse =
            lib.all (k:
              builtins.elem k vmLib.allLanguageKeys
              && builtins.elem k vmLib.allLspServerKeys
              && vmLib.defaultVmDict.languages.${k} == false
              && guests.sandbox.languages.${k} == false
            ) newLangKeys
            && !(builtins.elem "rescript" vmLib.allLanguageKeys)
            && !(builtins.elem "rescript" vmLib.allLspServerKeys)
            && !(builtins.elem "jank" vmLib.allLanguageKeys)
            && !(builtins.elem "jolt" vmLib.allLanguageKeys);

          domainsSchemaDefaultFalseAndSandboxParity =
            vmLib.defaultVmDict.domains == vmLib.mkAllFalseDomains
            && guests.sandbox.domains == vmLib.defaultVmDict.domains
            && guests.sandbox.lsp == vmLib.defaultVmDict.lsp
            && !(builtins.tryEval (vmLib.defineHost { domains = {}; })).success;

          strictHostIsolationMaintained =
            lib.all (pkg: !(builtins.elem pkg hostSystemPkgNames)) [
              "carp" "clojuredart" "let-go"
              "metasploit" "ghidra" "burpsuite" "sqlmap" "nuclei"
              "tailscale" "syncthing" "localsend" "filen-desktop"
              "ollama" "llama-cpp" "obs-studio" "kdenlive" "kikko-webdev-templates"
            ];

          profileKeyHashesDomains =
            sandboxSpec.profileKey != webdevSpec.profileKey
            && webdevSpec.profileKey != pentestSpec.profileKey
            && pentestSpec.profileKey != remoteSpec.profileKey
            && remoteSpec.profileKey != aiSpec.profileKey;

          fiveClojureDialectsWiredInGuest =
            cljSpec.languages.carp
            && cljSpec.languages.clojuredart
            && cljSpec.languages.letgo
            && lib.all (pkg: builtins.elem pkg cljPkgs) [
              "carp" "clojuredart" "let-go" "clojure" "clj-pulse"
            ];

          webdevVendoredTemplatesAndLanguagesWired =
            webdevSpec.domains.webdev
            && webdevSpec.languages.html
            && webdevSpec.languages.php
            && builtins.elem "kikko-webdev-templates" webdevPkgs
            && builtins.elem "php84" webdevPkgs
            && builtins.elem "composer" webdevPkgs
            && builtins.elem "tailwindcss-language-server" webdevPkgs
            && builtins.elem "/share/kikko" webdevCfg.environment.pathsToLink
            && webdevCfg.environment.sessionVariables.KIKKO_WEBDEV_TEMPLATES == "/usr/share/kikko/templates/webdev"
            && hasRulePrefix "L+ /usr/share/kikko - - - - /run/current-system/sw/share/kikko" webdevCfg.systemd.tmpfiles.rules
            && !(hasRulePrefix "L+ /usr/share/kikko " sandboxCfg.systemd.tmpfiles.rules)
            && builtins.length expectedWebdevStacks == 23
            && lib.all (s: builtins.pathExists (../resources/templates/webdev + "/${s}/README.md")) expectedWebdevStacks;

          defconPentestAndIsolatedRemoteAndAiDaemonsWired =
            pentestSpec.domains.pentest
            && pentestSpec.gui.clipboard == "explicit"
            && lib.all (pkg: builtins.elem pkg pentestPkgs) [
              "metasploit" "zap" "bloodhound-ce" "ghidra" "rizin" "nuclei" "ffuf" "sqlmap" "hashcat"
            ]
            && !(builtins.elem "burpsuite" pentestPkgs)
            && !(builtins.elem "caido-cli" pentestPkgs)
            && !(builtins.elem "caido-desktop" pentestPkgs)
            && remoteSpec.domains.remote.tailscale
            && remoteSpec.domains.remote.syncthing
            && remoteSpec.domains.remote.localsend
            && remoteSpec.domains.remote.filen
            && lib.all (pkg: builtins.elem pkg remotePkgs) [
              "tailscale" "syncthing" "localsend" "filen-cli" "filen-desktop"
            ]
            && remoteCfg.systemd.services.kikko-guest-tailscaled.condition
            && hasSubstr "--tun=userspace-networking" remoteCfg.systemd.services.kikko-guest-tailscaled.content.script
            && remoteCfg.systemd.services.kikko-guest-syncthing.condition
            && !sandboxCfg.systemd.services.kikko-guest-tailscaled.condition
            && !sandboxCfg.systemd.services.kikko-guest-syncthing.condition
            && aiCfg.systemd.services.kikko-guest-ollama.condition
            && !sandboxCfg.systemd.services.kikko-guest-ollama.condition
            && (
              let
                aiPyDrv = lib.findFirst (p: (p.pname or p.name) == "python3-with-packages") null aiCfg.environment.systemPackages;
                aiPyEnvNames = if aiPyDrv != null then map (p: p.pname or p.name) (aiPyDrv.envPackages or []) else [];
              in
              builtins.elem "ollama" aiPkgs
              && builtins.elem "llama-cpp" aiPkgs
              && lib.all (pkg: builtins.elem pkg aiPyEnvNames) [
                "python3-torch" "python3-opencv4" "python3-gymnasium"
              ]
            )
            && builtins.length (builtins.attrNames guests.discoveredGuests) == 49;
        };
      expected = {
        newLanguagesAndLspsRegisteredAndDefaultFalse    = true;
        domainsSchemaDefaultFalseAndSandboxParity       = true;
        strictHostIsolationMaintained                   = true;
        profileKeyHashesDomains                         = true;
        fiveClojureDialectsWiredInGuest                 = true;
        webdevVendoredTemplatesAndLanguagesWired        = true;
        defconPentestAndIsolatedRemoteAndAiDaemonsWired = true;
      };
    };

    # 10. Generic Wine Bottle (`guests.wine-app` -> `guests.ux-wine`), Live Checkpoints & Bidirectional `kikko-lan`
    windowsUxWorkaroundsAndLanAirlock = {
      expr =
        let
          hasSubstr     = sub: s: builtins.length (lib.splitString sub s) > 1;
          hasRegex      = pat: s: builtins.match ".*${pat}.*" s != null;
          hasRulePrefix = pref: rules: builtins.any (r: builtins.substring 0 (builtins.stringLength pref) r == pref) rules;

          winGuiSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { wg = guests.windows-gui; };
            baseVmDict = vmLib.defaultVmDict;
          });
          wineAppSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { wa = guests.wine-app; };
            baseVmDict = vmLib.defaultVmDict;
          });
          uxWineSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { ux = guests.ux-wine; };
            baseVmDict = vmLib.defaultVmDict;
          });
          lazySpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = guests.presets.lazy;
            baseVmDict = vmLib.defaultVmDict;
          });
          uxWineCfg  = (kikkoGuest.mkGuestVmProfile uxWineSpec).guestConfig;
          uxWinePkgs = map (p: p.pname or p.name) uxWineCfg.environment.systemPackages;

          winKvmVars = kikkoVars // {
            host = vmLib.defineHost {
              windowsKvm = true;
            };
          };
          winKvmCliMod = import ../modules/cli {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = winKvmVars;
          };
          winKvmUnit     = winKvmCliMod.systemd.services."kikko-win-vm@";
          defaultWinUnit = cliMod.systemd.services."kikko-win-vm@";
          nftTemplateSrc = builtins.readFile ../resources/etc/nftables.conf.tmpl;
          appVmUnit      = microvmMod.systemd.services."kikko-app-vm@".content.serviceConfig;
          hostSubvolSvc  = hostMod.systemd.services.kikko-storage-init.script;
          appSubvolSvc   = microvmMod.systemd.services.kikko-app-vm-storage.content.script;
          startAppVmSrc  = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          kikkoAppCliSrc = builtins.readFile ../rust/bins/kikko-vm-cli/src/tools.rs;
          wineInstallDrv = builtins.head (builtins.filter (p: (p.pname or p.name) == "wine-install") uxWineCfg.environment.systemPackages);
          noSwapSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { noswap = guests.minimal { swapFileGiB = 0; }; };
            baseVmDict = vmLib.defaultVmDict;
          });
          noSwapCfg = (kikkoGuest.mkGuestVmProfile noSwapSpec).guestConfig;
          allBlueprintsNorm = vmLib.normalizeFleet {
            vmsInput   = guests.discoveredGuests;
            baseVmDict = vmLib.defaultVmDict;
          };
          badSwapEval = builtins.tryEval (
            (builtins.head (vmLib.normalizeFleet {
              vmsInput   = { bad = { diskSizeGiB = 16; swapFileGiB = 16; }; };
              baseVmDict = vmLib.defaultVmDict;
            })).profileKey
          );
        in
        {
          genericWineBottleAndUxLayerWired =
            winGuiSpec.gui.windows.enable
            && !winGuiSpec.languages.rust
            && lazySpec.languages.rust
            && wineAppSpec.gui.windows.enable
            && wineAppSpec.audio.enable
            && !wineAppSpec.languages.rust
            && guests.wineApp.name == "wine-app"
            && uxWineSpec.domains.ux
            && uxWineSpec.audio.enable
            && uxWineSpec.gui.windows.enable
            && guests.uxWine.name == "ux-wine"
            && builtins.elem "wine-install" uxWinePkgs
            && !(builtins.elem "ux-wine-install" uxWinePkgs)
            && builtins.elem "wine-gui" uxWinePkgs
            && builtins.elem "freerdp" uxWinePkgs
            && builtins.elem "dxvk" uxWinePkgs
            && uxWineCfg.services.envfs.enable
            && uxWineCfg.systemd.services.kikko-guest-wine-init.condition
            && hasRegex "setup_dxvk\\.sh" wineInstallDrv.text
            && hasRegex "--with-d3d10" wineInstallDrv.text;

          windowsKvmAndLiveCheckpointsWired =
            vmLib.defaultHostDict.windowsKvm == false
            && !defaultWinUnit.condition
            && winKvmUnit.condition
            && winKvmUnit.content.serviceConfig.TemporaryFileSystem == "/run:mode=0755"
            && winKvmUnit.content.serviceConfig.DeviceAllow == [ "/dev/kvm rw" ]
            && builtins.elem "kikko-win-vm" (map (p: p.pname or p.name) cliMod.environment.systemPackages)
            && hasSubstr "subvol create --fallback-mkdir" hostSubvolSvc
            && hasSubstr "subvol create --fallback-mkdir" appSubvolSvc;

          bidirectionalLanAirlockAndMcastWired =
            hasSubstr "set app_tcp_allowed_ports" nftTemplateSrc
            && hasSubstr "set app_udp_allowed_ports" nftTemplateSrc
            && hasSubstr "tcp dport @app_tcp_allowed_ports" nftTemplateSrc
            && hasSubstr "udp dport @app_udp_allowed_ports" nftTemplateSrc
            && hasSubstr "ip daddr 224.0.0.167" nftTemplateSrc
            && hasSubstr "udp dport { 21027, 53317 }" nftTemplateSrc
            && builtins.pathExists ../rust/bins/kikko-mcast-join/src/main.rs
            && hasSubstr "bin/kikko-lan" kikkoCli.kikkoCtlCli.buildCommand
            && hasSubstr "--mode=nft-sync app-open %i" appVmUnit.ExecStartPost
            && hasSubstr "--mode=nft-sync app-close %i" appVmUnit.ExecStopPost
            && builtins.length guests.app-syncthing.network.forwardPorts == 4;

          runtimeGapsClosedAndAppVmCheckpoints =
            !(hasRegex "--seed-only" (builtins.readFile ../rust/bins/kikko-sys-cli/src/zellij.rs))
            && lib.all (vm: vm.swapFileGiB >= 0 && vm.swapFileGiB < vm.diskSizeGiB) allBlueprintsNorm
            && !badSwapEval.success
            && noSwapCfg.swapDevices == []
            && uxWineCfg.swapDevices != []
            && hasSubstr "\"-qmp\".into()" startAppVmSrc
            && hasSubstr "\"--api-socket\".into()" startAppVmSrc
            && hasSubstr "\"--socket\".into()" startAppVmSrc
            && hasSubstr "\"--multicall=kikko-ctl\"" kikkoAppCliSrc
            && hasSubstr "\"checkpoint\"" kikkoAppCliSrc
            && hasSubstr "\"checkpoint-rm\"" kikkoAppCliSrc
            && hasSubstr "\"checkpoints\"" kikkoAppCliSrc
            && !(hasRegex "\"crosvm\"" hostMod.environment.etc."kikko/ctl.json".text);
        };
      expected = {
        genericWineBottleAndUxLayerWired     = true;
        windowsKvmAndLiveCheckpointsWired    = true;
        bidirectionalLanAirlockAndMcastWired = true;
        runtimeGapsClosedAndAppVmCheckpoints = true;
      };
    };

    voidvaultParityPamMountsLuksAndSerial = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;
          hasRegex = pat: hay:
            builtins.match ".*${pat}.*" hay != null;
          hasRulePrefix = prefix: rules:
            lib.any (r: lib.hasPrefix prefix r) rules;

          # 1. Custom `pam.sshUsePam = true` + declarative hashed passwords + Host serial console
          customHostVars = kikkoVars // {
            grubUser          = "vaultgrub";
            grubPasswordHash  = "grub.pbkdf2.sha512.25000.AABB.CCDD";
            adminPasswordHash = "$y$j9T$sleJxKNAgRnG7E8s$Fjg0/vuRz.GgF0FwDE04gP2i6oMq/Y4kodb1RLTbR3";
            sftpPasswordHash  = "*";
            sshAuthorizedKeys = {
              admin = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKikkoAdminTestKey" ];
              sftp  = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKikkoSftpTestKey" ];
            };
            pam = kikkoVars.pam // {
              sshUsePam = true;
              u2fEnable = true;
            };
            serialConsole = kikkoVars.serialConsole // {
              host     = true;
              guests   = false;
              hostPort = "ttyS1";
              hostBaud = 57600;
              hostUnit = 1;
            };
          };
          customHostMod = import ../modules/host {
            config = evalConfig;
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = customHostVars;
          };
          customKernelMod = import ../modules/kernel {
            config = evalConfig;
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = customHostVars;
          };

          # 2. Fleet-wide `defaultSerialConsole = false` with per-VM `mixins.serialConsole` override
          noSerialFleet = vmLib.normalizeFleet {
            vmsInput = {
              alphaQuiet = guests.sandbox;
              bravoLoud  = guests.sandbox [ vmLib.mixins.serialConsole ];
            };
            defaultSerialConsole = false;
          };
          quietVm  = builtins.elemAt noSerialFleet 0;
          loudVm   = builtins.elemAt noSerialFleet 1;
          quietCfg = (kikkoGuest.mkGuestVmProfile quietVm).guestConfig;
          loudCfg  = (kikkoGuest.mkGuestVmProfile loudVm).guestConfig;

          # 3. Pre-bootstrap sanity validator negative tests
          defaultErrors      = vmLib.validateStorageAndAuthConfig kikkoVars;
          badBootArgonErrors = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            luksBoot = kikkoVars.luksBoot // { pbkdf = "argon2id"; };
          });
          badXtsKeyErrors    = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            luksRoot = kikkoVars.luksRoot // { cipher = "aes-xts-plain64"; keySize = 128; };
          });
          badOffsetErrors    = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            luksRoot = kikkoVars.luksRoot // { payloadOffset = 4096; };
          });
          badSectorErrors    = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            luksRoot = kikkoVars.luksRoot // { sectorSize = 512; };
          });
          badPlainPassErrors = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            adminPasswordHash = "plaintext-secret";
          });
          badLockedSshKeyErrors = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            sftpPasswordHash  = "!";
            sshAuthorizedKeys = { admin = []; sftp = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest" ]; };
          });

          bootFmtArgs = diskoConfig.disko.devices.disk.main.content.partitions.luks_boot.content.extraFormatArgs;
          rootFmtArgs = diskoConfig.disko.devices.disk.main.content.partitions.luks_root.content.extraFormatArgs;
        in {
          pamHardeningAndUsePamToggleWork =
            hostMod.services.openssh.settings.UsePAM == false
            && !(hostMod.security.pam.services ? sshd)
            && hostMod.security.pam.services.su.requireWheel == true
            && hostMod.security.pam.services.login.logFailures == (lib.mkForce false)
            && hostMod.security.pam.services.login.allowNullPassword == (lib.mkForce false)
            && hostMod.security.pam.services.login.rules.auth.faillock-preauth.enable == true
            && builtins.elem "conf=/etc/security/faillock.conf" hostMod.security.pam.services.login.rules.auth.faillock-preauth.args
            && builtins.elem "conf=/etc/security/faillock.conf" hostMod.security.pam.services.login.rules.auth.faillock-authfail.args
            && builtins.elem "conf=/etc/security/faillock.conf" hostMod.security.pam.services.login.rules.account.faillock.args
            && hostMod.security.pam.services.login.rules.auth.securetty.enable == true
            && hostMod.security.pam.services.login.rules.auth.securetty.order < hostMod.security.pam.services.login.rules.auth.faillock-preauth.order
            && builtins.elem "noconsole" hostMod.security.pam.services.login.rules.auth.securetty.args
            && hostMod.security.pam.services.login.rules.account.access.enable == true
            && builtins.elem "accessfile=/etc/security/access.conf" hostMod.security.pam.services.login.rules.account.access.args
            && (hostMod.environment.etc ? "securetty")
            && (hostMod.environment.etc ? "security/access.conf")
            && (hostMod.environment.etc ? "security/faillock.conf")
            && customHostMod.services.openssh.settings.UsePAM == true
            && (customHostMod.security.pam.services ? sshd)
            && builtins.elem "nodns" customHostMod.security.pam.services.sshd.rules.account.access.args
            && builtins.elem "accessfile=/etc/security/access.conf" customHostMod.security.pam.services.sshd.rules.account.access.args
            && customHostMod.security.pam.u2f.enable == false
            && customHostMod.security.pam.services.login.u2f.enable == true
            && customHostMod.security.pam.services.sudo.u2f.enable == true
            && customHostMod.security.pam.services.sshd.u2f.enable == true
            && !(customHostMod.kikko.host.gomplateBaseContext ? adminPasswordHash)
            && !(customHostMod.kikko.host.gomplateBaseContext ? grubPasswordHash)
            && !(customHostMod.kikko.host.gomplateBaseContext ? _rawUserConfig);

          softpanoramaMountsAndTmpNoexecWork =
            let
              btrfsSubs = diskoConfig.disko.devices.disk.main.content.partitions.luks_root.content.content.subvolumes;
            in
            builtins.elem "noexec" hostMod.fileSystems."/tmp".options
            && builtins.elem "noexec" hostMod.boot.specialFileSystems."/dev/shm".options
            && !(hostMod.fileSystems ? "/srv")
            && !(hostMod.fileSystems ? "/var")
            && !(hostMod.fileSystems ? "/var/lib/ai-vms")
            && !(hostMod.fileSystems ? "/opt")
            && !(hostMod.fileSystems ? "/root")
            && !(hostMod.fileSystems ? "/mnt")
            && builtins.elem "noexec" btrfsSubs."/@srv".mountOptions
            && builtins.elem "noexec" btrfsSubs."/@var".mountOptions
            && builtins.elem "noexec" btrfsSubs."/@ai-vms".mountOptions
            && builtins.elem "nosuid" btrfsSubs."/@opt".mountOptions
            && builtins.elem "nosuid" btrfsSubs."/@root".mountOptions
            && !(hostMod.system.activationScripts ? kikkoHostFhsBin)
            && hasRegex "kikko-tmp" cliMod.kikko.cli.kikkoCtlCli.buildCommand;

          declarativeHashesGrubUserAndLuksValidationWork =
            defaultErrors == []
            && badBootArgonErrors != []
            && badXtsKeyErrors != []
            && badOffsetErrors != []
            && badSectorErrors != []
            && badPlainPassErrors != []
            && badLockedSshKeyErrors != []
            && builtins.elem "--cipher" bootFmtArgs
            && builtins.elem "--cipher" rootFmtArgs
            && builtins.elem "--pbkdf-parallel" rootFmtArgs
            && !(hostMod.users.users.admin ? hashedPassword)
            && customHostMod.users.users.admin.hashedPassword == customHostVars.adminPasswordHash
            && customHostMod.users.users.sftp.hashedPassword == "*"
            && builtins.length customHostMod.users.users.admin.openssh.authorizedKeys.keys == 1
            && hasSubstr "set superusers=\"vaultgrub\"" customKernelMod.boot.loader.grub.extraConfig;

          hostAndGuestSerialConsoleConfigurable =
            !(hostMod.systemd.services."serial-getty@ttyS0".enable)
            && !(builtins.elem "console=ttyS0,115200n8" kernelMod.boot.kernelParams)
            && customHostMod.systemd.services."serial-getty@ttyS1".enable
            && builtins.elem "console=ttyS1,57600n8" customKernelMod.boot.kernelParams
            && hasSubstr "serial --unit=1 --speed=57600" customKernelMod.boot.loader.grub.extraConfig
            && quietVm.serialConsole == false
            && loudVm.serialConsole == true
            && quietVm.profileKey != loudVm.profileKey
            && quietCfg.systemd.services."serial-getty@ttyS0".enable == false
            && loudCfg.systemd.services."serial-getty@ttyS0".enable == true
            && hasRegex "\"serialConsole\":true" cliMod.environment.etc."kikko/vms/${primaryVm.id}.json".text
            && hasRegex "\"serialConsole\":true" microvmMod.environment.etc."kikko/app-vms/app-firefox.json".text;
        };
      expected = {
        pamHardeningAndUsePamToggleWork                = true;
        softpanoramaMountsAndTmpNoexecWork             = true;
        declarativeHashesGrubUserAndLuksValidationWork = true;
        hostAndGuestSerialConsoleConfigurable          = true;
      };
    };

    multiBackendStoragePlannerDiskoAndInitrd = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;

          mkEvalForStorage = stSpec:
            let
              vars = kikkoVars // {
                appVms  = { firefox = guests.app-firefox; };
                storage = userConfig.storage // stSpec;
              };
              plan = vmLib.storage.resolveStoragePlan vars;
              dCfg = import ../disko-config.nix {
                inherit lib;
                pkgs      = mockPkgs;
                kikkoVars = vars;
              };
              kCfg = import ../modules/kernel {
                config    = evalConfig;
                pkgs      = mockPkgs;
                inherit lib;
                kikkoVars = vars;
              };
              hCfg = import ../modules/host {
                config    = evalConfig;
                pkgs      = mockPkgs;
                inherit lib;
                kikkoVars = vars;
              };
              mCfg = import ../modules/microvm {
                config    = evalConfig;
                pkgs      = mockPkgs;
                inherit lib;
                kikkoVars = vars;
              };
            in {
              inherit plan dCfg kCfg hCfg mCfg;
            };

          # 1. Ext4 + LVM on unified LUKS1 (single-prompt GRUB2 cryptodisk, Voidvault LV layout)
          ext4LvmUnified1 = mkEvalForStorage {
            filesystem = "ext4";
            lvm = {
              enable   = true;
              vgName   = "vg0";
              thinPool = false;
              volumes  = { root = "32G"; };
            };
            encryption = {
              mode        = "luks";
              luksVersion = "luks1";
            };
            boot = {
              layout     = "unified";
              encryption = "grub-luks1";
            };
            unlock = {
              policy = "single-prompt";
            };
          };

          # 2. Ext4 on unified LUKS2 (must emit PBKDF2 security degradation warning)
          ext4UnifiedLuks2Plan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "ext4";
              encryption = { mode = "luks"; luksVersion = "luks2"; };
              boot       = { layout = "unified"; encryption = "grub-luks2"; };
              unlock     = { policy = "single-prompt"; };
            };
          };

          # 3. Unified bcachefs must be rejected (GRUB2 lacks bcachefs driver)
          badUnifiedBcachefsPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "bcachefs";
              boot       = { layout = "unified"; encryption = "grub-luks2"; };
            };
          };

          # 4. XFS + dm-thin LVM + unencrypted /boot + systemd-cryptenroll (tpm2+pin)
          xfsThinCryptenroll = mkEvalForStorage {
            filesystem = "xfs";
            lvm = {
              enable   = true;
              vgName   = "vg0";
              thinPool = true;
              volumes  = {};
            };
            encryption = {
              mode        = "luks";
              luksVersion = "luks2";
            };
            boot = {
              layout     = "split";
              encryption = "none";
            };
            unlock = {
              policy = "cryptenroll";
              cryptenroll = {
                method   = "tpm2+pin";
                tpm2Pcrs = "0+2+4+7";
              };
            };
          };
          xfsKconfig = kconfig.mkHostHardenedKconfig xfsThinCryptenroll.plan;

          # 5. ZFS with native aes-256-gcm encryption vs ZFS on LUKS2 (and negative check without hostId)
          zfsNative = mkEvalForStorage {
            filesystem = "zfs";
            encryption = {
              mode        = "native";
              luksVersion = "luks2";
            };
            boot = {
              layout     = "split";
              encryption = "none";
            };
            unlock = {
              policy = "single-prompt";
            };
            zfs = {
              poolName = "rpool";
              hostId   = "8425e349";
              ashift   = 12;
            };
          };
          zfsLuksPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "zfs";
              encryption = { mode = "luks"; luksVersion = "luks2"; };
              boot       = { layout = "split"; encryption = "grub-luks1"; };
              unlock     = { policy = "two-prompts"; };
              zfs        = { poolName = "rpool"; hostId = "8425e349"; ashift = 12; };
            };
          };
          badZfsNoHostIdPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "zfs";
              encryption = { mode = "native"; luksVersion = "luks2"; };
              boot       = { layout = "split"; encryption = "none"; };
              zfs        = { poolName = "rpool"; hostId = null; ashift = 12; };
            };
          };
          badLvmBarePctPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "ext4";
              lvm = { enable = true; vgName = "vg0"; thinPool = false; volumes = { home = "100%"; }; };
            };
          };
          badThinExtentsPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "xfs";
              lvm = { enable = true; vgName = "vg0"; thinPool = true; volumes = { home = "64G"; "ai-vms" = "100%FREE"; }; };
            };
          };
          badBootDiskUnifiedPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              targetDisk = "/dev/nvme0n1";
              bootDisk   = "/dev/sda";
              filesystem = "ext4";
              encryption = { mode = "luks"; luksVersion = "luks1"; };
              boot       = { layout = "unified"; encryption = "grub-luks1"; };
              unlock     = { policy = "single-prompt"; };
            };
          };
          badDetachedSingleDiskPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              targetDisk     = "/dev/nvme0n1";
              bootDisk       = null;
              detachedHeader = true;
            };
          };
          ext4Kconfig = kconfig.mkHostHardenedKconfig ext4LvmUnified1.plan;
          zfsKconfig  = kconfig.mkHostHardenedKconfig zfsNative.plan;
          flakeStyleSplatVars = kikkoVars // userConfig.storage // {
            storage = userConfig.storage // {
              filesystem = "xfs";
              encryption = { mode = "none"; luksVersion = "luks2"; };
              boot       = { layout = "split"; encryption = "none"; };
              unlock     = { policy = "none"; };
            };
          };
          flakeSplatResolved = vmLib.storage.resolveStoragePlan flakeStyleSplatVars;

          # 6. Unencrypted XFS (0 prompts) & native-on-ext4 guard vs allowUnencryptedNative
          unencryptedXfs = mkEvalForStorage {
            filesystem = "xfs";
            encryption = { mode = "none"; luksVersion = "luks2"; };
            boot       = { layout = "split"; encryption = "none"; };
            unlock     = { policy = "none"; };
          };
          badNativeExt4Plan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "ext4";
              encryption = { mode = "native"; luksVersion = "luks2"; allowUnencryptedNative = false; };
              boot       = { layout = "split"; encryption = "none"; };
            };
          };
          noopNativeExt4Plan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "ext4";
              encryption = { mode = "native"; luksVersion = "luks2"; allowUnencryptedNative = true; };
              boot       = { layout = "split"; encryption = "none"; };
              unlock     = { policy = "none"; };
            };
          };

          # 7. Detached root LUKS2 header stored on a distinct `bootDisk` (`/dev/sda`)
          detachedDualDisk = mkEvalForStorage {
            targetDisk     = "/dev/disk/by-id/nvme-Kikko_Root_Test";
            bootDisk       = "/dev/sda";
            detachedHeader = true;
            filesystem     = "bcachefs";
            encryption     = { mode = "luks"; luksVersion = "luks2"; };
            boot           = { layout = "split"; encryption = "grub-luks1"; };
            unlock         = { policy = "two-prompts"; };
          };

          # 8. Limine KISS bootloader (`2G` `flush` FAT32 `/boot` ESP, zero `grubPasswordHash`,
          #    BLAKE2b `enrollConfig`, `detachedHeader` VFAT Stage-1 mount, `sbctl` Secure Boot,
          #    `enableEditor` unauthenticated warning, and negative conflict gates)
          mkEvalForLimine = extraVars: stSpec:
            let
              vars = kikkoVars // extraVars // {
                appVms  = { firefox = guests.app-firefox; };
                storage = lib.recursiveUpdate userConfig.storage stSpec;
              };
              plan = vmLib.storage.resolveStoragePlan vars;
              dCfg = import ../disko-config.nix {
                inherit lib;
                pkgs      = mockPkgs;
                kikkoVars = vars;
              };
              kCfg = import ../modules/kernel {
                config    = evalConfig;
                pkgs      = mockPkgs;
                inherit lib;
                kikkoVars = vars;
              };
              hCfg = import ../modules/host {
                config    = evalConfig;
                pkgs      = mockPkgs;
                inherit lib;
                kikkoVars = vars;
              };
            in {
              inherit plan dCfg kCfg hCfg;
            };

          limineUefi = mkEvalForLimine { grubPasswordHash = ""; } {
            filesystem = "bcachefs";
            encryption = { mode = "luks"; luksVersion = "luks2"; };
            boot = {
              loader         = "limine";
              layout         = "split";
              encryption     = "none";
              maxGenerations = 10;
            };
            unlock = { policy = "single-prompt"; };
          };
          limineBcachefsKconfig = kconfig.mkHostHardenedKconfig limineUefi.plan;

          limineDetachedSecBoot = mkEvalForLimine { grubPasswordHash = ""; } {
            targetDisk     = "/dev/disk/by-id/nvme-Kikko_Root_Test";
            bootDisk       = "/dev/sda";
            detachedHeader = true;
            filesystem     = "bcachefs";
            encryption     = { mode = "luks"; luksVersion = "luks2"; };
            boot = {
              loader     = "limine";
              layout     = "split";
              encryption = "none";
              limine = {
                secureBoot = true;
              };
            };
            unlock = {
              policy      = "cryptenroll";
              cryptenroll = { method = "fido2"; tpm2Pcrs = "0+7"; };
            };
          };

          limineEditorPlan = vmLib.storage.compileStoragePlan {
            storage = lib.recursiveUpdate userConfig.storage {
              boot = {
                loader     = "limine";
                encryption = "none";
                limine     = { enableEditor = true; };
              };
              unlock = { policy = "single-prompt"; };
            };
          };
          limineBiosEval = mkEvalForLimine { grubPasswordHash = ""; } {
            boot = {
              loader     = "limine";
              encryption = "none";
              limine     = { biosSupport = true; };
            };
            unlock = { policy = "single-prompt"; };
          };
          limineBiosPlan = limineBiosEval.plan;
          limineLuksPlusNativePlan = vmLib.storage.compileStoragePlan {
            storage = lib.recursiveUpdate userConfig.storage {
              filesystem = "bcachefs";
              encryption = { mode = "luks+native"; luksVersion = "luks2"; };
              boot       = { loader = "limine"; encryption = "none"; };
              unlock     = { policy = "two-prompts"; };
            };
          };
          limineLuksPlusNativeInferredPlan = vmLib.storage.compileStoragePlan {
            storage = {
              filesystem = "bcachefs";
              encryption = { mode = "luks+native"; luksVersion = "luks2"; };
              boot       = { loader = "limine"; };
            };
          };
          limineMinimalPlan = vmLib.storage.compileStoragePlan {
            storage = {
              boot = { loader = "limine"; };
            };
          };
          badLimineGrubLuksPlan = vmLib.storage.compileStoragePlan {
            storage = lib.recursiveUpdate userConfig.storage {
              boot = { loader = "limine"; encryption = "grub-luks1"; };
            };
          };
          badLimineUnifiedPlan = vmLib.storage.compileStoragePlan {
            storage = lib.recursiveUpdate userConfig.storage {
              filesystem = "ext4";
              boot       = { loader = "limine"; layout = "unified"; encryption = "none"; };
              unlock     = { policy = "single-prompt"; };
            };
          };
          badLimineEditorSecBootPlan = vmLib.storage.compileStoragePlan {
            storage = lib.recursiveUpdate userConfig.storage {
              boot = {
                loader     = "limine";
                encryption = "none";
                limine     = { enableEditor = true; secureBoot = true; };
              };
              unlock = { policy = "single-prompt"; };
            };
          };
          badLimineBiosSecBootPlan = vmLib.storage.compileStoragePlan {
            storage = lib.recursiveUpdate userConfig.storage {
              boot = {
                loader     = "limine";
                encryption = "none";
                limine     = { biosSupport = true; secureBoot = true; };
              };
              unlock = { policy = "single-prompt"; };
            };
          };
        in {
          defaultBcachefsPlanAndSystemdInitrd =
            defaultStoragePlan.errors == []
            && defaultStoragePlan.warnings == []
            && defaultStoragePlan.promptCount == 2
            && defaultStoragePlan.filesystem == "btrfs"
            && defaultStoragePlan.capabilities.checkpointBackend == "btrfs-subvol"
            && defaultStoragePlan.capabilities.quotaBackend == "btrfs-squota"
            && defaultStoragePlan.capabilities.usesSelfBindMounts == false
            && kernelMod.boot.initrd.systemd.enable == true
            && kernelMod.boot.loader.grub.enableCryptodisk == true
            && (kernelMod.boot.initrd.secrets ? "/etc/secrets/initrd/luks.key")
            && hasSubstr "\"storage\":" hostMod.environment.etc."kikko/ctl.json".text
            && vmLib.storage.tuiSchema.schemaVersion == 1;

          ext4LvmUnifiedLuks1AndLuks2Warnings =
            ext4LvmUnified1.plan.errors == []
            && ext4LvmUnified1.plan.luksRootSectorSize == 512
            && ext4LvmUnified1.plan.luksRoot.pbkdf == "pbkdf2"
            && ext4LvmUnified1.plan.luksRoot.payloadOffset == 4096
            && ext4LvmUnified1.plan.promptCount == 1
            && ext4LvmUnified1.plan.capabilities.usesSelfBindMounts == false
            && ext4LvmUnified1.plan.capabilities.checkpointBackend == "copy-fallback"
            && (ext4LvmUnified1.hCfg.services.lvm.enable.content or ext4LvmUnified1.hCfg.services.lvm.enable) == true
            && !(ext4LvmUnified1.hCfg.fileSystems ? "/var")
            && (ext4LvmUnified1.dCfg.disko.devices ? lvm_vg)
            && (ext4LvmUnified1.dCfg.disko.devices.lvm_vg.vg0.lvs ? nix)
            && (ext4LvmUnified1.dCfg.disko.devices.lvm_vg.vg0.lvs ? "ai-vms")
            && ext4LvmUnified1.dCfg.disko.devices.lvm_vg.vg0.lvs.root.size == "32G"
            && builtins.elem "encrypt" ext4LvmUnified1.dCfg.disko.devices.lvm_vg.vg0.lvs.root.content.extraArgs
            && builtins.elem "encrypt,project,quota" ext4LvmUnified1.dCfg.disko.devices.lvm_vg.vg0.lvs.home.content.extraArgs
            && hasSubstr "setquota -P" ext4LvmUnified1.hCfg.systemd.services.kikko-storage-init.script
            && (ext4Kconfig ? QFMT_V2)
            && (ext4Kconfig ? FS_ENCRYPTION)
            && lib.any (hasSubstr "pbkdf2") ext4UnifiedLuks2Plan.warnings
            && badUnifiedBcachefsPlan.errors != []
            && badLvmBarePctPlan.errors != []
            && badThinExtentsPlan.errors != []
            && flakeSplatResolved.filesystem == "xfs"
            && flakeSplatResolved.encryption.mode == "none";

          xfsThinLvmAndSystemdCryptenrollTpm2 =
            xfsThinCryptenroll.plan.errors == []
            && lib.any (hasSubstr "PCR 4") xfsThinCryptenroll.plan.warnings
            && xfsThinCryptenroll.plan.capabilities.checkpointBackend == "ficlone-reflink"
            && xfsThinCryptenroll.plan.capabilities.workspaceQuotaMount == "/home"
            && (xfsThinCryptenroll.dCfg.disko.devices.lvm_vg.vg0.lvs ? kikko_thinpool)
            && xfsThinCryptenroll.kCfg.boot.loader.grub.enableCryptodisk == false
            && xfsThinCryptenroll.kCfg.boot.initrd.systemd.tpm2.enable == true
            && builtins.elem "tpm2-device=auto" xfsThinCryptenroll.kCfg.boot.initrd.luks.devices."crypted-root".crypttabExtraOpts
            && builtins.elem "tpm2-pin=yes" xfsThinCryptenroll.kCfg.boot.initrd.luks.devices."crypted-root".crypttabExtraOpts
            && !(xfsThinCryptenroll.kCfg.boot.initrd.secrets ? "/etc/secrets/initrd/luks.key")
            && hasSubstr "'/home'" xfsThinCryptenroll.hCfg.systemd.services.kikko-storage-init.script
            && hasSubstr "'/home'" xfsThinCryptenroll.mCfg.systemd.services.kikko-app-vm-storage.content.script
            && (xfsKconfig ? XFS_FS)
            && (xfsKconfig ? DM_THIN_PROVISIONING)
            && (xfsKconfig ? TCG_TPM)
            && !(xfsKconfig ? BCACHEFS_FS);

          zfsNativeEncryptionAndUnencryptedModes =
            zfsNative.plan.errors == []
            && badZfsNoHostIdPlan.errors != []
            && zfsNative.plan.capabilities.checkpointBackend == "copy-fallback"
            && zfsLuksPlan.capabilities.checkpointBackend == "ficlone-reflink"
            && zfsNative.plan.capabilities.supportsRootSnapshots == true
            && (zfsKconfig ? ZLIB_INFLATE)
            && (zfsNative.dCfg.disko.devices ? zpool)
            && zfsNative.dCfg.disko.devices.zpool.rpool.rootFsOptions.encryption == "aes-256-gcm"
            && zfsNative.kCfg.networking.hostId == "8425e349"
            && hasSubstr "projectquota@" zfsNative.hCfg.systemd.services.kikko-storage-init.script
            && unencryptedXfs.plan.errors == []
            && unencryptedXfs.plan.promptCount == 0
            && unencryptedXfs.kCfg.boot.initrd.luks.devices == {}
            && badNativeExt4Plan.errors != []
            && noopNativeExt4Plan.errors == []
            && noopNativeExt4Plan.warnings != [];

          detachedRootLuksHeaderOnDistinctBootDisk =
            detachedDualDisk.plan.errors == []
            && badBootDiskUnifiedPlan.errors != []
            && badDetachedSingleDiskPlan.errors != []
            && detachedDualDisk.plan.minBootDiskMiB >= 2598
            && detachedDualDisk.plan.expectedGptPartitions == []
            && detachedDualDisk.plan.luksBootPartIndex == 3
            && detachedDualDisk.plan.luksRoot.payloadOffset == 0
            && (detachedDualDisk.dCfg.disko.devices.disk ? boot)
            && (detachedDualDisk.dCfg.disko.devices.disk.boot.device.content or detachedDualDisk.dCfg.disko.devices.disk.boot.device) == "/dev/sda"
            && (detachedDualDisk.kCfg.boot.loader.grub.devices.content or detachedDualDisk.kCfg.boot.loader.grub.devices) == [ "/dev/sda" ]
            && detachedDualDisk.dCfg.disko.devices.disk.main.content.type == "luks"
            && builtins.elem "--header" detachedDualDisk.dCfg.disko.devices.disk.main.content.extraFormatArgs
            && builtins.elem "/run/kikko-boot-hdr/kikko-root-luks.hdr" detachedDualDisk.dCfg.disko.devices.disk.main.content.extraFormatArgs
            && builtins.elem "--header" detachedDualDisk.dCfg.disko.devices.disk.main.content.extraOpenArgs
            && detachedDualDisk.dCfg.disko.devices.disk.main.content.settings.header == "/run/kikko-boot-hdr/kikko-root-luks.hdr"
            && (detachedDualDisk.kCfg.boot.initrd.luks.devices."crypted-root".header.content or detachedDualDisk.kCfg.boot.initrd.luks.devices."crypted-root".header) == "/kikko-root-luks.hdr:/dev/mapper/crypted-boot"
            && (detachedDualDisk.kCfg.boot.initrd.systemd.mounts or []) == []
            && (detachedDualDisk.kCfg.boot.initrd.systemd.services ? "systemd-cryptsetup@crypted\\x2droot")
            && detachedDualDisk.kCfg.boot.initrd.systemd.services."systemd-cryptsetup@crypted\\x2droot".overrideStrategy == "asDropin"
            && builtins.elem "systemd-cryptsetup@crypted\\x2dboot.service" detachedDualDisk.kCfg.boot.initrd.systemd.services."systemd-cryptsetup@crypted\\x2droot".after
            && builtins.elem "uas" detachedDualDisk.kCfg.boot.initrd.availableKernelModules;

          limineBootloaderAndFat32ResilienceMitigations =
            limineUefi.plan.errors == []
            && limineUefi.plan.warnings == []
            && limineMinimalPlan.errors == []
            && limineMinimalPlan.boot.encryption == "none"
            && limineMinimalPlan.unlock.policy == "single-prompt"
            && lib.all (a: a.assertion) limineUefi.kCfg.assertions
            && limineUefi.kCfg.boot.loader.grub.enable == false
            && limineUefi.kCfg.boot.loader.limine.enable == true
            && (limineUefi.kCfg.boot.loader.limine.enrollConfig.content or limineUefi.kCfg.boot.loader.limine.enrollConfig) == true
            && limineUefi.kCfg.boot.loader.limine.enableEditor == false
            && (limineUefi.kCfg.boot.loader.limine.panicOnChecksumMismatch.content or limineUefi.kCfg.boot.loader.limine.panicOnChecksumMismatch) == true
            && limineUefi.kCfg.boot.loader.limine.maxGenerations == 10
            && limineUefi.kCfg.boot.loader.efi.efiSysMountPoint == "/boot"
            && limineUefi.kCfg.boot.initrd.compressor == "zstd"
            && limineUefi.kCfg.boot.initrd.systemd.emergencyAccess == false
            && limineUefi.dCfg.disko.devices.disk.main.content.partitions.esp.size == "2G"
            && limineUefi.dCfg.disko.devices.disk.main.content.partitions.esp.content.mountpoint == "/boot"
            && builtins.elem "flush" limineUefi.dCfg.disko.devices.disk.main.content.partitions.esp.content.mountOptions
            && !(limineUefi.dCfg.disko.devices.disk.main.content.partitions ? boot)
            && !(limineUefi.dCfg.disko.devices.disk.main.content.partitions ? luks_boot)
            && limineUefi.dCfg.disko.devices.disk.main.content.partitions.luks_root.priority == 3
            && limineUefi.plan.expectedGptPartitions == [ 1 2 3 ]
            && limineUefi.plan.luksRootPartIndex == 3
            && (limineUefi.hCfg.system.activationScripts ? kikkoSyncAndMirrorBootMeta)
            && !(limineBcachefsKconfig ? EXT4_FS)
            && (limineBcachefsKconfig ? NLS_CODEPAGE_437)
            && limineDetachedSecBoot.plan.errors == []
            && lib.any (hasSubstr "sbctl") limineDetachedSecBoot.plan.warnings
            && limineDetachedSecBoot.kCfg.boot.loader.limine.secureBoot.enable == true
            && limineDetachedSecBoot.kCfg.boot.loader.limine.secureBoot.autoGenerateKeys == true
            && !(limineUefi.kCfg.boot.loader.limine ? extraInstallCommands)
            && hasSubstr "kikko-sync-boot-meta" kernelMod.boot.loader.grub.extraInstallCommands
            && builtins.elem mockPkgs.limine limineDetachedSecBoot.hCfg.environment.systemPackages
            && builtins.elem mockPkgs.sbctl limineDetachedSecBoot.hCfg.environment.systemPackages
            && !(limineDetachedSecBoot.dCfg.disko.devices.disk.boot.content.partitions ? boot)
            && (limineDetachedSecBoot.kCfg.boot.initrd.luks.devices."crypted-root".header.content or limineDetachedSecBoot.kCfg.boot.initrd.luks.devices."crypted-root".header) == "/kikko-root-luks.hdr:/dev/disk/by-partlabel/disk-boot-esp"
            && (limineDetachedSecBoot.kCfg.boot.initrd.systemd.mounts or []) == []
            && builtins.elem "vfat" limineDetachedSecBoot.kCfg.boot.initrd.supportedFilesystems
            && limineEditorPlan.errors == []
            && limineEditorPlan.boot.limine.enrollConfig == false
            && lib.any (hasSubstr "zero user/superuser password-hash") limineEditorPlan.warnings
            && limineBiosPlan.errors == []
            && limineBiosPlan.boot.limine.enrollConfig == false
            && limineBiosEval.kCfg.boot.loader.limine.partitionIndex == 1
            && limineUefi.kCfg.boot.loader.limine.partitionIndex == null
            && limineLuksPlusNativePlan.errors == []
            && limineLuksPlusNativePlan.promptCount == 2
            && limineLuksPlusNativeInferredPlan.errors == []
            && limineLuksPlusNativeInferredPlan.unlock.policy == "two-prompts"
            && badLimineGrubLuksPlan.errors != []
            && badLimineUnifiedPlan.errors != []
            && badLimineEditorSecBootPlan.errors != []
            && badLimineBiosSecBootPlan.errors != []
            && builtins.elem "limine" vmLib.storage.tuiSchema.bootLoaders;
        };
      expected = {
        defaultBcachefsPlanAndSystemdInitrd           = true;
        ext4LvmUnifiedLuks1AndLuks2Warnings           = true;
        xfsThinLvmAndSystemdCryptenrollTpm2           = true;
        zfsNativeEncryptionAndUnencryptedModes        = true;
        detachedRootLuksHeaderOnDistinctBootDisk      = true;
        limineBootloaderAndFat32ResilienceMitigations = true;
      };
    };

    auditFixesAndVoidvaultWireguardPort = {
      expr =
        let
          hasSubstr     = needle: hay: builtins.length (lib.splitString needle hay) > 1;
          hasRegex      = pat: hay: builtins.match ".*${pat}.*" hay != null;
          hasRulePrefix = prefix: rules: lib.any (r: lib.hasPrefix prefix r) rules;

          docsCtx        = kikkoHost.mkDocsGomplateContext { isHost = true; };
          flakeSrc       = builtins.readFile ../resources/bin/kikko-install.sh;
          doctorSrc      = builtins.readFile ../rust/bins/kikko-sys-cli/src/doctor.rs;
          menuSrc        = builtins.readFile ../resources/bin/kikko-menu.janet;
          recoveryTmpl   = builtins.readFile ../resources/docs/RECOVERY.md.tmpl;
          wgTableTmpl    = builtins.readFile ../resources/etc/nftables/wireguard/table/wireguard.nft.tmpl;
          startAppVmSrc  = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          vsockCliSrc    = builtins.readFile ../rust/bins/kikko-vm-cli/src/vsock.rs;
          airlockSrc     = builtins.readFile ../rust/bins/kikko-sys-cli/src/airlock.rs;
          wgCliBuild     = cliMod.kikko.cli.kikkoWgCli.buildCommand;
          cliPkgNames    = map (p: p.pname or p.name) cliMod.environment.systemPackages;

          ext4ThinPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "ext4";
              lvm        = { enable = true; vgName = "vg0"; thinPool = true; volumes = {}; };
            };
          };
          zfsNativePlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              filesystem = "zfs";
              encryption = { mode = "native"; luksVersion = "luks2"; };
              boot       = { layout = "split"; encryption = "none"; };
              unlock     = { policy = "single-prompt"; };
              zfs        = { poolName = "rpool"; hostId = "8425e349"; ashift = 12; };
            };
          };
        in {
          clipGuiAllVmIdsAndDiskOverrideWired =
            hasSubstr "kikko-vm-cli" cliMod.kikko.cli.kikkoClipCli.buildCommand
            && hasSubstr "rt.vm_ids" vsockCliSrc
            && hasSubstr "rt.app_keys" vsockCliSrc
            && hasRegex "BOOTSTRAP_JSON=\"[$]FLAKE_DIR/kikko-bootstrap[.]json\"" flakeSrc
            && hasRegex "elif \\[ \"[$]TARGET_DISK\" != \"[$]CFG_TARGET_DISK\" ]; then" flakeSrc;

          recoveryDocsAndQuotaCapabilitiesWired =
            (docsCtx ? hasLuks)
            && (docsCtx ? hasNativeEncryption)
            && (docsCtx ? zfsPoolName)
            && (docsCtx ? lvmVgName)
            && hasRegex "zpool import -N" recoveryTmpl
            && hasRegex "zfs mount -a" recoveryTmpl
            && hasRegex "vgchange -ay" recoveryTmpl
            && hasRegex "zfs load-key -a" recoveryTmpl
            && zfsNativePlan.capabilities.quotaBackend == "zfs-projectquota"
            && ext4ThinPlan.errors == []
            && lib.any (hasSubstr "FICLONE") ext4ThinPlan.warnings
            && hasRegex "\"enableWorkspaceQuota\":" hostMod.environment.etc."kikko/ctl.json".text
            && hasRegex "quota_backend" doctorSrc;

          voidvaultWireguardPortWired =
            (hostMod.environment.etc ? "nftables.conf")
            && (hostMod.environment.etc ? "nftables/wireguard")
            && (hostMod.environment.etc ? "dnscrypt-proxy/kikko-base.toml")
            && builtins.elem "d /etc/wireguard 0700 root root -" hostMod.systemd.tmpfiles.rules
            && builtins.elem "wireguard-tools" commonPkgNames
            && builtins.elem "kikko-wg-cli" cliPkgNames
            && hasSubstr "kikko-sys-cli" wgCliBuild
            && hasSubstr "kikko-wg-server-up" wgCliBuild
            && hasSubstr "kikko-wg-server-down" wgCliBuild
            && hasSubstr "airlock_reload(cfg)" airlockSrc
            && hasSubstr "/etc/dnscrypt-proxy/kikko-base.toml" airlockSrc
            && hasSubstr "dnscrypt-proxy.service.d/kikko-wireguard.conf" airlockSrc
            && !(hasSubstr "proxy_arp" airlockSrc)
            && hasRegex "iifname [$]WIREGUARD_INTERFACE oifname [$]INET_INTERFACE counter masquerade random,persistent" wgTableTmpl
            && !(hasSubstr "log level info" wgTableTmpl)
            && hasRegex "disableIpv6" wgTableTmpl
            && kconfig.hostHardenedKconfig.WIREGUARD == lib.kernel.module
            && kconfig.hostHardenedKconfig.NF_NAT == lib.kernel.yes
            && kconfig.hostHardenedKconfig.NFT_NAT == lib.kernel.yes
            && kconfig.hostHardenedKconfig.NFT_MASQ == lib.kernel.yes
            && (kconfig.mkHostHardenedKconfig { disableIpv6 = false; }).IPV6 == lib.kernel.yes
            && kconfig.guestVirtioHardenedKconfig.WIREGUARD == lib.kernel.module
            && builtins.pathExists ../docs/wireguard.md;

          crosvmReadonlySharesMcastAndMenuLabelsWired =
            hasSubstr "\"--readonly\".into()" startAppVmSrc
            && hasSubstr "format!(\"--tag={}\", tag)" startAppVmSrc
            && hasSubstr "Some(sh.tag.as_str())" startAppVmSrc
            && hasSubstr "format!(\"fs,socket={}\", ssock.display())" startAppVmSrc
            && !(hasSubstr "CROSVM_HELP" startAppVmSrc)
            && hasSubstr "224.0.0.167" startAppVmSrc
            && !(hasRegex "[(]bcachefs[)]" menuSrc)
            && !(hasRegex "bcachefs Snapshot" menuSrc);
        };
      expected = {
        clipGuiAllVmIdsAndDiskOverrideWired         = true;
        recoveryDocsAndQuotaCapabilitiesWired       = true;
        voidvaultWireguardPortWired                 = true;
        crosvmReadonlySharesMcastAndMenuLabelsWired = true;
      };
    };

    voidTinkererGremlinHardening = {
      expr =
        let
          hasRegex = pat: hay: builtins.match ".*${pat}.*" hay != null;

          sandboxSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { sandbox = guests.sandbox; };
            baseVmDict = vmLib.defaultVmDict;
          });
          sandboxCfg = (kikkoGuest.mkGuestVmProfile sandboxSpec).guestConfig;

          noClipAppNorm = vmLib.normalizeAppVms {
            appVmsInput = {
              firefox = guests.app-firefox { broker.clipboard = false; };
            };
            baseVmDict = userConfig.defaultVm;
            inherit (userConfig) rootfs;
          };
          noClipAppSpec = builtins.head noClipAppNorm;
          noClipAppCfg  = (kikkoGuest.mkGuestVmProfile noClipAppSpec).guestConfig;

          nftTemplateSrc  = builtins.readFile ../resources/etc/nftables.conf.tmpl;

          badStorageKeyPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // {
              boot = userConfig.storage.boot // { typoKey = true; };
            };
          };

          xfsUnifiedSpec = lib.recursiveUpdate userConfig.storage {
            filesystem = "xfs";
            encryption = { mode = "luks"; luksVersion = "luks1"; };
            boot       = { loader = "grub"; layout = "unified"; encryption = "grub-luks1"; };
            unlock     = { policy = "single-prompt"; };
          };
          xfsUnifiedPlan = vmLib.storage.compileStoragePlan { storage = xfsUnifiedSpec; };
          xfsUnifiedDisko = import ../modules/storage/disko.nix {
            inherit lib;
            pkgs = mockPkgs;
            kikkoVars = kikkoVars // {
              storage     = xfsUnifiedSpec;
              storagePlan = xfsUnifiedPlan;
            };
          };
          xfsUnifiedArgs = xfsUnifiedDisko.disko.devices.disk.main.content.partitions.luks_root.content.content.extraArgs;

          defaultLvs   = vmLib.storage.mkDefaultLvmVolumeList {};
          thinLvs      = vmLib.storage.mkDefaultLvmVolumeList { thinPool = true; };
          varLv        = lib.findFirst (lv: lv.name == "var") null defaultLvs;
          homeLv       = lib.findFirst (lv: lv.name == "home") null defaultLvs;
          bcachefsPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // { filesystem = "bcachefs"; };
          };
          protMounts   = vmLib.storage.mkHostProtectiveFileSystems bcachefsPlan;
          btTbEnabledK = kconfig.mkHostHardenedKconfig { disableBluetooth = false; disableThunderbolt = false; };
        in
        {
          guestMountOverrideAndAppVmIsolation =
            sandboxCfg.virtualisation.fileSystems.content == {}
            && (sandboxCfg.fileSystems ? "/")
            && builtins.elem "wheel" sandboxCfg.users.users.${kikkoVars.devUser}.extraGroups
            && !(builtins.elem "wheel" noClipAppCfg.users.users.${kikkoVars.devUser}.extraGroups)
            && sandboxCfg.systemd.services."serial-getty@hvc1".unitConfig.ConditionPathExists == "/dev/hvc1"
            && (sandboxCfg.systemd.services ? kikko-guest-hostname)
            && noClipAppCfg.systemd.services.kikko-guest-clip.condition == true
            && hasRegex "root_owner=0:0,root_perms=0755" (builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs)
            && hasRegex "debugfs_bin\\.clone\\(\\), \"-w\"" (builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs);

          hostHardeningRtcDnsWpaAndNoLogFlood =
            hostMod.services.chrony.enable == true
            && hostMod.services.chrony.initstepslew.enabled == false
            && builtins.elem "-4" hostMod.services.chrony.extraFlags
            && (hostMod.services.dnscrypt-proxy.settings ? bootstrap_resolvers)
            && !(hostMod.services.dnscrypt-proxy.settings ? fallback_resolvers)
            && builtins.elem "wpa_supplicant" hostMod.users.users.${kikkoVars.adminUser}.extraGroups
            && hostMod.networking.wireless.allowAuxiliaryImperativeNetworks == true
            && builtins.elem "z /etc/wpa_supplicant 0750 wpa_supplicant wpa_supplicant -" hostMod.systemd.tmpfiles.rules
            && builtins.elem "d /var/lib/ai-vms 0711 root kvm -" hostMod.systemd.tmpfiles.rules
            && !(builtins.elem "quickshell" hostSystemPkgNames)
            && !(hasRegex "ct state established, related counter log" nftTemplateSrc)
            && hasRegex "limit rate 10/minute burst 5 packets" nftTemplateSrc
            && !(builtins.pathExists ../resources/etc/profile.d/shell-timeout.sh.tmpl)
            && !(hostMod.environment.etc ? "profile.d/shell-timeout.sh")
            && !(builtins.pathExists ../resources/etc/ssh/sshd_config.tmpl)
            && !(builtins.pathExists ../resources/etc/ssh/sshd_config_sftp.tmpl)
            && !(builtins.pathExists ../resources/etc/securetty.tmpl)
            && !(builtins.pathExists ../resources/etc/security/access.conf.tmpl)
            && !(builtins.pathExists ../resources/etc/security/faillock.conf.tmpl)
            && hasRegex "blacklist mei" kernelMod.boot.extraModprobeConfig
            && !(builtins.pathExists ../resources/etc/modprobe.d/modprobe.conf.tmpl)
            && kconfig.hostHardenedKconfig.INTEL_MEI == (lib.mkForce lib.kernel.no);

          storageUnknownKeysXfsGrubAndKernelKconfig =
            badStorageKeyPlan.errors != []
            && builtins.elem "-i" xfsUnifiedArgs
            && builtins.elem "nrext64=0" xfsUnifiedArgs
            && builtins.length defaultLvs == 5
            && builtins.length thinLvs == 5
            && varLv.size == "8G"
            && homeLv.size == "85%FREE"
            && builtins.elem "nofail" protMounts."/var".options
            && !(builtins.elem "x-systemd.mkdir" protMounts."/var".options)
            && !(protMounts ? "/mnt")
            && (vmLib.storage.mkHostProtectiveFileSystems defaultStoragePlan) == {}
            && btTbEnabledK.BT == lib.kernel.module
            && btTbEnabledK.BT_HCIBTUSB == lib.kernel.module
            && btTbEnabledK.USB4 == lib.kernel.module
            && kconfig.guestVirtioHardenedKconfig.CAN == (lib.mkForce lib.kernel.no)
            && kconfig.guestVirtioCanHardenedKconfig.CAN == lib.kernel.module
            && kconfig.guestVirtioCanHardenedKconfig.CAN_VCAN == lib.kernel.module;
        };
      expected = {
        guestMountOverrideAndAppVmIsolation       = true;
        hostHardeningRtcDnsWpaAndNoLogFlood       = true;
        storageUnknownKeysXfsGrubAndKernelKconfig = true;
      };
    };

    tinkererCraftsmanshipMaturityGate = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          installShSrc   = builtins.readFile ../resources/bin/kikko-install.sh;
          vmToolsSrc     = builtins.readFile ../rust/bins/kikko-vm-cli/src/tools.rs;
          vmLaunchSrc    = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          loJsonText     = multiMicrovmMod.environment.etc."kikko/app-vms/app-libreoffice.json".text;
          aiVmSvcCfg     = hostMod.systemd.services."ai-vm@".serviceConfig;
          waybarJsonSrc  = builtins.readFile ../resources/dotfiles/waybar/config.jsonc;

          sandboxSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { sandbox = guests.sandbox; };
            baseVmDict = vmLib.defaultVmDict;
          });
          sandboxCfg = (kikkoGuest.mkGuestVmProfile sandboxSpec).guestConfig;

          roboticsSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { rob = guests.robotics; };
            baseVmDict = vmLib.defaultVmDict;
          });
          roboticsCfg = (kikkoGuest.mkGuestVmProfile roboticsSpec).guestConfig;

          guiRunDrv = builtins.head (
            builtins.filter (p: (p.pname or p.name) == "gui-run") sandboxCfg.environment.systemPackages
          );
          guiRunSrc = guiRunDrv.text;
        in
        {
          declarativeRootfsCompilerAndHostEnvfsSplit =
            (testRootfsBundle.etcEntries ? "custom.conf")
            && builtins.elem "d /var/cache/kikko-test 0750 dev users -" testRootfsBundle.tmpfilesRules
            && builtins.elem "L+ /usr/local/bin/vi - root root - /run/current-system/sw/bin/nvim" testRootfsBundle.tmpfilesRules
            && testRootfsBundle.syncScript == ""
            && !(hostMod.system.activationScripts ? kikkoHostFhsBin)
            && sandboxCfg.services.envfs.enable == true
            && !(builtins.elem "pwru" commonPkgNames);

          staticCliFlagsVirtioRoStoreAndPasstNoUdpLeak =
            !(hasSubstr "waypipe --help" vmToolsSrc)
            && !(hasSubstr "waypipe --help" guiRunSrc)
            && !(hasSubstr "CROSVM_HELP" vmLaunchSrc)
            && !(hasSubstr "\"--vsock\"" vmToolsSrc)
            && hasSubstr "\"--unix\".into()" vmToolsSrc
            && hasSubstr "\"--secctx\".into()" vmToolsSrc
            && !(hasSubstr "VM_GUEST_CID:VM_VSOCK_PORT" vmToolsSrc)
            && hasSubstr "-s \"2:${"$"}{PORT}\"" guiRunSrc
            && !(hasSubstr "--secctx" guiRunSrc)
            && (builtins.length (vmLib.normalizeFleet {
              vmsInput = {
                fnbuild = guests.sandbox {
                  provision = [
                    (vmLib.installBin "scripts/x.sh" {
                      text  = "echo hi\n";
                      build = _pkgs: "cp \"$src\" \"$out\"";
                    })
                  ];
                };
              };
            })) == 1
            && hasSubstr "\"-u\",\"none\"" loJsonText
            && hasSubstr "serial=kikko-ro-store" vmLaunchSrc
            && hasSubstr "id=kikko-ro-store" vmLaunchSrc
            && sandboxCfg.fileSystems."/nix/.ro-store".device == "/dev/disk/by-id/virtio-kikko-ro-store"
            && !(sandboxCfg.system.activationScripts ? kikkoDynamicHostname);

          signalDrivenWaybarAndBackupBaselineAndSelectiveCan =
            hasSubstr "pkill -x -RTMIN+8 waybar" aiVmSvcCfg.ExecStartPost
            && hasSubstr "pkill -x -RTMIN+8 waybar" aiVmSvcCfg.ExecStopPost
            && hasSubstr "\"signal\": 8" waybarJsonSrc
            && hasSubstr "\"signal\": 9" waybarJsonSrc
            && hasSubstr "pkill -x -RTMIN+9 waybar" kikkoCli.kikkoNightlightCli.text
            && hasSubstr "pkill -x -RTMIN+9 waybar" kikkoCli.kikkoCaffeineCli.text
            && hasSubstr "pkill -x -RTMIN+9 waybar" kikkoCli.kikkoCaptureCli.text
            && hasSubstr "pkill -x -RTMIN+9 waybar" kikkoCli.kikkoHyprCli.text
            && hasSubstr "/mnt/var/backups/etc-nixos-install-baseline" installShSrc
            && !(hasSubstr "/var/log/kikko-install/etc-nixos-install-baseline" installShSrc)
            && roboticsSpec.domains.robotics == true
            && (roboticsCfg ? boot)
            && builtins.elem "can-utils" (map (p: p.pname or p.name) roboticsCfg.environment.systemPackages)
            && !(builtins.elem "can-utils" (map (p: p.pname or p.name) sandboxCfg.environment.systemPackages));
        };
      expected = {
        declarativeRootfsCompilerAndHostEnvfsSplit         = true;
        staticCliFlagsVirtioRoStoreAndPasstNoUdpLeak       = true;
        signalDrivenWaybarAndBackupBaselineAndSelectiveCan = true;
      };
    };

    round2MaturityHardening = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          nftTmpl      = builtins.readFile ../resources/etc/nftables.conf.tmpl;
          wgConstTmpl  = builtins.readFile ../resources/etc/nftables/wireguard/constants/wireguard.nft;
          recoveryTmpl = builtins.readFile ../resources/docs/RECOVERY.md.tmpl;
          footIni      = builtins.readFile ../resources/dotfiles/foot/foot.ini;
          fuzzelIni    = builtins.readFile ../resources/dotfiles/fuzzel/fuzzel.ini;
          themeJanet   = builtins.readFile ../resources/bin/kikko-theme.janet;
          editorFnl      = builtins.readFile ../resources/dotfiles/nvim/fnl/plugins/editor.fnl;
          anteFnl        = builtins.readFile ../resources/dotfiles/nvim/fnl/plugins/ante.fnl;
          hyprlockConf   = builtins.readFile ../resources/dotfiles/hypr/hyprlock.conf;
          herdrTmpl      = builtins.readFile ../resources/dotfiles/herdr/config.toml.tmpl;
          helixLangTmpl  = builtins.readFile ../resources/dotfiles/helix/languages.toml.tmpl;
          airlockSrc     = builtins.readFile ../rust/bins/kikko-sys-cli/src/airlock.rs;
          sysCfgSrc      = builtins.readFile ../rust/bins/kikko-sys-cli/src/config.rs;
          wireplumberLua = hostMod.services.pipewire.wireplumber.extraScripts."client/find-kikko-vm-access.lua" or "";

          erofsSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput   = { e = guests.minimal vmLib.mixins.erofsStore; };
            baseVmDict = vmLib.defaultVmDict;
          });
          erofsProf = kikkoGuest.mkGuestVmProfile erofsSpec;

          ffAppSpec = builtins.head multiBackendAppVmsNorm;
          ffAppCfg  = (kikkoGuest.mkGuestVmProfile ffAppSpec).guestConfig;
          ffAppPkgs = map (p: p.pname or p.name) ffAppCfg.environment.systemPackages;

          guestDotfilesCtx = kikkoHost.mkDotfilesGomplateContext {
            isHost         = false;
            pluginPackPath = "/mock-store/nvim-pack";
            vmLanguages    = primaryVm.languages;
            vmLsp          = primaryVm.lsp;
            vmHelix        = primaryVm.helix;
            vmGui          = primaryVm.gui;
            vmCross        = primaryVm.cross;
          };

          sandboxSpec = builtins.head normalizedDefaultFleet;
          sandboxCfg  = (kikkoGuest.mkGuestVmProfile sandboxSpec).guestConfig;

          vmLaunchSrc    = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          vmCfgSrc       = builtins.readFile ../rust/bins/kikko-vm-cli/src/config.rs;
          vmToolsSrc     = builtins.readFile ../rust/bins/kikko-vm-cli/src/tools.rs;
          vsockCliSrc    = builtins.readFile ../rust/bins/kikko-vm-cli/src/vsock.rs;
          guestIpcSrc    = builtins.readFile ../rust/bins/kikko-guest-ipc/src/main.rs;
          aiVmSvc        = hostMod.systemd.services."ai-vm@".serviceConfig;
          appVmSvc       = microvmMod.systemd.services."kikko-app-vm@".content.serviceConfig;
          wobSvc         = hostMod.hjem.users.${kikkoVars.adminUser}.systemd.services.wob.serviceConfig;
          guestHjemCfg   = sandboxCfg.hjem.users.${kikkoVars.devUser}.xdg.config.files;

          # Engine combinator fixes: mkVmGroup passes { name = k; }, forwardPorts concat, appKey collision guard
          grpExpanded = vmLib.normalizeFleet {
            vmsInput = [ (vmLib.mkVmGroup { vms = { alpha = guests.minimal; }; }) ];
            baseVmDict = vmLib.defaultVmDict;
          };
          mergedPorts = vmLib.mergeVmDicts
            { network = { forwardPorts = [ { host = 10001; guest = 80; } ]; }; }
            { network = { forwardPorts = [ { host = 10002; guest = 443; } ]; }; };
          dupAppKeyEval = builtins.tryEval (
            builtins.length (vmLib.normalizeAppVms {
              appVmsInput = {
                foo       = { appCommand = "true"; };
                "app-foo" = { appCommand = "true"; };
              };
              baseVmDict = userConfig.defaultVm;
            })
          );

          # Split-boot LUKS1 sector size = 512
          splitLuks1Plan = vmLib.storage.compileStoragePlan {
            storage = lib.recursiveUpdate userConfig.storage {
              filesystem = "ext4";
              encryption = { mode = "luks"; luksVersion = "luks1"; };
              boot       = { loader = "grub"; layout = "split"; encryption = "grub-luks1"; };
            };
          };
        in
        {
          nftablesFamilyKconfigAndNativeSysctl =
            hasSubstr "define INET_INTERFACE = \"<% .inetInterface %>\"" nftTmpl
            && hasSubstr "define WIREGUARD_INTERFACE = \"wg0\"" wgConstTmpl
            && hasSubstr "table inet filter" nftTmpl
            && hasSubstr "meta nfproto ipv6 counter drop" nftTmpl
            && kconfig.hostHardenedKconfig.IPV6 == lib.kernel.yes
            && kconfig.hostHardenedKconfig.NF_TABLES_INET == lib.kernel.yes
            && kconfig.hostHardenedKconfig.NF_TABLES_IPV4 == lib.kernel.yes
            && kconfig.hostHardenedKconfig.NF_TABLES_IPV6 == lib.kernel.yes
            && kconfig.hostHardenedKconfig.NFT_REJECT_INET == (lib.kernel.option lib.kernel.yes)
            && kconfig.hostHardenedKconfig.NFT_REJECT_IPV4 == (lib.kernel.option lib.kernel.yes)
            && kconfig.hostHardenedKconfig.NF_LOG_IPV4 == (lib.kernel.option lib.kernel.yes)
            && kconfig.guestVirtioHardenedKconfig.IPV6 == lib.kernel.yes
            && kconfig.guestVirtioHardenedKconfig.MODIFY_LDT_SYSCALL == (lib.mkForce lib.kernel.no)
            && (kconfig.mkGuestVirtioHardenedKconfig { enableWineLdt = true; }).MODIFY_LDT_SYSCALL == lib.kernel.yes
            && builtins.elem "ipv6.disable=1" kernelMod.boot.kernelParams
            && builtins.elem "ipv6.disable=1" sandboxCfg.boot.kernelParams
            && (kernelMod.boot.kernel.sysctl ? "kernel.kptr_restrict")
            && kernelMod.boot.kernel.sysctl."kernel.core_pattern".content == null
            && kernelMod.boot.kernel.sysctl."net.ipv6.conf.all.disable_ipv6".content == null
            && kernelMod.boot.kernel.sysctl."net.ipv6.conf.default.disable_ipv6".content == null
            && !(kernelMod.boot.kernel.sysctl ? "net.ipv4.tcp_low_latency")
            && !(builtins.pathExists ../resources/etc/sysctl.d/99-sysctl.conf.tmpl)
            && !(builtins.pathExists ../resources/etc/resolvconf.conf.tmpl)
            && hostMod.networking.resolvconf.useLocalResolver == true
            && hasSubstr "dnscryptBaseToml" sysCfgSrc
            && hasSubstr "rewrite_dnscrypt_toml" airlockSrc
            && hasSubstr "kikko-wg-server-up" cliMod.kikko.cli.kikkoWgCli.buildCommand;

          rootfsDesktopAndGuestCacheIsolation =
            hasSubstr "--exclude='/etc'" (builtins.readFile ../modules/host/rootfs.nix)
            && !(hasSubstr "rsync -dlptD" (builtins.readFile ../modules/host/rootfs.nix))
            && hasSubstr "stdenv.cc.cc.lib" (builtins.readFile ../modules/host/rootfs.nix)
            && hasSubstr "wob -c %h/.local/state/kikko/current/theme/wob.ini" wobSvc.ExecStart
            && (kikkoHost.commonMonochromeCliEnv ? GLOW_STYLE)
            && (guestHjemCfg ? "herdr/agent-detection/ante.toml")
            && !(guestHjemCfg ? "herdr/agents/ante.toml")
            && (guestHjemCfg ? "ante/settings.json")
            && !(guestHjemCfg ? "ante/config.toml")
            && (sandboxCfg.environment.sessionVariables.ANTE_HOME == "$HOME/.config/ante")
            && (hostMod.system.activationScripts ? kikkoGcVmClosureStores)
            && hasSubstr "kikko-gc-vm-closure-stores" hostMod.system.activationScripts.kikkoGcVmClosureStores.text
            && hasSubstr "booted.json" (builtins.readFile ../modules/host/vms.nix)
            && hasSubstr "booted.json" vmCfgSrc
            && hasSubstr "port.monitor" wireplumberLua
            && hasSubstr "airlock-state.json" airlockSrc
            && !(guestDotfilesCtx ? targetDisk)
            && !(guestDotfilesCtx ? storageSummary)
            && !(guestDotfilesCtx ? hostName);

          erofsLeanAppVmsAndMicrovmIsolation =
            hasSubstr "--tar=f" erofsProf.guestStoreImg.buildCommand
            && hasSubstr "\"$out\" -" erofsProf.guestStoreImg.buildCommand
            && hasSubstr "set -euo pipefail" erofsProf.guestStoreImg.buildCommand
            && !(builtins.elem "neovim" ffAppPkgs)
            && !(builtins.elem "helix-steel" ffAppPkgs)
            && !(builtins.elem "ante" ffAppPkgs)
            && !(builtins.elem "gcc" ffAppPkgs)
            && !(builtins.elem "clang" ffAppPkgs)
            && !(builtins.elem "rust-analyzer" ffAppPkgs)
            && ffAppCfg.documentation.dev.enable == false
            && ffAppCfg.environment.sessionVariables.NIXOS_OZONE_WL == "1"
            && !(hasSubstr "-numa node,memdev=mem" vmLaunchSrc)
            && !(hasSubstr "-numa node,memdev=mem0" vmLaunchSrc)
            && hasSubstr "memory-backend=mem" vmLaunchSrc
            && hasSubstr "memory-backend=mem0" vmLaunchSrc
            && hasSubstr "--secctx" vmToolsSrc
            && hasSubstr "--no-clipboard" vmToolsSrc
            && !(hasSubstr "Falling back to full Host PipeWire" vmToolsSrc)
            && hasSubstr "4 * 1024 * 1024" vsockCliSrc
            && hasSubstr "4 * 1024 * 1024" guestIpcSrc
            && aiVmSvc.TemporaryFileSystem == "/run:mode=0755"
            && aiVmSvc.ProtectProc == "invisible"
            && !(aiVmSvc ? ProcSubset)
            && aiVmSvc.TimeoutStopSec == 35
            && (aiVmSvc ? ExecStop)
            && appVmSvc.TemporaryFileSystem == "/run:mode=0755"
            && !(builtins.elem "-/run/systemd/system" appVmSvc.BindPaths)
            && builtins.elem "-/run/opengl-driver" multiMicrovmMod.systemd.services."kikko-app-vm@app-browser-crosvm".serviceConfig.BindReadOnlyPaths
            && appVmSvc.ProtectProc == "invisible"
            && !(appVmSvc ? ProcSubset)
            && appVmSvc.TimeoutStopSec == 35
            && (appVmSvc ? ExecStop);

          engineStorageAndDotfilePolish =
            (builtins.head grpExpanded).id == "alpha"
            && builtins.length mergedPorts.network.forwardPorts == 2
            && !dupAppKeyEval.success
            && splitLuks1Plan.errors == []
            && splitLuks1Plan.luksRootSectorSize == 512
            && !(builtins.elem "fsck" diskoConfig.disko.devices.disk.main.content.partitions.luks_root.content.content.subvolumes."/@".mountOptions)
            && !(hasSubstr "''\${" recoveryTmpl)
            && hasSubstr "[main]\ninclude=" footIni
            && hasSubstr "[main]\ninclude=" fuzzelIni
            && !(hasSubstr "color=080808 ffffff" footIni)
            && hasSubstr "cursor=080808 ffffff" footIni
            && hasSubstr "cursor=%s %s" themeJanet
            && !(hasSubstr "color=%s %s" themeJanet)
            && hasSubstr ":cut_key \"m\"" editorFnl
            && hasSubstr ":default_mappings false" editorFnl
            && hasSubstr "name = \"steel\"" helixLangTmpl
            && hasSubstr "grammar = \"scheme\"" helixLangTmpl
            && builtins.length kikkoGuest.nvimPluginPack.entries == 39
            && lib.all (a: a.assertion) hostMod.assertions
            && !(hasSubstr "ante /term" anteFnl)
            && !(hasSubstr "no_fade_in" hyprlockConf)
            && hasSubstr "onboarding = false" herdrTmpl
            && hasSubstr "[theme]" herdrTmpl;
        };
      expected = {
        nftablesFamilyKconfigAndNativeSysctl = true;
        rootfsDesktopAndGuestCacheIsolation  = true;
        erofsLeanAppVmsAndMicrovmIsolation   = true;
        engineStorageAndDotfilePolish        = true;
      };
    };

    staticPieVmRewriteAndIsolateVmUids = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;

          legacyVars = kikkoVars // {
            isolateVmUids = false;
          };
          legacyHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = legacyVars;
          };
          isoVars = kikkoVars // {
            isolateVmUids = true;
          };
          isoHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = isoVars;
          };
          isoCliMod = import ../modules/cli {
            config    = evalConfig // { kikko = evalConfig.kikko // { host = isoHostMod.kikko.host; }; };
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = isoVars;
          };
          isoMicrovmMod = import ../modules/microvm {
            config    = evalConfig // { kikko = evalConfig.kikko // { host = isoHostMod.kikko.host; }; };
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = isoVars;
          };

          sbVm    = builtins.head normalizedDefaultFleet;
          appVm   = builtins.head kikkoVars.normalizedAppVms;
          sbCfg   = (kikkoGuest.mkGuestVmProfile sbVm).guestConfig;
          appCfg  = (kikkoGuest.mkGuestVmProfile appVm).guestConfig;
          rtJson  = hostMod.environment.etc."kikko/vm-runtime.json".text;
          sbDrop  = isoCliMod.systemd.services."ai-vm@${sbVm.id}".serviceConfig;
          appDrop = isoMicrovmMod.systemd.services."kikko-app-vm@${appVm.appKey}".serviceConfig;
          sysRustSrc      = builtins.readFile ../rust/crates/kikko-sys/src/lib.rs;
          secBufRustSrc   = builtins.readFile ../rust/crates/kikko-secbuf/src/lib.rs;
          vsockRustSrc    = builtins.readFile ../rust/bins/kikko-vm-cli/src/vsock.rs;
          guestIpcRustSrc = builtins.readFile ../rust/bins/kikko-guest-ipc/src/main.rs;
          badIsoErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // { isolateVmUids = "yes"; });
        in
        {
          secretMemoryHygieneAndBootstrapPipe =
            hasSubstr "PR_SET_DUMPABLE" sysRustSrc
            && hasSubstr "MADV_DONTDUMP" secBufRustSrc
            && hasSubstr "MADV_WIPEONFORK" secBufRustSrc
            && hasSubstr "MADV_DONTFORK" secBufRustSrc
            && hasSubstr "setsid" secBufRustSrc
            && hasSubstr "mlock" secBufRustSrc
            && hasSubstr "compiler_fence" secBufRustSrc
            && hasSubstr "write_volatile" secBufRustSrc
            && hasSubstr "spawn_feed" secBufRustSrc
            && hasSubstr "wipe_and_unlink" secBufRustSrc
            && hasSubstr "harden_process" vsockRustSrc
            && hasSubstr "SecBuf::alloc" vsockRustSrc
            && hasSubstr "harden_process" guestIpcRustSrc
            && hasSubstr "store_secbuf_to_clip" guestIpcRustSrc
            && hasSubstr "load_clip_to_secbuf" guestIpcRustSrc
            && hasSubstr "wipe_and_unlink" guestIpcRustSrc;

          jsonRuntimeAndGuestManifestsWired =
            (hostMod.environment.etc ? "kikko/vm-runtime.json")
            && !(hostMod.environment.etc ? "kikko/vm-runtime.jdn")
            && hasSubstr "\"schemaVersion\":1" rtJson
            && hasSubstr "\"kikkoVmCli\":" rtJson
            && hasSubstr "\"appAliasMap\":" rtJson
            && (cliMod.environment.etc ? "kikko/vms/${sbVm.id}.json")
            && !(cliMod.environment.etc ? "kikko/vms/${sbVm.id}.conf")
            && !(cliMod.environment.etc ? "kikko/vms/${sbVm.id}.jdn")
            && (microvmMod.environment.etc ? "kikko/app-vms/${appVm.appKey}.json")
            && !(microvmMod.environment.etc ? "kikko/app-vms/${appVm.appKey}.conf")
            && !(microvmMod.environment.etc ? "kikko/app-vms/${appVm.appKey}.jdn")
            && (sbCfg.environment.etc ? "kikko/guest-broker.json")
            && (appCfg.environment.etc ? "kikko/guest-broker.json")
            && !(sbCfg.environment.etc ? "kikko/guest-broker.jdn")
            && hasSubstr "kikko-guest-ipc --mode=clip-daemon" appCfg.systemd.services.kikko-guest-clip.content.serviceConfig.ExecStart;

          zeroBashCoreVmAndBrokerClis =
            hasSubstr "kikko-vm-cli" kikkoCli.startAiVmInstance.buildCommand
            && hasSubstr "kikko-vm-cli" kikkoCli.vmshellCli.buildCommand
            && hasSubstr "kikko-vm-cli" kikkoCli.vmfindCli.buildCommand
            && hasSubstr "kikko-vm-cli" kikkoCli.vmguiCli.buildCommand
            && hasSubstr "kikko-vm-cli" kikkoCli.kikkoBrokerCli.buildCommand
            && hasSubstr "kikko-vm-cli" kikkoCli.kikkoClipCli.buildCommand
            && hasSubstr "kikko-vm-cli" microvmMod.kikko.microvm.startKikkoAppVmInstance.buildCommand
            && hasSubstr "kikko-vm-cli" microvmMod.kikko.microvm.kikkoAppCli.buildCommand
            && hasSubstr "kikko-sys-cli" kikkoCli.kikkoWgCli.buildCommand;

          isolateVmUidsOptInAndDisjointRanges =
            !(legacyHostMod.users.users ? ${sbVm.vmUser})
            && !(legacyHostMod.users.users ? ${appVm.vmUser})
            && builtins.any (w: hasSubstr "isolateVmUids = false" w) (legacyHostMod.warnings or [])
            && (hostMod.users.users ? ${sbVm.vmUser})
            && (hostMod.users.users ? ${appVm.vmUser})
            && sbVm.vmUid >= 10000 && sbVm.vmUid < 20000
            && appVm.vmUid >= 20000 && appVm.vmUid < 20700
            && sbVm.vmUser == "kikko-vm-${toString sbVm.vmUid}"
            && appVm.vmUser == "kikko-vm-${toString appVm.vmUid}"
            && (isoHostMod.users.users ? ${sbVm.vmUser})
            && (isoHostMod.users.users ? ${appVm.vmUser})
            && isoHostMod.users.users.${sbVm.vmUser}.uid == sbVm.vmUid
            && isoHostMod.users.users.${appVm.vmUser}.uid == appVm.vmUid
            && (isoHostMod.users.groups ? kikko-vm-ws)
            && builtins.elem sbVm.vmUser isoHostMod.users.users.${kikkoVars.devUser}.extraGroups
            && builtins.elem appVm.vmUser isoHostMod.users.users.${kikkoVars.devUser}.extraGroups
            && builtins.elem "d /var/lib/ai-vms 0711 root kvm -" isoHostMod.systemd.tmpfiles.rules
            && builtins.elem "a+ /home/${kikkoVars.devUser} - - - - g:kikko-vm-ws:x" isoHostMod.systemd.tmpfiles.rules
            && sbDrop.User == sbVm.vmUser
            && sbDrop.Group == sbVm.vmUser
            && appDrop.User == appVm.vmUser
            && appDrop.Group == appVm.vmUser
            && builtins.length badIsoErrs > 0;
        };
      expected = {
        secretMemoryHygieneAndBootstrapPipe = true;
        jsonRuntimeAndGuestManifestsWired   = true;
        zeroBashCoreVmAndBrokerClis         = true;
        isolateVmUidsOptInAndDisjointRanges = true;
      };
    };

    testDesktopUxCustomizations = {
      expr =
        let
          pkgNamesOf = cfg: map (p: p.pname or p.name or "") (cfg.environment.systemPackages or []);
          fontNamesOf = cfg: map (p: p.pname or p.name or "") (cfg.fonts.packages or []);
          hostPkgs = pkgNamesOf hostMod;
          hostFonts = fontNamesOf hostMod;
          sandboxVm = builtins.head normalizedDefaultFleet;
          sandboxCfg = (kikkoGuest.mkGuestVmProfile sandboxVm).guestConfig;
          sandboxPkgs = pkgNamesOf sandboxCfg;
          sandboxFonts = fontNamesOf sandboxCfg;
          appVm = builtins.head kikkoVars.normalizedAppVms;
          appCfg = (kikkoGuest.mkGuestVmProfile appVm).guestConfig;
          appFonts = fontNamesOf appCfg;

          # 1. Competing LSP providers: default `clj-pulse` vs explicit `clojure-lsp` & string shorthand
          cljDefaultSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { clj = guests.clojure; };
          });
          cljLegacySpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { clj = guests.clojure [ vmLib.mixins.clojureLsp ]; };
          });
          cljShorthandSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { clj = guests.clojure { lsp.servers.clojure = "clojure-lsp"; }; };
          });
          altOmniSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = {
              alt = guests.omni {
                lsp = {
                  servers = {
                    c          = "ccls";
                    cpp        = "ccls";
                    clojure    = "clojure-lsp";
                    javascript = "tsgo";
                    lua        = "emmylua-ls";
                    perl       = "perl-languageserver";
                  };
                  providers = {
                    csharp = "roslyn";
                    elixir = "expert";
                    html   = "superhtml";
                    nim    = "nimlsp";
                    php    = "intelephense";
                    python = "ty";
                    ruby   = "solargraph";
                  };
                };
              };
            };
          });
          altOmniPkgs = pkgNamesOf (kikkoGuest.mkGuestVmProfile altOmniSpec).guestConfig;
          cljDefaultPkgs = pkgNamesOf (kikkoGuest.mkGuestVmProfile cljDefaultSpec).guestConfig;
          cljLegacyPkgs = pkgNamesOf (kikkoGuest.mkGuestVmProfile cljLegacySpec).guestConfig;

          # Check second wave of Python/JS/C# providers (`vtsls`, `omnisharp`, `basedpyright`, `pyrefly`, `zuban`, `pylsp`, `jedi`, `perlnavigator`)
          wave2Spec = builtins.head (vmLib.normalizeFleet {
            vmsInput = {
              w2 = guests.omni {
                lsp.providers = {
                  csharp     = "omnisharp-roslyn"; # alias test
                  javascript = "vtsls";
                  perl       = "perlnavigator";
                  python     = "pyrefly";
                };
              };
            };
          });
          wave2Pkgs = pkgNamesOf (kikkoGuest.mkGuestVmProfile wave2Spec).guestConfig;

          badProviderEval = builtins.tryEval (
            (builtins.head (vmLib.normalizeFleet {
              vmsInput = { bad = guests.sandbox { lsp.providers.clojure = "nonexistent-lsp"; }; };
            })).profileKey
          );

          # 2. Configurable CLI Git pagers (`delta`, `comview`, `difftastic`, `diffr`, `diff-so-fancy`, `less`)
          comviewHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // { gitPager = "comview"; };
          };
          difftHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // { gitPager = "difftastic"; };
          };
          defaultSandboxSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { sb = guests.sandbox; };
          });
          comviewVmSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { sb = guests.sandbox [ vmLib.mixins.gitPagerComview ]; };
          });
          explicitDeltaVmSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { sb = guests.sandbox [ vmLib.mixins.gitPagerDelta ]; };
          });
          inheritedComviewVmSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput        = { sb = guests.sandbox; };
            defaultGitPager = "comview";
          });
          difftVmSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { sb = guests.sandbox [ vmLib.mixins.gitPagerDifftastic ]; };
          });
          difftVmPkgs = pkgNamesOf (kikkoGuest.mkGuestVmProfile difftVmSpec).guestConfig;
          badPagerErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // { gitPager = "bogus-pager"; });
          badVmPagerEval = builtins.tryEval (
            (builtins.head (vmLib.normalizeFleet {
              vmsInput = { sb = guests.sandbox { gitPager = "bogus-pager"; }; };
            })).profileKey
          );

          # 3. Gated Zig support (`zig`, `zigdoc`, `ziglint`)
          zigVmSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { zigvm = guests.sandbox { languages.zig = true; }; };
          });
          zigVmPkgs = pkgNamesOf (kikkoGuest.mkGuestVmProfile zigVmSpec).guestConfig;

          # 4. Opt-In Multilingual i18n (Asian, Hebrew, Arabic, Russian): fonts, locales, Wayland Fcitx5 IME, Hunspell
          enabledI18nVars = kikkoVars // {
            i18n = vmLib.normalizeI18nConfig true;
          };
          enabledI18nHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = enabledI18nVars;
          };
          enabledI18nEvalConfig = evalConfig // {
            kikko = evalConfig.kikko // { host = enabledI18nHostMod.kikko.host; };
          };
          enabledI18nGuestMod = import ../modules/guest {
            config      = enabledI18nEvalConfig;
            pkgs        = mockPkgs;
            inherit lib;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            kikkoVars   = enabledI18nVars;
            hjem        = mockHjem;
          };
          enabledI18nSandboxCfg = (enabledI18nGuestMod.kikko.guest.mkGuestVmProfile (builtins.head normalizedDefaultFleet)).guestConfig;
          officeSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { off = guests.app-libreoffice; };
          });
          enabledOfficeCfg = (enabledI18nGuestMod.kikko.guest.mkGuestVmProfile officeSpec).guestConfig;
          officePkgs = pkgNamesOf enabledOfficeCfg;
          dvorakI18nHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              xkbLayout  = "us";
              xkbVariant = "dvorak";
              i18n       = vmLib.normalizeI18nConfig { enable = true; inputMethod = true; packs = true; extraInputMethods = [ "mozc" ]; };
            };
          };
          badI18nErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            i18n = { packs.klingon = true; };
          });
          badI18nTypeErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            _rawUserConfig = { i18n = { packs = "cjk"; }; };
            i18n           = vmLib.normalizeI18nConfig { packs = "cjk"; };
          });
          badI18nScalarErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            _rawUserConfig = { i18n = 123; };
            i18n           = vmLib.normalizeI18nConfig 123;
          });
          requiredLocales = [
            "zh_CN.UTF-8/UTF-8" "zh_TW.UTF-8/UTF-8" "ja_JP.UTF-8/UTF-8" "ko_KR.UTF-8/UTF-8"
            "th_TH.UTF-8/UTF-8" "my_MM/UTF-8" "lo_LA/UTF-8" "vi_VN/UTF-8" "bo_CN/UTF-8" "id_ID.UTF-8/UTF-8"
            "hi_IN/UTF-8" "bn_BD/UTF-8" "bn_IN/UTF-8" "mr_IN/UTF-8" "si_LK/UTF-8" "ta_IN/UTF-8"
            "gu_IN/UTF-8" "ur_PK/UTF-8" "kn_IN/UTF-8" "ml_IN/UTF-8" "pa_IN/UTF-8"
            "ks_IN/UTF-8" "ks_IN@devanagari/UTF-8" "ne_NP/UTF-8"
            "he_IL.UTF-8/UTF-8" "ar_SA.UTF-8/UTF-8" "ar_EG.UTF-8/UTF-8" "ru_RU.UTF-8/UTF-8"
          ];
          requiredFonts = [
            "noto-fonts" "noto-fonts-cjk-sans" "noto-fonts-cjk-serif" "sarasa-gothic"
            "sil-padauk" "tibetan-machine" "lklug-sinhala" "culmus" "amiri" "scheherazade-new" "vazir-fonts"
            "lohit-fonts-devanagari" "lohit-fonts-bengali" "lohit-fonts-marathi" "lohit-fonts-tamil"
            "lohit-fonts-gujarati" "lohit-fonts-kannada" "lohit-fonts-malayalam" "lohit-fonts-gurmukhi"
            "lohit-fonts-kashmiri" "lohit-fonts-nepali"
          ];
          enabledHostFonts    = fontNamesOf enabledI18nHostMod;
          enabledSandboxFonts = fontNamesOf enabledI18nSandboxCfg;
          enabledAppFonts     = fontNamesOf enabledOfficeCfg;
          fcitx5AddonNames    = map (p: p.pname or p.name or "") (enabledI18nHostMod.i18n.inputMethod.fcitx5.addons or []);
        in
        {
          competingLspProvidersConfigurable =
            cljDefaultSpec.lsp.providers.clojure == "clj-pulse"
            && cljLegacySpec.lsp.providers.clojure == "clojure-lsp"
            && cljShorthandSpec.lsp.providers.clojure == "clojure-lsp"
            && cljShorthandSpec.lsp.servers.clojure == true
            && cljDefaultSpec.profileKey != cljLegacySpec.profileKey
            && cljLegacySpec.profileKey == cljShorthandSpec.profileKey
            && builtins.elem "clj-pulse" cljDefaultPkgs
            && !(builtins.elem "clojure-lsp" cljDefaultPkgs)
            && builtins.elem "clojure-lsp" cljLegacyPkgs
            && !(builtins.elem "clj-pulse" cljLegacyPkgs)
            && lib.all (p: builtins.elem p altOmniPkgs) [
              "ccls" "clojure-lsp" "roslyn-ls" "expert" "superhtml" "typescript-go"
              "emmylua-ls" "nimlsp" "perlls" "intelephense" "ty" "ruff" "solargraph"
            ]
            && !(builtins.elem "clj-pulse" altOmniPkgs)
            && !(builtins.elem "pyright" altOmniPkgs)
            && !(builtins.elem "ruby-lsp" altOmniPkgs)
            && lib.all (p: builtins.elem p wave2Pkgs) [
              "omnisharp-roslyn" "vtsls" "perlnavigator" "pyrefly" "ruff"
            ]
            && !badProviderEval.success
            && !(builtins.elem "clj-pulse" hostPkgs)
            && !(builtins.elem "clojure-lsp" hostPkgs);

          gitPagerSelectionAndComview =
            kikkoVars.gitPager == "delta"
            && builtins.elem "delta" hostPkgs
            && !(builtins.elem "comview" hostPkgs)
            && builtins.elem "comview" (pkgNamesOf comviewHostMod)
            && builtins.elem "delta" sandboxPkgs
            && !(builtins.elem "comview" sandboxPkgs)
            && (comviewHostMod.kikko.host.mkDotfilesGomplateContext { isHost = true; }).gitPager == "comview"
            && (hostMod.kikko.host.mkDotfilesGomplateContext { isHost = false; vmGitPager = "comview"; }).gitPager == "comview"
            && comviewVmSpec.profileKey != defaultSandboxSpec.profileKey
            && explicitDeltaVmSpec.profileKey == defaultSandboxSpec.profileKey
            && inheritedComviewVmSpec.profileKey == comviewVmSpec.profileKey
            && builtins.elem "difftastic" (pkgNamesOf difftHostMod)
            && builtins.elem "difftastic" difftVmPkgs
            && !(builtins.elem "difftastic" sandboxPkgs)
            && builtins.length badPagerErrs > 0
            && !badVmPagerEval.success;

          zigGatedIncludesZigdocAndZiglint =
            builtins.elem "zig" zigVmPkgs
            && builtins.elem "zigdoc" zigVmPkgs
            && builtins.elem "ziglint" zigVmPkgs
            && !(builtins.elem "zig" sandboxPkgs)
            && !(builtins.elem "zigdoc" sandboxPkgs)
            && !(builtins.elem "ziglint" sandboxPkgs)
            && !(builtins.elem "zig" hostPkgs)
            && !(builtins.elem "zigdoc" hostPkgs)
            && !(builtins.elem "ziglint" hostPkgs);

          multilingualI18nFontsLocalesImeAndSpellcheck =
            hostMod.i18n.extraLocales == []
            && hostMod.i18n.inputMethod.enable == false
            && !(builtins.elem "noto-fonts-cjk-sans" hostFonts)
            && lib.all (loc: builtins.elem loc enabledI18nHostMod.i18n.extraLocales) requiredLocales
            && lib.all (loc: builtins.elem loc enabledI18nSandboxCfg.i18n.extraLocales) requiredLocales
            && lib.all (f: builtins.elem f enabledHostFonts) requiredFonts
            && lib.all (f: builtins.elem f enabledSandboxFonts) requiredFonts
            && lib.all (f: builtins.elem f enabledAppFonts) requiredFonts
            && enabledI18nHostMod.i18n.inputMethod.enable == true
            && enabledI18nHostMod.i18n.inputMethod.type == "fcitx5"
            && enabledI18nHostMod.i18n.inputMethod.fcitx5.waylandFrontend == true
            && lib.all (a: builtins.elem a fcitx5AddonNames) [
              "fcitx5-chinese-addons" "fcitx5-rime" "fcitx5-chewing" "fcitx5-mozc" "fcitx5-hangul"
              "fcitx5-unikey" "fcitx5-bamboo" "fcitx5-openbangla-keyboard" "fcitx5-m17n"
              "fcitx5-table-other" "fcitx5-black-simplicity"
            ]
            && !(builtins.elem "fcitx5-configtool" fcitx5AddonNames)
            && (dvorakI18nHostMod.i18n.inputMethod.fcitx5.settings.inputMethod."Groups/0".DefaultIM or "") == "keyboard-us-dvorak"
            && (dvorakI18nHostMod.i18n.inputMethod.fcitx5.settings.inputMethod."Groups/0"."Default Layout" or "") == "us-dvorak"
            && (enabledI18nHostMod.hjem.users.${kikkoVars.devUser}.systemd.services ? fcitx5)
            && !enabledI18nHostMod.security.polkit.enable.content
            && lib.all (d: builtins.elem d officePkgs) [
              "hunspell-dict-en-us" "hunspell-dict-ru-ru" "hunspell-dict-he-il"
              "hunspell-dict-id-id" "hunspell-dict-ko-kr" "hunspell-dict-th-th"
            ]
            && builtins.length badI18nErrs > 0
            && builtins.length badI18nTypeErrs > 0
            && builtins.length badI18nScalarErrs > 0;
        };
      expected = {
        competingLspProvidersConfigurable             = true;
        gitPagerSelectionAndComview                   = true;
        zigGatedIncludesZigdocAndZiglint              = true;
        multilingualI18nFontsLocalesImeAndSpellcheck  = true;
      };
    };

    stubCleanupRollbackAndMenuFixes = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;
          storageOpsRs = builtins.readFile ../rust/bins/kikko-sys-cli/src/storage_ops.rs;
          ctlRs        = builtins.readFile ../rust/bins/kikko-sys-cli/src/ctl.rs;
          vmToolsRs    = builtins.readFile ../rust/bins/kikko-vm-cli/src/tools.rs;
          installSh    = builtins.readFile ../resources/bin/kikko-install.sh;
          helixLangs   = builtins.readFile ../resources/dotfiles/helix/languages.toml.tmpl;
          langsDoc     = builtins.readFile ../docs/languages-and-editor.md;
          compCmd      = kikkoCli.kikkoVmCompletions.buildCommand;

          ext4CliMod = import ../modules/cli {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              storage = (kikkoVars.storage or {}) // {
                filesystem = "ext4";
                enableRootSnapshots = false;
              };
            };
          };
          vmHelpers = import ../lib/vm-runtime-helpers.nix { inherit lib; };
        in
        {
          vmAndAppRollbackWired =
            hasSubstr "pub fn bch_subvol_rollback" storageOpsRs
            && hasSubstr "bch_subvol_rollback" ctlRs
            && hasSubstr "rollback_state_allowed" ctlRs
            && hasSubstr "\"rollback\"" ctlRs
            && hasSubstr "\"--multicall=kikko-ctl\"" vmToolsRs
            && hasSubstr "\"rollback\"" vmToolsRs
            && hasSubstr "checkpoint rollback checkpoint-rm checkpoints" compCmd
            && hasSubstr "-a rollback" compCmd;

          kikkoMenuRootSnapshotsWired =
            hasSubstr "export KIKKO_SUPPORTS_ROOT_SNAPSHOTS=1" kikkoCli.kikkoMenuCli.text
            && hasSubstr "export KIKKO_SUPPORTS_ROOT_SNAPSHOTS=0" ext4CliMod.kikko.cli.kikkoMenuCli.text;

          completionsAndInstallerFixed =
            !(hasSubstr "daemon handle --self-test" compCmd)
            && hasSubstr "daemon --self-test --help" compCmd
            && hasSubstr "\"$BOOT_DISK_ARG\" != \"$CFG_BOOT_DISK\"" installSh
            && !(hasSubstr "\"$BOOT_DISK\" != \"$CFG_BOOT_DISK\"" installSh);

          lispLspParityAndDeadCodeRemoved =
            !(hasSubstr "[language-server.chicken-lsp-server]" helixLangs)
            && !(hasSubstr "alive-lsp" langsDoc)
            && !(builtins.pathExists ../resources/c)
            && (builtins.attrNames vmHelpers) == [ "compileVmNetAndShares" ]
            && !(kikkoHost ? kikkoVsockGateCmd)
            && !(microvmMod.kikko.microvm ? kikkoFido2BrokerCmd);
        };
      expected = {
        vmAndAppRollbackWired           = true;
        kikkoMenuRootSnapshotsWired     = true;
        completionsAndInstallerFixed    = true;
        lispLspParityAndDeadCodeRemoved = true;
      };
    };

    devToolingAndReviewerDocs = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;
          flakeSrc   = builtins.readFile ../flake.nix;
          verifySrc  = builtins.readFile ../scripts/verify.janet;
          hookSrc    = builtins.readFile ../.agents/hooks/pre-tool-gate.janet;
          matrixSrc  = builtins.readFile ../tests/flake-matrix.nix;
          readmeSrc  = builtins.readFile ../README.md;

          prefixBeforeUsr = src: needlePrefix: needleUsr:
            let
              parts = lib.splitString needlePrefix src;
            in
            builtins.length parts > 1
            && hasSubstr needleUsr src
            && !(hasSubstr needleUsr (builtins.head parts));
        in
        {
          flakeExportsMultiArchDevTooling =
            hasSubstr "devSystems = [ \"x86_64-linux\" \"aarch64-linux\" ];" flakeSrc
            && hasSubstr "ovmfFullX86Fd = nixpkgs.legacyPackages.x86_64-linux.OVMFFull.fd;" flakeSrc
            && hasSubstr "devPkgs.OVMF.fd" flakeSrc
            && hasSubstr "diskoPkgAarch64 = disko.packages.aarch64-linux.disko;" flakeSrc
            && hasSubstr "disko               = diskoPkgAarch64;" flakeSrc
            && hasSubstr "devPkgs.janet" flakeSrc
            && hasSubstr "devPkgs.gcc" flakeSrc
            && hasSubstr "devPkgs.pkgsStatic.buildPackages.rustc.out" flakeSrc
            && hasSubstr "devPkgs.pkgsStatic.buildPackages.cargo.out" flakeSrc
            && hasSubstr "devPkgs.shellcheck" flakeSrc
            && hasSubstr "devPkgs.lua5_5" flakeSrc
            && hasSubstr "devPkgs.just" flakeSrc
            && hasSubstr "devPkgs.jq" flakeSrc
            && hasSubstr "devPkgs.qemu" flakeSrc
            && hasSubstr "devPkgs.swtpm" flakeSrc
            && hasSubstr "devPkgs.expect" flakeSrc
            && hasSubstr "devPkgs.socat" flakeSrc
            && hasSubstr "devPkgs.xorriso" flakeSrc
            && hasSubstr "devPkgs.mtools" flakeSrc
            && hasSubstr "devPkgs.neovim-unwrapped" flakeSrc
            && hasSubstr "dev-tools           = devToolingBySystem.x86_64-linux.devToolsPkg;" flakeSrc
            && hasSubstr "verify-tools        = devToolingBySystem.x86_64-linux.verifyToolsPkg;" flakeSrc
            && hasSubstr "dev-tools           = devToolingBySystem.aarch64-linux.devToolsPkg;" flakeSrc
            && hasSubstr "verify-tools        = devToolingBySystem.aarch64-linux.verifyToolsPkg;" flakeSrc
            && hasSubstr "devShells = lib.genAttrs devSystems" flakeSrc;

          cleanToolDiscoveryNoStoreScanOrLegacyC =
            !(hasSubstr "os/dir \"/nix/store\"" verifySrc)
            && !(hasSubstr "janet.h" verifySrc)
            && !(hasSubstr "libjanet.a" verifySrc)
            && !(hasSubstr "janet.h" hookSrc)
            && hasSubstr "KIKKO_RUST_BIN_DIR" verifySrc;

          flakeMatrixAndReadmeWired =
            hasSubstr "devToolsAarch64" matrixSrc
            && hasSubstr "verifyShellX86" matrixSrc
            && hasSubstr "devToolsAarch64" verifySrc
            && hasSubstr "develop .#verify" readmeSrc
            && hasSubstr "profile add .#dev-tools" readmeSrc
            && hasSubstr "janet ./scripts/verify.janet --flake" readmeSrc;
        };
      expected = {
        flakeExportsMultiArchDevTooling        = true;
        cleanToolDiscoveryNoStoreScanOrLegacyC = true;
        flakeMatrixAndReadmeWired              = true;
      };
    };

    voidvaultParityWave1 = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;
          installSh   = builtins.readFile ../resources/bin/kikko-install.sh;
          nftTmpl     = builtins.readFile ../resources/etc/nftables.conf.tmpl;
          recTmpl     = builtins.readFile ../resources/docs/RECOVERY.md.tmpl;
          ctlJanet    = builtins.readFile ../rust/bins/kikko-sys-cli/src/ctl.rs;

          customVars = kikkoVars // {
            enableWifi = false;
            airgap     = true;
            bootstrap  = (kikkoVars.bootstrap or {}) // {
              extraSubstituters          = [ "https://cache.corp.internal" ];
              extraTrustedPublicKeys     = [ "corp-cache-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ];
              ignoreUpstreamSubstituters = true;
              persistSubstitutersToHost  = true;
              augment                    = true;
            };
            pam = vmLib.defaultPamDict // {
              passwordHash    = "sha512";
              passwordRounds  = 700000;
              passwordMaxDays = 99999;
            };
            host = vmLib.defineHost {
              disableSmt = true;
            };
            storage = {
              filesystem = "xfs";
              lvm = {
                enable       = true;
                vgName       = "vg_corp";
                thinPool     = true;
                thinPoolName = "corp_thin";
              };
              luksBoot = {
                mapperName = "bootvault";
              };
              luksRoot = {
                mapperName = "vault";
              };
            };
          };
          customHost = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = customVars;
            hjem      = mockHjem;
          };
          customKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = customVars;
          };
          customDisko = import ../modules/storage/disko.nix {
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = customVars;
          };

          badIgnoreSubsErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            bootstrap = (kikkoVars.bootstrap or {}) // {
              ignoreUpstreamSubstituters = true;
              extraSubstituters          = [];
            };
          });
          badIgnoreNoKeyErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            bootstrap = (kikkoVars.bootstrap or {}) // {
              ignoreUpstreamSubstituters = true;
              extraSubstituters          = [ "https://cache.corp.internal" ];
              extraTrustedPublicKeys     = [];
              allowUnsignedSubstituters  = false;
            };
          });
          badSameMapperErrs = (vmLib.storage.compileStoragePlan {
            storage = {
              luksBoot.mapperName = "vault";
              luksRoot.mapperName = "vault";
            };
          }).errors;
          badPamRoundsErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            pam = vmLib.defaultPamDict // {
              passwordHash   = "yescrypt";
              passwordRounds = 99;
            };
          });
          badPamExpiryErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            pam = vmLib.defaultPamDict // {
              passwordMaxDays = 5;
              passwordMinDays = 10;
            };
          });
        in
        {
          strictSubstitutersAndFailClosedValidation =
            (customHost.nix.settings.substituters.content or customHost.nix.settings.substituters) == [ "https://cache.corp.internal" ]
            && (customHost.nix.settings.trusted-public-keys.content or customHost.nix.settings.trusted-public-keys) == [ "corp-cache-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ]
            && (customHost.nix.settings.substitute.content or customHost.nix.settings.substitute) == false
            && builtins.length badIgnoreSubsErrs > 0
            && builtins.length badIgnoreNoKeyErrs > 0
            && hasSubstr "--ignore-upstream-caches" installSh
            && hasSubstr "substituters = \${subs}" installSh;

          augmentAndUsbRereadptWired =
            hasSubstr "--augment" installSh
            && hasSubstr "nixos-enter --root /mnt" installSh
            && hasSubstr "blockdev --rereadpt" installSh
            && hasSubstr "udevadm settle --timeout=15" installSh;

          customMapperAndThinPoolNamesWired =
            (customKernel.boot.initrd.luks.devices ? bootvault)
            && (customKernel.boot.initrd.luks.devices ? vault)
            && !(customKernel.boot.initrd.luks.devices ? "crypted-root")
            && (customDisko.disko.devices.lvm_vg.vg_corp.lvs ? corp_thin)
            && customDisko.disko.devices.lvm_vg.vg_corp.lvs.ai-vms.pool == "corp_thin"
            && builtins.length badSameMapperErrs > 0
            && hasSubstr "luksRootMapperName" recTmpl
            && hasSubstr "luksBootMapperName" recTmpl;

          pamPasswdLoginDefsModuliAndTtyCursor =
            hostMod.security.loginDefs.settings.ENCRYPT_METHOD == "YESCRYPT"
            && hostMod.security.loginDefs.settings.PASS_MAX_DAYS == 99999
            && customHost.security.loginDefs.settings.ENCRYPT_METHOD == "SHA512"
            && customHost.security.loginDefs.settings.SHA_CRYPT_MIN_ROUNDS == 700000
            && (customHost.security.pam.services.passwd.rules.password.unix.settings.sha512.content or false) == true
            && customHost.security.pam.services.passwd.rules.password.unix.settings.rounds == 700000
            && (hostMod.security.pam.services.passwd.rules.password.unix.settings.nullok.content or true) == false
            && (hostMod.services.openssh ? moduliFile)
            && hasSubstr "awk '$5 > 4095'" hostMod.services.openssh.moduliFile.buildCommand
            && builtins.elem "w /sys/class/graphics/fbcon/cursor_blink - - - - 0" hostMod.systemd.tmpfiles.rules
            && hasSubstr "ATTR{cursor_blink}=\"0\"" hostMod.services.udev.extraRules
            && hasSubstr "ATTR{queue/scheduler}=\"bfq\"" hostMod.services.udev.extraRules
            && builtins.length badPamRoundsErrs > 0
            && builtins.length badPamExpiryErrs > 0;

          wifiOptOutAirgapAndDefensiveKernelParams =
            customHost.networking.wireless.enable == false
            && customHost.networking.dhcpcd.enable == false
            && customHost.services.chrony.enable == false
            && customHost.services.dnscrypt-proxy.enable == false
            && !(builtins.elem "wpa_supplicant" customHost.users.users.admin.extraGroups)
            && hasSubstr "blacklist iwlwifi" customKernel.boot.extraModprobeConfig
            && (customKernel.kikko.kernel.hostHardenedKconfig ? WLAN)
            && hasSubstr "<%- if .airgap %>" nftTmpl
            && hasSubstr "kikko-ctl wifi: Wi-Fi is disabled" ctlJanet
            && builtins.elem "debugfs=off" kernelMod.boot.kernelParams
            && builtins.elem "iommu=force" kernelMod.boot.kernelParams
            && builtins.elem "efi=disable_early_pci_dma" kernelMod.boot.kernelParams
            && builtins.elem "zswap.enabled=0" kernelMod.boot.kernelParams
            && !(builtins.elem "nosmt=force" kernelMod.boot.kernelParams)
            && builtins.elem "nosmt=force" customKernel.boot.kernelParams
            && builtins.elem "mds=full,nosmt" customKernel.boot.kernelParams;
        };
      expected = {
        strictSubstitutersAndFailClosedValidation = true;
        augmentAndUsbRereadptWired                = true;
        customMapperAndThinPoolNamesWired         = true;
        pamPasswdLoginDefsModuliAndTtyCursor      = true;
        wifiOptOutAirgapAndDefensiveKernelParams  = true;
      };
    };

    epic2KernelsAndWave2Hardening = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;
          installSh = builtins.readFile ../resources/bin/kikko-install.sh;

          # 1. Epic 2 Kernel Advisor, Tiers, Complete 2^3 Guest Matrix & Custom Guest Auto-Build
          recDefault = vmLib.kernels.recommendForConfig kikkoVars;
          diffSB     = recDefault.diffs.strictToBalanced;
          diffHG     = recDefault.diffs.hostToGuest;
          matrixPkgs = vmLib.kernels.mkKernelMatrixPackages mockPkgs;
          recCombinedAndPatched = vmLib.kernels.recommendForConfig (kikkoVars // {
            normalizedVms = vmLib.normalizeFleet {
              vmsInput = {
                omni       = guests.omni [ vmLib.mixins.strictGuestKernel ];
                allThree   = guests.omni [ vmLib.mixins.crosvmGpu vmLib.mixins.strictGuestKernel ];
                patchedBox = guests.sandbox { kernelPatches = [ ./mini-lib.nix ]; };
              };
            };
            normalizedAppVms = vmLib.normalizeAppVms {
              appVmsInput = {
                patchedApp = guests.app-firefox { kernelPatches = [ ./mini-lib.nix ]; };
              };
            };
          });

          # 2. Pure minimal zero-VM Host + Whonix machine-id (Stage-1 + Stage-2) + pwquality + airgap firmware
          minimalVars = kikkoVars // {
            airgap        = true;
            enableWifi    = false;
            machineId     = "whonix";
            vmIds         = [];
            normalizedVms = [];
            normalizedAppVms = [];
            vms           = {};
            appVms        = {};
            pam = vmLib.defaultPamDict // {
              pwqualityEnable = true;
              pwquality = vmLib.defaultPamDict.pwquality // {
                minlen   = 16;
                minclass = 4;
              };
            };
            host = vmLib.defineHost {
              minimal = true;
              gpu = {
                driver = "none";
              };
            };
          };
          minimalHost = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = minimalVars;
            hjem      = mockHjem;
          };
          minimalPkgNames = map (p: p.pname or p.name) minimalHost.environment.systemPackages;

          # 3. Portable removable-media mode + cpuVendor = "auto" + Nvidia Open PRIME + balanced kernel + XWayland off
          portableVars = kikkoVars // {
            cpuVendor = "auto";
            storage = {
              portable = true;
            };
            host = vmLib.defineHost {
              kernel         = "balanced";
              enableXwayland = false;
              gpu = {
                driver = "nvidia-open";
                prime = {
                  enable      = true;
                  mode        = "offload";
                  nvidiaBusId = "PCI:1:0:0";
                  intelBusId  = "PCI:0:2:0";
                };
              };
            };
          };
          portableHost = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = portableVars;
            hjem      = mockHjem;
          };
          portableKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = portableVars;
          };
          portableHw = import ../hardware-configuration.nix {
            config    = evalConfig;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            inherit lib;
            kikkoVars = portableVars;
          };
          portablePkgNames = map (p: p.pname or p.name) portableHost.environment.systemPackages;

          # 4. Guest VM systemd Stage-1 initrd check
          sandboxProfile = kikkoGuest.mkGuestVmProfile (builtins.head normalizedDefaultFleet);
          guestInitrdMods = sandboxProfile.guestConfig.boot.initrd.kernelModules.content or sandboxProfile.guestConfig.boot.initrd.kernelModules;
          guestInitrdSystemdOn =
            (sandboxProfile.guestConfig.boot.initrd.systemd.enable or false) == true
            && (sandboxProfile.guestConfig.boot.initrd.systemd.emergencyAccess or true) == false
            && (sandboxProfile.guestConfig.fileSystems."/nix/.ro-store".noCheck or false) == true
            && !(builtins.elem "virtio_gpu" guestInitrdMods)
            && !(builtins.elem "dm_mod" guestInitrdMods);

          # 5. Fail-closed validators
          badPortableTpmErrs = (vmLib.storage.compileStoragePlan {
            storage = {
              portable = true;
              unlock = {
                policy = "cryptenroll";
                cryptenroll.method = "tpm2+pin";
              };
            };
          }).errors;
          okPortableFidoErrs = (vmLib.storage.compileStoragePlan {
            storage = {
              portable = true;
              unlock = {
                policy = "cryptenroll";
                cryptenroll.method = "fido2";
              };
            };
          }).errors;
          badPortableDetachedVolatile = (vmLib.storage.compileStoragePlan {
            storage = {
              portable       = true;
              targetDisk     = "/dev/sda";
              bootDisk       = "/dev/sdb";
              detachedHeader = true;
            };
          }).errors;
          badMachineIdZeroErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            machineId = "00000000000000000000000000000000";
          });
          badPrimeNoBusErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            host = vmLib.defineHost {
              gpu = {
                driver = "nvidia-open";
                prime.enable = true;
              };
            };
          });
          badPwqMinlenErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            pam = vmLib.defaultPamDict // {
              pwqualityEnable = true;
              pwquality = vmLib.defaultPamDict.pwquality // { minlen = 3; };
            };
          });
          emptyFleetPreset = vmLib.normalizeFleet {
            vmsInput   = vmLib.hostPresets.minimal.vms;
            allowEmpty = true;
          };
          oneVmPreset = vmLib.normalizeFleet {
            vmsInput = vmLib.hostPresets.hypervisor.vms;
          };

          # 6. Source-only binary policy (`system.allowPrebuiltBinaries = false`)
          sourceOnlyGuestMod = import ../modules/guest {
            config      = evalConfig;
            pkgs        = mockPkgs;
            inherit lib;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            kikkoVars   = kikkoVars // { allowPrebuiltBinaries = false; };
            hjem        = mockHjem;
          };
          sourceOnlySandbox = sourceOnlyGuestMod.kikko.guest.mkGuestVmProfile (builtins.head normalizedDefaultFleet);
          sourceOnlySandboxPkgs = map (p: p.pname or p.name) sourceOnlySandbox.guestConfig.environment.systemPackages;
          okSourceOnlyErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // { allowPrebuiltBinaries = false; });
          badSourceOnlyErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // { allowPrebuiltBinaries = "no"; });

          # 7. `hardware-facter.json` -> `host.gpu.driver = "auto"` + `RECOVERY.md.tmpl` wiring
          facterAmdOnIntelHost = import ../modules/host {
            config = evalConfig;
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              cpuVendor = "intel";
              _facterReportOverride = {
                hardware = {
                  cpu = [ { vendor_name = "GenuineIntel"; } ];
                  graphics_card = [
                    {
                      vendor_name  = "Advanced Micro Devices, Inc. [AMD/ATI]";
                      vendor_id    = 4098;
                      device_name  = "Radeon RX 7900 XT";
                      driver       = "amdgpu";
                      sysfs_bus_id = "0000:03:00.0";
                    }
                  ];
                  disk = [
                    { vendor_name = "Samsung"; device_name = "NVMe SSD"; driver = "nvme"; }
                  ];
                };
              };
            };
            hjem = mockHjem;
          };
          facterHybridHost = import ../modules/host {
            config = evalConfig;
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              cpuVendor = "intel";
              _facterReportOverride = {
                hardware = {
                  cpu = [ { vendor_name = "GenuineIntel"; } ];
                  graphics_card = [
                    {
                      vendor_name  = "Intel Corporation";
                      vendor_id    = 32902;
                      device_name  = "Alder Lake-P Integrated Graphics";
                      driver       = "i915";
                      sysfs_bus_id = "0000:00:02.0";
                    }
                    {
                      vendor_name  = "NVIDIA Corporation";
                      vendor_id    = 4318;
                      device_name  = "GA106M [GeForce RTX 3060 Mobile]";
                      driver       = "nouveau";
                      sysfs_bus_id = "0000:01:00.0";
                    }
                  ];
                };
              };
            };
            hjem = mockHjem;
          };
          facterPortableIgnoredHost = import ../modules/host {
            config = evalConfig;
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = portableVars // {
              _facterReportOverride = {
                hardware.graphics_card = [
                  { vendor_name = "NVIDIA Corporation"; vendor_id = 4318; driver = "nouveau"; sysfs_bus_id = "0000:01:00.0"; }
                ];
              };
            };
            hjem = mockHjem;
          };
          facterAmdExtraPkgs    = map (p: p.pname or p.name) facterAmdOnIntelHost.hardware.graphics.extraPackages;
          facterHybridExtraPkgs = map (p: p.pname or p.name) facterHybridHost.hardware.graphics.extraPackages;
          facterHybridRep       = facterHybridHost.kikko.host.gomplateBaseContext.hardwareReport;
          recoveryTmpl          = builtins.readFile ../resources/docs/RECOVERY.md.tmpl;

          # 8. Uncached-build preflight, source-build recommendations & fast-bootstrap fallbacks
          recOmniSourceOnly = vmLib.kernels.recommendForConfig (kikkoVars // {
            allowPrebuiltBinaries = false;
            normalizedVms = vmLib.normalizeFleet {
              vmsInput = { omni = guests.omni; };
            };
          });
          omniNormalSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = {
              omni = guests.omni {
                kernelPatches  = [ ./mini-lib.nix ];
                packagePatches = { waypipe = [ ./mini-lib.nix ]; };
              };
            };
          });
          omniFallbackSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = {
              omni = guests.omni {
                kernelPatches  = [ ./mini-lib.nix ];
                packagePatches = { waypipe = [ ./mini-lib.nix ]; };
              };
            };
            fallbackStockKernels   = true;
            fallbackBinaryFriendly = true;
          });
          fbGuestMod = import ../modules/guest {
            config      = evalConfig;
            pkgs        = mockPkgs;
            inherit lib;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            kikkoVars   = kikkoVars // {
              bootstrap = (kikkoVars.bootstrap or {}) // {
                fallbackStockKernels   = true;
                fallbackBinaryFriendly = true;
              };
            };
            hjem        = mockHjem;
          };
          fbSandboxSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput               = { sandbox = guests.sandbox; };
            fallbackStockKernels   = true;
            fallbackBinaryFriendly = true;
          });
          fbSandboxPkgs = map (p: p.pname or p.name) (fbGuestMod.kikko.guest.mkGuestVmProfile fbSandboxSpec).guestConfig.environment.systemPackages;
          okBootstrapFbErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            bootstrap = (kikkoVars.bootstrap or {}) // {
              fallbackStockKernels   = true;
              fallbackBinaryFriendly = true;
            };
          });
          badBootstrapFbKernelErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            bootstrap = (kikkoVars.bootstrap or {}) // {
              fallbackStockKernels = "yes";
            };
          });
          badBootstrapFbBinaryErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            bootstrap = (kikkoVars.bootstrap or {}) // {
              fallbackBinaryFriendly = 1;
            };
          });

          # 9. Multi-phase bootstrap projections, Phase-1 purity, Golden Topologies & kikko-hydrate
          primeBaseCfg = {
            storage = { filesystem = "bcachefs"; targetDisk = "/dev/nvme0n1"; };
            host = {
              minimal = false;
              kernel  = "hardened-lts";
              gpu = {
                driver = "nvidia-open";
                prime = { enable = true; mode = "offload"; nvidiaBusId = "PCI:1:0:0"; intelBusId = "PCI:0:2:0"; };
              };
            };
            vms = { omni = guests.omni; };
            appVms = { firefox = guests.app-firefox; };
            sandboxes = { legacy = guests.sandbox; };
            bootstrap = { mode = "two-phase"; extraSubstituters = [ "file:///mnt/usb-cache" ]; };
          };
          projPhase1   = vmLib.projectBootstrapPhase { phase = "phase1";          userConfig = primeBaseCfg; };
          projStage2a  = vmLib.projectBootstrapPhase { phase = "stage2a-host";    userConfig = primeBaseCfg; };
          projStage2b  = vmLib.projectBootstrapPhase { phase = "stage2b-host-full"; userConfig = primeBaseCfg; };
          badBootModeErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            bootstrap = (kikkoVars.bootstrap or {}) // { mode = "three-phase"; };
          });
          badBootPhaseErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            bootstrap = (kikkoVars.bootstrap or {}) // { phase = "phase9"; };
          });
          badBakePhase1Errs = vmLib.validateStorageAndAuthConfig (kikkoVars // {
            bootstrap = (kikkoVars.bootstrap or {}) // { bakeIsoPhase1Store = "yes"; };
          });
          phase1Vars = kikkoVars // {
            vmIds = [];
            normalizedVms = [];
            normalizedAppVms = [];
            vms = {};
            appVms = {};
            host = vmLib.defineHost {
              minimal = true;
              kernel  = "6.18";
              gpu.driver = "none";
            };
            bootstrap = (kikkoVars.bootstrap or {}) // {
              mode  = "two-phase";
              phase = "phase1";
              fallbackStockKernels   = true;
              fallbackBinaryFriendly = true;
            };
          };
          phase1HostMod = import ../modules/host {
            config = evalConfig;
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = phase1Vars;
            hjem = mockHjem;
          };
          phase1CliMod = import ../modules/cli {
            config = evalConfig // { kikko = evalConfig.kikko // { host = phase1HostMod.kikko.host; }; };
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = phase1Vars;
          };
          phase1CliPkgs = map (p: p.pname or p.name) phase1CliMod.environment.systemPackages;
          phase1IsoMod = import ../modules/iso {
            pkgs = mockPkgs;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            inherit lib kikkoVars;
            kikkoIsoArgs = {
              repoSrc              = "/mock-store/kikko-src";
              diskoPkg             = mockDiskoPkg;
              kikkoInstaller       = mockKikkoInstaller;
              kikkoHydratePkg      = mockPkgs.writeShellScriptBin "kikko-hydrate" "exit 0";
              flakeInputStorePaths = [ "/mock-store/nixpkgs-src" ];
              bakeMode             = "phase1";
              phase1System         = mockWorkstationSystem;
            };
          };
          goldenAllValid = lib.all (k:
            let
              t = vmLib.goldenHostTopologies.${k};
              st =
                if (t.storage.filesystem or "") == "zfs" then
                  t.storage // { zfs = (t.storage.zfs or {}) // { hostId = "8425e349"; }; }
                else t.storage;
            in
            (vmLib.storage.compileStoragePlan { storage = st; }).errors == []
          ) (builtins.attrNames vmLib.goldenHostTopologies);
        in
        {
          epic2KernelAdvisorMatrixAndDiffs =
            recDefault.host.matrixTarget == "kernel-host-btrfs"
            && builtins.elem "kernel-guest" recDefault.guests.matrixTargets
            && builtins.elem "kernel-guest-dev-fast" recDefault.guests.matrixTargets
            && builtins.length recDefault.tiers == 3
            && builtins.length (builtins.attrNames vmLib.kernels.kernelMatrixSpecs) == 21
            && builtins.length (builtins.attrNames matrixPkgs) == 21
            && builtins.elem "kernel-guest-can-wine" recCombinedAndPatched.guests.matrixTargets
            && builtins.elem "kernel-guest-can-gpu-wine" recCombinedAndPatched.guests.matrixTargets
            && recCombinedAndPatched.guests.hasCustomGuest == true
            && builtins.length recCombinedAndPatched.guests.exactFlakeRefs == 2
            && builtins.any (r: hasSubstr "kikko.guest.uniqueVmProfiles." r) recCombinedAndPatched.guests.exactFlakeRefs
            && builtins.any (r: hasSubstr "kikko.microvm.appVmProfiles." r) recCombinedAndPatched.guests.exactFlakeRefs
            && builtins.any (e: e.symbol == "DEBUG_FS" && e.from == "n" && e.to == "y") diffSB.changed
            && builtins.any (e: e.symbol == "MEDIA_SUPPORT" && e.from == "n" && e.to == "m") diffSB.changed
            && builtins.any (e: e.symbol == "VIRTIO_BLK") diffHG.added
            && builtins.pathExists ../resources/bin/kikko-kernel.janet
            && builtins.pathExists ../resources/bin/kikko-sync-bundle.janet
            && builtins.pathExists ../docs/kernels.md;

          minimalHostPresetsPwqualityAirgapFirmwareAndMachineId =
            (vmLib.hostPresets ? minimal)
            && (vmLib.hostPresets ? hypervisor)
            && !(vmLib.hostPresets ? voidvault)
            && !(vmLib.hostPresets ? voidvaultVm)
            && emptyFleetPreset == []
            && builtins.length oneVmPreset == 1
            && minimalHost.programs.hyprland.enable == false
            && minimalHost.services.pipewire.enable == false
            && minimalHost.services.seatd.enable == false
            && minimalHost.programs.fish.enable == false
            && minimalHost.hardware.graphics.enable == false
            && minimalHost.hardware.enableAllFirmware == false
            && minimalHost.hardware.enableRedistributableFirmware == false
            && minimalHost.hardware.wirelessRegulatoryDatabase == false
            && minimalHost.hardware.firmware.condition == true
            && !(builtins.elem "hyprland" minimalPkgNames)
            && !(builtins.elem "qemu_kvm" minimalPkgNames)
            && !(builtins.elem "fish" minimalPkgNames)
            && builtins.elem "vim" minimalPkgNames
            && builtins.elem "libpwquality" minimalPkgNames
            && !(builtins.elem "seat" minimalHost.users.users.admin.extraGroups)
            && !(hasSubstr "\"fzf\":\"\"" minimalHost.environment.etc."kikko/ctl.json".text)
            && !(hasSubstr "\"dnscryptProxy\":\"\"" minimalHost.environment.etc."kikko/ctl.json".text)
            && minimalHost.security.pam.services.passwd.rules.password.pwquality.condition == true
            && builtins.elem "minlen=16" minimalHost.security.pam.services.passwd.rules.password.pwquality.content.args
            && builtins.elem "minclass=4" minimalHost.security.pam.services.passwd.rules.password.pwquality.content.args
            && hasSubstr "minlen = 16" minimalHost.environment.etc."security/pwquality.conf".text
            && minimalHost.environment.etc."machine-id".text == "b08dfa6083e7567a1921a715000001fb\n"
            && minimalHost.boot.initrd.systemd.contents."/etc/machine-id".text == "b08dfa6083e7567a1921a715000001fb\n"
            && minimalHost.system.activationScripts.kikkoMachineIdRecovery.condition == false
            && portableHost.boot.initrd.systemd.contents == {}
            && portableHost.system.activationScripts.kikkoMachineIdRecovery.condition == true
            && hasSubstr "systemd-machine-id-setup" portableHost.system.activationScripts.kikkoMachineIdRecovery.content.text
            && builtins.length badMachineIdZeroErrs > 0
            && builtins.length badPwqMinlenErrs > 0;

          portableAutoCpuNvidiaOpenAndBalancedKernel =
            portableHost.hardware.cpu.intel.updateMicrocode == true
            && portableHost.hardware.cpu.amd.updateMicrocode == true
            && !(builtins.elem "microcode-intel" portablePkgNames)
            && !(builtins.elem "microcode-amd" portablePkgNames)
            && !(builtins.elem "kvm-intel" portableHost.boot.kernelModules)
            && !(builtins.elem "kvm-amd" portableHost.boot.kernelModules)
            && (portableHost.systemd.services ? kikko-kvm-autoload)
            && !(portableHost.systemd.services.kikko-kvm-autoload ? before)
            && builtins.elem "kikko-kvm-autoload.service" hostMod.systemd.services."ai-vm@".after
            && builtins.elem "kikko-kvm-autoload.service" (microvmMod.systemd.services."kikko-app-vm@".content or microvmMod.systemd.services."kikko-app-vm@").after
            && builtins.elem "lsm=landlock,lockdown,yama,integrity,bpf" portableKernel.boot.kernelParams
            && !(builtins.elem "lockdown=integrity" portableKernel.boot.kernelParams)
            && hasSubstr "\"integrity\" > /sys/kernel/security/lockdown" portableKernel.systemd.services.kikko-kernel-lockdown.script
            && !(builtins.elem "kvm-intel" portableHw.boot.kernelModules)
            && !(builtins.elem "kvm-amd" portableHw.boot.kernelModules)
            && builtins.elem "usb_storage" portableKernel.boot.initrd.availableKernelModules
            && builtins.elem "vmd" portableKernel.boot.initrd.availableKernelModules
            && builtins.elem "intel_iommu=on" portableKernel.boot.kernelParams
            && builtins.elem "amd_iommu=force_isolation" portableKernel.boot.kernelParams
            && !(builtins.elem "debugfs=off" portableKernel.boot.kernelParams)
            && !(hasSubstr "blacklist uvcvideo" portableKernel.boot.extraModprobeConfig)
            && portableHost.programs.hyprland.xwayland.enable == false
            && portableHost.services.xserver.videoDrivers.condition == true
            && portableHost.hardware.nvidia.condition == true
            && portableHost.hardware.nvidia.content.open == true
            && portableHost.hardware.nvidia.content.modesetting.enable == true
            && portableHost.hardware.nvidia.content.prime.offload.enable == true
            && builtins.any (p: (p.pname or p.name) == "intel-media-driver") portableHost.hardware.graphics.extraPackages
            && builtins.length badPortableTpmErrs > 0
            && okPortableFidoErrs == []
            && builtins.length badPortableDetachedVolatile > 0
            && builtins.length badPrimeNoBusErrs > 0
            && hasSubstr "--portable" installSh
            && hasSubstr "nixos-facter" installSh;

          guestInitrdSystemdEnabled = guestInitrdSystemdOn;

          sourceOnlyPrebuiltBinaryPolicy =
            okSourceOnlyErrs == []
            && builtins.length badSourceOnlyErrs > 0
            && !(builtins.elem "ante" sourceOnlySandboxPkgs)
            && builtins.elem "gemini-cli" sourceOnlySandboxPkgs
            && builtins.elem "herdr" sourceOnlySandboxPkgs
            && builtins.elem "kwt" sourceOnlySandboxPkgs
            && sourceOnlySandbox.guestConfig.environment.sessionVariables.AI_AGENT == "gemini";

          facterGpuAutoAndRecoveryWired =
            !(builtins.elem "intel-media-driver" facterAmdExtraPkgs)
            && builtins.elem "libva-vdpau-driver" facterAmdExtraPkgs
            && builtins.elem "intel-media-driver" facterHybridExtraPkgs
            && facterHybridHost.hardware.nvidia.condition == false
            && facterHybridRep.hasFacter == true
            && facterHybridRep.detectedGpuSummary == "hybrid-intel-nvidia"
            && facterHybridRep.isHybridGpu == true
            && facterHybridRep.nvidiaPrimeBusId == "PCI:1:0:0"
            && facterHybridRep.intelPrimeBusId == "PCI:0:2:0"
            && facterPortableIgnoredHost.kikko.host.gomplateBaseContext.hardwareReport.hasFacter == false
            && hasSubstr "hardwareReport" recoveryTmpl
            && hasSubstr "detectedGpuSummary" recoveryTmpl;

          uncachedBuildPreflightAndFallbacks =
            recDefault.sourceBuilds.hasHeavySources == true
            && builtins.elem "source-overlay-bundle" recDefault.sourceBuilds.recommendedTargets
            && !(builtins.elem "guest-source-bundle" recDefault.sourceBuilds.recommendedTargets)
            && builtins.elem "source-overlay-bundle" recOmniSourceOnly.sourceBuilds.recommendedTargets
            && builtins.elem "carp-source" recOmniSourceOnly.sourceBuilds.recommendedTargets
            && !(builtins.elem "jank-source" recOmniSourceOnly.sourceBuilds.recommendedTargets)
            && !(builtins.elem "jolt-source" recOmniSourceOnly.sourceBuilds.recommendedTargets)
            && omniFallbackSpec.kernel == "6.18"
            && omniFallbackSpec.kernelPatches == []
            && omniFallbackSpec.helix.enable == false
            && omniFallbackSpec.languages.carp == false
            && omniFallbackSpec.packagePatches == {}
            && omniFallbackSpec.profileKey != omniNormalSpec.profileKey
            && !(builtins.elem "herdr" fbSandboxPkgs)
            && !(builtins.elem "helix-steel" fbSandboxPkgs)
            && okBootstrapFbErrs == []
            && builtins.length badBootstrapFbKernelErrs > 0
            && builtins.length badBootstrapFbBinaryErrs > 0
            && hasSubstr "--on-uncached-build" installSh
            && hasSubstr "--bootstrap-fast" installSh
            && hasSubstr "check_uncached_heavy_builds" installSh
            && hasSubstr "fallbackStockKernels" installSh
            && hasSubstr "fallbackBinaryFriendly" installSh;

          multiPhaseBootstrapAndHydration =
            projPhase1.host.minimal == true
            && projPhase1.host.kernel == "6.18"
            && projPhase1.host.gpu.driver == "none"
            && projPhase1.host.gpu.prime.enable == false
            && projPhase1.rootfs.enable == false
            && projPhase1.vms == {}
            && projPhase1.appVms == {}
            && !(projPhase1 ? sandboxes)
            && projPhase1.storage.filesystem == "bcachefs"
            && projPhase1.bootstrap.phase == "phase1"
            && projPhase1.bootstrap.extraSubstituters == [ "file:///mnt/usb-cache" ]
            && projStage2a.host.minimal == false
            && projStage2a.host.kernel == "6.18"
            && projStage2a.vms == {}
            && projStage2a.bootstrap.phase == "stage2a-host"
            && projStage2b.host.kernel == "hardened-lts"
            && projStage2b.vms == {}
            && projStage2b.bootstrap.phase == "stage2b-host-full"
            && builtins.length badBootModeErrs > 0
            && builtins.length badBootPhaseErrs > 0
            && builtins.length badBakePhase1Errs > 0
            && phase1HostMod.hardware.enableAllFirmware == false
            && phase1HostMod.hardware.enableRedistributableFirmware == true
            && (phase1HostMod.environment.etc ? "kikko/bootstrap-phase.json")
            && hasSubstr "\"isPhase1\":true" phase1HostMod.environment.etc."kikko/bootstrap-phase.json".text
            && hasSubstr "kikko-hydrate" phase1HostMod.programs.bash.loginShellInit
            && !(hasSubstr "kikko-fido2-broker" phase1HostMod.services.udev.extraRules)
            && builtins.elem "kikko-hydrate" phase1CliPkgs
            && !(builtins.elem "kikko-ctl" phase1CliPkgs)
            && phase1IsoMod.image.baseName.content == "kikko-installer-phase1"
            && phase1IsoMod.isoImage.volumeID == "KIKKO_PHASE1_X86_64"
            && builtins.length (builtins.attrNames vmLib.goldenHostTopologies) == 4
            && goldenAllValid
            && builtins.pathExists ../resources/bin/kikko-hydrate.janet
            && builtins.pathExists ../docs/bootstrap.md
            && hasSubstr "--phase1" installSh
            && hasSubstr "--single-phase" installSh
            && hasSubstr "workstation-phase1" installSh
            && hasSubstr "kikko-phase1-rescue" installSh
            && hasSubstr "bootstrap-state.json" installSh;
        };
      expected = {
        epic2KernelAdvisorMatrixAndDiffs                      = true;
        minimalHostPresetsPwqualityAirgapFirmwareAndMachineId = true;
        portableAutoCpuNvidiaOpenAndBalancedKernel            = true;
        guestInitrdSystemdEnabled                             = true;
        sourceOnlyPrebuiltBinaryPolicy                        = true;
        facterGpuAutoAndRecoveryWired                         = true;
        uncachedBuildPreflightAndFallbacks                    = true;
        multiPhaseBootstrapAndHydration                       = true;
      };
    };

    voidVeteranAuditWave1Gate = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          kconfig = import ../modules/kernel/kconfig.nix { inherit lib; };

          # 1. Path-traversal VM key must throw (previously dead `_` binding in expandKeyedEntryWithRoot)
          badKeyEval = builtins.tryEval (builtins.deepSeq (vmLib.normalizeFleet {
            vmsInput = { "../etc" = guests.sandbox; };
          }) true);

          # 2. `_rawUserConfig` must never leak password hashes into gomplateBaseContext
          secretHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              _rawUserConfig = {
                system = {
                  grubPasswordHash  = "grub.pbkdf2.sha512.10000.deadbeef.cafebabe";
                  adminPasswordHash = "$y$j9T$testsalt$testhashvalue1234567890";
                };
              };
            };
          };
          secretJson = builtins.toJSON secretHostMod.kikko.host.gomplateBaseContext;

          # 3. `host.minimal = true` must render gitPager = "less" (not broken "delta")
          minDotfilesCtx = kikkoHost.mkDotfilesGomplateContext {
            isHost     = true;
            vmGitPager = "less";
          };

          # 4. ZFS + LUKS Stage-1 ordering against cryptsetup.target
          zfsLuksVars = kikkoVars // {
            storage = vmLib.defaultStorageSpec // {
              filesystem      = "zfs";
              encryption      = { mode = "luks"; luksVersion = "luks2"; };
              boot            = { loader = "limine"; layout = "split"; encryption = "none"; };
              unlock          = { policy = "single-prompt"; };
              zfs             = { poolName = "rpool"; hostId = "8425e349"; ashift = 12; };
            };
          };
          zfsLuksKernel = (mkVariantSet zfsLuksVars).kernel;

          # 5. Limine secureBoot + panicOnChecksumMismatch = false rejected cleanly
          badLimineSecBootPlan = vmLib.compileStoragePlan {
            storage = vmLib.defaultStorageSpec // {
              boot = {
                loader     = "limine";
                layout     = "split";
                encryption = "none";
                limine     = { secureBoot = true; panicOnChecksumMismatch = false; };
              };
              unlock = { policy = "single-prompt"; };
            };
          };

          # 6. Balanced kernel uses integrity lockdown (early on in-tree ext4; deferred via kikko-kernel-lockdown on out-of-tree bcachefs)
          balKcfgExt4 = kconfig.mkHostBalancedKconfig { filesystem = "ext4"; };
          balKcfgBch  = kconfig.mkHostBalancedKconfig { filesystem = "bcachefs"; };

          # 7. Guest clip daemon preserves RuntimeDirectory across restarts
          sampleAppCfg = (builtins.head (builtins.attrValues microvmMod.kikko.microvm.appVmProfiles)).guestConfig;
        in {
          vmKeyPathTraversalRejected = !badKeyEval.success;
          rawUserConfigStrippedFromGomplate =
            !(secretHostMod.kikko.host.gomplateBaseContext ? _rawUserConfig)
            && !(hasSubstr "deadbeef" secretJson)
            && !(hasSubstr "testsalt" secretJson);
          minimalHostGitPagerHonored = minDotfilesCtx.gitPager == "less";
          luksDmUdevEnabledInStage1AndStage2 =
            (hostMod.services.lvm.enable.content or hostMod.services.lvm.enable) == true
            && (hostMod.boot.initrd.services.lvm.enable.content or hostMod.boot.initrd.services.lvm.enable) == true;
          pamPreAuthRunsBeforeU2f =
            hostMod.security.pam.services.login.rules.auth.securetty.order < 10900
            && hostMod.security.pam.services.login.rules.auth.faillock-preauth.order < 10900
            && !(hostMod.security.pam.u2f.settings ? nouserok);
          dbusBrokerProcAndDoasRunAsRoot =
            builtins.elem "proc" hostMod.systemd.services.dbus-broker.serviceConfig.SupplementaryGroups
            && builtins.all (r: (r.runAs or "") == "root") hostMod.security.doas.extraRules;
          xdgPortalIncludesGtkFallback =
            builtins.elem "gtk" hostMod.xdg.portal.config.common.default;
          zfsLuksStage1WaitsForCryptsetup =
            builtins.elem "cryptsetup.target" zfsLuksKernel.boot.initrd.systemd.services."zfs-import-rpool".after
            && builtins.elem "cryptsetup.target" zfsLuksKernel.boot.initrd.systemd.services."zfs-import-rpool".requires;
          limineSecBootPanicConflictRejected = badLimineSecBootPlan.errors != [];
          balancedKernelUsesIntegrityLockdown =
            balKcfgExt4.LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY == (lib.mkForce lib.kernel.no)
            && balKcfgExt4.LOCK_DOWN_KERNEL_FORCE_INTEGRITY == lib.kernel.yes
            && balKcfgBch.LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY == (lib.mkForce lib.kernel.no)
            && balKcfgBch.LOCK_DOWN_KERNEL_FORCE_NONE == lib.kernel.yes;
          guestClipPreservesRuntimeDir =
            sampleAppCfg.systemd.services.kikko-guest-clip.content.serviceConfig.RuntimeDirectoryPreserve == "yes";
        };
      expected = {
        vmKeyPathTraversalRejected          = true;
        rawUserConfigStrippedFromGomplate   = true;
        minimalHostGitPagerHonored          = true;
        luksDmUdevEnabledInStage1AndStage2  = true;
        pamPreAuthRunsBeforeU2f             = true;
        dbusBrokerProcAndDoasRunAsRoot      = true;
        xdgPortalIncludesGtkFallback        = true;
        zfsLuksStage1WaitsForCryptsetup     = true;
        limineSecBootPanicConflictRejected  = true;
        balancedKernelUsesIntegrityLockdown = true;
        guestClipPreservesRuntimeDir        = true;
      };
    };

    wave2MaturityGate = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          diskoMod  = import ../modules/storage/disko.nix { inherit lib kikkoVars; pkgs = mockPkgs; };
          luks1DiskoText = diskoMod.disko.devices.disk.main.content.partitions.luks_boot.content.preCreateHook or "";

          # Detached header must reject volatile /dev/nvme0n1 targetDisk
          badDetachedHdrPlan = vmLib.compileStoragePlan {
            storage = vmLib.defaultStorageSpec // {
              targetDisk     = "/dev/nvme0n1";
              detachedHeader = true;
              bootDevice     = "/dev/disk/by-id/usb-Kikko_Boot";
            };
          };

          # Minimal Host kikko-docs closure must omit glow/bat/fzf/chawan
          minHostMod = (mkVariantSet (kikkoVars // {
            host = (kikkoVars.host or {}) // { minimal = true; };
          })).host;
          minDocsPkg = minHostMod.kikko.host.kikkoDocsCli;
          minDocsStr = toString (minDocsPkg.text or "");

          # Desktop Host with windowsKvm = true & isolateVmUids = true creates kikko-win user
          winHostMod = (mkVariantSet (kikkoVars // {
            host = (kikkoVars.host or {}) // { windowsKvm = true; };
            isolateVmUids = true;
          })).host;

          # Guest with remote tailscale uses DynamicUser = true
          remoteSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { r = guests.minimal { domains.remote = true; }; };
            baseVmDict = vmLib.defaultVmDict;
          });
          remoteCfg = (kikkoGuest.mkGuestVmProfile remoteSpec).guestConfig;

          installShSrc     = builtins.readFile ../resources/bin/kikko-install.sh;
          liveUsbShSrc     = builtins.readFile ../bootstrap-liveusb.sh;
          hydrateSrc       = builtins.readFile ../resources/bin/kikko-hydrate.janet;
          vmLaunchSrc      = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          vmToolsSrc       = builtins.readFile ../rust/bins/kikko-vm-cli/src/tools.rs;
          fido2BrokerSrc   = builtins.readFile ../rust/bins/kikko-fido2-broker/src/main.rs;
          vimrcTmpl        = builtins.readFile ../resources/dotfiles/vim/vimrc.tmpl;
          bashrcTmpl       = builtins.readFile ../resources/dotfiles/bash/bashrc.tmpl;
          fishTmpl         = builtins.readFile ../resources/dotfiles/fish/config.fish.tmpl;
          hyprLuaTmpl      = builtins.readFile ../resources/dotfiles/hypr/hyprland.lua.tmpl;
          microvmModSrc    = builtins.readFile ../modules/microvm/default.nix;
        in {
          diskoLuks1StripsPersistentHook =
            hasSubstr "--persistent" luks1DiskoText && hasSubstr "cryptsetup()" luks1DiskoText;
          detachedHeaderRejectsVolatileTargetDisk =
            badDetachedHdrPlan.errors != [];
          installerGuards4KnZfsExportAndNonInteractive =
            hasSubstr "blockdev --getss" installShSrc
            && hasSubstr "zpool export" installShSrc
            && hasSubstr "NON_INTERACTIVE_MODE" installShSrc
            && hasSubstr "umask 0077" liveUsbShSrc;
          hydrateStampsLockAndPrunesGcRoots =
            hasSubstr "flake-lock-sha" hydrateSrc
            && hasSubstr "prune-stale-vm-gcroots!" hydrateSrc
            && hasSubstr "deterministic-nix-error?" hydrateSrc
            && hasSubstr "warn-if-running-kernel-diverges" hydrateSrc;
          hostOwnedCrosvmSocketAndSidecarService =
            hasSubstr "/run/kikko-host-app-" microvmModSrc
            && hasSubstr "--peer-uid" vmToolsSrc
            && hasSubstr "handle_vm_sidecar" vmToolsSrc
            && (hostMod.hjem.users.dev.systemd.services ? "kikko-vm-sidecar@");
          desktopHardeningFcitxMaskNoGbmAndVimClipboard =
            let
              i18nMaskHost = import ../modules/host {
                config    = evalConfig;
                pkgs      = mockPkgs;
                inherit lib;
                kikkoVars = kikkoVars // { i18n = vmLib.normalizeI18nConfig true; };
              };
            in
            !(hostMod.environment.sessionVariables ? GBM_BACKEND)
            && !(builtins.elem "proc" hostMod.users.users.dev.extraGroups)
            && !(hostMod.hjem.users.dev.xdg.config.files ? "autostart/org.fcitx.Fcitx5.desktop")
            && (i18nMaskHost.hjem.users.dev.xdg.config.files ? "autostart/org.fcitx.Fcitx5.desktop")
            && hasSubstr "GPG_TTY" bashrcTmpl
            && hasSubstr "GPG_TTY" fishTmpl
            && !(hasSubstr "KikkoWaylandClipboard" vimrcTmpl)
            && hasSubstr "kikko-hyprland-session.target" hyprLuaTmpl
            && (kikkoCli ? kikkoHyprlandWrapper);
          minimalDocsOmitsInteractiveBloat =
            !(hasSubstr "/bin/glow" minDocsStr)
            && !(hasSubstr "/bin/cha" minDocsStr)
            && !(hasSubstr "/bin/fzf" minDocsStr)
            && !(hasSubstr "/bin/bat" minDocsStr);
          vmRuntimeHardlinksFlockAndWinUidIsolation =
            hasSubstr "fs::hard_link" vmLaunchSrc
            && hasSubstr "flock_lock_file" vmLaunchSrc
            && hasSubstr "\"--readonly\"" vmLaunchSrc
            && (winHostMod.users.users ? kikko-win)
            && ((remoteCfg.systemd.services.kikko-guest-tailscaled.content.serviceConfig.User or "") == "tailscaled");
          fido2CborPinGuardAndFailClosedCid =
            hasSubstr "inspect_client_pin_cbor" fido2BrokerSrc
            && hasSubstr "KIKKO_ALLOW_UNIX_PEER" fido2BrokerSrc;
        };
      expected = {
        diskoLuks1StripsPersistentHook                = true;
        detachedHeaderRejectsVolatileTargetDisk       = true;
        installerGuards4KnZfsExportAndNonInteractive  = true;
        hydrateStampsLockAndPrunesGcRoots             = true;
        hostOwnedCrosvmSocketAndSidecarService        = true;
        desktopHardeningFcitxMaskNoGbmAndVimClipboard = true;
        minimalDocsOmitsInteractiveBloat              = true;
        vmRuntimeHardlinksFlockAndWinUidIsolation     = true;
        fido2CborPinGuardAndFailClosedCid             = true;
      };
    };

    wave3MaturityGate = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          badEnc   = builtins.tryEval (vmLib.validateUserConfig { storage.encryption = "none"; });
          badGpu   = builtins.tryEval (vmLib.validateUserConfig { host.gpu = "nvidia"; });
          badKey   = builtins.tryEval (vmLib.validateUserConfig { storage.diskSizeGB = 500; });
          mergedHost = vmLib.applyHostPreset
            { host = { kernel = "balanced"; gpu = { driver = "amd"; }; }; }
            vmLib.hostPresets.minimal;
          minHostOnlyMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              vms           = { tiny = guests.minimal; };
              normalizedVms = vmLib.normalizeFleet { vmsInput = { tiny = guests.minimal; }; };
            };
          };
          commonPkgNames = map (p: p.pname or "") (minHostOnlyMod.kikko.host.mkCommonPackages mockPkgs);
          guestMinNames  = map (p: p.pname or "") (minHostOnlyMod.kikko.host.mkGuestMinimalPackages mockPkgs);
          appFirefoxCfg  = (builtins.head (builtins.attrValues microvmMod.kikko.microvm.appVmProfiles)).guestConfig;
          kdenlivePkgList =
            let
              vm = builtins.head (vmLib.normalizeAppVms { appVmsInput = { kdenlive = guests.app-kdenlive; }; });
            in vm.extraPackages or [];
          rustOnlyPack = guestMod.kikko.guest.mkNvimPluginPack {
            pkgsSet     = mockPkgs;
            vmLanguages = vmLib.defaultVmDict.languages // { rust = true; };
          };
          tsEntry = (builtins.head (builtins.filter (e: (e.name or "") == "nvim-treesitter") rustOnlyPack.entries)).path;
          kernelsSrc = builtins.readFile ../lib/kernels.nix;
          gomplateSrc = builtins.readFile ../modules/host/gomplate.nix;
          isoSrc = builtins.readFile ../modules/iso/default.nix;
          toolchainsSrc = builtins.readFile ../modules/guest/toolchains.nix;
          hostKcfg = kconfig.hostHardenedKconfig;
        in {
          schemaRejectsTyposAndWrongTypes =
            !badEnc.success && !badGpu.success && !badKey.success;
          applyHostPresetDeepMerges =
            mergedHost.host.minimal == true
            && mergedHost.host.kernel == "balanced"
            && mergedHost.host.gpu.driver == "amd";
          hostQuartetUnconditionalWithoutPrimaryVm =
            !(kikkoVars ? primaryVm)
            && !(builtins.elem "lua" commonPkgNames)
            && !(builtins.elem "lua5_5" commonPkgNames)
            && !(builtins.elem "luajit" commonPkgNames)
            && !(builtins.elem "fennel" commonPkgNames)
            && !(builtins.elem "janet" commonPkgNames)
            && !(builtins.elem "rakudo" commonPkgNames)
            && !(builtins.elem "gomplate" commonPkgNames);
          appVmDietStripsDevBloatAndKitchenSinkDomains =
            appFirefoxCfg.programs.nix-ld.enable == false
            && appFirefoxCfg.services.envfs.enable == false
            && appFirefoxCfg.programs.fish.enable == false
            && !(builtins.elem "janet" guestMinNames)
            && !(guests.app-kdenlive.domains.video or false)
            && builtins.elem "kdePackages.kdenlive" kdenlivePkgList;
          treesitterGrammarsGatedOnEnabledLanguages =
            builtins.elem "ts-grammar-rust" tsEntry.selectedGrammars
            && !(builtins.elem "ts-grammar-fortran" tsEntry.selectedGrammars);
          gomplateRetiredAndPureNixEtc =
            hasSubstr "pkgs.gomplate" gomplateSrc
            && hasSubstr "--missing-key error" gomplateSrc
            && !(builtins.pathExists ../modules/host/templates.nix)
            && !(builtins.pathExists ../scripts/render-tmpl.janet)
            && hasSubstr "pkgs.gomplate" isoSrc;
          kernelRustOffAndStrictConfigErrors =
            hasSubstr "ignoreConfigErrors = false" kernelsSrc
            && (hostKcfg.RUST.content.tristate or "") == "n"
            && (hostKcfg.RUST.content.optional or false) == true
            && hostKcfg.MITIGATION_PAGE_TABLE_ISOLATION == (lib.kernel.option lib.kernel.yes)
            && hostKcfg.BLK_DEV_DM == lib.kernel.module
            && hostKcfg.DM_CRYPT == lib.kernel.module
            && !(hasSubstr "optPkg " toolchainsSrc);
        };
      expected = {
        schemaRejectsTyposAndWrongTypes              = true;
        applyHostPresetDeepMerges                    = true;
        hostQuartetUnconditionalWithoutPrimaryVm     = true;
        appVmDietStripsDevBloatAndKitchenSinkDomains = true;
        treesitterGrammarsGatedOnEnabledLanguages    = true;
        gomplateRetiredAndPureNixEtc                 = true;
        kernelRustOffAndStrictConfigErrors           = true;
      };
    };

    wave4VerificationGate = {
      expr =
        let
          mergedList = lib.mkMerge [ [ 1 2 ] (lib.mkIf false [ 99 ]) (lib.mkIf true [ 3 ]) ];
          mergedSet  = lib.mkMerge [
            { a = lib.mkDefault 1; b = [ "x" ]; }
            (lib.mkIf false { a = lib.mkForce 999; })
            { a = 2; b = [ "y" ]; }
            { a = lib.mkForce 42; }
          ];
          minVar = mkVariantSet (kikkoVars // {
            host = (kikkoVars.host or {}) // { minimal = true; };
          });
          rustOnlyPack = guestMod.kikko.guest.mkNvimPluginPack {
            pkgsSet     = mockPkgs;
            vmLanguages = vmLib.defaultVmDict.languages // { sbcl = true; guile = true; ada = true; hyprland = true; };
          };
          tsEntry = (builtins.head (builtins.filter (e: (e.name or "") == "nvim-treesitter") rustOnlyPack.entries)).path;
        in {
          miniLibMkMergeHandlesListsIfsAndPriorities =
            mergedList == [ 1 2 3 ]
            && mergedSet.a == 42
            && mergedSet.b == [ "x" "y" ];
          variantSetIsolatesHostConfig =
            minVar.config.kikko.host.kikkoDocsCli.text != evalConfig.kikko.host.kikkoDocsCli.text;
          treesitterMapsRealLanguageKeys =
            builtins.elem "ts-grammar-commonlisp" tsEntry.selectedGrammars
            && builtins.elem "ts-grammar-scheme" tsEntry.selectedGrammars
            && builtins.elem "ts-grammar-ada" tsEntry.selectedGrammars
            && builtins.elem "ts-grammar-hyprlang" tsEntry.selectedGrammars
            && builtins.elem "ts-grammar-sql" tsEntry.selectedGrammars;
          guestEtcHostsRegularWritable =
            ((builtins.head (builtins.attrValues microvmMod.kikko.microvm.appVmProfiles)).guestConfig.environment.etc.hosts.mode or "") == "0644";
        };
      expected = {
        miniLibMkMergeHandlesListsIfsAndPriorities = true;
        variantSetIsolatesHostConfig               = true;
        treesitterMapsRealLanguageKeys             = true;
        guestEtcHostsRegularWritable               = true;
      };
    };

    # Phase D & E: Complete static-PIE musl zero-crate Rust rewrite (all 9 binaries) +
    # JSON manifests + `devUser` never-in-`proc` assertion + customizable `system.winVmUser`
    phaseDRustBoundaryRewrite = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          ipcHelpersSrc = builtins.readFile ../pkgs/ipc-helpers.nix;
          cargoLockSrc  = builtins.readFile ../rust/Cargo.lock;
          editorsSrc    = builtins.readFile ../modules/guest/editors.nix;
          vmRuntimeSrc  = builtins.readFile ../modules/cli/vm-runtime.nix;
          rustBins = [
            "kikko-wayland-relay"
            "kikko-serial-hub"
            "kikko-vsock-gate"
            "kikko-fido2-guest"
            "kikko-mcast-join"
            "kikko-fido2-broker"
            "kikko-guest-ipc"
            "kikko-sys-cli"
            "kikko-vm-cli"
          ];
          rustCrates = [ "kikko-sys" "kikko-secbuf" "kikko-json" "kikko-wl-proto" ];
          obsoleteFiles = [
            ../resources/c
            ../rust/crates/kikko-jdn
            ../resources/bin/kikko-fido2-broker.janet
            ../resources/bin/kikko-guest-ipc.janet
            ../resources/bin/kikko-ctl.janet
            ../resources/bin/kikko-doctor.janet
            ../resources/bin/zellij-send-keys.janet
            ../resources/bin/kikko-vm-launch.janet
            ../resources/bin/kikko-vm-tools.janet
            ../resources/bin/kikko-vsock-cli.janet
          ];

          # 1. `devUser` never-in-`proc` runtime NixOS assertion (positive & negative tests)
          procAssertions = builtins.filter (a: hasSubstr "must never belong to the 'proc' group" (a.message or "")) (hostMod.assertions or []);
          badDevProcExtraGroupHost = import ../modules/host {
            config = evalConfig // {
              users = {
                users.${kikkoVars.devUser}.extraGroups = [ "proc" ];
                groups = {};
              };
            };
            pkgs = mockPkgs;
            inherit lib;
            inherit kikkoVars;
          };
          badDevProcMembersHost = import ../modules/host {
            config = evalConfig // {
              users = {
                users = {};
                groups.proc.members = [ kikkoVars.devUser ];
              };
            };
            pkgs = mockPkgs;
            inherit lib;
            inherit kikkoVars;
          };
          badExtraGroupProcAssert = builtins.head (builtins.filter (a: hasSubstr "must never belong to the 'proc' group" (a.message or "")) (badDevProcExtraGroupHost.assertions or []));
          badMembersProcAssert    = builtins.head (builtins.filter (a: hasSubstr "must never belong to the 'proc' group" (a.message or "")) (badDevProcMembersHost.assertions or []));

          # 2. Customizable `system.winVmUser`, `system.winVmUid` (default 20999), & `system.vmUserPrefix`
          defaultWinHost = import ../modules/host {
            config = evalConfig;
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              isolateVmUids = true;
              host = (kikkoVars.host or {}) // { windowsKvm = true; };
            };
          };
          customBoxVms = vmLib.normalizeFleet {
            vmsInput     = kikkoVars.vms;
            baseVmDict   = kikkoVars.defaultVm;
            inherit (userConfig) rootfs;
            vmUserPrefix = "box-";
          };
          customBoxAppVms = vmLib.normalizeAppVms {
            appVmsInput  = kikkoVars.appVms;
            baseVmDict   = kikkoVars.defaultVm;
            inherit (userConfig) rootfs;
            vmUserPrefix = "box-";
          };
          customWinVars = kikkoVars // {
            winVmUser        = "win-sandbox";
            winVmUid         = 21500;
            vmUserPrefix     = "box-";
            isolateVmUids    = true;
            normalizedVms    = customBoxVms;
            normalizedAppVms = customBoxAppVms;
            host             = (kikkoVars.host or {}) // { windowsKvm = true; };
          };
          customWinHost = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = customWinVars;
          };
          # Also verify modules/{host,microvm} fallback normalization respects vmUserPrefix
          customWinHostFallback = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = builtins.removeAttrs customWinVars [ "normalizedVms" "normalizedAppVms" ];
          };
          customWinMicrovm = import ../modules/microvm {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = customWinVars;
          };
          customWinCli = import ../modules/cli {
            config = evalConfig // {
              kikko = evalConfig.kikko // {
                host = customWinHost.kikko.host;
              };
            };
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = customWinVars;
          };
          firstBoxVm      = builtins.head customBoxVms;
          firstBoxAppVm   = builtins.head customBoxAppVms;
          customWinSvcCfg = customWinCli.systemd.services."kikko-win-vm@".content.serviceConfig;
          customHostInit  = customWinHost.systemd.services."kikko-storage-init".script;
          customAppInit   = customWinMicrovm.systemd.services."kikko-app-vm-storage".content.script;
          badWinRoot      = builtins.tryEval (vmLib.validateUserConfig { system.winVmUser = "root"; });
          badWinCollide   = builtins.tryEval (vmLib.validateUserConfig { system.devUser = "dev"; system.winVmUser = "dev"; });
          badWinProc      = builtins.tryEval (vmLib.validateUserConfig { system.winVmUser = "proc"; });
          badWinVmUid     = builtins.tryEval (vmLib.validateUserConfig { system.winVmUser = "kikko-vm-10001"; });
          badWinCustomPfx = builtins.tryEval (vmLib.validateUserConfig { system.vmUserPrefix = "box-"; system.winVmUser = "box-10001"; });
          badWinCustomWs  = builtins.tryEval (vmLib.validateUserConfig { system.vmUserPrefix = "box-"; system.winVmUser = "box-ws"; });
          badWinSyntax    = builtins.tryEval (vmLib.validateUserConfig { system.winVmUser = "BAD USER"; });
          badUidLow       = builtins.tryEval (vmLib.validateUserConfig { system.winVmUid = 959; });
          badUidSandbox   = builtins.tryEval (vmLib.validateUserConfig { system.winVmUid = 10500; });
          badUidApp       = builtins.tryEval (vmLib.validateUserConfig { system.winVmUid = 20050; });
          badUidHigh      = builtins.tryEval (vmLib.validateUserConfig { system.winVmUid = 61000; });
          badUidType      = builtins.tryEval (vmLib.validateUserConfig { system.winVmUid = "20999"; });
          badPfxUpper     = builtins.tryEval (vmLib.validateUserConfig { system.vmUserPrefix = "BAD-"; });
          badPfxEmpty     = builtins.tryEval (vmLib.validateUserConfig { system.vmUserPrefix = ""; });
          badPfxTooLong   = builtins.tryEval (vmLib.validateUserConfig { system.vmUserPrefix = "this-prefix-is-way-too-long-"; });
          badPfxCollideWs = builtins.tryEval (vmLib.validateUserConfig { system.devUser = "box-ws"; system.vmUserPrefix = "box-"; });
          badPfxCollideU  = builtins.tryEval (vmLib.validateUserConfig { system.devUser = "box-10001"; system.vmUserPrefix = "box-"; });
          engBadUidLow    = vmLib.validateStorageAndAuthConfig { winVmUid = 959; };
          engBadPfxUpper  = vmLib.validateStorageAndAuthConfig { vmUserPrefix = "BAD-"; };
          engBadWinCustom = vmLib.validateStorageAndAuthConfig { vmUserPrefix = "box-"; winVmUser = "box-10001"; };
          engBadWinWs     = vmLib.validateStorageAndAuthConfig { vmUserPrefix = "box-"; winVmUser = "box-ws"; };
        in {
          allThirteenRustCratesPresent =
            builtins.pathExists ../rust/Cargo.toml
            && builtins.pathExists ../rust/Cargo.lock
            && hasSubstr "exclude = [\"fuzz\"]" (builtins.readFile ../rust/Cargo.toml)
            && builtins.pathExists ../rust/fuzz/Cargo.toml
            && builtins.pathExists ../rust/fuzz/fuzz_targets/wayland_relay.rs
            && builtins.pathExists ../rust/fuzz/fuzz_targets/fido2_cbor.rs
            && builtins.pathExists ../rust/fuzz/fuzz_targets/vsock_gate_filters.rs
            && lib.all (c: builtins.pathExists (../rust/crates + "/${c}/src/lib.rs")) rustCrates
            && lib.all (b: builtins.pathExists (../rust/bins + "/${b}/src/main.rs")) rustBins;
          singlePinnedLibcCrateOnly =
            builtins.length (lib.splitString "checksum =" cargoLockSrc) == 2
            && builtins.length (lib.splitString "registry+" cargoLockSrc) == 2
            && hasSubstr "name = \"libc\"" cargoLockSrc
            && hasSubstr "bcc35a38544a891a5f7c865aca548a982ccb3b8650a5b06d0fd33a10283c56fc" cargoLockSrc
            && hasSubstr "kikko-cargo-vendor" ipcHelpersSrc;
          obsoleteCAndEmbeddedJanetFilesRemoved =
            lib.all (p: !(builtins.pathExists p)) obsoleteFiles
            && !(builtins.pathExists ../scripts/gen-wl-proto.py)
            && builtins.pathExists ../scripts/gen-wl-proto.janet
            && !(hasSubstr "python3" ipcHelpersSrc)
            && hasSubstr "gen-wl-proto.janet" ipcHelpersSrc
            && !(hasSubstr "janetStaticMusl" ipcHelpersSrc)
            && !(hasSubstr "pkgsStatic.janet" ipcHelpersSrc)
            && !(hasSubstr "kikko-acpi-stop-win-vm" vmRuntimeSrc)
            && hasSubstr "acpiStopWinVm} win %i" vmRuntimeSrc;
          ipcHelpersUsesPkgsStaticOfflineLocked =
            hasSubstr "final.pkgsStatic" ipcHelpersSrc
            && hasSubstr "--offline" ipcHelpersSrc
            && hasSubstr "--locked" ipcHelpersSrc
            && hasSubstr "allowedReferences = []" ipcHelpersSrc
            && hasSubstr "-static-pie" ipcHelpersSrc;
          devUserNeverInProcInvariantEnforced =
            builtins.length procAssertions == 1
            && (builtins.head procAssertions).assertion == true
            && badExtraGroupProcAssert.assertion == false
            && badMembersProcAssert.assertion == false;
          customWinVmUserPropagatesAndValidates =
            defaultWinHost.users.users.kikko-win.uid == 20999
            && defaultWinHost.users.groups.kikko-win.gid == 20999
            && !(customWinHost.users.users ? kikko-win)
            && (customWinHost.users.users ? win-sandbox)
            && customWinHost.users.users.win-sandbox.isSystemUser == true
            && customWinHost.users.users.win-sandbox.uid == 21500
            && customWinHost.users.users.win-sandbox.group == "win-sandbox"
            && (customWinHost.users.groups ? win-sandbox)
            && customWinHost.users.groups.win-sandbox.gid == 21500
            && customWinSvcCfg.User == "win-sandbox"
            && customWinSvcCfg.Group == "win-sandbox"
            && hasSubstr "win-sandbox" customWinCli.kikko.cli.kikkoWinVmCli.text
            && !badWinRoot.success
            && !badWinCollide.success
            && !badWinProc.success
            && !badWinVmUid.success
            && !badWinCustomPfx.success
            && !badWinCustomWs.success
            && !badWinSyntax.success
            && !badUidLow.success
            && !badUidSandbox.success
            && !badUidApp.success
            && !badUidHigh.success
            && !badUidType.success
            && builtins.any (e: hasSubstr "system.winVmUid" e) engBadUidLow
            && builtins.any (e: hasSubstr "system.winVmUser" e) engBadWinCustom
            && builtins.any (e: hasSubstr "system.winVmUser" e) engBadWinWs;
          customVmUserPrefixPropagatesAndValidates =
            firstBoxVm.vmUser == "box-${toString firstBoxVm.vmUid}"
            && firstBoxAppVm.vmUser == "box-${toString firstBoxAppVm.vmUid}"
            && firstBoxVm.profileKey == (builtins.head normalizedDefaultFleet).profileKey
            && (builtins.head customWinHostFallback.kikko.host.normalizedVms).vmUser == firstBoxVm.vmUser
            && (customWinHost.users.groups ? box-ws)
            && !(customWinHost.users.groups ? kikko-vm-ws)
            && (customWinHost.users.users ? ${firstBoxVm.vmUser})
            && (customWinHost.users.users ? ${firstBoxAppVm.vmUser})
            && builtins.elem "box-ws" customWinHost.users.users.${firstBoxVm.vmUser}.extraGroups
            && builtins.any (r: hasSubstr "g:box-ws:x" r) customWinHost.systemd.tmpfiles.rules
            && !(builtins.any (r: hasSubstr "g:kikko-vm-ws:x" r) customWinHost.systemd.tmpfiles.rules)
            && hasSubstr "g:box-ws:x" customHostInit
            && !(hasSubstr "g:kikko-vm-ws:x" customHostInit)
            && hasSubstr "g:box-ws:x" customAppInit
            && !(hasSubstr "g:kikko-vm-ws:x" customAppInit)
            && customWinCli.systemd.services."ai-vm@${firstBoxVm.id}".serviceConfig.User == firstBoxVm.vmUser
            && customWinMicrovm.systemd.services."kikko-app-vm@${firstBoxAppVm.appKey}".serviceConfig.User == firstBoxAppVm.vmUser
            && hasSubstr "\"vmUser\":\"${firstBoxVm.vmUser}\"" customWinCli.environment.etc."kikko/vms/${firstBoxVm.id}.json".text
            && hasSubstr "\"vmUser\":\"${firstBoxAppVm.vmUser}\"" customWinMicrovm.environment.etc."kikko/app-vms/${firstBoxAppVm.appKey}.json".text
            && !badPfxUpper.success
            && !badPfxEmpty.success
            && !badPfxTooLong.success
            && !badPfxCollideWs.success
            && !badPfxCollideU.success
            && builtins.any (e: hasSubstr "system.vmUserPrefix" e) engBadPfxUpper;
          rescriptFullyPurged =
            !(hasSubstr "\"rescript\"" editorsSrc)
            && !(builtins.elem "rescript" vmLib.allLanguageKeys)
            && !(builtins.elem "rescript" vmLib.allLspServerKeys);
        };
      expected = {
        allThirteenRustCratesPresent             = true;
        singlePinnedLibcCrateOnly                = true;
        obsoleteCAndEmbeddedJanetFilesRemoved    = true;
        ipcHelpersUsesPkgsStaticOfflineLocked    = true;
        devUserNeverInProcInvariantEnforced      = true;
        customWinVmUserPropagatesAndValidates    = true;
        customVmUserPrefixPropagatesAndValidates = true;
        rescriptFullyPurged                      = true;
      };
    };

    wave5ASecurityAudit = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          nftSrc      = builtins.readFile ../resources/etc/nftables.conf.tmpl;
          wgFwdSrc    = builtins.readFile ../resources/etc/nftables/wireguard/table/inet/filter/forward/wireguard.nft;
          footSrc     = builtins.readFile ../resources/dotfiles/foot/foot.ini;
          tmuxSrc     = builtins.readFile ../resources/dotfiles/tmux/tmux.conf.tmpl;
          diskoSrc    = builtins.readFile ../modules/storage/disko.nix;
          launchSrc   = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          procUtilSrc = builtins.readFile ../rust/bins/kikko-vm-cli/src/proc_util.rs;
          serHubSrc   = builtins.readFile ../rust/bins/kikko-serial-hub/src/main.rs;
          fidoSrc     = builtins.readFile ../rust/bins/kikko-fido2-broker/src/main.rs;
          fidoGuest   = builtins.readFile ../rust/bins/kikko-fido2-guest/src/main.rs;
          airlockSrc  = builtins.readFile ../rust/bins/kikko-sys-cli/src/airlock.rs;
          netlinkSrc  = builtins.readFile ../rust/bins/kikko-sys-cli/src/netlink.rs;
          menuSrc     = builtins.readFile ../resources/bin/kikko-menu.janet;

          noHostStoreAssertion = lib.findFirst
            (a: hasSubstr "must never mount Host" (a.message or ""))
            null
            (hostMod.assertions or []);
          badHostStoreHost = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              normalizedVms = [
                ((builtins.head kikkoVars.normalizedVms) // {
                  extraShares = [ { hostPath = "/nix/store"; mountPoint = "/mnt/leak"; tag = "leak"; } ];
                })
              ];
            };
          };
          badHostStoreAssertion = lib.findFirst
            (a: hasSubstr "must never mount Host" (a.message or ""))
            null
            (badHostStoreHost.assertions or []);

          trimPlan = vmLib.storage.compileStoragePlan {
            storage = userConfig.storage // { allowDiscards = true; suspendLock = true; };
          };
          trimDisko = import ../modules/storage/disko.nix {
            inherit lib;
            pkgs = mockPkgs;
            kikkoVars = kikkoVars // {
              storage     = userConfig.storage // { allowDiscards = true; suspendLock = true; };
              storagePlan = trimPlan;
            };
          };

          igmpDropIdx   = builtins.stringLength (builtins.head (lib.splitString "ip daddr 224.0.0.167 counter drop" nftSrc));
          igmpAcceptIdx = builtins.stringLength (builtins.head (lib.splitString "ip protocol igmp accept" nftSrc));

          firstVmSc  = hostMod.systemd.services."ai-vm@".serviceConfig;
          firstAppSc = microvmMod.systemd.services."kikko-app-vm@".content.serviceConfig;
          winVmSc    = cliMod.systemd.services."kikko-win-vm@".content.serviceConfig;
        in
        {
          guestNeverMountsHostNixStoreInvariant =
            noHostStoreAssertion != null
            && noHostStoreAssertion.assertion == true
            && badHostStoreAssertion != null
            && badHostStoreAssertion.assertion == false;

          storageTrimTpm2AndNoXtraceSecretLeak =
            defaultStoragePlan.allowDiscards == false
            && defaultStoragePlan.suspendLock == false
            && defaultStoragePlan.unlock.cryptenroll.tpm2Pcrs == "0+7"
            && trimPlan.allowDiscards == true
            && trimPlan.suspendLock == true
            && trimDisko.disko.devices.disk.main.content.partitions.luks_root.content.settings.allowDiscards == true
            && !(hasSubstr "set -x" diskoSrc);

          hostNetworkNftablesNtsMacAndWgPivot =
            hostMod.services.chrony.enableNTS == true
            && (hostMod.environment.etc ? "systemd/network/10-kikko-ether-mac.link")
            && (hostMod.users.users ? "dnscrypt-proxy")
            && hasSubstr "meter ssh_rate_v4" nftSrc
            && hasSubstr "th dport 53 meta skuid != <% .dnscryptUid %> counter drop" nftSrc
            && hasSubstr "destination-unreachable," nftSrc
            && !(hasSubstr "  router-advertisement," nftSrc)
            && !(hasSubstr "  echo-request," nftSrc)
            && !(hasSubstr "reject with icmpx type port-unreachable" nftSrc)
            && igmpDropIdx < igmpAcceptIdx
            && hasSubstr "oifname $INET_INTERFACE" wgFwdSrc;

          vmSandboxPasstVirtiofsdCrosvmAndVncUnix =
            vmLib.defaultVmDict.network.mode == "passt"
            && hasSubstr "--no-map-gw" launchSrc
            && hasSubstr "--map-host-loopback" launchSrc
            && hasSubstr "--sandbox=namespace" launchSrc
            && hasSubstr "--seccomp=kill" launchSrc
            && hasSubstr "--uid-map=:0:" launchSrc
            && hasSubstr "--translate-uid=squash-host:0:" launchSrc
            && !(hasSubstr "--sandbox=none" launchSrc)
            && hasSubstr "pivot-root=" launchSrc
            && !(hasSubstr "--disable-sandbox" launchSrc)
            && hasSubstr "vnc-bridge" (builtins.readFile ../rust/bins/kikko-vm-cli/src/main.rs)
            && hasSubstr "vnc.sock" (builtins.readFile ../modules/cli/vm-runtime.nix)
            && hasSubstr "~@raw-io" (builtins.concatStringsSep " " (firstVmSc.SystemCallFilter or []))
            && hasSubstr "~@raw-io" (builtins.concatStringsSep " " (firstAppSc.SystemCallFilter or []))
            && hasSubstr "~@raw-io" (builtins.concatStringsSep " " (winVmSc.SystemCallFilter or []));

          terminalClipboardSleepAirlockAndFido2Hardening =
            hasSubstr "osc52=disabled" footSrc
            && hasSubstr "set-clipboard off" tmuxSrc
            && hasSubstr "Osc52Filter" serHubSrc
            && hasSubstr "Osc52Filter" procUtilSrc
            && hasSubstr "SO_PEERCRED" serHubSrc
            && hasSubstr "%t/cliphist/db" (hostMod.hjem.users.${kikkoVars.adminUser}.systemd.services.cliphist-text.serviceConfig.ExecStart or "")
            && hasSubstr "cliphist/db" menuSrc
            && (hostMod.systemd.services ? kikko-sleep-airlock)
            && hasSubstr "boottime_ms" airlockSrc
            && hasSubstr "NLM_F_DUMP_INTR" netlinkSrc
            && hasSubstr "inspect_fido_hid_descriptor" fidoSrc
            && hasSubstr "extract_ctap2_rp_id" fidoSrc
            && hasSubstr "CTAPHID_KEEPALIVE" fidoSrc
            && !(hasSubstr "const CTAPHID_LOCK" fidoSrc)
            && hasSubstr "900_000" fidoGuest;
        };
      expected = {
        guestNeverMountsHostNixStoreInvariant           = true;
        storageTrimTpm2AndNoXtraceSecretLeak            = true;
        hostNetworkNftablesNtsMacAndWgPivot             = true;
        vmSandboxPasstVirtiofsdCrosvmAndVncUnix         = true;
        terminalClipboardSleepAirlockAndFido2Hardening  = true;
      };
    };

    wave5BKernelPerfHardenedGentoo = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          kernelsLib = import ../lib/kernels.nix { inherit lib; };
          kcfg       = kconfig.commonHardenedKconfig;
          devFastCfg = kconfig.guestVirtioDevFastKconfig;
          strictCfg  = kconfig.guestVirtioHardenedKconfig;

          # Verify `resolveBaseHardenedLtsPackages` prefers 6.18 over 6.12 (no silent 6.18->6.12 skew)
          mockKernelSet = {
            linuxKernel.packages = {
              linux_6_12_hardened = { tag = "6.12-hardened"; };
            };
            linuxPackages_6_18 = { tag = "6.18-lts"; };
            linuxPackages_6_12 = { tag = "6.12-lts"; };
          };
          resolvedBase = kernelsLib.resolveBaseHardenedLtsPackages mockKernelSet;

          # Verify balanced tier sysctls & powertop gating & doctor expectedLockdown
          balVars = kikkoVars // {
            host = (kikkoVars.host or {}) // { kernel = "balanced"; };
          };
          balKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = balVars;
          };
          balHost = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = balVars;
          };
          balPkgNames = map (p: p.pname or p.name or "") balHost.environment.systemPackages;

          # Verify strictOvercommit + graphene-hardened-light triggers explicit assertion failure
          badOvercommitKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // { strictOvercommit = true; };
          };
          overcommitAssert = lib.findFirst
            (a: hasSubstr "strictOvercommit" (a.message or ""))
            null
            (badOvercommitKernel.assertions or []);

          # Verify Guest dev-fast vs strict kernel split + virtiofs workspaces + zstd -3 SquashFS
          sbVm = builtins.head normalizedDefaultFleet;
          strictSbVm = builtins.head (vmLib.normalizeFleet {
            vmsInput = { strictbox = guests.sandbox [ vmLib.mixins.strictGuestKernel ]; };
            baseVmDict = vmLib.defaultVmDict;
          });
          appVm = builtins.head kikkoVars.normalizedAppVms;
          sbGuestCfg     = (kikkoGuest.mkGuestVmProfile sbVm).guestConfig;
          strictGuestCfg = (kikkoGuest.mkGuestVmProfile strictSbVm).guestConfig;
          appGuestCfg    = (kikkoGuest.mkGuestVmProfile appVm).guestConfig;

          opsRust     = builtins.readFile ../rust/crates/kikko-sys/src/ops.rs;
          storageRust = builtins.readFile ../rust/bins/kikko-sys-cli/src/storage_ops.rs;
          launchRust  = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          relayRust   = builtins.readFile ../rust/bins/kikko-wayland-relay/src/main.rs;
          vgateRust   = builtins.readFile ../rust/bins/kikko-vsock-gate/src/main.rs;
          ipcNix      = builtins.readFile ../pkgs/ipc-helpers.nix;
          guestNix    = builtins.readFile ../modules/guest/default.nix;
        in
        {
          noSilent618SkewAndKconfigPerfFixes =
            resolvedBase.tag == "6.18-lts"
            && kcfg.INIT_ON_ALLOC_DEFAULT_ON == lib.mkForce lib.kernel.no
            && kcfg.INIT_ON_FREE_DEFAULT_ON == lib.kernel.yes
            && kcfg.PAGE_POISONING == lib.mkForce lib.kernel.no
            && kcfg.EDAC == lib.kernel.yes
            && kcfg.X86_USER_SHADOW_STACK == (lib.kernel.option lib.kernel.yes)
            && !(builtins.elem "mce=0" kernelMod.boot.kernelParams)
            && !(builtins.elem "init_on_alloc=1" kernelMod.boot.kernelParams)
            && !(builtins.elem "amd_iommu=on" kernelMod.boot.kernelParams)
            && builtins.elem "init_on_free=1" kernelMod.boot.kernelParams
            && kernelMod.boot.initrd.compressorArgs == [ "-3" "-T0" ]
            && !(builtins.elem "systemd-udev-settle.service" (kernelMod.systemd.services.kikko-kernel-lockdown.after or []))
            && hasSubstr "udevadm settle --timeout=15" kernelMod.systemd.services.kikko-kernel-lockdown.script
            && !(hasSubstr "/sys/kernel/security/lockdown || true" kernelMod.systemd.services.kikko-kernel-lockdown.script);

          sysctlHardenedGentooAndBalancedTierFixes =
            kernelMod.boot.kernel.sysctl."vm.mmap_min_addr".content == 65536
            && kernelMod.boot.kernel.sysctl."vm.max_map_count".content == 1048576
            && kernelMod.boot.kernel.sysctl."net.ipv4.tcp_timestamps".content == 1
            && kernelMod.boot.kernel.sysctl."-net.core.default_qdisc".content == "fq"
            && kernelMod.boot.kernel.sysctl."net.ipv4.tcp_syn_retries".content == 5
            && kernelMod.boot.kernel.sysctl."-kernel.perf_event_paranoid".content == 3
            && balKernel.boot.kernel.sysctl."kernel.kptr_restrict".content == 1
            && balKernel.boot.kernel.sysctl."-kernel.perf_event_paranoid".content == 1
            && hostMod.environment.memoryAllocator.provider == "graphene-hardened-light"
            && overcommitAssert != null
            && overcommitAssert.assertion == false
            && !(builtins.elem "powertop" hostSystemPkgNames)
            && builtins.elem "powertop" balPkgNames
            && hasSubstr "\"expectedLockdown\":\"integrity\"" balHost.environment.etc."kikko/ctl.json".text
            && hasSubstr "integrity lockdown" kernelsLib.hostTierCatalog.balanced.summary;

          guestVirtiofsDevFastSplitAndZstd3 =
            let
              vfsSpec = builtins.head (vmLib.normalizeFleet {
                vmsInput = { vfs = guests.sandbox [ vmLib.mixins.virtiofsWorkspace ]; };
              });
              vfsGuestCfg = (kikkoGuest.mkGuestVmProfile vfsSpec).guestConfig;
            in
            devFastCfg.INIT_ON_FREE_DEFAULT_ON == lib.mkForce lib.kernel.no
            && strictCfg.INIT_ON_FREE_DEFAULT_ON == lib.kernel.yes
            && !(builtins.elem "init_on_free=1" sbGuestCfg.boot.kernelParams)
            && builtins.elem "init_on_free=1" strictGuestCfg.boot.kernelParams
            && builtins.elem "init_on_free=1" appGuestCfg.boot.kernelParams
            && sbGuestCfg.fileSystems."/home/${kikkoVars.devUser}/workspace".fsType == "virtiofs"
            && vfsGuestCfg.fileSystems."/home/${kikkoVars.devUser}/workspace".fsType == "virtiofs"
            && hasSubstr "zstd -Xcompression-level 3" guestNix
            && hasSubstr "virtio-9p-pci" launchRust
            && hasSubstr "vhost-user-fs-pci" launchRust;

          bcachefsCliAbiAssertUdevAndRustPerf =
            !(hasSubstr "BCH_IOCTL_SUBVOLUME_CREATE" opsRust)
            && !(hasSubstr "BchIoctlSubvolume" opsRust)
            && hasSubstr "build_subvol_create_args" storageRust
            && hasSubstr "fsync_dir_regular_files" storageRust
            && hasSubstr "_Static_assert(sizeof(struct uhid_event) == 4380" ipcNix
            && hasSubstr "stage_store_tree" launchRust
            && hasSubstr "data_buf: &mut [u8]" relayRust
            && hasSubstr "HALF_CLOSE_DRAIN_TIMEOUT_MS: u64 = 30_000" vgateRust
            && hasSubstr "ENV{DEVTYPE}==\"disk\"" hostMod.services.udev.extraRules
            && hasSubstr "ACTION==\"add|change\", SUBSYSTEM==\"hidraw\"" hostMod.services.udev.extraRules;
        };
      expected = {
        noSilent618SkewAndKconfigPerfFixes       = true;
        sysctlHardenedGentooAndBalancedTierFixes = true;
        guestVirtiofsDevFastSplitAndZstd3        = true;
        bcachefsCliAbiAssertUdevAndRustPerf      = true;
      };
    };

    # 60. Wave 5C: Desktop, UX, Editor, Zero-Socat, MIME Clipboard & Opt-in Localhost Dev Preview
    wave5CDesktopUxEditors = {
      expr =
        let
          hasSubstr = needle: hay: builtins.length (lib.splitString needle hay) > 1;
          devSudoRule = lib.findFirst (r: builtins.elem kikkoVars.devUser (r.users or [])) null hostMod.security.sudo.extraRules;
          devSudoCmds = map (c: c.command) (devSudoRule.commands or []);
          portalNames = map (p: p.pname or p.name or "") (hostMod.xdg.portal.extraPortals or []);
          footIni     = builtins.readFile ../resources/dotfiles/foot/foot.ini;
          gitCfg      = builtins.readFile ../resources/dotfiles/git/config.tmpl;
          vimrcTmpl   = builtins.readFile ../resources/dotfiles/vim/vimrc.tmpl;
          sattyToml   = builtins.readFile ../resources/dotfiles/satty/config.toml;
          helixCfg    = builtins.readFile ../resources/dotfiles/helix/config.toml;
          nvimOpts    = builtins.readFile ../resources/dotfiles/nvim/fnl/core/options.fnl;
          nvimInit    = builtins.readFile ../resources/dotfiles/nvim/fnl/core/init.fnl.tmpl;
          nvimKeys    = builtins.readFile ../resources/dotfiles/nvim/fnl/core/keymaps.fnl;
          nvimEditor  = builtins.readFile ../resources/dotfiles/nvim/fnl/plugins/editor.fnl;
          brokersNix  = builtins.readFile ../modules/guest/brokers.nix;
          vmRtNix     = builtins.readFile ../modules/cli/vm-runtime.nix;
          themeJanet  = builtins.readFile ../resources/bin/kikko-theme.janet;
          toolsRust   = builtins.readFile ../rust/bins/kikko-vm-cli/src/tools.rs;
          vsockRust   = builtins.readFile ../rust/bins/kikko-vm-cli/src/vsock.rs;
          guestIpcRs  = builtins.readFile ../rust/bins/kikko-guest-ipc/src/main.rs;
          previewApp  = vmLib.normalizeAppVms {
            appVmsInput = { firefox = guests.app-firefox [ (vmLib.mixins.devPreviewPorts [ 3000 8000 ]) ]; };
          };
          badPreview  = builtins.tryEval (builtins.deepSeq (vmLib.normalizeAppVms {
            appVmsInput = { firefox = guests.app-firefox [ (vmLib.mixins.devPreviewPorts [ 22 ]) ]; };
          }) true);
        in
        {
          devScopedVmSudoAndGtkPortal =
            builtins.elem "xdg-desktop-portal-gtk" portalNames
            && !(builtins.elem "wheel" hostMod.users.users.${kikkoVars.devUser}.extraGroups)
            && !(builtins.elem "proc" hostMod.users.users.${kikkoVars.devUser}.extraGroups)
            && builtins.any (c: hasSubstr "systemctl start kikko-app-vm@app-firefox.service" c) devSudoCmds
            && builtins.any (c: hasSubstr "systemctl start ai-vm@${primaryVm.id}.service" c) devSudoCmds
            && !(builtins.any (c: hasSubstr "*" c) devSudoCmds);

          desktopClipboardGitVimColorAndThemes =
            hasSubstr "clipboard-copy=Control+Shift+c XF86Copy Control+Insert" footIni
            && hasSubstr "clipboard-paste=Control+Shift+v XF86Paste Shift+Insert" footIni
            && hasSubstr "primary-paste=Control+Shift+Insert" footIni
            && hasSubstr "path = ~/.config/git/local.gitconfig" gitCfg
            && hasSubstr "[delta \"light\"]" gitCfg
            && builtins.elem "f %h/.gitconfig 0600 - - -" hostMod.systemd.user.tmpfiles.rules
            && !(hasSubstr "KikkoWaylandClipboard" vimrcTmpl)
            && !(hasSubstr "nnoremap m d" vimrcTmpl)
            && !(builtins.pathExists ../resources/dotfiles/zathura)
            && hasSubstr "#ff5555" sattyToml
            && hasSubstr "\"shell.sh\"" themeJanet
            && hasSubstr "\"fish.fish\"" themeJanet
            && hasSubstr "\"theme.yml\"" themeJanet
            && hasSubstr "sync_toggles_lua" kikkoCli.kikkoHyprCli.text
            && !(hasSubstr "lua5_5" kikkoCli.kikkoKeybindingsCli.text)
            && hasSubstr "ENVIRON[\"SEL\"]" kikkoCli.kikkoKeybindingsCli.text;

          zeroSocatMimeClipSidecarAndDevPreview =
            !(hasSubstr "pkgs.socat" brokersNix)
            && !(hasSubstr "pkgs.socat" vmRtNix)
            && hasSubstr "--mode=audio-proxy" brokersNix
            && hasSubstr "--mode=dev-preview" brokersNix
            && hasSubstr "CONFIRM RESET" toolsRust
            && hasSubstr "handle_dev_preview_proxy" vsockRust
            && hasSubstr "PULL_MIME" vsockRust
            && hasSubstr "PULL_MIME" guestIpcRs
            && hasSubstr "handle_audio_proxy" guestIpcRs
            && (builtins.head previewApp).network.devPreviewPorts == [ 3000 8000 ]
            && !badPreview.success;

          guestEditorsFzfOilLocalAndHelixInsertFixed =
            hasSubstr "fzf-lua" nvimKeys
            && hasSubstr "<cmd>Oil<CR>" nvimKeys
            && hasSubstr "kikko-clip" nvimOpts
            && hasSubstr "nvim-local" nvimInit
            && hasSubstr "vim.g.kikko_enable_cutlass" nvimEditor
            && !(hasSubstr "C-h = \":tmux-move-left\"\nC-j" (builtins.elemAt (lib.splitString "[keys.insert]" helixCfg) 1));
        };
      expected = {
        devScopedVmSudoAndGtkPortal                = true;
        desktopClipboardGitVimColorAndThemes       = true;
        zeroSocatMimeClipSidecarAndDevPreview      = true;
        guestEditorsFzfOilLocalAndHelixInsertFixed = true;
      };
    };

    # 31. Wave 5D: Lean Default Diet, 1-VM Calm UX, Gemini/Antigravity Promotion, Opt-In Unfree/Prebuilt/i18n/Shells/Helix & Rails 8 Starter
    wave5DDietGeminiAndRails8 = {
      expr =
        let
          hasSubstr = sub: hay: builtins.length (lib.splitString sub hay) > 1;
          pkgNamesOf = cfg: map (p: p.pname or p.name or "") (cfg.environment.systemPackages or []);
          defaultSandboxCfg = (kikkoGuest.mkGuestVmProfile (builtins.head normalizedDefaultFleet)).guestConfig;
          defaultSandboxPkgs = pkgNamesOf defaultSandboxCfg;

          extraShellsHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = vmLib.defineHost (kikkoVars.host // { extraShells = [ "nushell" "elvish" ]; });
            };
          };
          extraShellsHostPkgs = map (p: p.pname or p.name or "") (extraShellsHostMod.kikko.host.mkCommonPackages mockPkgs);

          unfreeHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // { allowUnfree = true; };
          };

          anteNoPrebuiltSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { ante = guests.sandbox [ vmLib.mixins.ante ]; };
          });
          anteAssertionFailsClosed =
            !(builtins.tryEval (builtins.deepSeq (kikkoGuest.mkGuestVmProfile anteNoPrebuiltSpec).guestConfig.assertions true)).success;

          officeSandboxSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { doc = guests.sandbox [ vmLib.mixins.office ]; };
          });
          officeSandboxPkgs = pkgNamesOf (kikkoGuest.mkGuestVmProfile officeSandboxSpec).guestConfig;

          antigravityAppSpec = builtins.head (vmLib.normalizeAppVms {
            appVmsInput = { antigravity = guests.app-antigravity; };
          });

          anteFnl   = builtins.readFile ../resources/dotfiles/nvim/fnl/plugins/ante.fnl;
          keymaps   = builtins.readFile ../resources/dotfiles/nvim/fnl/core/keymaps.fnl;
          kwtToml   = builtins.readFile ../resources/dotfiles/kwt/config.toml;
          tmuxTmpl  = builtins.readFile ../resources/dotfiles/tmux/tmux.conf.tmpl;
          railsGem  = builtins.readFile ../resources/templates/webdev/rails/Gemfile;
        in
        {
          singleVmCalmWaybarAndLeanSandbox =
            builtins.length normalizedDefaultFleet == 1
            && (builtins.head normalizedDefaultFleet).id == "sandbox"
            && (builtins.head normalizedDefaultFleet).kernel == "hardened-lts"
            && (builtins.head normalizedDefaultFleet).strictGuestKernel == false
            && hasSubstr "SANDBOX" kikkoCli.waybarVmStatusCli.text
            && builtins.elem "gemini-cli" defaultSandboxPkgs
            && !(builtins.elem "ante" defaultSandboxPkgs)
            && !(builtins.elem "helix-steel" defaultSandboxPkgs)
            && !(builtins.elem "typst" defaultSandboxPkgs)
            && !(builtins.elem "tinymist" defaultSandboxPkgs)
            && !(builtins.elem "hyprland-qtutils" defaultSandboxPkgs)
            && !(builtins.elem "boost" defaultSandboxPkgs)
            && builtins.elem "typst" officeSandboxPkgs
            && builtins.elem "tinymist" officeSandboxPkgs;

          freeSourceDefaultsAndOptInHostShells =
            kikkoVars.allowPrebuiltBinaries == false
            && kikkoVars.allowUnfree == false
            && hostMod.nixpkgs.config.allowUnfree == false
            && hostMod.hardware.enableAllFirmware == false
            && hostMod.hardware.enableRedistributableFirmware == true
            && unfreeHostMod.nixpkgs.config.allowUnfree == true
            && unfreeHostMod.hardware.enableAllFirmware == true
            && builtins.length hostMod.environment.shells == 1
            && builtins.length extraShellsHostMod.environment.shells == 3
            && builtins.elem "nushell" extraShellsHostPkgs
            && builtins.elem "elvish" extraShellsHostPkgs
            && !(hostMod.hjem.users.${kikkoVars.devUser}.xdg.config.files ? "nushell/config.nu")
            && (extraShellsHostMod.hjem.users.${kikkoVars.devUser}.xdg.config.files ? "nushell/config.nu");

          geminiAntigravityPromotedAndAnteFailClosed =
            defaultSandboxCfg.environment.sessionVariables.AI_AGENT == "gemini"
            && anteAssertionFailsClosed
            && antigravityAppSpec.appCommand == "antigravity --enable-wayland-ime"
            && builtins.elem "antigravity" antigravityAppSpec.extraPackages
            && hasSubstr "GeminiToggle" anteFnl
            && hasSubstr "nvim_win_hide" anteFnl
            && hasSubstr "<cmd>GeminiToggle<CR>" keymaps
            && hasSubstr "default = \"gemini\"" kwtToml
            && hasSubstr "kwt/gemini" tmuxTmpl;

          rails8HotwireSqliteStarterComplete =
            hasSubstr "sqlite3" railsGem
            && hasSubstr "turbo-rails" railsGem
            && hasSubstr "stimulus-rails" railsGem
            && builtins.pathExists ../resources/templates/webdev/rails/bin/rails
            && builtins.pathExists ../resources/templates/webdev/rails/config/routes.rb
            && builtins.pathExists ../resources/templates/webdev/rails/app/models/note.rb
            && builtins.pathExists ../resources/templates/webdev/rails/app/controllers/notes_controller.rb
            && builtins.pathExists ../resources/templates/webdev/rails/app/views/notes/create.turbo_stream.erb
            && builtins.pathExists ../resources/templates/webdev/rails/app/javascript/controllers/note_form_controller.js
            && builtins.pathExists ../resources/templates/webdev/rails/test/controllers/notes_controller_test.rb;
        };
      expected = {
        singleVmCalmWaybarAndLeanSandbox           = true;
        freeSourceDefaultsAndOptInHostShells       = true;
        geminiAntigravityPromotedAndAnteFailClosed = true;
        rails8HotwireSqliteStarterComplete         = true;
      };
    };

    # 32. Wave 5E: Ephemeral DispVM, Guest `machineId` Parity, Opt-In Hardware Hacking, L2 `tap`, `re-hardware` Kernel & `guests.pentest-hw`
    wave5EPowerCapabilities = {
      expr =
        let
          hasSubstr = sub: hay: builtins.length (lib.splitString sub hay) > 1;
          pkgNamesOf = cfg: map (p: p.pname or p.name or "") (cfg.environment.systemPackages or []);

          # 1. Ephemeral DispVM mode
          dispSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { disp = guests.sandbox [ vmLib.mixins.ephemeral ]; };
          });
          dispCfg = (kikkoGuest.mkGuestVmProfile dispSpec).guestConfig;
          normalSpec = builtins.head normalizedDefaultFleet;
          normalCfg  = (kikkoGuest.mkGuestVmProfile normalSpec).guestConfig;

          # 2. Guest `machineId` parity ("whonix" & custom 32-hex)
          whonixGuestMod = import ../modules/guest {
            config      = evalConfig;
            pkgs        = mockPkgs;
            inherit lib;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            kikkoVars   = kikkoVars // { machineId = "whonix"; };
            hjem        = mockHjem;
          };
          whonixGuestCfg = (whonixGuestMod.kikko.guest.mkGuestVmProfile normalSpec).guestConfig;
          customMid = "0123456789abcdef0123456789abcdef";
          customMidGuestMod = import ../modules/guest {
            config      = evalConfig;
            pkgs        = mockPkgs;
            inherit lib;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            kikkoVars   = kikkoVars // { machineId = customMid; };
            hjem        = mockHjem;
          };
          customMidGuestCfg = (customMidGuestMod.kikko.guest.mkGuestVmProfile normalSpec).guestConfig;

          # 3. Hardware hacking + L2 tap + `re-hardware` kernel + `guests.pentest-hw`
          hwSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = {
              lab = guests.pentest-hw [
                (vmLib.mixins.hardwarePassthrough {
                  usb     = [ "1d50:6089" ];
                  serial  = [ "/dev/ttyUSB0" ];
                  vfioPci = [ "0000:03:00.0" ];
                })
                (vmLib.mixins.tapNetwork { tapIface = "tap-lab0"; tapBridge = "br-lab"; })
              ];
            };
          });
          hwGuestCfg = (kikkoGuest.mkGuestVmProfile hwSpec).guestConfig;
          hwGuestPkgs = pkgNamesOf hwGuestCfg;
          hwPyDrv = lib.findFirst (p: (p.pname or p.name or "") == "python3-with-packages") null hwGuestCfg.environment.systemPackages;
          hwPyNames = if hwPyDrv != null then map (p: p.pname or p.name or "") (hwPyDrv.envPackages or []) else [];

          hwCliMod = import ../modules/cli {
            config = evalConfig // {
              kikko = evalConfig.kikko // {
                host = evalConfig.kikko.host // {
                  normalizedVms = [ hwSpec ];
                  vmIds         = [ hwSpec.id ];
                };
                guest = evalConfig.kikko.guest // {
                  uniqueVmProfiles = evalConfig.kikko.guest.uniqueVmProfiles // {
                    ${hwSpec.profileKey} = kikkoGuest.mkGuestVmProfile hwSpec;
                  };
                };
              };
            };
            pkgs = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              vms           = { lab = guests.pentest-hw; };
              normalizedVms = [ hwSpec ];
              vmIds         = [ hwSpec.id ];
            };
          };
          hwDropin  = hwCliMod.systemd.services."ai-vm@lab".serviceConfig;
          hwManifest = hwCliMod.environment.etc."kikko/vms/lab.json".text;
          reHwKcfg  = kconfig.guestReHardwareKconfig;
          reHwRec   = vmLib.kernels.recommendForConfig (kikkoVars // { normalizedVms = [ hwSpec ]; });

          badUsb    = builtins.tryEval (builtins.deepSeq (vmLib.normalizeFleet { vmsInput = { b = guests.sandbox [ (vmLib.mixins.hardwarePassthrough { usb = [ "not-usb" ]; }) ]; }; }) true);
          badSerial = builtins.tryEval (builtins.deepSeq (vmLib.normalizeFleet { vmsInput = { b = guests.sandbox [ (vmLib.mixins.hardwarePassthrough { serial = [ "/dev/mem" ]; }) ]; }; }) true);
          badVfio   = builtins.tryEval (builtins.deepSeq (vmLib.normalizeFleet { vmsInput = { b = guests.sandbox [ (vmLib.mixins.hardwarePassthrough { vfioPci = [ "0000:99:99.9" ]; }) ]; }; }) true);
          badTapApp = builtins.tryEval (builtins.deepSeq (vmLib.normalizeAppVms { appVmsInput = { b = guests.app-firefox [ { hypervisor = "crosvm"; } (vmLib.mixins.tapNetwork { tapIface = "tap0"; }) ]; }; }) true);
          launchRs  = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
        in
        {
          ephemeralDispVmZeroDiskAndSwap =
            dispSpec.ephemeral == true
            && dispSpec.swapFileGiB == 0
            && dispSpec.profileKey != normalSpec.profileKey
            && dispCfg.fileSystems."/".fsType == "tmpfs"
            && dispCfg.fileSystems."/nix/.rw-store".fsType == "tmpfs"
            && dispCfg.swapDevices == []
            && (dispCfg.boot.initrd.systemd.services ? kikko-ephemeral-rw-store)
            && builtins.elem "sysroot-nix-.rw\\x2dstore.mount" dispCfg.boot.initrd.systemd.services.kikko-ephemeral-rw-store.requires
            && kconfig.guestVirtioHardenedKconfig.TMPFS_XATTR == lib.kernel.yes
            && kconfig.clangCfiKconfig.CFI == lib.kernel.yes
            && kconfig.clangCfiKconfig.LTO_CLANG_THIN == lib.kernel.yes
            && hasSubstr "kikko.ephemeral=1" launchRs
            && hasSubstr "\"--dns-forward\"" launchRs;

          guestMachineIdParity =
            !(normalCfg.environment.etc ? "machine-id")
            && whonixGuestCfg.environment.etc."machine-id".text == "b08dfa6083e7567a1921a715000001fb\n"
            && whonixGuestCfg.boot.initrd.systemd.contents."/etc/machine-id".text == "b08dfa6083e7567a1921a715000001fb\n"
            && customMidGuestCfg.environment.etc."machine-id".text == "${customMid}\n"
            && customMidGuestCfg.boot.initrd.systemd.contents."/etc/machine-id".text == "${customMid}\n";

          reHardwareKernelPentestToolsAndScopedDropin =
            hwSpec.kernel == "re-hardware"
            && hwSpec.network.mode == "tap"
            && hwSpec.network.tapIface == "tap-lab0"
            && builtins.elem "kernel-guest-re-hardware" reHwRec.guests.matrixTargets
            && reHwKcfg.USB_SUPPORT == lib.mkForce lib.kernel.yes
            && reHwKcfg.USB_XHCI_HCD == lib.mkForce lib.kernel.yes
            && reHwKcfg.USB_SERIAL == lib.mkForce lib.kernel.module
            && reHwKcfg.MAC80211 == lib.mkForce lib.kernel.module
            && reHwKcfg.CAN == lib.kernel.module
            && reHwKcfg.KPROBES == lib.mkForce lib.kernel.yes
            && reHwKcfg.FTRACE == lib.mkForce lib.kernel.yes
            && reHwKcfg.DEBUG_FS == lib.mkForce lib.kernel.yes
            && reHwKcfg.USERFAULTFD == lib.mkForce lib.kernel.yes
            && reHwKcfg.ETHERNET == lib.mkForce lib.kernel.yes
            && reHwKcfg.LOCK_DOWN_KERNEL_FORCE_NONE == lib.mkForce lib.kernel.yes
            && !(builtins.elem "lockdown=integrity" hwGuestCfg.boot.kernelParams)
            && !(builtins.elem "lockdown=confidentiality" hwGuestCfg.boot.kernelParams)
            && lib.all (p: builtins.elem p hwGuestPkgs) [ "aflplusplus" "checksec" "one_gadget" "ropgadget" "tcpdump" "wireshark-cli" ]
            && lib.all (p: builtins.elem p hwPyNames) [ "python3-pwntools" "python3-ropper" "python3-scapy" "python3-impacket" ]
            && !(builtins.elem "/dev/net/tun rw" hostMod.systemd.services."ai-vm@".serviceConfig.DeviceAllow)
            && !(builtins.elem "/dev/net/tun rw" microvmMod.systemd.services."kikko-app-vm@".content.serviceConfig.DeviceAllow)
            && builtins.elem "/dev/net/tun rw" hwDropin.DeviceAllow
            && builtins.elem "char-usb_device rw" hwDropin.DeviceAllow
            && builtins.elem "/dev/ttyUSB0 rw" hwDropin.DeviceAllow
            && builtins.elem "/dev/vfio/vfio rw" hwDropin.DeviceAllow
            && builtins.elem "-/dev/bus/usb" hwDropin.BindPaths
            && builtins.elem "-/dev/ttyUSB0" hwDropin.BindPaths
            && builtins.elem "-/dev/vfio" hwDropin.BindPaths
            && hwDropin.LimitMEMLOCK == "infinity"
            && hasSubstr "\"tapIface\":\"tap-lab0\"" hwManifest
            && hasSubstr "\"hwUsb\":[\"1d50:6089\"]" hwManifest
            && hasSubstr "tap,id=net0,ifname=tap-lab0,script=no,downscript=no" hwManifest
            && !badUsb.success
            && !badSerial.success
            && !badVfio.success
            && !badTapApp.success;
        };
      expected = {
        ephemeralDispVmZeroDiskAndSwap              = true;
        guestMachineIdParity                        = true;
        reHardwareKernelPentestToolsAndScopedDropin = true;
      };
    };

    # 33. Wave 5F: VirtIO-FS Default (`9p` Opt-In), Host Lua/ImageMagick Prune & Full Closure of Linus/Greg-KH/DHH/DefCon Critiques
    wave5FAllCritiquesClosure = {
      expr =
        let
          hasSubstr = needle: hay: builtins.length (lib.splitString needle hay) > 1;
          vmRuntimeJson = builtins.fromJSON hostMod.environment.etc."kikko/vm-runtime.json".text;
          ninepHostMod = import ../modules/host {
            config = evalConfig;
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              vms           = { sandbox = guests.sandbox [ vmLib.mixins.ninepWorkspace ]; };
              normalizedVms = vmLib.normalizeFleet {
                vmsInput = { sandbox = guests.sandbox [ vmLib.mixins.ninepWorkspace ]; };
              };
              appVms           = {};
              normalizedAppVms = [];
            };
          };
          ninepRuntimeJson = builtins.fromJSON ninepHostMod.environment.etc."kikko/vm-runtime.json".text;
          airgapVars = kikkoVars // {
            vms           = { sandbox = guests.sandbox [ vmLib.mixins.offline vmLib.mixins.ninepWorkspace ]; };
            normalizedVms = vmLib.normalizeFleet {
              vmsInput = { sandbox = guests.sandbox [ vmLib.mixins.offline vmLib.mixins.ninepWorkspace ]; };
            };
          };
          airgapCliMod = import ../modules/cli {
            config = evalConfig // {
              kikko = evalConfig.kikko // {
                host = evalConfig.kikko.host // {
                  normalizedVms = airgapVars.normalizedVms;
                  vmIds         = [ "sandbox" ];
                };
              };
            };
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = airgapVars;
          };

          smtOffKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = vmLib.defineHost (kikkoVars.host // { disableSmt = false; });
            };
          };
          smtOnKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = vmLib.defineHost (kikkoVars.host // { disableSmt = true; });
            };
          };
          meiOnKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = vmLib.defineHost (kikkoVars.host // { enableIntelMei = true; });
            };
          };
          meiKcfg = kconfig.mkHostHardenedKconfig { enableIntelMei = true; };
          defKcfg = kconfig.hostHardenedKconfig;

          ugSlirpHostMod = import ../modules/host {
            config = evalConfig;
            pkgs   = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = vmLib.defineHost (kikkoVars.host // {
                usbGuard = {
                  enable               = true;
                  presentDevicePolicy  = "allow";
                  implicitPolicyTarget = "block";
                  rules                = "allow id 1d6b:0002";
                };
              });
              vms = { legacy = guests.sandbox [ { network.mode = "slirp"; } ]; };
              normalizedVms = vmLib.normalizeFleet {
                vmsInput = { legacy = guests.sandbox [ { network.mode = "slirp"; } ]; };
              };
            };
          };

          nftTmplSrc   = builtins.readFile ../resources/etc/nftables.conf.tmpl;
          gomplateNix  = builtins.readFile ../modules/host/gomplate.nix;
          desktopNix   = builtins.readFile ../modules/host/desktop.nix;
          cliDeskNix   = builtins.readFile ../modules/cli/desktop.nix;
          themeJanet   = builtins.readFile ../resources/bin/kikko-theme.janet;
          menuJanet    = builtins.readFile ../resources/bin/kikko-menu.janet;
          launchRs     = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          procUtilRs   = builtins.readFile ../rust/bins/kikko-vm-cli/src/proc_util.rs;
          vgateRs      = builtins.readFile ../rust/bins/kikko-vsock-gate/src/main.rs;
          guestIpcRs   = builtins.readFile ../rust/bins/kikko-guest-ipc/src/main.rs;
          storageRs    = builtins.readFile ../rust/bins/kikko-sys-cli/src/storage_ops.rs;
          ctlRs        = builtins.readFile ../rust/bins/kikko-sys-cli/src/ctl.rs;
          doctorRs     = builtins.readFile ../rust/bins/kikko-sys-cli/src/doctor.rs;
          kernelNix    = builtins.readFile ../modules/kernel/default.nix;
          kconfigNix   = builtins.readFile ../modules/kernel/kconfig.nix;
          hostDocsNix  = builtins.readFile ../modules/host/docs.nix;
        in
        {
          virtiofsOptInAnd9pDefault =
            vmRuntimeJson.bins.virtiofsd != ""
            && ninepRuntimeJson.bins.virtiofsd == ""
            && primaryVm.network.mode == "passt"
            && hostMod.warnings == []
            && !(builtins.elem "~@mount" hostMod.systemd.services."ai-vm@".serviceConfig.SystemCallFilter)
            && !(builtins.elem "~@mount" microvmMod.systemd.services."kikko-app-vm@".content.serviceConfig.SystemCallFilter)
            && !(cliMod.systemd.services."ai-vm@sandbox".serviceConfig ? SystemCallFilter)
            && builtins.elem "~@mount" airgapCliMod.systemd.services."ai-vm@sandbox".serviceConfig.SystemCallFilter
            && !(microvmMod.systemd.services."kikko-app-vm@app-firefox".serviceConfig ? SystemCallFilter)
            && primaryVm.workspaceBackend == "virtiofs";

          hostPrunedLuaAndImageMagick =
            !(builtins.elem "lua" commonPkgNames)
            && !(builtins.elem "lua5_5" commonPkgNames)
            && !(builtins.elem "luajit" commonPkgNames)
            && !(builtins.elem "fennel" commonPkgNames)
            && !(builtins.elem "imagemagick" hostSystemPkgNames)
            && !(hasSubstr "pkgs.imagemagick" desktopNix)
            && !(hasSubstr "pkgs.imagemagick" cliDeskNix)
            && !(hasSubstr "render-theme-wallpaper-png" themeJanet)
            && hasSubstr "swaybgLauncher" desktopNix
            && !(hasSubstr "KIKKO_MAGICK_BIN" themeJanet);

          linusItemsClosed =
            builtins.elem "l1tf=flush" smtOffKernel.boot.kernelParams
            && !(builtins.elem "l1tf=full" smtOffKernel.boot.kernelParams)
            && !(builtins.elem "l1tf=full,force" smtOffKernel.boot.kernelParams)
            && builtins.elem "l1tf=full,force" smtOnKernel.boot.kernelParams
            && hasSubstr "FicloneFirst" launchRs
            && hasSubstr "else if cmd == \"SYNC\"" guestIpcRs
            && hasSubstr "pub fn guest_vsock_sync" storageRs
            && hasSubstr "open_verified_ctrl_sock_dir(&sock.to_string_lossy())" storageRs
            && hasSubstr "guest_vsock_sync(" ctlRs
            && hasSubstr "CHLD_PENDING" vgateRs
            && hasSubstr "wait_path_inotify" ctlRs
            && hasSubstr "SUPERVISE_WAKE_FD" procUtilRs
            && !(hasSubstr "Duration::from_millis(200)" procUtilRs)
            && !(hasSubstr "\"6.6\": Stock Linux 6.6" kernelNix)
            && !(hasSubstr "systemd-udev-settle.service" kconfigNix)
            && hasSubstr "enabledLanguagesCsv = \"(none on Host)\"" hostDocsNix;

          gregKhDhhAndDefconClosed =
            defKcfg.IOSCHED_BFQ == lib.kernel.option lib.kernel.yes
            && defKcfg.INTEL_MEI == lib.mkForce lib.kernel.no
            && meiKcfg.INTEL_MEI == lib.kernel.yes
            && meiKcfg.INTEL_MEI_ME == lib.kernel.module
            && hasSubstr "blacklist mei_me" smtOffKernel.boot.extraModprobeConfig
            && !(hasSubstr "blacklist mei_me" meiOnKernel.boot.extraModprobeConfig)
            && ugSlirpHostMod.services.usbguard.content.enable == true
            && ugSlirpHostMod.services.usbguard.content.dbus.enable == false
            && builtins.any (w: hasSubstr "network.mode = \"slirp\"" w) ugSlirpHostMod.warnings
            && hasSubstr "meta skuid { 10000-20699, <% .winVmUid %> } ip daddr { 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255 } counter drop" nftTmplSrc
            && hasSubstr "ip6 daddr { fc00::/7, fe80::/10, ff00::/8 } counter drop" nftTmplSrc
            && hasSubstr "renderGomplateTree" gomplateNix
            && kikkoHost.etcGomplateContext.blockVmLanEgress == true
            && kikkoHost.etcGomplateContext.isolateVmUids == true
            && hasSubstr "hyprlock-active?" menuJanet
            && hasSubstr "RLIMIT_MEMLOCK" doctorRs;
        };
      expected = {
        virtiofsOptInAnd9pDefault   = true;
        hostPrunedLuaAndImageMagick = true;
        linusItemsClosed            = true;
        gregKhDhhAndDefconClosed    = true;
      };
    };

    # 34. Wave 5G: Round-2 Deep-Audit Closure (FIDO2 Canonical CBOR, Per-VM `/nix/store`, Windows `passt`,
    #     nftables Loopback/CGNAT/UID Isolation, Hardware Passthrough/VFIO/TAP, Strict Clang-CFI & Host Pruning)
    wave5GAllRound2CritiquesClosure = {
      expr =
        let
          hasSubstr = needle: hay: builtins.length (lib.splitString needle hay) > 1;
          fidoRs     = builtins.readFile ../rust/bins/kikko-fido2-broker/src/main.rs;
          launchRs   = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          storageRs  = builtins.readFile ../rust/bins/kikko-sys-cli/src/storage_ops.rs;
          ctlRs      = builtins.readFile ../rust/bins/kikko-sys-cli/src/ctl.rs;
          winScript  = (import ../modules/cli {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // { host = kikkoVars.host // { windowsKvm = true; }; };
          }).kikko.cli.startWindowsKvmInstance.text;
          winHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // { host = kikkoVars.host // { windowsKvm = true; }; };
          };
          winRuntimeJson = builtins.fromJSON winHostMod.environment.etc."kikko/vm-runtime.json".text;

          nftTmpl      = builtins.readFile ../resources/etc/nftables.conf.tmpl;
          nftNormalOut = builtins.elemAt (lib.splitString "type filter hook output priority 0; policy accept;" nftTmpl) 1;
          estabIdx     = builtins.stringLength (builtins.head (lib.splitString "oifname \"lo\" ct state { established, related } accept" nftNormalOut));
          loDnsIdx     = builtins.stringLength (builtins.head (lib.splitString "oifname \"lo\" meta skuid { 10000-20699, <% .winVmUid %> } ip daddr 127.0.0.1" nftNormalOut));
          loDropIdx    = builtins.stringLength (builtins.head (lib.splitString "oifname \"lo\" meta skuid { 10000-20699, <% .winVmUid %> } counter drop" nftNormalOut));

          # Hardware passthrough (USB, serial, VFIO) + re-hardware Guest
          hwSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = {
              lab = guests.pentest-hw [
                (vmLib.mixins.hardwarePassthrough {
                  usb     = [ "1d50:6089" ];
                  serial  = [ "/dev/ttyUSB0" ];
                  vfioPci = [ "0000:03:00.0" ];
                })
                (vmLib.mixins.tapNetwork { tapIface = "tap-lab0"; tapBridge = "br-lab"; })
              ];
            };
          });
          hwHostVars = kikkoVars // {
            vms           = { lab = guests.pentest-hw; };
            normalizedVms = [ hwSpec ];
            vmIds         = [ "lab" ];
          };
          hwHostMod   = import ../modules/host { config = evalConfig; pkgs = mockPkgs; inherit lib; kikkoVars = hwHostVars; };
          hwKernelMod = import ../modules/kernel { config = evalConfig; pkgs = mockPkgs; inherit lib; kikkoVars = hwHostVars; };
          hwGuestCfg  = (kikkoGuest.mkGuestVmProfile hwSpec).guestConfig;

          # Clang-CFI + out-of-tree kmod (bcachefs) assertion must fail closed; in-tree default btrfs passes
          cfiBchKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host    = kikkoVars.host // { kernelToolchain = "clang-cfi"; };
              storage = userConfig.storage // { filesystem = "bcachefs"; };
            };
          };
          cfiBtrfsKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // { kernelToolchain = "clang-cfi"; };
            };
          };
          cfiAssertion = lib.findFirst
            (a: hasSubstr "clang-cfi" (a.message or ""))
            null
            (cfiBchKernel.assertions or []);
          cfiBtrfsAssertion = lib.findFirst
            (a: hasSubstr "clang-cfi" (a.message or ""))
            null
            (cfiBtrfsKernel.assertions or []);
          balKernelMod = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // { host = kikkoVars.host // { kernel = "balanced"; }; };
          };
          stockKernelMod = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // { host = kikkoVars.host // { kernel = "6.18"; }; };
          };

          # Opt-in kernel Rust + Thunderbolt opt-out + kernel advisor parity + hardenedKernel mixin
          rustKcfgOn  = kconfig.mkHostHardenedKconfig { enableKernelRust = true; };
          rustKcfgOff = kconfig.hostHardenedKconfig;
          tbKcfgOff   = kconfig.mkHostHardenedKconfig { disableThunderbolt = true; };
          recMeiOn    = vmLib.kernels.recommendForConfig (kikkoVars // {
            host = kikkoVars.host // { enableIntelMei = true; };
          });
          recRustOn   = vmLib.kernels.recommendForConfig (kikkoVars // {
            host = kikkoVars.host // { enableKernelRust = true; };
          });
          hardenedMixinVm = builtins.head (vmLib.normalizeFleet {
            vmsInput = { h = guests.sandbox [ vmLib.mixins.hardenedKernel ]; };
          });

          # Editor init load order, Rails README, Guest clip MEMLOCK & pruned Host tools
          nvimInitTmpl     = builtins.readFile ../resources/dotfiles/nvim/fnl/core/init.fnl.tmpl;
          localIdx         = builtins.stringLength (builtins.head (lib.splitString "nvim-local/init.lua" nvimInitTmpl));
          pluginsIdx       = builtins.stringLength (builtins.head (lib.splitString "(require :plugins.init)" nvimInitTmpl));
          railsReadme      = builtins.readFile ../resources/templates/webdev/rails/README.md;
          sampleGuestCfg   = (kikkoGuest.mkGuestVmProfile primaryVm).guestConfig;
          prunedHostTools  = [
            "ast-grep" "bubblewrap" "chawan" "groff" "proxychains-ng" "scdoc"
            "shellcheck" "socat" "sqlite-interactive" "strace" "texinfo" "watchexec"
          ];
          sandboxManifest = builtins.fromJSON cliMod.environment.etc."kikko/vms/sandbox.json".text;
          appManifest     = builtins.fromJSON microvmMod.environment.etc."kikko/app-vms/app-firefox.json".text;
        in
        {
          fido2CanonicalCborAndFailClosedLock =
            hasSubstr "CTAP2_ERR_INVALID_CBOR" fidoRs
            && hasSubstr "seen_keys" fidoRs
            && hasSubstr "seen_rp_keys" fidoRs
            && hasSubstr "LockResult::Unavailable | LockResult::Busy => false" fidoRs
            && hasSubstr "} else if hid_lock.is_some() {" fidoRs
            && !(hasSubstr "LockResult::Unavailable => true" fidoRs);

          windowsKvmPasstAndNftablesLoopbackCgnat =
            hasSubstr "/bin/passt" winScript
            && hasSubstr "--map-host-loopback none" winScript
            && hasSubstr "export PATH=" winScript
            && hasSubstr "--no-dns --no-gw" winScript
            && !(hasSubstr "--outbound 127.0.0.1" winScript)
            && !(hasSubstr "-nic \"user," winScript)
            && winRuntimeJson.bins.passt != ""
            && estabIdx < loDnsIdx
            && loDropIdx > loDnsIdx
            && hasSubstr "100.64.0.0/10" nftTmpl
            && hasSubstr "224.0.0.0/4, 255.255.255.255" nftTmpl
            && hasSubstr "meta skuid != { 10000-20699, <% .winVmUid %> } tcp dport @app_tcp_allowed_ports accept" nftTmpl
            && hasSubstr "meta skuid { <% .lanAppVmUidsCsv %> } tcp dport @app_tcp_allowed_ports accept" nftTmpl;

          perVmMinimalNixStoreIsolation =
            !(builtins.elem "/nix/store" (hostMod.systemd.services."ai-vm@".serviceConfig.BindReadOnlyPaths or []))
            && !(builtins.elem "/nix/store" (microvmMod.systemd.services."kikko-app-vm@".content.serviceConfig.BindReadOnlyPaths or []))
            && !(builtins.elem "/nix/store" (cliMod.systemd.services."kikko-win-vm@".content.serviceConfig.BindReadOnlyPaths or []))
            && builtins.elem "/nix/.kikko-vmm-stores/sandbox-sandbox:/nix/store" cliMod.systemd.services."ai-vm@sandbox".serviceConfig.BindReadOnlyPaths
            && builtins.elem "/nix/.kikko-vmm-stores/app-app-firefox:/nix/store" microvmMod.systemd.services."kikko-app-vm@app-firefox".serviceConfig.BindReadOnlyPaths
            && builtins.elem "/nix/.kikko-vmm-stores/win-%i:/nix/store" cliMod.systemd.services."kikko-win-vm@".content.serviceConfig.BindReadOnlyPaths
            && (sandboxManifest.vmmClosurePaths or "") != ""
            && (appManifest.vmmClosurePaths or "") != ""
            && hasSubstr "stage_store_symlink_chain_under" launchRs
            && hasSubstr "/etc/localtime" launchRs
            && hasSubstr "hv == \"qemu-kvm\" || hv == \"microvm\"" (builtins.readFile ../modules/microvm/default.nix)
            && hasSubstr "ln -s \"\${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli\" \"$out\"" (builtins.readFile ../modules/cli/vm-runtime.nix);

          hardwarePassthroughTapVfioAndReHardwareFixed =
            hasSubstr "1d50" hwHostMod.services.udev.extraRules
            && hasSubstr "ENV{DEVTYPE}==\"usb_device\"" hwHostMod.services.udev.extraRules
            && hasSubstr "$devnode" hwHostMod.services.udev.extraRules
            && !(hasSubstr "/dev/%k" hwHostMod.services.udev.extraRules)
            && hasSubstr "ttyUSB0" hwHostMod.services.udev.extraRules
            && hasSubstr "setfacl" hwHostMod.services.udev.extraRules
            && builtins.elem "vfio_pci" hwHostMod.boot.kernelModules
            && hwKernelMod.kikko.kernel.hostHardenedKconfig.VFIO_PCI == lib.kernel.module
            && kconfig.guestReHardwareKconfig.RT2800USB_RT53XX == lib.mkForce (lib.kernel.option lib.kernel.yes)
            && hasSubstr "prepare_tap_interface" launchRs
            && hasSubstr "prepare_vfio_acls" launchRs
            && hwGuestCfg.hardware.enableRedistributableFirmware.content.content == true;

          kernelClangCfiMsrRustThunderboltAndMixinFixed =
            kconfig.clangCfiKconfig.LTO_NONE == lib.mkForce lib.kernel.no
            && kconfig.clangCfiKconfig.LTO_CLANG_THIN == lib.kernel.yes
            && kconfig.clangCfiKconfig.CFI == lib.kernel.yes
            && cfiAssertion != null
            && cfiAssertion.assertion == false
            && cfiBtrfsAssertion != null
            && cfiBtrfsAssertion.assertion == true
            && hasSubstr "blacklist msr" kernelMod.boot.extraModprobeConfig
            && !(hasSubstr "blacklist msr" balKernelMod.boot.extraModprobeConfig)
            && !(hasSubstr "blacklist msr" stockKernelMod.boot.extraModprobeConfig)
            && kikkoVars.disableThunderbolt == false
            && rustKcfgOff.USB4 == lib.kernel.module
            && tbKcfgOff.USB4 == lib.mkForce lib.kernel.no
            && kikkoVars.host.enableKernelRust == false
            && rustKcfgOn.RUST == lib.mkForce lib.kernel.yes
            && !(rustKcfgOn ? DRM_NOVA)
            && recMeiOn.host.matrixTarget == null
            && recRustOn.host.matrixTarget == null
            && hardenedMixinVm.strictGuestKernel == true
            && !(builtins.elem "init_on_alloc=1" hardenedMixinVm.extraKernelParams)
            && !(builtins.elem "lockdown=confidentiality" hardenedMixinVm.extraKernelParams);

          hostPrunedCrosvmFsyncClipMemlockNvimAndRailsFixed =
            builtins.all (p: !(builtins.elem p commonPkgNames)) prunedHostTools
            && hasSubstr "fsync_dir_path" storageRs
            && hasSubstr "fsync_dir_path" ctlRs
            && sampleGuestCfg.systemd.services.kikko-guest-clip.content.serviceConfig.LimitMEMLOCK == "64M"
            && localIdx < pluginsIdx
            && hasSubstr "devPreviewPorts" railsReadme
            && !(hasSubstr "Allow Host-to-Guest preview port 3000" railsReadme);
        };
      expected = {
        fido2CanonicalCborAndFailClosedLock               = true;
        windowsKvmPasstAndNftablesLoopbackCgnat           = true;
        perVmMinimalNixStoreIsolation                     = true;
        hardwarePassthroughTapVfioAndReHardwareFixed      = true;
        kernelClangCfiMsrRustThunderboltAndMixinFixed     = true;
        hostPrunedCrosvmFsyncClipMemlockNvimAndRailsFixed = true;
      };
    };

    # 35. Wave 5H: Upstream Build-Time Gomplate, VirtIO-FS Default (`9p` Opt-In), In-Tree Btrfs Default & 5-LV Thin-LVM Refactor
    wave5HGomplateVirtiofsBtrfsAndThinLvm = {
      expr =
        let
          hasSubstr = needle: hay: builtins.length (lib.splitString needle hay) > 1;
          gomplateNix = builtins.readFile ../modules/host/gomplate.nix;
          docsNix     = builtins.readFile ../modules/host/docs.nix;
          diskoDef    = import ../modules/storage/disko.nix {
            inherit lib kikkoVars;
            pkgs = mockPkgs;
          };
          btrfsRootContent = diskoDef.disko.devices.disk.main.content.partitions.luks_root.content.content;
          thinLvmVars = kikkoVars // {
            storage = userConfig.storage // {
              filesystem = "xfs";
              lvm        = { enable = true; vgName = "vg0"; thinPool = true; thinPoolName = "kikko_thinpool"; };
              boot       = { loader = "limine"; layout = "split"; encryption = "none"; };
              unlock     = { policy = "single-prompt"; };
            };
          };
          thinLvmPlan = vmLib.storage.resolveStoragePlan thinLvmVars;
          thinLvmDisko = import ../modules/storage/disko.nix {
            inherit lib;
            pkgs      = mockPkgs;
            kikkoVars = thinLvmVars // { storagePlan = thinLvmPlan; };
          };
          thinLvmHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = thinLvmVars // { storagePlan = thinLvmPlan; };
          };
          thinLvmKernel = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = thinLvmVars // { storagePlan = thinLvmPlan; };
          };
          thinVgLvs = thinLvmDisko.disko.devices.lvm_vg.vg0.lvs;
          linLvmVars = kikkoVars // {
            storage = userConfig.storage // {
              filesystem = "ext4";
              lvm        = { enable = true; vgName = "vg0"; thinPool = false; };
              boot       = { loader = "limine"; layout = "split"; encryption = "none"; };
              unlock     = { policy = "single-prompt"; };
            };
          };
          linLvmPlan = vmLib.storage.resolveStoragePlan linLvmVars;
          linLvmDisko = import ../modules/storage/disko.nix {
            inherit lib;
            pkgs      = mockPkgs;
            kikkoVars = linLvmVars // { storagePlan = linLvmPlan; };
          };
          unifiedBtrfsVars = kikkoVars // {
            storage = userConfig.storage // {
              filesystem = "btrfs";
              encryption = { mode = "luks"; luksVersion = "luks1"; };
              boot       = { loader = "grub"; layout = "unified"; encryption = "grub-luks1"; };
              unlock     = { policy = "single-prompt"; };
            };
          };
          unifiedBtrfsPlan = vmLib.storage.resolveStoragePlan unifiedBtrfsVars;
          unifiedBtrfsDisko = import ../modules/storage/disko.nix {
            inherit lib;
            pkgs      = mockPkgs;
            kikkoVars = unifiedBtrfsVars // { storagePlan = unifiedBtrfsPlan; };
          };
          unifiedBtrfsArgs = unifiedBtrfsDisko.disko.devices.disk.main.content.partitions.luks_root.content.content.extraArgs;
          ctlJsonObj       = builtins.fromJSON hostMod.environment.etc."kikko/ctl.json".text;
          vmRtJsonObj      = builtins.fromJSON hostMod.environment.etc."kikko/vm-runtime.json".text;
          launchRs         = builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs;
          toolsRs          = builtins.readFile ../rust/bins/kikko-vm-cli/src/tools.rs;
          storageOpsRs     = builtins.readFile ../rust/bins/kikko-sys-cli/src/storage_ops.rs;
          offlineStoreStrs = map (p: p.pname or p.name or (if builtins.isString p then p else "")) offlineIsoMod.isoImage.storeContents;
          loAppDropin      = microvmMod.systemd.services."kikko-app-vm@app-libreoffice".serviceConfig;
          vfsVmBase        = hostMod.systemd.services."kikko-virtiofs-vm@";
          vfsAppBase       = microvmMod.systemd.services."kikko-virtiofs-app@".content;
          sbDropinUnit     = cliMod.systemd.services."ai-vm@sandbox";
          sbVfsDropin      = cliMod.systemd.services."kikko-virtiofs-vm@sandbox".serviceConfig;
          loVfsDropin      = microvmMod.systemd.services."kikko-virtiofs-app@app-libreoffice".serviceConfig;
          sbJsonObj        = builtins.fromJSON cliMod.environment.etc."kikko/vms/sandbox.json".text;
          appJsonObj       = builtins.fromJSON microvmMod.environment.etc."kikko/app-vms/app-libreoffice.json".text;
          ninepFleet       = vmLib.normalizeFleet {
            vmsInput = { legacy9p = guests.sandbox [ vmLib.mixins.ninepWorkspace ]; };
          };
          ninepVars        = kikkoVars // {
            normalizedVms  = ninepFleet;
            isolateVmUids  = false;
          };
          ninepHostMod     = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = ninepVars;
          };
          ninepGuestMod    = import ../modules/guest {
            config      = evalConfig // { kikko = evalConfig.kikko // { host = ninepHostMod.kikko.host; }; };
            pkgs        = mockPkgs;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            hjem        = mockHjem;
            inherit lib;
            kikkoVars   = ninepVars;
          };
          ninepCliMod      = import ../modules/cli {
            config    = evalConfig // {
              kikko = evalConfig.kikko // {
                host  = ninepHostMod.kikko.host;
                guest = ninepGuestMod.kikko.guest;
              };
            };
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = ninepVars;
          };
          ninepDropUnit    = ninepCliMod.systemd.services."ai-vm@legacy9p";
          ninepJsonObj     = builtins.fromJSON ninepCliMod.environment.etc."kikko/vms/legacy9p.json".text;
          chAppVars        = kikkoVars // {
            normalizedAppVms = vmLib.normalizeAppVms {
              appVmsInput = {
                ch-slirp   = guests.app-libreoffice { hypervisor = "cloud-hypervisor"; network.mode = "slirp"; };
                ch-offline = guests.app-libreoffice { hypervisor = "cloud-hypervisor"; network.mode = "offline"; };
              };
            };
          };
          chMicrovmMod     = import ../modules/microvm {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = chAppVars;
          };
          chSlirpDropin    = chMicrovmMod.systemd.services."kikko-app-vm@app-ch-slirp".serviceConfig;
          chOfflineDropin  = chMicrovmMod.systemd.services."kikko-app-vm@app-ch-offline".serviceConfig;
        in
        {
          upstreamGomplateRestoredZeroCustomEngine =
            builtins.pathExists ../modules/host/gomplate.nix
            && !(builtins.pathExists ../modules/host/templates.nix)
            && !(builtins.pathExists ../scripts/render-tmpl.janet)
            && hasSubstr "pkgs.gomplate" gomplateNix
            && hasSubstr "--missing-key error" gomplateNix
            && !(builtins.elem "gomplate" commonPkgNames)
            && builtins.any (p: hasSubstr "gomplate" p) offlineStoreStrs
            && hasSubstr "open_browser()" docsNix;

          btrfsDefaultEarlyLockdownSubvolsAndSquota =
            defaultStoragePlan.filesystem == "btrfs"
            && kconfig.hostHardenedKconfig.BTRFS_FS == lib.kernel.yes
            && kconfig.hostHardenedKconfig.CRYPTO_XXHASH == lib.kernel.yes
            && kconfig.hostHardenedKconfig.LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY == lib.kernel.yes
            && builtins.elem "lockdown=confidentiality" kernelMod.boot.kernelParams
            && kernelMod.services.btrfs.autoScrub.condition == true
            && btrfsRootContent.type == "btrfs"
            && builtins.elem "xxhash" btrfsRootContent.extraArgs
            && !(builtins.elem "crc32c" btrfsRootContent.extraArgs)
            && unifiedBtrfsPlan.errors == []
            && builtins.elem "xxhash" unifiedBtrfsArgs
            && !(builtins.elem "crc32c" unifiedBtrfsArgs)
            && !(builtins.any (w: hasSubstr "crc32c" w) unifiedBtrfsPlan.warnings)
            && (btrfsRootContent.subvolumes ? "/@")
            && (btrfsRootContent.subvolumes ? "/@nix")
            && (btrfsRootContent.subvolumes ? "/@home")
            && (btrfsRootContent.subvolumes ? "/@ai-vms")
            && (btrfsRootContent.subvolumes ? "/@snapshots")
            && hasSubstr "btrfs quota enable --simple" btrfsRootContent.postMountHook
            && hasSubstr "chattr +C" btrfsRootContent.postMountHook
            && hasSubstr "is not a Btrfs subvolume" hostMod.systemd.services.kikko-storage-init.script
            && ctlJsonObj.storage.filesystem == "btrfs"
            && ctlJsonObj.storage.checkpointBackend == "btrfs-subvol"
            && ctlJsonObj.storage.quotaBackend == "btrfs-squota"
            && (ctlJsonObj.bins ? btrfs)
            && (vmRtJsonObj.bins.btrfs or "") != ""
            && (vmRtJsonObj.bins.repquota or "nonempty") == ""
            && hasSubstr "rt.filesystem == \"btrfs\"" toolsRs
            && hasSubstr "classify_subvol_cli_errno" storageOpsRs;

          fiveLvThinLvmPoolReserveDmeventdAndSnapshots =
            thinLvmPlan.errors == []
            && thinLvmPlan.capabilities.supportsRootSnapshots == true
            && thinLvmPlan.ctlSummary.lvmVgName == "vg0"
            && builtins.length thinLvmPlan.lvm.resolvedVolumes == 5
            && thinVgLvs.kikko_thinpool.size == "90%FREE"
            && thinVgLvs.kikko_thinpool.lvm_type == "thin-pool"
            && thinVgLvs.root.lvm_type == "thinlv"
            && thinVgLvs.nix.lvm_type == "thinlv"
            && thinVgLvs.var.lvm_type == "thinlv"
            && thinVgLvs."ai-vms".lvm_type == "thinlv"
            && thinVgLvs.home.lvm_type == "thinlv"
            && (linLvmDisko.disko.devices.lvm_vg.vg0.lvs.home.priority or 0) == 1500
            && !(linLvmDisko.disko.devices.lvm_vg.vg0.lvs.nix ? priority)
            && (!(thinLvmKernel ? services) || !(thinLvmKernel.services ? lvm))
            && thinLvmHostMod.services.lvm.dmeventd.enable == true
            && thinLvmHostMod.services.lvm.boot.thin.enable == true
            && hasSubstr "thin_pool_autoextend_threshold = 80" thinLvmKernel.environment.etc."lvm/lvm.conf".content.text;

          virtiofsDefaultAndNinepOptIn =
            vmLib.defaultVmDict.workspaceBackend == "virtiofs"
            && primaryVm.workspaceBackend == "virtiofs"
            && (vmLib.mixins.ninepWorkspace.workspaceBackend or "") == "9p"
            && (vmLib.mixins.virtiofsWorkspace.workspaceBackend or "") == "virtiofs"
            && hasSubstr "--sandbox=namespace" launchRs
            && !(hasSubstr "--sandbox=none" launchRs)
            && hasSubstr "--uid-map=:0:" launchRs
            && hasSubstr "--translate-uid=squash-host:0:" launchRs
            && hasSubstr "--translate-uid=squash-guest:0:0:4294967295" launchRs
            && !(hasSubstr ":workspace:type=fs:cache=auto" launchRs)
            && vfsVmBase.serviceConfig.Type == "notify"
            && vfsVmBase.serviceConfig.Group == "nogroup"
            && vfsVmBase.serviceConfig.SupplementaryGroups == []
            && vfsVmBase.serviceConfig.PrivateNetwork == true
            && vfsVmBase.serviceConfig.DevicePolicy == "closed"
            && !(vfsVmBase.serviceConfig ? ProtectKernelTunables)
            && !(vfsVmBase.serviceConfig ? ProtectKernelLogs)
            && !(vfsVmBase.serviceConfig ? ProtectProc)
            && builtins.elem "-/run/systemd/notify" vfsVmBase.serviceConfig.BindPaths
            && vfsAppBase.serviceConfig.Type == "notify"
            && vfsAppBase.serviceConfig.Group == "nogroup"
            && vfsAppBase.serviceConfig.SupplementaryGroups == []
            && vfsAppBase.serviceConfig.PrivateNetwork == true
            && vfsAppBase.serviceConfig.DevicePolicy == "closed"
            && ninepHostMod.systemd.services."kikko-virtiofs-vm@".serviceConfig.Group == "vmconsole"
            && ninepHostMod.systemd.services."kikko-virtiofs-vm@".serviceConfig.SupplementaryGroups == [ "users" ]
            && !(ninepCliMod.systemd.services ? "kikko-virtiofs-vm@legacy9p")
            && !(ninepDropUnit ? bindsTo)
            && builtins.elem "-/home/dev/workspaces/legacy9p" (ninepDropUnit.serviceConfig.BindPaths or [])
            && (ninepJsonObj.vfsClosurePaths or "nonempty") == ""
            && hostMod.systemd.services."ai-vm@".serviceConfig.ProtectKernelTunables == true
            && hostMod.systemd.services."ai-vm@".serviceConfig.ProtectProc == "invisible"
            && hostMod.systemd.services."ai-vm@".serviceConfig.RestartSec == 2
            && microvmMod.systemd.services."kikko-app-vm@".content.serviceConfig.RestartSec == 2
            && !(builtins.elem "~@mount" (chSlirpDropin.SystemCallFilter or []))
            && builtins.elem "~@mount" (chOfflineDropin.SystemCallFilter or [])
            && !(builtins.elem "-/home/dev/workspaces/%i" hostMod.systemd.services."ai-vm@".serviceConfig.BindPaths)
            && !(sbDropinUnit ? bindsTo)
            && builtins.elem "kikko-virtiofs-vm@sandbox.service" (sbDropinUnit.requires or [])
            && builtins.elem "kikko-virtiofs-vm@sandbox.service" (sbDropinUnit.after or [])
            && builtins.elem "kikko-virtiofs-fail-vm@%i.service" (vfsVmBase.onFailure or [])
            && builtins.elem "kikko-virtiofs-fail-app@%i.service" (vfsAppBase.onFailure or [])
            && builtins.elem "/run/kikko-vfs-vm-sandbox" (sbDropinUnit.serviceConfig.BindPaths or [])
            && !(builtins.elem "-/home/dev/workspaces/sandbox" (sbDropinUnit.serviceConfig.BindPaths or []))
            && builtins.elem "-/home/dev/workspaces/sandbox" (sbVfsDropin.BindPaths or [])
            && builtins.elem "/nix/.kikko-vmm-stores/vfs-sandbox-sandbox:/nix/store" (sbVfsDropin.BindReadOnlyPaths or [])
            && builtins.elem "-/home/dev/workspaces/app-libreoffice" (loVfsDropin.BindPaths or [])
            && builtins.elem "/nix/.kikko-vmm-stores/vfs-app-app-libreoffice:/nix/store" (loVfsDropin.BindReadOnlyPaths or [])
            && (sbJsonObj.vfsClosurePaths or "") != ""
            && (appJsonObj.vfsClosurePaths or "") != ""
            && builtins.elem "~@mount" (loAppDropin.SystemCallFilter or []);
        };
      expected = {
        upstreamGomplateRestoredZeroCustomEngine     = true;
        btrfsDefaultEarlyLockdownSubvolsAndSquota    = true;
        fiveLvThinLvmPoolReserveDmeventdAndSnapshots = true;
        virtiofsDefaultAndNinepOptIn                 = true;
      };
    };

    # 36. Wave 5I: Round-3 5-Critic Closure (Input-Group Ban, Admin Hyprland Parity, PrivatePIDs + io_uring Block,
    #     Offline VMM Network Cage, Stock-6.18 Lockdown Gate, VFIO Stripping, Pentest allowUnfree Gate,
    #     Host Package Diet, Build-Time Keybindings TSV, Pure-Rust vmfind .git/HEAD, Live Out-of-Band vmshell Resize)
    wave5IRound3FoundationsAndSecurityClosure = {
      expr =
        let
          hasSubstr    = needle: hay: builtins.isString hay && lib.hasInfix needle hay;
          hostPkgNames = map (p: p.pname or p.name or "") hostMod.environment.systemPackages;
          devGroups    = hostMod.users.users.${kikkoVars.devUser}.extraGroups or [];
          adminGroups  = hostMod.users.users.${kikkoVars.adminUser}.extraGroups or [];
          inputAssert  = lib.findFirst (a: hasSubstr "input" (a.message or "")) null (hostMod.assertions or []);

          stockKernelMod = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // { kernel = "6.18"; };
            };
          };
          badStockCfiKernelMod = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // { kernel = "6.18"; kernelToolchain = "clang-cfi"; };
            };
          };
          stockCfiAssert = lib.findFirst (a: hasSubstr "only applies to Kikko's whittled kernels" (a.message or "")) null (badStockCfiKernelMod.assertions or []);
          noVfioKcfg     = kconfig.mkHostHardenedKconfig { hasVfioPassthrough = false; };
          reHwKcfg       = kconfig.mkGuestReHardwareKconfig;

          unfreeGuestMod = import ../modules/guest {
            config      = evalConfig;
            pkgs        = mockPkgs;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            hjem        = mockHjem;
            inherit lib;
            kikkoVars   = kikkoVars // { allowUnfree = true; };
          };
          pentestSpecUnfree = builtins.head (vmLib.normalizeFleet {
            vmsInput = { sec = guests.pentest; };
          });
          pentestUnfreePkgs = map (p: p.pname or p.name or "")
            (unfreeGuestMod.kikko.guest.mkGuestVmProfile pentestSpecUnfree).guestConfig.environment.systemPackages;

          rubySpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { rails = guests.sandbox { languages.ruby = true; }; };
          });
          rubyGuestPkgs = map (p: p.pname or p.name or "")
            (guestMod.kikko.guest.mkGuestVmProfile rubySpec).guestConfig.environment.systemPackages;

          winCliMod = import ../modules/cli {
            config    = evalConfig // {
              environment.etc."ld-nix.so.preload".source = "/mock-store/kikko-ld-preload";
            };
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // { windowsKvm = true; };
            };
          };

          offlineVmSpec = builtins.head (vmLib.normalizeFleet {
            vmsInput = { air = guests.sandbox [ vmLib.mixins.offline ]; };
          });
          offlineVars = kikkoVars // { normalizedVms = [ offlineVmSpec ]; };
          offlineGuestMod = import ../modules/guest {
            config      = evalConfig // { kikko = evalConfig.kikko // { host = evalConfig.kikko.host // { normalizedVms = [ offlineVmSpec ]; }; }; };
            pkgs        = mockPkgs;
            modulesPath = "/mock-nixpkgs/nixos/modules";
            hjem        = mockHjem;
            inherit lib;
            kikkoVars   = offlineVars;
          };
          offlineCliMod = import ../modules/cli {
            config    = evalConfig // {
              kikko = evalConfig.kikko // {
                host  = evalConfig.kikko.host // { normalizedVms = [ offlineVmSpec ]; };
                guest = offlineGuestMod.kikko.guest;
              };
            };
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = offlineVars;
          };
          offlineVmSc  = offlineCliMod.systemd.services."ai-vm@air".serviceConfig;
          offlineAppSc = microvmMod.systemd.services."kikko-app-vm@app-libreoffice".serviceConfig;
          aiVmBaseSc   = hostMod.systemd.services."ai-vm@".serviceConfig;
          vfsVmBaseSc  = hostMod.systemd.services."kikko-virtiofs-vm@".serviceConfig;
          appBaseSc    = microvmMod.systemd.services."kikko-app-vm@".content.serviceConfig;
          vfsAppBaseSc = microvmMod.systemd.services."kikko-virtiofs-app@".content.serviceConfig;
          winVmBaseSc  = winCliMod.systemd.services."kikko-win-vm@".content.serviceConfig;

          toolsRs    = builtins.readFile ../rust/bins/kikko-vm-cli/src/tools.rs;
          vsockRs    = builtins.readFile ../rust/bins/kikko-vm-cli/src/vsock.rs;
          fidoRs     = builtins.readFile ../rust/bins/kikko-fido2-broker/src/main.rs;
          guestIpcRs = builtins.readFile ../rust/bins/kikko-guest-ipc/src/main.rs;
          gitTmpl    = builtins.readFile ../resources/dotfiles/git/config.tmpl;
          hostSudoRule = lib.findFirst (r: builtins.elem kikkoVars.devUser (r.users or [])) null hostMod.security.sudo.extraRules;
          doasHostMod  = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // { useDoas = true; enableWifi = false; };
          };
          ctlRs      = builtins.readFile ../rust/bins/kikko-sys-cli/src/ctl.rs;
          vmRtNix    = builtins.readFile ../modules/cli/vm-runtime.nix;
          optsNix    = builtins.readFile ../modules/options/default.nix;
          kikkoMan   = builtins.readFile ../resources/docs/man/kikko.7.scd.tmpl;
          polkitHostMod = import ../modules/host {
            config    = evalConfig // { security.polkit.enable = true; };
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // { enablePolkit = true; };
            };
          };
          polkitCtlObj = builtins.fromJSON polkitHostMod.environment.etc."kikko/ctl.json".text;
          defaultCtlObj = builtins.fromJSON hostMod.environment.etc."kikko/ctl.json".text;
          tuiJsonStr   = builtins.toJSON vmLib.tuiContract;
          tuiParsed    = builtins.fromJSON tuiJsonStr;
        in
        {
          inputGroupBannedAndAdminHyprlandParity =
            !(builtins.elem "input" devGroups)
            && !(builtins.elem "input" adminGroups)
            && inputAssert != null
            && inputAssert.assertion == true
            && hostSudoRule != null
            && builtins.elem kikkoVars.adminUser (hostSudoRule.users or [])
            && builtins.any (r: builtins.elem kikkoVars.adminUser (r.users or []) && (r.args or []) == [ "start" "ai-vm@sandbox.service" ])
              doasHostMod.security.doas.extraRules
            && builtins.elem "a+ /home/${kikkoVars.devUser} - - - - u:${kikkoVars.adminUser}:x" doasHostMod.systemd.tmpfiles.rules
            && builtins.elem "a+ ${kikkoVars.devWorkspacesDir} - - - - u:${kikkoVars.adminUser}:rx" doasHostMod.systemd.tmpfiles.rules
            && hasSubstr "u:${kikkoVars.adminUser}:rwX,d:u:${kikkoVars.adminUser}:rwX" hostMod.systemd.services.kikko-storage-init.script
            && hasSubstr "u:${kikkoVars.adminUser}:rwX,d:u:${kikkoVars.adminUser}:rwX" microvmMod.systemd.services.kikko-app-vm-storage.content.script
            && hasSubstr "u:${kikkoVars.adminUser}:rwx" microvmMod.systemd.services.kikko-app-vm-storage.content.script;

          vmmPrivatePidsIoUringBlockOfflineCageAndHwTeardown =
            aiVmBaseSc.PrivatePIDs == true
            && vfsVmBaseSc.PrivatePIDs == true
            && appBaseSc.PrivatePIDs == true
            && vfsAppBaseSc.PrivatePIDs == true
            && winVmBaseSc.PrivatePIDs == true
            && builtins.elem "~io_uring_setup" (aiVmBaseSc.SystemCallFilter or [])
            && builtins.elem "~io_uring_setup" (vfsVmBaseSc.SystemCallFilter or [])
            && builtins.elem "~io_uring_setup" (appBaseSc.SystemCallFilter or [])
            && builtins.elem "~io_uring_setup" (vfsAppBaseSc.SystemCallFilter or [])
            && builtins.elem "~io_uring_setup" (winVmBaseSc.SystemCallFilter or [])
            && offlineVmSc.IPAddressDeny == "any"
            && offlineVmSc.RestrictAddressFamilies == [ "AF_UNIX" "AF_VSOCK" ]
            && offlineAppSc.IPAddressDeny == "any"
            && offlineAppSc.RestrictAddressFamilies == [ "AF_UNIX" "AF_VSOCK" ]
            && builtins.any (hasSubstr "kikko-teardown-vm-hw") (aiVmBaseSc.ExecStopPost or [])
            && builtins.any (hasSubstr "kikko-teardown-vm-hw") (appBaseSc.ExecStopPost or [])
            && (winCliMod.systemd.generators ? kikko-win-vm-offline)
            && hasSubstr "/etc/kikko/win-vm-offline" winCliMod.systemd.generators.kikko-win-vm-offline.text
            && hasSubstr "SOCK_SEQPACKET" (builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs)
            && hasSubstr "ld-nix.so.preload" (builtins.readFile ../rust/bins/kikko-vm-cli/src/launch.rs);

          kernelLockdownStockGateVfioIoUringAndRubyToolchain =
            (kernelMod.systemd.services ? kikko-kernel-lockdown)
            && !(stockKernelMod.systemd.services ? kikko-kernel-lockdown)
            && !(builtins.elem "lockdown=confidentiality" stockKernelMod.boot.kernelParams)
            && stockCfiAssert != null
            && stockCfiAssert.assertion == false
            && (kernelMod.boot.kernel.sysctl."-kernel.io_uring_disabled".content or kernelMod.boot.kernel.sysctl."-kernel.io_uring_disabled") == 2
            && kconfig.hostHardenedKconfig.MODULE_SIG_ALL == lib.kernel.yes
            && kconfig.hostHardenedKconfig.MODULE_SIG_SHA512 == lib.kernel.yes
            && noVfioKcfg.VFIO_NOIOMMU == lib.mkForce (lib.kernel.option lib.kernel.no)
            && noVfioKcfg.VFIO == lib.mkForce lib.kernel.no
            && reHwKcfg.UPROBES == lib.mkForce (lib.kernel.option lib.kernel.yes)
            && reHwKcfg.KALLSYMS_ALL == lib.mkForce lib.kernel.yes
            && builtins.elem "burpsuite" pentestUnfreePkgs
            && builtins.elem "caido-cli" pentestUnfreePkgs
            && builtins.elem "caido-desktop" pentestUnfreePkgs
            && builtins.elem "gcc" rubyGuestPkgs
            && builtins.elem "pkg-config" rubyGuestPkgs;

          hostDietZeroGitSafeDirPureRustVmfindAndOobResize =
            !(builtins.elem "zathura" hostPkgNames)
            && !(builtins.elem "bootiso" hostPkgNames)
            && !(builtins.elem "icdiff" hostPkgNames)
            && !(builtins.elem "peru" hostPkgNames)
            && !(builtins.elem "man-pages" hostPkgNames)
            && !(builtins.elem "man-pages-posix" hostPkgNames)
            && !(builtins.elem "d %h/.config/nvim-local 0700 - - -" hostMod.systemd.user.tmpfiles.rules)
            && builtins.elem "d %h/.config/nvim-local 0700 - - -" sampleGuestCfg.systemd.user.tmpfiles.rules
            && !(hasSubstr "[safe]" gitTmpl)
            && !(hasSubstr "safe.directory" toolsRs)
            && hasSubstr "fn read_git_head_branch_at" toolsRs
            && hasSubstr "read_bounded_file_at" toolsRs
            && hasSubstr "send_guest_tty_resize(" toolsRs
            && hasSubstr "cmd.strip_prefix(\"RESIZE \")" guestIpcRs
            && hasSubstr "KIKKO_FIDO2_ALLOW_U2F" fidoRs
            && hasSubstr "format_broker_url_display" vsockRs
            && hasSubstr "\"launch\" | \"start\"" ctlRs
            && !(hasSubstr "WIN_VNC_PORT" vmRtNix)
            && !(hasSubstr "--vnc-port" vmRtNix)
            && hasSubstr "tpm2Pcrs = mkOption { type = types.str; default = \"0+7\"; };" optsNix
            && hasSubstr "kikko-docs --browser" kikkoMan
            && !(hasSubstr "lua5_5" cliMod.kikko.cli.kikkoKeybindingsCli.text)
            && builtins.elem "-polkit-" hostMod.system.forbiddenDependenciesRegexes
            && defaultCtlObj.enablePolkit == false
            && polkitHostMod.security.polkit.enable == true
            && polkitHostMod.system.forbiddenDependenciesRegexes == []
            && polkitCtlObj.enablePolkit == true
            && (lib.findFirst (a: hasSubstr "Polkit" (a.message or "")) null polkitHostMod.assertions).assertion == true
            && tuiParsed.schemaVersion == 1
            && tuiParsed.bootstrapOverrideRel == "kikko-bootstrap.json"
            && builtins.length tuiParsed.host.kernelTiers == 3
            && builtins.length tuiParsed.host.gpuDrivers == 7
            && builtins.length tuiParsed.host.themes >= 16
            && tuiParsed.host.defaults.enablePolkit == false
            && tuiParsed.host.defaults.enableIntelMei == false
            && builtins.length tuiParsed.guests.sandboxes >= 30
            && builtins.length tuiParsed.guests.appVms >= 10
            && builtins.pathExists ../docs/kikkoscript-migration.md;
        };
      expected = {
        inputGroupBannedAndAdminHyprlandParity             = true;
        vmmPrivatePidsIoUringBlockOfflineCageAndHwTeardown = true;
        kernelLockdownStockGateVfioIoUringAndRubyToolchain = true;
        hostDietZeroGitSafeDirPureRustVmfindAndOobResize   = true;
      };
    };

    hostSubsystemsAndComposablePresets = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;
          iwdHostMod = import ../modules/host {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // {
                networkBackend = "iwd";
              };
            };
          };
          nmHostMod = import ../modules/host {
            config    = evalConfig // { security.polkit.enable = true; };
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // {
                enablePolkit   = true;
                networkBackend = "networkmanager";
                rtkit          = true;
                udisks2        = true;
                usbGuard       = kikkoVars.host.usbGuard // { enable = true; dbus = true; };
              };
            };
          };
          iwdCtl   = builtins.fromJSON iwdHostMod.environment.etc."kikko/ctl.json".text;
          nmCtl    = builtins.fromJSON nmHostMod.environment.etc."kikko/ctl.json".text;
          iwdPkgs  = map (p: p.pname or p.name or "") iwdHostMod.environment.systemPackages;
          nmPkgs   = map (p: p.pname or p.name or "") nmHostMod.environment.systemPackages;

          nmNoPolkitErrs     = vmLib.validateStorageAndAuthConfig (kikkoVars // { host = kikkoVars.host // { networkBackend = "networkmanager"; }; });
          rtkitNoPolkitErrs  = vmLib.validateStorageAndAuthConfig (kikkoVars // { host = kikkoVars.host // { rtkit = true; }; });
          udisksNoPolkitErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // { host = kikkoVars.host // { udisks2 = true; }; });
          ugDbusNoPolkitErrs = vmLib.validateStorageAndAuthConfig (kikkoVars // { host = kikkoVars.host // { usbGuard = kikkoVars.host.usbGuard // { enable = true; dbus = true; }; }; });
          iwdNoPolkitErrs    = vmLib.validateStorageAndAuthConfig (kikkoVars // { host = kikkoVars.host // { networkBackend = "iwd"; }; });
          badBackendErrs     = vmLib.validateStorageAndAuthConfig (kikkoVars // { host = kikkoVars.host // { networkBackend = "connman"; }; });

          mergedOmarchy = vmLib.applyHostPreset vmLib.hostPresets.omarchyWifi {
            host = { kernel = "balanced"; };
            vms  = { sandbox = guests.sandbox; };
          };
          mergedConvenience = vmLib.applyHostPreset vmLib.hostPresets.desktopConvenience {
            host = { kernel = "balanced"; };
            vms  = { sandbox = guests.sandbox; };
          };
          phase1Convenience = vmLib.projectBootstrapPhase {
            phase      = "phase1";
            userConfig = mergedConvenience;
          };
          tuiParsed         = builtins.fromJSON (builtins.toJSON vmLib.tuiContract);
        in
        {
          iwdPolkitFreeOmarchyStack =
            iwdNoPolkitErrs == []
            && iwdHostMod.networking.wireless.enable == false
            && iwdHostMod.networking.wireless.iwd.enable == true
            && iwdHostMod.networking.wireless.iwd.settings.General.EnableNetworkConfiguration == false
            && iwdHostMod.networking.wireless.iwd.settings.General.AddressRandomization == "network"
            && iwdHostMod.networking.dhcpcd.enable == true
            && iwdHostMod.networking.networkmanager.enable == false
            && builtins.elem "-polkit-" iwdHostMod.system.forbiddenDependenciesRegexes
            && builtins.length iwdHostMod.services.dbus.packages == 1
            && builtins.hasAttr "kikko-wifi" iwdHostMod.users.groups
            && builtins.elem "kikko-wifi" iwdHostMod.users.users.${kikkoVars.adminUser}.extraGroups
            && builtins.elem "kikko-wifi" iwdHostMod.users.users.${kikkoVars.devUser}.extraGroups
            && !(builtins.elem "wpa_supplicant" iwdHostMod.users.users.${kikkoVars.adminUser}.extraGroups)
            && !(builtins.any (r: hasSubstr "/etc/wpa_supplicant" r) iwdHostMod.systemd.tmpfiles.rules)
            && builtins.elem "iwd" iwdPkgs
            && builtins.elem "impala" iwdPkgs
            && !(builtins.elem "wpa_supplicant" iwdPkgs)
            && iwdCtl.networkBackend == "iwd"
            && builtins.hasAttr "iwctl" iwdCtl.bins
            && builtins.hasAttr "impala" iwdCtl.bins
            && !(builtins.hasAttr "wpaCli" iwdCtl.bins);

          polkitGatedSubsystemsAndValidation =
            builtins.any (hasSubstr "requires host.enablePolkit = true") nmNoPolkitErrs
            && builtins.any (hasSubstr "host.rtkit = true requires host.enablePolkit = true") rtkitNoPolkitErrs
            && builtins.any (hasSubstr "host.udisks2 = true requires host.enablePolkit = true") udisksNoPolkitErrs
            && builtins.any (hasSubstr "host.usbGuard.dbus = true requires host.enablePolkit = true") ugDbusNoPolkitErrs
            && builtins.any (hasSubstr "host.networkBackend") badBackendErrs
            && nmHostMod.security.polkit.enable == true
            && nmHostMod.system.forbiddenDependenciesRegexes == []
            && nmHostMod.networking.networkmanager.enable == true
            && nmHostMod.networking.networkmanager.dns == "none"
            && nmHostMod.networking.dhcpcd.enable == false
            && nmHostMod.security.rtkit.enable == true
            && nmHostMod.services.udisks2.enable == true
            && nmHostMod.services.usbguard.content.dbus.enable == true
            && builtins.elem "networkmanager" nmHostMod.users.users.${kikkoVars.adminUser}.extraGroups
            && builtins.elem "networkmanager" nmHostMod.users.users.${kikkoVars.devUser}.extraGroups
            && !(builtins.elem "dhcpcd" nmPkgs)
            && nmCtl.networkBackend == "networkmanager"
            && builtins.hasAttr "nmcli" nmCtl.bins
            && builtins.hasAttr "nmtui" nmCtl.bins;

          composablePresetsPhase1AndTuiContract =
            mergedOmarchy.host.kernel == "balanced"
            && mergedOmarchy.host.networkBackend == "iwd"
            && builtins.hasAttr "sandbox" mergedOmarchy.vms
            && mergedConvenience.host.kernel == "balanced"
            && mergedConvenience.host.enablePolkit == true
            && mergedConvenience.host.networkBackend == "networkmanager"
            && mergedConvenience.host.rtkit == true
            && mergedConvenience.host.udisks2 == true
            && builtins.hasAttr "sandbox" mergedConvenience.vms
            && phase1Convenience.host.enablePolkit == false
            && phase1Convenience.host.networkBackend == "wpa_supplicant"
            && phase1Convenience.host.rtkit == false
            && phase1Convenience.host.udisks2 == false
            && phase1Convenience.host.usbGuard.dbus == false
            && tuiParsed.host.networkBackends == [ "wpa_supplicant" "iwd" "networkmanager" ]
            && tuiParsed.host.defaults.networkBackend == "wpa_supplicant"
            && tuiParsed.host.defaults.rtkit == false
            && tuiParsed.host.defaults.udisks2 == false
            && tuiParsed.host.defaults.usbGuard.dbus == false
            && builtins.elem "omarchyWifi" tuiParsed.host.presets
            && builtins.elem "desktopConvenience" tuiParsed.host.presets;
        };
      expected = {
        iwdPolkitFreeOmarchyStack             = true;
        polkitGatedSubsystemsAndValidation    = true;
        composablePresetsPhase1AndTuiContract = true;
      };
    };

    linuxHardenedPatchsetIntegration = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;
          kModVm = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars;
          };
          kModNoVm = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              normalizedVms    = [];
              normalizedAppVms = [];
              host             = kikkoVars.host // { minimal = true; windowsKvm = false; };
            };
          };
          kModBalanced = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // { kernel = "balanced"; };
            };
          };
          kModUnpatched = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // { enableHardenedPatchset = false; };
            };
          };
          kModStock = import ../modules/kernel {
            config    = evalConfig;
            pkgs      = mockPkgs;
            inherit lib;
            kikkoVars = kikkoVars // {
              host = kikkoVars.host // { kernel = "6.18"; };
            };
          };
          hostK      = kModVm.boot.kernelPackages.kernel;
          balK       = kModBalanced.boot.kernelPackages.kernel;
          unpatchedK = kModUnpatched.boot.kernelPackages.kernel;
          strictG    = (kModVm.kikko.kernel.resolveGuestKernelForSpec { strictGuestKernel = true; }).kernel;
          devFastG   = (kModVm.kikko.kernel.resolveGuestKernelForSpec { strictGuestKernel = false; }).kernel;
          hostPatchNames = map (p: p.name or "") (hostK.kernelPatches or []);
          mismatchEval = builtins.tryEval (builtins.deepSeq (
            vmLib.kernels.mkWhittledHardenedLtsPackagesEx {
              pkgs = mockPkgs // {
                linuxPackages_6_18 = mockPkgs.linuxPackages_6_18 // {
                  kernel = mockPkgs.linuxPackages_6_18.kernel.override { version = "6.18.99"; modDirVersion = "6.18.99"; };
                };
              };
              structuredExtraConfig = kconfig.hostHardenedKconfig;
            }
          ) true);
          kconfig = import ../modules/kernel/kconfig.nix { inherit lib; };
          tuiParsed = builtins.fromJSON (builtins.toJSON vmLib.tuiContract);
        in
        {
          pinnedPatchAndKconfigWired =
            hostK.version == "6.18.63-hardened1"
            && hostK.modDirVersion == "6.18.63-hardened1"
            && builtins.elem "linux-hardened-v6.18.63-hardened1" hostPatchNames
            && hostK.structuredExtraConfig.SLAB_CANARY.content.tristate == "y"
            && hostK.structuredExtraConfig.SLAB_SANITIZE_VERIFY.content.tristate == "y"
            && hostK.structuredExtraConfig.PAGE_SANITIZE_VERIFY.content.tristate == "y"
            && hostK.structuredExtraConfig.SECURITY_PERF_EVENTS_RESTRICT.content.tristate == "y"
            && hostK.structuredExtraConfig.SECURITY_TIOCSTI_RESTRICT.content.tristate == "y"
            && hostK.structuredExtraConfig.SECURITY_SELINUX.content.tristate == "n"
            && hostK.structuredExtraConfig.OVERLAY_FS_UNPRIVILEGED.content.tristate == "n"
            && hostK.structuredExtraConfig.USER_NS_UNPRIVILEGED.content.tristate == "n"
            && hostK.structuredExtraConfig.TCP_SIMULT_CONNECT_DEFAULT_ON.content.tristate == "n"
            && balK.version == "6.18.63-hardened1"
            && balK.structuredExtraConfig.SLAB_CANARY.content.tristate == "y"
            && balK.structuredExtraConfig.SECURITY_PERF_EVENTS_RESTRICT.content.tristate == "n"
            && strictG.version == "6.18.63-hardened1"
            && strictG.structuredExtraConfig.SLAB_CANARY.content.tristate == "y"
            && strictG.structuredExtraConfig.USER_NS_UNPRIVILEGED.content.tristate == "y"
            && devFastG.version == "6.18.63-hardened1"
            && devFastG.structuredExtraConfig.SLAB_CANARY.content.tristate == "n"
            && devFastG.structuredExtraConfig.SLAB_SANITIZE_VERIFY.content.tristate == "n"
            && devFastG.structuredExtraConfig.PAGE_SANITIZE_VERIFY.content.tristate == "n"
            && devFastG.structuredExtraConfig.USER_NS_UNPRIVILEGED.content.tristate == "y";

          hostSysctlUsernsPerfAndEscapeHatch =
            kModVm.boot.kernel.sysctl."-kernel.perf_event_paranoid".content == 3
            && kModVm.boot.kernel.sysctl."-kernel.unprivileged_userns_clone".content == 1
            && kModVm.boot.kernel.sysctl."-kernel.tiocsti_restrict".content == 1
            && kModVm.boot.kernel.sysctl."-kernel.device_sidechannel_restrict".content == 1
            && kModVm.boot.kernel.sysctl."-net.ipv4.tcp_simult_connect".content == 0
            && kModNoVm.boot.kernel.sysctl."-kernel.unprivileged_userns_clone".content == 0
            && kModBalanced.boot.kernel.sysctl."-kernel.perf_event_paranoid".content == 1
            && kModStock.boot.kernel.sysctl."-kernel.perf_event_paranoid".content == 2
            && !(kModStock.boot.kernel.sysctl ? "-kernel.unprivileged_userns_clone")
            && unpatchedK.version == "6.18.63"
            && !(unpatchedK.structuredExtraConfig ? SLAB_CANARY)
            && !(kModUnpatched.boot.kernel.sysctl ? "-kernel.unprivileged_userns_clone")
            && kModUnpatched.boot.kernel.sysctl."-kernel.perf_event_paranoid".content == 2
            && !mismatchEval.success
            && tuiParsed.host.defaults.enableHardenedPatchset == true
            && hasSubstr "v6.18.63-hardened1" (builtins.head tuiParsed.host.kernelTiers).summary;
        };
      expected = {
        pinnedPatchAndKconfigWired         = true;
        hostSysctlUsernsPerfAndEscapeHatch = true;
      };
    };

    bareStarterTemplateAuditable = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;
          bareFlake  = builtins.readFile ../templates/bare/flake.nix;
          bareDisko  = builtins.readFile ../templates/bare/disko.nix;
          bareCfgSrc = builtins.readFile ../templates/bare/configuration.nix;
          bareDoc    = builtins.readFile ../templates/bare/INSTALL.md;
          bareCfgMod = import ../templates/bare/configuration.nix { inherit lib; pkgs = mockPkgs; };
          bareDskMod = import ../templates/bare/disko.nix {};
          flakeSrc   = builtins.readFile ../flake.nix;
        in
        {
          zeroKikkoVarsAndSmallAuditableFootprint =
            !(hasSubstr "kikkoVars" bareFlake)
            && !(hasSubstr "kikkoVars" bareDisko)
            && !(hasSubstr "kikkoVars" bareCfgSrc)
            && !(hasSubstr "kikko-install" bareDoc)
            && !(hasSubstr "kikko-hydrate" bareDoc)
            && !(hasSubstr "specialArgs" bareFlake)
            && hasSubstr "# --- config.h ---" bareFlake
            && hasSubstr "# --- /config.h ---" bareFlake
            && hasSubstr "# --- config.h ---" bareDisko
            && hasSubstr "# --- /config.h ---" bareDisko
            && hasSubstr "# --- config.h ---" bareCfgSrc
            && hasSubstr "# --- /config.h ---" bareCfgSrc
            && builtins.stringLength bareFlake < 2500
            && builtins.stringLength bareDisko < 2500
            && builtins.stringLength bareCfgSrc < 2500
            && bareCfgMod.networking.hostName == "myhost"
            && bareCfgMod.services.openssh.enable.content == false
            && bareCfgMod.boot.kernelPackages.content.kernel.version == "6.18.63"
            && bareDskMod.disko.devices.disk.main.content.partitions.luks.content.type == "luks"
            && hasSubstr "templates = {" flakeSrc
            && hasSubstr "nixosModules = import ./bricks;" flakeSrc
            && hasSubstr "path        = ./templates/bare;" flakeSrc
            && builtins.pathExists ../docs/roadmap.md;
        };
      expected = {
        zeroKikkoVarsAndSmallAuditableFootprint = true;
      };
    };

    standaloneNixosModulesBricks = {
      expr =
        let
          hasSubstr = needle: hay:
            builtins.length (lib.splitString needle hay) > 1;
          bricksIndex = import ../bricks;
          brickNames  = builtins.attrNames bricksIndex;
          brickSrcs   = lib.genAttrs brickNames (n: builtins.readFile bricksIndex.${n});
          diskoIndex  = import ../bricks/disko;
          diskoNames  = builtins.attrNames diskoIndex;
          diskoSrcs   = lib.genAttrs diskoNames (n: builtins.readFile diskoIndex.${n});
          catalog     = import ../bricks/appliances.nix;
          catalogSrc  = builtins.readFile ../bricks/appliances.nix;
          catalogJson = builtins.toJSON catalog;
          appNames    = builtins.attrNames catalog.appliances;
          flakeSrc    = builtins.readFile ../flake.nix;
          ipcNixSrc   = builtins.readFile ../pkgs/ipc-helpers.nix;
          # Every standalone brick MUST avoid kikkoVars, gomplate, and specialArgs coupling
          # and stay small & auditable (< 16 KiB for foundation bricks, < 44 KB for un-minified isolation bricks).
          allBricksPureAndSmall = builtins.all (n:
            let
              s     = brickSrcs.${n};
              limit = if (catalog.bricks.${n}.realm or "") == "foundation" then 16384 else 44000;
            in
            !(hasSubstr "kikkoVars" s)
            && !(hasSubstr "gomplate" s)
            && builtins.stringLength s < limit
          ) brickNames;
          criticalBrickRegressionsGuarded =
            hasSubstr "ip daddr 127.0.0.1 meta l4proto { tcp, udp } th dport 53 accept" brickSrcs."vm-isolated-host"
            && hasSubstr "fib daddr type { local, broadcast, anycast, multicast } reject" brickSrcs."vm-isolated-host"
            && hasSubstr "vsockBackend     = \"vhost-user\"" brickSrcs."vm-isolated-host"
            && hasSubstr "3770 root \${u}" brickSrcs."vm-isolated-host"
            && hasSubstr "pkgs.qemu_test" brickSrcs."vm-isolated-host"
            && hasSubstr "kikko-vfs-preflight-" brickSrcs."vm-isolated-host"
            && hasSubstr "vhost-user-vsock-pci" brickSrcs."vm-isolated-host"
            && hasSubstr "--readonly" brickSrcs."vm-isolated-host"
            && hasSubstr "kikko-check-shared-dir" brickSrcs."vm-isolated-host"
            && hasSubstr "isWritableSafeSharedDir" brickSrcs."vm-isolated-host"
            && hasSubstr "allowUnsafeWritableShare" brickSrcs."vm-isolated-host"
            && hasSubstr "sharedDirReadOnly        = lib.mkOption { type = lib.types.bool; default = true;" brickSrcs."vm-isolated-host"
            && hasSubstr "--validate-patch" brickSrcs."vm-patch-airlock"
            && hasSubstr "kikko-vm-export-patch" brickSrcs."vm-patch-airlock"
            && hasSubstr "kikko-vm-git-fetch" brickSrcs."vm-patch-airlock"
            && hasSubstr "delta --no-gitconfig --paging=never" brickSrcs."vm-patch-airlock"
            && hasSubstr "KIKKO_FIDO2_ALLOWED_RPIDS" brickSrcs."vm-gui-wayland"
            && hasSubstr "KIKKO_FIDO2_SAK_FILE" brickSrcs."vm-gui-wayland"
            && hasSubstr "kikko-guest-patch-export" brickSrcs."vm-app-guests"
            && hasSubstr "--rlimit-nofile=16384" brickSrcs."vm-isolated-host"
            && hasSubstr "--translate-uid=squash-host:" brickSrcs."vm-isolated-host"
            && hasSubstr "[ \"$$\" -ne 1 ]" brickSrcs."vm-isolated-host"
            && hasSubstr "198.18.0.0/15" brickSrcs."vm-isolated-host"
            && hasSubstr "64:ff9b::/96" brickSrcs."vm-isolated-host"
            && hasSubstr "-a" brickSrcs."vm-isolated-host"
            && hasSubstr "10.0.2.15" brickSrcs."vm-isolated-host"
            && hasSubstr "OPEN_URL" brickSrcs."vm-gui-wayland"
            && hasSubstr "Deny\\nCopy URL\\nOpen URL" brickSrcs."vm-gui-wayland"
            && hasSubstr "waypipe --no-gpu" brickSrcs."vm-gui-wayland"
            && hasSubstr "isolateWaypipeUid        = true" brickSrcs."vm-gui-wayland"
            && hasSubstr "isolateFido2Uid          = true" brickSrcs."vm-gui-wayland"
            && hasSubstr "--prompt-server" brickSrcs."vm-gui-wayland"
            && hasSubstr "char-hidraw rw" brickSrcs."vm-gui-wayland"
            && hasSubstr "kikko-fido2-prompt" brickSrcs."vm-gui-wayland"
            && hasSubstr "40000 + config.cid" brickSrcs."vm-gui-wayland"
            && hasSubstr "3770 root \${u}" brickSrcs."vm-gui-wayland"
            && hasSubstr "AssertPathExists" brickSrcs."vm-gui-wayland"
            && !(hasSubstr "ConditionPathExists" brickSrcs."vm-gui-wayland")
            && hasSubstr "--upstream-uid" brickSrcs."vm-gui-wayland"
            && hasSubstr "--allowlist" brickSrcs."vm-gui-wayland"
            && hasSubstr "--no-fullscreen" brickSrcs."vm-gui-wayland"
            && hasSubstr "--validate-url" brickSrcs."vm-gui-wayland"
            && hasSubstr "--scrub-clip" brickSrcs."vm-gui-wayland"
            && !(hasSubstr "\\xc2[\\x80-\\x9f]" brickSrcs."vm-gui-wayland")
            && hasSubstr "LimitCORE" brickSrcs."vm-gui-wayland"
            && hasSubstr "PUSH_LEN" brickSrcs."vm-gui-wayland"
            && hasSubstr "kikko-waypipe-" brickSrcs."vm-gui-wayland"
            && hasSubstr "--peer-uid" brickSrcs."vm-gui-wayland"
            && hasSubstr "--listen-unix" brickSrcs."vm-gui-wayland"
            && hasSubstr "--app-id-prefix" brickSrcs."vm-gui-wayland"
            && hasSubstr "KIKKO_EXPECTED_UID" brickSrcs."vm-gui-wayland"
            && hasSubstr "--timeout-ms 10000" brickSrcs."vm-gui-wayland"
            && hasSubstr "exec 9>&-" brickSrcs."vm-gui-wayland"
            && hasSubstr "shopt -s nullglob" brickSrcs."desktop-hyprland-seatd"
            && hasSubstr "HYPRLAND_INSTANCE_SIGNATURE" brickSrcs."desktop-hyprland-seatd"
            && hasSubstr "displayManager" brickSrcs."desktop-hyprland-seatd"
            && hasSubstr "tuigreet" brickSrcs."desktop-hyprland-seatd"
            && hasSubstr "agreety" brickSrcs."desktop-hyprland-seatd"
            && hasSubstr "x11Support" brickSrcs."desktop-hyprland-seatd"
            && hasSubstr "hyprctl" brickSrcs."desktop-hyprland-seatd"
            && hasSubstr "windowrule = border_color" brickSrcs."desktop-hyprland-seatd"
            && !(hasSubstr "windowrulev2" brickSrcs."desktop-hyprland-seatd")
            && hasSubstr "lib.recursiveUpdate" brickSrcs."pam-hardening"
            && hasSubstr "greetd" brickSrcs."pam-hardening"
            && hasSubstr "dbus-broker" brickSrcs."mounts-softpanorama"
            && hasSubstr "th dport { 53, 853 } reject" brickSrcs."net-dnscrypt-nftables"
            && hasSubstr "UsePAM" brickSrcs."ssh-sftp-airlock"
            && hasSubstr "reproducible-deferred" brickSrcs."kernel-hardened"
            && hasSubstr "reproducible-external" brickSrcs."kernel-hardened"
            && hasSubstr "signedKernelPackages" brickSrcs."kernel-hardened"
            && hasSubstr "intel_iommu=on" brickSrcs."kernel-hardened"
            && hasSubstr "kikko-empty-module-sig-key" brickSrcs."kernel-hardened"
            && hasSubstr "@@ -4,5 +4,5 @@" brickSrcs."kernel-hardened"
            && hasSubstr "PRIVATE KEY" brickSrcs."kernel-hardened"
            && hasSubstr "enableVfio" brickSrcs."kernel-hardened"
            && hasSubstr "pcie_acs_override" brickSrcs."kernel-hardened"
            && hasSubstr "kikko-vfio-preflight-" brickSrcs."vm-gpu-passthrough"
            && hasSubstr "driver_override" brickSrcs."vm-gpu-passthrough"
            && hasSubstr "gpuLeaseGroup" brickSrcs."vm-gpu-passthrough"
            && hasSubstr "kikko-vm-deliver" brickSrcs."vm-gpu-passthrough"
            && hasSubstr "rescue-no-vfio" brickSrcs."vm-gpu-passthrough"
            && hasSubstr "kikko-vfio-audit" brickSrcs."vm-gpu-passthrough"
            && !(hasSubstr "\"virtio-balloon-pci\"" brickSrcs."vm-gpu-passthrough")
            && hasSubstr "kikko-sys-gui-handoff" brickSrcs."vm-sys-gui"
            && hasSubstr "kikko-sys-gui-watchdog" brickSrcs."vm-sys-gui"
            && hasSubstr "kikko-sys-gui-console-restore" brickSrcs."vm-sys-gui"
            && hasSubstr "SYS_GUI_READY" brickSrcs."vm-sys-gui"
            && hasSubstr "--ch-target" brickSrcs."vm-sys-gui"
            && hasSubstr "./desktop-hyprland-seatd.nix" brickSrcs."vm-sys-gui"
            && hasSubstr "host-tty-rescue" brickSrcs."vm-sys-gui"
            && !(hasSubstr "\"virtio-balloon-pci\"" brickSrcs."vm-sys-gui")
            && builtins.pathExists ../docs/sys-gui.md
            && hasSubstr "kikko-persist-audit" brickSrcs."ephemeral-root"
            && hasSubstr "kikko-persist-diff" brickSrcs."ephemeral-root"
            && hasSubstr "kikko-persist-passwd" brickSrcs."ephemeral-root"
            && hasSubstr "bsdtar --format mtree" brickSrcs."ephemeral-root"
            && hasSubstr "users.mutableUsers == false" brickSrcs."ephemeral-root"
            && hasSubstr "/var/lib/systemd/linger" brickSrcs."ephemeral-root"
            && hasSubstr "kikko-etc-diff" brickSrcs."etc-overlay-audit"
            && hasSubstr "system.etc.overlay" brickSrcs."etc-overlay-audit"
            && hasSubstr "0:0" brickSrcs."etc-overlay-audit"
            && !(hasSubstr "EPOCH.json" brickSrcs."etc-overlay-audit")
            && !(hasSubstr "zramSwap" brickSrcs."etc-overlay-audit")
            && !(builtins.pathExists ../bricks/boot-secure-limine.nix)
            && hasSubstr "SUBSYSTEM==\"hidraw\", GROUP=\"fido\"" brickSrcs."vm-app-guests"
            && hasSubstr "GROUP=\"kikko-uhid\"" brickSrcs."vm-app-guests"
            && hasSubstr "allowUnfreePredicate" brickSrcs."vm-app-guests"
            && hasSubstr "StartLimitIntervalSec" brickSrcs."vm-app-guests"
            && hasSubstr "--local-clipboard" brickSrcs."vm-app-guests"
            && !(hasSubstr "wayland-clip-proxy" brickSrcs."vm-app-guests")
            && !(builtins.pathExists ../rust/bins/kikko-guest-ipc/src/wl_clip.rs)
            && builtins.pathExists ../pkgs/waypipe-local-clip.nix
            && builtins.pathExists ../pkgs/patches/waypipe-local-clipboard.patch
            && hasSubstr "LAUNCH_LEN" brickSrcs."vm-app-guests";
          allDiskoBricksPureAndSmall = builtins.all (n:
            let s = diskoSrcs.${n}; in
            !(hasSubstr "kikkoVars" s)
            && !(hasSubstr "storagePlan" s)
            && hasSubstr "# --- config.h ---" s
            && hasSubstr "# --- /config.h ---" s
            && builtins.stringLength s < 7000
          ) diskoNames;
          configHeaderNormalizedBricks = builtins.all (n:
            let
              s     = brickSrcs.${n};
              parts = lib.splitString "\n  # --- config.h ---\n" s;
              body  = if builtins.length parts == 2 then builtins.head (lib.splitString "\n  # --- /config.h ---\n" (builtins.elemAt parts 1)) else "";
              uKnob = catalog.bricks.${n}.userKnob or null;
            in
            (catalog.bricks.${n}.hasConfigHeader or false) == true
            && builtins.length parts == 2
            && body != ""
            && !(hasSubstr "pkgs." body)
            && (uKnob == null || hasSubstr "${uKnob}" body)
          ) brickNames;
          foundationBrickNames = builtins.attrNames (catalog.foundation.bricks or {});
          isolationBrickNames  = builtins.attrNames (catalog.isolation.bricks or {});
          containedAppNames    = builtins.attrNames (catalog.isolation.containedApps or {});
          containedAppUids     = map (n: catalog.isolation.containedApps.${n}.uid) containedAppNames;
          containedAppCids     = map (n: catalog.isolation.containedApps.${n}.cid) containedAppNames;
          appliancesIntegrity =
            (catalog.schemaVersion or 0) == 2
            && !(hasSubstr "kikkoVars" catalogSrc)
            && !(hasSubstr "gomplate" catalogSrc)
            && builtins.stringLength catalogJson > 2000
            && (catalog.bootstrapContract.zeroCostAbstraction or false) == true
            && (catalog.bootstrapContract.installedBootstrapperOnHost or true) == false
            && (catalog.bootstrapContract.configHeader.startMarker or "") == "# --- config.h ---"
            && (catalog.bootstrapContract.configHeader.endMarker or "") == "# --- /config.h ---"
            && (catalog.bootstrapContract.configHeader.maxBlocksPerFile or 0) == 1
            && (catalog.bootstrapContract.configHeader.canonicalRedactionSentinel or "") == "# --- config.h (redacted) ---"
            && (catalog.bootstrapContract.diskoInvocationPolicy or "") == "locked-flake-input-only"
            && (catalog.bootstrapContract.unfreePolicy or "") == "guest-scoped-allowlist-only"
            && (catalog.bootstrapContract.pinnedInputs.nixpkgs.rev or "") != ""
            && (catalog.bootstrapContract.pinnedInputs.disko.narHash or "") != ""
            && builtins.elem "flake.lock" (catalog.bootstrapContract.emittedFiles or [])
            && builtins.elem "PROVENANCE.json" (catalog.bootstrapContract.emittedFiles or [])
            && (catalog.bootstrapContract.architecture or "") == "option-b-plan-inspect-execute"
            && (catalog.bootstrapContract.referencePlanner or "") == "scripts/kikko-plan.janet"
            && (catalog.bootstrapContract.bodySha256Scope or "") == "upstream-logic-drift-detection-only"
            && (catalog.bootstrapContract.integrityPolicy or "") == "detached-ssh-sig-on-sealed-provenance"
            && (catalog.bootstrapContract.signatureNamespace or "") == "kikko-provenance-v1"
            && builtins.elem "recoveryMdSha256" (catalog.bootstrapContract.requiredRecoveryFields or [])
            && builtins.elem "acceptedDowngrades" (catalog.bootstrapContract.requiredRecoveryFields or [])
            && builtins.all (bn: catalog.bootstrapContract.securityPolicy ? ${bn}) brickNames
            && (catalog.bootstrapContract.securityPolicy.polkit-ban.enable or false) == true
            && (catalog.bootstrapContract.securityPolicy.ssh-sftp-airlock.passwordAuth or true) == false
            && (catalog.bootstrapContract.securityPolicy.ssh-sftp-airlock.autoStart or true) == false
            && (catalog.bootstrapContract.securityPolicy.kernel-hardened.tier or "") == "strict"
            && (catalog.bootstrapContract.securityPolicy.kernel-hardened.enableIntelMei or true) == false
            && (catalog.bootstrapContract.securityPolicy.etc-overlay-audit.mutable or true) == false
            && (catalog.bootstrapContract.securityPolicy.vm-isolated-host.vsockBackend or "") == "vhost-user"
            && (catalog.bootstrapContract.securityPolicy.net-dnscrypt-nftables.extraInputRules or "x") == ""
            && (catalog.bootstrapContract.securityPolicy.net-dnscrypt-nftables.allowedTcpPorts or [ 1 ]) == []
            && (catalog.bootstrapContract.securityPolicy.net-dnscrypt-nftables.allowedUdpPorts or [ 1 ]) == []
            && (catalog.bootstrapContract.securityPolicy.vm-patch-airlock.allowExecMode or true) == false
            && (catalog.bootstrapContract.securityPolicy.vm-gpu-passthrough.defaultOffline or false) == true
            && (catalog.bootstrapContract.securityPolicy.vm-gpu-passthrough.allowLookingGlass or true) == false
            && (catalog.bootstrapContract.securityPolicy.vm-gpu-passthrough.allowUnsafeReset or true) == false
            && (catalog.bootstrapContract.securityPolicy.vm-gpu-passthrough.enableRescueBootEntry or false) == true
            && (catalog.bootstrapContract.securityPolicy.vm-sys-gui.enableRescueBootEntry or false) == true
            && (catalog.bootstrapContract.securityPolicy.vm-sys-gui.allowUnsafeReset or true) == false
            && builtins.all (ca: (catalog.isolation.containedApps.${ca}.sharedDirReadOnly or false) == true) containedAppNames
            && (catalog.bootstrapContract.securityPolicy.vm-gui-wayland.isolateWaypipeUid or false) == true
            && (catalog.bootstrapContract.securityPolicy.vm-gui-wayland.isolateFido2Uid or false) == true
            && builtins.all (bn:
              let b = catalog.bricks.${bn}; in
              builtins.stringLength (b.sha256 or "") == 64
              && builtins.stringLength (b.bodySha256 or "") == 64
              && (b.bytes or 0) > 100
              && (b.standaloneCopy || builtins.length (builtins.attrNames (b.transitiveFiles or {})) >= 2)
            ) brickNames
            && builtins.all (dn:
              let d = catalog.foundation.diskoModules.${dn}; in
              builtins.stringLength (d.sha256 or "") == 64
              && builtins.stringLength (d.bodySha256 or "") == 64
              && d.hasConfigHeader == true
              && hasSubstr "run .#disko -- --mode mount ./disko.nix" (d.recovery.diskoMountCmd or "")
            ) diskoNames
            && builtins.all (tn:
              let t = catalog.isolation.rustTools.${tn}; in
              (t.version or "") == "0.3.0"
              && (t.packageAttr or "") == tn
              && builtins.stringLength (t.cargoLockSha256 or "") == 64
              && builtins.length (builtins.attrNames (t.sourceFiles or {})) >= 5
            ) (builtins.attrNames (catalog.isolation.rustTools or {}))
            && catalog.isolation.containedApps.antigravity.allowUnfreePackages == [ "antigravity" ]
            && !(hasSubstr "config.allowUnfree = true" brickSrcs."vm-app-guests")
            && hasSubstr "allowUnfreePredicate" brickSrcs."vm-app-guests"
            && hasSubstr "packages.\${system}.disko" (builtins.readFile ../templates/bare/flake.nix)
            && hasSubstr "nixos-26.05" (builtins.readFile ../templates/bare/flake.nix)
            && hasSubstr "--build-id=none" ipcNixSrc
            && hasSubstr "doInstallCheck = true;" ipcNixSrc
            && hasSubstr "GNU_RELRO" ipcNixSrc
            && hasSubstr "readelf -W -l" ipcNixSrc
            && hasSubstr "noexecstack" ipcNixSrc
            && configHeaderNormalizedBricks
            && builtins.elem "RECOVERY.md" (catalog.bootstrapContract.emittedFiles or [])
            && builtins.elem "SHA256SUMS" (catalog.bootstrapContract.emittedFiles or [])
            && builtins.elem "baseline.tar" (catalog.bootstrapContract.emittedFiles or [])
            && builtins.length foundationBrickNames == 10
            && builtins.length isolationBrickNames == 6
            && builtins.all (b: !(builtins.elem b isolationBrickNames)) foundationBrickNames
            && builtins.all (b: catalog.foundation.bricks.${b}.realm == "foundation") foundationBrickNames
            && builtins.all (b: catalog.isolation.bricks.${b}.realm == "isolation") isolationBrickNames
            && builtins.attrNames catalog.bricks == brickNames
            && builtins.attrNames catalog.diskoModules == diskoNames
            && builtins.attrNames catalog.foundation.diskoModules == diskoNames
            && builtins.all (dn:
              let r = catalog.foundation.diskoModules.${dn}.recovery or {}; in
              builtins.isString (r.diskoMountCmd or null)
              && builtins.isString (r.enterCmd or null)
              && builtins.isString (r.verifyMountCmd or null)
              && builtins.length (r.preflightSteps or []) >= 2
              && builtins.length (r.preMountSteps or []) >= 1
              && builtins.length (r.unlockSteps or []) >= 1
              && builtins.length (r.mounts or []) >= 2
              && (builtins.head r.mounts).target == "/mnt"
              && builtins.any (m: m.target == "/mnt/boot") r.mounts
              && builtins.length (r.teardownSteps or []) >= 2
              && builtins.length (r.liveUsbPackages or []) >= 1
              && builtins.elem "flush" (r.espMountOptions or [])
            ) diskoNames
            && builtins.elem "thin-provisioning-tools" catalog.foundation.diskoModules.xfs-thin-lvm.recovery.liveUsbPackages
            && !(builtins.elem "sudo zfs unmount -a" catalog.foundation.diskoModules.zfs-native.recovery.teardownSteps)
            && builtins.length containedAppNames == 4
            && builtins.elem "antigravity" containedAppNames
            && builtins.elem "firefox" containedAppNames
            && builtins.elem "libreoffice" containedAppNames
            && builtins.elem "dev-sandbox" containedAppNames
            && builtins.length (lib.unique containedAppUids) == builtins.length containedAppUids
            && builtins.length (lib.unique containedAppCids) == builtins.length containedAppCids
            && catalog.isolation.containedApps.antigravity.allowUnfree == true
            && catalog.isolation.containedApps.firefox.fido2 == true
            && catalog.isolation.containedApps.libreoffice.offline == true
            && catalog.isolation.containedApps.dev-sandbox.urlBroker == true
            && builtins.length appNames == 7
            && builtins.elem "bare" appNames
            && builtins.elem "server-airlock" appNames
            && builtins.elem "laptop-minimal" appNames
            && builtins.elem "hypervisor-minimal" appNames
            && builtins.elem "app-hypervisor" appNames
            && builtins.elem "studio-workstation" appNames
            && builtins.elem "headless-sys-gui" appNames
            && builtins.all (an:
              let a = catalog.appliances.${an}; in
              (catalog.foundation.diskoModules ? ${a.defaultDisko})
              && (a.foundationBricks ++ a.isolationBricks) == a.bricks
              && builtins.all (b: catalog.foundation.bricks ? ${b}) a.foundationBricks
              && builtins.all (b: catalog.isolation.bricks ? ${b}) a.isolationBricks
              && builtins.all (b: catalog.bricks ? ${b}) a.optionalBricks
              && builtins.all (ca: catalog.isolation.containedApps ? ${ca}) a.defaultContainedApps
            ) appNames
            && builtins.elem "antigravity" catalog.appliances.app-hypervisor.defaultContainedApps
            && builtins.elem "firefox" catalog.appliances.app-hypervisor.defaultContainedApps
            && hasSubstr "lib.brickCatalog          = brickCatalogVal;" flakeSrc
            && hasSubstr "lib.mkDiskoLayout         = vmLib.mkDiskoLayout;" flakeSrc
            && hasSubstr "lib.planContract          =" flakeSrc;
        in
        {
          allElevenBricksExportedAndZeroKikkoVars =
            builtins.elem "polkit-ban" brickNames
            && builtins.elem "mounts-softpanorama" brickNames
            && builtins.elem "pam-hardening" brickNames
            && builtins.elem "wifi-iwd-impala" brickNames
            && builtins.elem "net-dnscrypt-nftables" brickNames
            && builtins.elem "ssh-sftp-airlock" brickNames
            && builtins.elem "kernel-hardened" brickNames
            && builtins.elem "desktop-hyprland-seatd" brickNames
            && builtins.elem "ephemeral-root" brickNames
            && builtins.elem "etc-overlay-audit" brickNames
            && builtins.elem "vm-isolated-host" brickNames
            && builtins.elem "vm-gui-wayland" brickNames
            && builtins.elem "vm-patch-airlock" brickNames
            && builtins.elem "vm-app-guests" brickNames
            && builtins.elem "vm-gpu-passthrough" brickNames
            && builtins.elem "vm-sys-gui" brickNames
            && builtins.length brickNames == 16
            && allBricksPureAndSmall
            && criticalBrickRegressionsGuarded;

          diskoModulesAndStandaloneRustToolsExported =
            builtins.elem "btrfs-luks2" diskoNames
            && builtins.elem "ext4-luks2" diskoNames
            && builtins.elem "xfs-thin-lvm" diskoNames
            && builtins.elem "zfs-native" diskoNames
            && builtins.length diskoNames == 4
            && allDiskoBricksPureAndSmall
            && hasSubstr "diskoModules = import ./bricks/disko;" flakeSrc
            && hasSubstr "standaloneRustPkgsX86" flakeSrc
            && hasSubstr "standaloneRustPkgsAarch64" flakeSrc
            && hasSubstr "allowedReferences = [];" ipcNixSrc
            && hasSubstr "kikko-fido2-broker  = mkStandaloneStaticBin" ipcNixSrc;

          pureDataAppliancesAndBrickCatalogValid = appliancesIntegrity;
        };
      expected = {
        allElevenBricksExportedAndZeroKikkoVars    = true;
        diskoModulesAndStandaloneRustToolsExported = true;
        pureDataAppliancesAndBrickCatalogValid     = true;
      };
    };

    optionBDiskoBuilderAndIntegrityBricks = {
      expr =
        let
          hasSubstr = sub: s: builtins.length (lib.splitString sub s) > 1;
          builder   = vmLib.diskoBuilder;
          kcfgLib   = import ../modules/kernel/kconfig.nix { inherit lib; };
          bch = builder.mkDiskoLayout {
            storage = {
              targetDisk = "/dev/nvme0n1";
              filesystem = "bcachefs";
              encryption.mode = "luks";
              boot = { loader = "limine"; layout = "split"; encryption = "none"; };
            };
          };
          xfsThin = builder.mkDiskoLayout {
            storage = {
              targetDisk = "/dev/vda";
              filesystem = "xfs";
              lvm = { enable = true; thinPool = true; volumes = { root.size = "50G"; home.size = "300G"; }; };
              encryption.mode = "luks";
              boot = { loader = "limine"; layout = "split"; encryption = "none"; };
            };
          };
          detLimine = builder.mkDiskoLayout {
            storage = {
              targetDisk     = "/dev/disk/by-id/nvme-Kikko_Root_Test";
              bootDisk       = "/dev/disk/by-id/usb-Kikko_Boot_Test";
              detachedHeader = true;
              filesystem     = "btrfs";
              encryption.mode = "luks";
              luksRoot.payloadOffset = 0;
              boot = { loader = "limine"; layout = "split"; encryption = "none"; };
            };
          };
          detGrub = builder.mkDiskoLayout {
            storage = {
              targetDisk     = "/dev/disk/by-id/nvme-Kikko_Root_Test";
              bootDisk       = "/dev/disk/by-id/usb-Kikko_Boot_Test";
              detachedHeader = true;
              filesystem     = "ext4";
              encryption.mode = "luks";
              luksRoot.payloadOffset = 0;
              boot = { loader = "grub"; layout = "split"; encryption = "grub-luks2"; };
            };
          };
          luks1Unified = builder.mkDiskoLayout {
            storage = {
              targetDisk = "/dev/vda";
              filesystem = "xfs";
              encryption = { mode = "luks"; luksVersion = "luks1"; };
              boot = { loader = "grub"; layout = "unified"; encryption = "grub-luks1"; };
            };
          };
          zfsNat = builder.mkDiskoLayout {
            storage = {
              targetDisk = "/dev/vda";
              filesystem = "zfs";
              encryption.mode = "native";
              zfs.hostId = "5e71c0de";
              boot = { loader = "limine"; layout = "split"; encryption = "none"; };
            };
          };
          zfsReservedEval = builtins.tryEval (builder.mkDiskoLayout {
            storage = {
              targetDisk = "/dev/vda";
              filesystem = "zfs";
              encryption.mode = "native";
              zfs.hostId = "a1b2c3d4";
              boot = { loader = "limine"; layout = "split"; encryption = "none"; };
            };
          }).devices;
          bchNat = builder.mkDiskoLayout {
            storage = {
              targetDisk = "/dev/vda";
              filesystem = "bcachefs";
              encryption.mode = "native";
              boot = { loader = "limine"; layout = "split"; encryption = "none"; };
            };
          };
          linLvm = builder.mkDiskoLayout {
            storage = {
              targetDisk = "/dev/vda";
              filesystem = "ext4";
              lvm = { enable = true; thinPool = false; };
              encryption.mode = "luks";
              boot = { loader = "limine"; layout = "split"; encryption = "none"; };
            };
          };
          xfsThinEph = builder.mkDiskoLayout {
            ephemeralRoot = true;
            storage = {
              targetDisk = "/dev/nvme0n1";
              filesystem = "xfs";
              lvm = {
                enable   = true;
                thinPool = true;
                volumes  = { root.size = "50G"; home.size = "300G"; };
              };
              encryption.mode = "luks";
              boot = { loader = "limine"; layout = "split"; encryption = "none"; };
            };
          };
          badDiskPathEval = builtins.tryEval (builder.mkDiskoLayout {
            storage = {
              targetDisk = "/dev/sda; id";
              filesystem = "btrfs";
              encryption.mode = "luks";
              boot = { loader = "limine"; layout = "split"; encryption = "none"; };
            };
          }).devices;
        in
        {
          bcachefsLuks2LimineOk =
            bch.devices.disk.main.content.partitions.root.content.content.format == "bcachefs"
            && bch.devices.disk.main.content.partitions.esp.content.mountpoint == "/boot"
            && builtins.elem "bcachefs" (bch.nixosConfig.boot.initrd.kernelModules or [])
            && hasSubstr "# --- config.h ---" bch.standaloneDiskoNix
            && hasSubstr "bcachefs" bch.recovery.repairHint;
          xfsThinCustomSizesOk =
            xfsThin.devices.lvm_vg.vg0.lvs.root.size == "50G"
            && xfsThin.devices.lvm_vg.vg0.lvs.home.size == "300G"
            && xfsThin.nixosConfig.services.lvm.boot.thin.enable == true
            && hasSubstr "thin_pool_autoextend_threshold = 80" xfsThin.nixosConfig.environment.etc."lvm/lvm.conf".text
            && builtins.any (s: hasSubstr "dm_thin_pool" s) xfsThin.recovery.unlockSteps
            && builtins.any (s: hasSubstr "thin_check_executable" s) xfsThin.recovery.unlockSteps
            && hasSubstr "/dev/vg0/root" xfsThin.recovery.repairHint
            && xfsThinEph.devices.lvm_vg.vg0.lvs.root.size == "50G"
            && xfsThinEph.devices.lvm_vg.vg0.lvs.home.size == "300G"
            && (xfsThinEph.devices.lvm_vg.vg0.lvs ? var_log)
            && !(xfsThinEph.devices.lvm_vg.vg0.lvs ? var)
            && !(xfsThinEph.devices.lvm_vg.vg0.lvs ? ai-vms);
          detachedHeaderAndBootableDiskoOk =
            (detLimine.devices.disk ? boot)
            && detLimine.devices.disk.main.content.settings.header == "/run/kikko-boot-hdr/kikko-root-luks.hdr"
            && builtins.elem "--offset" detLimine.devices.disk.main.content.extraFormatArgs
            && hasSubstr "umount \"/run/kikko-boot-hdr\"" (detLimine.devices.disk.main.content.postCreateHook or "")
            && detLimine.nixosConfig.boot.initrd.luks.devices.crypted-root.header.content == "/kikko-root-luks.hdr:/dev/disk/by-partlabel/disk-boot-esp"
            && hasSubstr "lib.mkForce \"/kikko-root-luks.hdr:/dev/disk/by-partlabel/disk-boot-esp\"" detLimine.standaloneDiskoNix
            && builtins.any (s: hasSubstr "--header /tmp/kikko-hdr/kikko-root-luks.hdr" s) detLimine.recovery.unlockSteps
            && detGrub.nixosConfig.boot.initrd.luks.devices.crypted-root.header.content == "/kikko-root-luks.hdr:/dev/mapper/crypted-boot"
            && (detGrub.nixosConfig.boot.initrd.systemd.services ? "systemd-cryptsetup@crypted\\x2droot")
            && builtins.elem "--sector-size" detGrub.devices.disk.boot.content.partitions.boot.content.extraFormatArgs
            && builtins.any (s: hasSubstr "/dev/mapper/crypted-boot /tmp/kikko-hdr" s) detGrub.recovery.unlockSteps;
          luks1ZfsAndBcachefsGuardsOk =
            hasSubstr "--persistent" (luks1Unified.devices.disk.main.content.partitions.root.content.preCreateHook or "")
            && builtins.elem "nrext64=0" (luks1Unified.devices.disk.main.content.partitions.root.content.content.extraArgs or [])
            && !zfsReservedEval.success
            && !badDiskPathEval.success
            && zfsNat.nixosConfig.boot.zfs.devNodes == "/dev/disk/by-partlabel"
            && (zfsNat.devices.zpool.rpool.datasets ? var)
            && !(zfsNat.devices.zpool.rpool.datasets.root.options ? mountpoint)
            && builtins.any (s: hasSubstr "-d /dev/disk/by-partlabel" s) zfsNat.recovery.unlockSteps
            && hasSubstr "zfsHostId = \"5e71c0de\";" zfsNat.standaloneDiskoNix
            && builtins.all (m: builtins.elem "zfsutil" (m.options or [])) (builtins.filter (m: m.fsType == "zfs") zfsNat.recovery.mounts)
            && hasSubstr "keyctl link @u @s" (bchNat.devices.disk.main.content.partitions.root.content.preMountHook or "")
            && linLvm.devices.lvm_vg.vg0.lvs.home.priority == 1500
            && !(linLvm.devices.lvm_vg.vg0.lvs.root ? priority)
            && !(linLvm.nixosConfig ? environment);
        };
      expected = {
        bcachefsLuks2LimineOk          = true;
        xfsThinCustomSizesOk           = true;
        detachedHeaderAndBootableDiskoOk = true;
        luks1ZfsAndBcachefsGuardsOk    = true;
      };
    };
  };

  failures = lib.runTests assertions;
  total    = builtins.length (builtins.attrNames assertions);
  firstVmJsonKey    = builtins.head (builtins.filter (k: lib.hasPrefix "kikko/vms/" k) (builtins.attrNames cliMod.environment.etc));
  firstAppVmJsonKey = builtins.head (builtins.filter (k: lib.hasPrefix "kikko/app-vms/" k) (builtins.attrNames microvmMod.environment.etc));
  sampleGuestCfg    = (builtins.head (builtins.attrValues guestMod.kikko.guest.uniqueVmProfiles)).guestConfig;
in
{
  ok      = failures == [];
  inherit total;
  passed  = total - (builtins.length failures);
  failed  = failures;
  ctlJson = hostMod.environment.etc."kikko/ctl.json".text;
  jsonPayloads = {
    ctl           = hostMod.environment.etc."kikko/ctl.json".text;
    vmRuntime     = hostMod.environment.etc."kikko/vm-runtime.json".text;
    vmManifest    = cliMod.environment.etc.${firstVmJsonKey}.text;
    appVmManifest = microvmMod.environment.etc.${firstAppVmJsonKey}.text;
    guestBroker   = sampleGuestCfg.environment.etc."kikko/guest-broker.json".text;
  };
  gomplateContexts = {
    etc          = kikkoHost.etcGomplateContext;
    dotfiles     = kikkoHost.mkDotfilesGomplateContext {
      isHost         = false;
      pluginPackPath = "/mock-store/nvim-pack";
      vmLanguages    = primaryVm.languages;
      vmLsp          = primaryVm.lsp;
      vmHelix        = primaryVm.helix;
      vmGui          = primaryVm.gui;
      vmCross        = primaryVm.cross;
    };
    dotfilesHost = kikkoHost.mkDotfilesGomplateContext { isHost = true; };
    docs         = kikkoHost.mkDocsGomplateContext { isHost = true; };
    docsGuest    = kikkoHost.mkDocsGomplateContext { isHost = false; };
  };
}
