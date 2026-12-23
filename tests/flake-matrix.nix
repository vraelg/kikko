# tests/flake-matrix.nix
/**
  Offline real-Nixpkgs `.drvPath` topology matrix evaluator for Kikko (`verify.janet --flake`).

  Evaluates full `nixosConfigurations` `.drvPath` closures against the locked `flake.lock`
  inputs (`nixpkgs`, `disko`, `hjem`) across all 6 canonical Kikko storage, bootloader,
  encryption, and Guest/App VM topologies—plus `install-iso`, `nvim-config`, and `helix-config`—
  guaranteeing `tests/eval.nix` mock coverage and real NixOS module evaluation never drift apart.

  # Type

  ```nix
  { flake ? AttrSet } -> AttrSet
  ```

  # Inputs

  `args`
  : Optional `flake` override (defaults to `builtins.getFlake ("path:" + toString ./..)`).
*/
{ flake ? builtins.getFlake ("path:" + toString ./..) }:
let
  vmLib  = flake.lib.vms;
  guests = vmLib.guests;
  mixins = vmLib.mixins;

  testGrubHash = "grub.pbkdf2.sha512.10000.00.00";
in
{
  btrfsGrub =
    (flake.lib.mkWorkstation {
      system.grubPasswordHash = testGrubHash;
    }).config.system.build.toplevel.drvPath;

  bcachefsGrub =
    (flake.lib.mkWorkstation {
      system.grubPasswordHash = testGrubHash;
      storage.filesystem      = "bcachefs";
    }).config.system.build.toplevel.drvPath;

  limineSecBoot =
    (flake.lib.mkWorkstation {
      storage = {
        boot = {
          loader     = "limine";
          layout     = "split";
          encryption = "none";
          limine.secureBoot = true;
        };
        unlock.policy = "single-prompt";
      };
    }).config.system.build.toplevel.drvPath;

  zfsNative =
    (flake.lib.mkWorkstation {
      storage = {
        filesystem      = "zfs";
        encryption.mode = "native";
        boot = {
          loader     = "limine";
          layout     = "split";
          encryption = "none";
        };
        unlock.policy = "single-prompt";
        zfs = {
          poolName = "rpool";
          hostId   = "8425e349";
          ashift   = 12;
        };
      };
    }).config.system.build.toplevel.drvPath;

  xfsThinLvmCryptenroll =
    (flake.lib.mkWorkstation {
      storage = {
        filesystem = "xfs";
        lvm = {
          enable   = true;
          vgName   = "vg0";
          thinPool = true;
        };
        boot = {
          loader     = "limine";
          layout     = "split";
          encryption = "none";
        };
        unlock = {
          policy = "cryptenroll";
          cryptenroll = {
            method   = "tpm2+pin";
            tpm2Pcrs = "0+7";
          };
        };
      };
    }).config.system.build.toplevel.drvPath;

  detachedHeaderDualDisk =
    (flake.lib.mkWorkstation {
      system.grubPasswordHash = testGrubHash;
      storage = {
        targetDisk     = "/dev/disk/by-id/nvme-Kikko_Root_Test";
        bootDisk       = "/dev/sda";
        detachedHeader = true;
      };
    }).config.system.build.toplevel.drvPath;

  omniRoboticsAndCrosvmGpu =
    let
      ws = flake.lib.mkWorkstation {
        system = {
          isolateVmUids = true;
          allowUnfree   = true;
          gitPager      = "comview";
        };
        storage = {
          boot = {
            loader     = "limine";
            layout     = "split";
            encryption = "none";
          };
          unlock.policy = "single-prompt";
        };
        vms = {
          omni     = guests.omni [ mixins.strictGuestKernel ] {
            lsp.providers = {
              c          = "ccls";
              clojure    = "clojure-lsp";
              csharp     = "roslyn";
              elixir     = "expert";
              html       = "superhtml";
              javascript = "tsgo";
              lua        = "emmylua-ls";
              nim        = "nimlsp";
              perl       = "perl-languageserver";
              php        = "intelephense";
              python     = "ty";
              ruby       = "solargraph";
            };
          };
          robotics = guests.robotics [ mixins.gitPagerDifftastic ];
        };
        appVms = {
          firefox = guests.app-firefox [ mixins.crosvmGpu mixins.erofsStore ];
          office  = guests.app-libreoffice mixins.hardlinkVirtiofsStore;
        };
      };
      omniVm = builtins.head (builtins.filter (v: v.id == "omni") ws.config.kikko.vars.normalizedVms);
      ffApp  = builtins.head (builtins.filter (v: v.shortAlias == "firefox") ws.config.kikko.microvm.normalizedAppVms);
      omniKernelDrv = ws.config.kikko.guest.uniqueVmProfiles.${omniVm.profileKey}.guestConfig.boot.kernelPackages.kernel.drvPath;
      ffKernelDrv   = ws.config.kikko.microvm.appVmProfiles.${ffApp.profileKey}.guestConfig.boot.kernelPackages.kernel.drvPath;
    in
    if omniKernelDrv != flake.packages.x86_64-linux.kernel-guest-can-wine.drvPath then
      throw "guests.omni Guest kernel diverged from packages.x86_64-linux.kernel-guest-can-wine!"
    else if ffKernelDrv != flake.packages.x86_64-linux.kernel-guest-gpu.drvPath then
      throw "crosvm-gpu App VM kernel diverged from packages.x86_64-linux.kernel-guest-gpu!"
    else
      ws.config.system.build.toplevel.drvPath;

  ext4LvmDoasPamWindowsKvm =
    (flake.lib.mkWorkstation {
      system = {
        useDoas          = true;
        disableIpv6      = false;
        grubPasswordHash = testGrubHash;
      };
      pam = {
        sshUsePam = true;
      };
      serialConsole = {
        host = true;
      };
      host = {
        windowsKvm = true;
      };
      storage = {
        filesystem = "ext4";
        lvm = {
          enable   = true;
          vgName   = "vg0";
          thinPool = false;
        };
        encryption = {
          mode        = "luks";
          luksVersion = "luks1";
        };
        boot = {
          loader     = "grub";
          layout     = "unified";
          encryption = "grub-luks1";
        };
        unlock.policy = "single-prompt";
      };
    }).config.system.build.toplevel.drvPath;

  lanAppVms =
    (flake.lib.mkWorkstation {
      storage = {
        boot = {
          loader     = "limine";
          layout     = "split";
          encryption = "none";
        };
        unlock.policy = "single-prompt";
      };
      vms = {
        remote = guests.remote;
        win    = guests.windows-gui;
      };
      appVms = {
        localsend = guests.app-localsend;
        syncthing = guests.app-syncthing;
      };
    }).config.system.build.toplevel.drvPath;

  airgapCustomCacheAndMapper =
    (flake.lib.mkWorkstation {
      bootstrap = {
        extraSubstituters          = [ "https://cache.corp.internal" ];
        extraTrustedPublicKeys     = [ "corp-cache-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ];
        ignoreUpstreamSubstituters = true;
        augment                    = true;
      };
      system = {
        enableWifi       = false;
        airgap           = true;
        grubPasswordHash = testGrubHash;
      };
      pam = {
        passwordHash    = "sha512";
        passwordRounds  = 700000;
        passwordMaxDays = 99999;
      };
      host = {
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
        luksBoot.mapperName = "bootvault";
        luksRoot.mapperName = "vault";
      };
    }).config.system.build.toplevel.drvPath;

  minimalHostNoVms =
    let
      ws = flake.lib.mkWorkstation (
        flake.lib.hostPresets.minimal // {
          system = {
            grubPasswordHash = testGrubHash;
            airgap           = true;
            enableWifi       = false;
            machineId        = "whonix";
          };
          pam = {
            pwqualityEnable = true;
            pwquality = {
              minlen   = 16;
              minclass = 3;
            };
          };
        }
      );
      stage1Mid = ws.config.boot.initrd.systemd.contents."/etc/machine-id".text or "";
      stage2Mid = ws.config.environment.etc."machine-id".text or "";
    in
    if stage1Mid != "b08dfa6083e7567a1921a715000001fb\n" || stage2Mid != "b08dfa6083e7567a1921a715000001fb\n" then
      throw "Stage-1 / Stage-2 /etc/machine-id mismatch in minimalHostNoVms!"
    else
      ws.config.system.build.toplevel.drvPath;

  minimalHostHypervisor =
    let
      ws = flake.lib.mkWorkstation (
        flake.lib.hostPresets.hypervisor // {
          system.grubPasswordHash = testGrubHash;
        }
      );
    in
    ws.config.system.build.toplevel.drvPath;

  sourceOnlyWorkstation =
    let
      ws = flake.lib.mkWorkstation {
        system = {
          grubPasswordHash      = testGrubHash;
          allowPrebuiltBinaries = false;
        };
      };
      wsPrebuilt = flake.lib.mkWorkstation {
        system = {
          grubPasswordHash      = testGrubHash;
          allowPrebuiltBinaries = true;
        };
      };
      prebuiltAnteHome = wsPrebuilt.pkgs.ante.meta.homepage or "";
      sourceAnteFails = !(builtins.tryEval ws.pkgs.ante.drvPath).success;
      exactSourceCacheParity =
        ws.pkgs.kwt.drvPath == flake.packages.x86_64-linux.kwt-source.drvPath
        && ws.pkgs.comview.drvPath == flake.packages.x86_64-linux.comview-source.drvPath
        && ws.pkgs.clj-pulse.drvPath == flake.packages.x86_64-linux.clj-pulse-source.drvPath
        && ws.pkgs.zigdoc.drvPath == flake.packages.x86_64-linux.zigdoc-source.drvPath
        && ws.pkgs.let-go.drvPath == flake.packages.x86_64-linux.let-go-source.drvPath;
    in
    if prebuiltAnteHome != "https://github.com/AntigmaLabs/ante" then
      throw "Opt-in prebuilt workstation pkgs.ante did not resolve to AntigmaLabs/ante (got ${prebuiltAnteHome})!"
    else if !sourceAnteFails then
      throw "Expected pkgs.ante to fail closed under default system.allowPrebuiltBinaries = false!"
    else if !exactSourceCacheParity then
      throw "Source-only overlay packages diverged from packages.x86_64-linux.*-source .drvPath!"
    else
      ws.config.system.build.toplevel.drvPath;

  sourceOverlayBundle =
    flake.packages.x86_64-linux.source-overlay-bundle.drvPath;

  guestSourceBundle =
    let
      ws = flake.nixosConfigurations.workstation;
      bundle = flake.packages.x86_64-linux.guest-source-bundle;
      ctxDrvs = builtins.attrNames (builtins.getContext bundle.buildCommand);
    in
    if !(builtins.elem ws.pkgs.herdr.drvPath ctxDrvs) then
      throw "guest-source-bundle missing exact pkgs.herdr.drvPath!"
    else if !(builtins.elem ws.pkgs.helix-steel.drvPath ctxDrvs) then
      throw "guest-source-bundle missing exact pkgs.helix-steel.drvPath!"
    else if !(builtins.elem ws.pkgs.steel-helix.drvPath ctxDrvs) then
      throw "guest-source-bundle missing exact pkgs.steel-helix.drvPath!"
    else if flake.packages.x86_64-linux.carp-source.drvPath != ws.pkgs.carp.drvPath then
      throw "carp-source diverged from workstation pkgs.carp.drvPath!"
    else
      bundle.drvPath;

  fastBootstrapFallback =
    let
      ws = flake.lib.mkWorkstation {
        system = {
          grubPasswordHash      = testGrubHash;
          allowPrebuiltBinaries = false;
          allowUnfree           = true;
        };
        bootstrap = {
          fallbackStockKernels   = true;
          fallbackBinaryFriendly = true;
        };
        vms = {
          omni = guests.omni;
        };
      };
      stockKernelDrv = ws.pkgs.linuxPackages_6_18.kernel.drvPath;
      hostKernelDrv  = ws.config.boot.kernelPackages.kernel.drvPath;
      omniVm         = builtins.head (builtins.filter (v: v.id == "omni") ws.config.kikko.vars.normalizedVms);
      omniProfile    = ws.config.kikko.guest.uniqueVmProfiles.${omniVm.profileKey};
      omniKernelDrv  = omniProfile.guestConfig.boot.kernelPackages.kernel.drvPath;
      omniPkgNames   = map (p: p.pname or p.name or "") omniProfile.guestConfig.environment.systemPackages;
    in
    if hostKernelDrv != stockKernelDrv then
      throw "fastBootstrapFallback Host kernel diverged from stock 6.18 (${hostKernelDrv} != ${stockKernelDrv})!"
    else if omniKernelDrv != stockKernelDrv then
      throw "fastBootstrapFallback Guest omni kernel diverged from stock 6.18 (${omniKernelDrv} != ${stockKernelDrv})!"
    else if omniVm.helix.enable || omniVm.languages.carp then
      throw "fastBootstrapFallback did not disable heavy source-built Guest components on omni!"
    else if builtins.elem "herdr" omniPkgNames then
      throw "fastBootstrapFallback did not omit herdr from Guest omni systemPackages!"
    else if ws.config.kikko.vars.allowPrebuiltBinaries != true then
      throw "fastBootstrapFallback did not relax system.allowPrebuiltBinaries to true!"
    else
      ws.config.system.build.toplevel.drvPath;

  portableAutoCpuNvidiaOpenBalanced =
    (flake.lib.mkWorkstation {
      system = {
        cpuVendor        = "auto";
        allowUnfree      = true;
        grubPasswordHash = testGrubHash;
      };
      storage = {
        portable = true;
      };
      host = {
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
    }).config.system.build.toplevel.drvPath;

  kernelMatrixCacheHitParity =
    let
      ws = flake.lib.mkWorkstation {
        system.grubPasswordHash = testGrubHash;
      };
      wsHostKernel = ws.config.boot.kernelPackages.kernel;
      wsHostKernelDrv = wsHostKernel.drvPath;
      matHostKernelDrv = flake.packages.x86_64-linux.kernel-host-btrfs.drvPath;
      wsHostPatches = map (p: p.name or "") (wsHostKernel.kernelPatches or []);
      sandboxVm = builtins.head ws.config.kikko.vars.normalizedVms;
      sandboxProfile = ws.config.kikko.guest.uniqueVmProfiles.${sandboxVm.profileKey};
      wsDevFastKernelDrv = sandboxProfile.guestConfig.boot.kernelPackages.kernel.drvPath;
      matDevFastKernelDrv = flake.packages.x86_64-linux.kernel-guest-dev-fast.drvPath;
      appVm = builtins.head ws.config.kikko.microvm.normalizedAppVms;
      appProfile = ws.config.kikko.microvm.appVmProfiles.${appVm.profileKey};
      wsStrictKernelDrv = appProfile.guestConfig.boot.kernelPackages.kernel.drvPath;
      matStrictKernelDrv = flake.packages.x86_64-linux.kernel-guest.drvPath;
      guestSystemdInitrd = sandboxProfile.guestConfig.boot.initrd.systemd.enable
        && appProfile.guestConfig.boot.initrd.systemd.enable;
    in
    if wsHostKernelDrv != matHostKernelDrv then
      throw "Host kernel cache-hit drift: workstation=${wsHostKernelDrv} vs matrix=${matHostKernelDrv}"
    else if wsHostKernel.version != "6.18.63-hardened1" || wsHostKernel.modDirVersion != "6.18.63-hardened1" then
      throw "Host hardened-lts kernel version/modDirVersion mismatch: ${wsHostKernel.version} / ${wsHostKernel.modDirVersion}"
    else if !(builtins.elem "linux-hardened-v6.18.63-hardened1" wsHostPatches) || !(builtins.elem "bridge-stp-helper" wsHostPatches) || !(builtins.elem "request-key-helper" wsHostPatches) then
      throw "Host hardened-lts kernel missing pinned linux-hardened or Nixpkgs base patches!"
    else if wsDevFastKernelDrv != matDevFastKernelDrv then
      throw "Guest dev-fast kernel cache-hit drift: workstation=${wsDevFastKernelDrv} vs matrix=${matDevFastKernelDrv}"
    else if wsStrictKernelDrv != matStrictKernelDrv then
      throw "Guest strict kernel cache-hit drift: workstation=${wsStrictKernelDrv} vs matrix=${matStrictKernelDrv}"
    else if !guestSystemdInitrd then
      throw "Expected Guest VM boot.initrd.systemd.enable == true!"
    else
      matHostKernelDrv;

  kernelHostBalancedBtrfs =
    flake.packages.x86_64-linux.kernel-host-balanced-btrfs.drvPath;

  kernelHostBtrfsBundle =
    flake.packages.x86_64-linux.kernel-host-btrfs-bundle.drvPath;

  kernelHostBtrfsNoWifi =
    flake.packages.x86_64-linux.kernel-host-btrfs-nowifi.drvPath;

  kernelHostBalancedBcachefs =
    flake.packages.x86_64-linux.kernel-host-balanced-bcachefs.drvPath;

  kernelHostBcachefsBundle =
    flake.packages.x86_64-linux.kernel-host-bcachefs-bundle.drvPath;

  kernelHostBcachefsNoWifi =
    flake.packages.x86_64-linux.kernel-host-bcachefs-nowifi.drvPath;

  kernelHostXfsLvm =
    flake.packages.x86_64-linux.kernel-host-xfs-lvm.drvPath;

  kernelGuestCan =
    flake.packages.x86_64-linux.kernel-guest-can.drvPath;

  kernelGuestGpu =
    flake.packages.x86_64-linux.kernel-guest-gpu.drvPath;

  kikkoKernelX86 =
    flake.packages.x86_64-linux.kikko-kernel.drvPath;

  kikkoKernelAarch64 =
    flake.packages.aarch64-linux.kikko-kernel.drvPath;

  kikkoSyncBundleX86 =
    flake.packages.x86_64-linux.kikko-sync-bundle.drvPath;

  kikkoSyncBundleAarch64 =
    flake.packages.aarch64-linux.kikko-sync-bundle.drvPath;

  kikkoHydrateX86 =
    flake.packages.x86_64-linux.kikko-hydrate.drvPath;

  kikkoHydrateAarch64 =
    flake.packages.aarch64-linux.kikko-hydrate.drvPath;

  workstationPhase1 =
    let
      ws = flake.lib.mkPhase1Workstation {
        system.grubPasswordHash = testGrubHash;
        host.gpu = {
          driver = "nvidia-open";
          prime = { enable = true; mode = "offload"; nvidiaBusId = "PCI:1:0:0"; intelBusId = "PCI:0:2:0"; };
        };
      };
      stockKernelDrv = ws.pkgs.linuxPackages_6_18.kernel.drvPath;
      pkgNames       = map (p: p.pname or p.name or "") ws.config.environment.systemPackages;
    in
    if ws.config.boot.kernelPackages.kernel.drvPath != stockKernelDrv then
      throw "workstationPhase1 kernel diverged from stock 6.18!"
    else if !ws.config.services.btrfs.autoScrub.enable then
      throw "workstationPhase1 must enable services.btrfs.autoScrub on default btrfs!"
    else if !ws.config.kikko.vars.host.minimal || ws.config.kikko.vars.normalizedVms != [] || ws.config.kikko.vars.normalizedAppVms != [] then
      throw "workstationPhase1 must be minimal with zero Guest/App VMs!"
    else if !(builtins.elem "kikko-hydrate" pkgNames) || builtins.elem "kikko-ctl" pkgNames then
      throw "workstationPhase1 must include kikko-hydrate and omit kikko-ipc-helpers-backed kikko-ctl!"
    else
      ws.config.system.build.toplevel.drvPath;

  workstationHostStock =
    let
      ws = flake.lib.mkHostWorkstation {
        system.grubPasswordHash = testGrubHash;
      };
    in
    if ws.config.boot.kernelPackages.kernel.drvPath != ws.pkgs.linuxPackages_6_18.kernel.drvPath then
      throw "workstationHostStock kernel diverged from stock 6.18!"
    else if ws.config.kikko.vars.host.minimal || ws.config.kikko.vars.normalizedVms != [] || ws.config.kikko.vars.normalizedAppVms != [] then
      throw "workstationHostStock must keep full Host desktop with zero VMs!"
    else
      ws.config.system.build.toplevel.drvPath;

  workstationHostFull =
    let
      ws = flake.lib.mkHostFullWorkstation {
        system.grubPasswordHash = testGrubHash;
      };
    in
    if ws.config.boot.kernelPackages.kernel.drvPath != flake.packages.x86_64-linux.kernel-host-btrfs.drvPath then
      throw "workstationHostFull kernel diverged from kernel-host-btrfs!"
    else if ws.config.kikko.vars.normalizedVms != [] || ws.config.kikko.vars.normalizedAppVms != [] then
      throw "workstationHostFull must stay decoupled from Guest/App VMs!"
    else
      ws.config.system.build.toplevel.drvPath;

  installIso =
    flake.packages.x86_64-linux.install-iso.drvPath;

  installIsoPhase1 =
    flake.packages.x86_64-linux.install-iso-phase1.drvPath;

  installIsoOffline =
    flake.packages.x86_64-linux.install-iso-offline.drvPath;

  kikkoInstaller =
    flake.packages.x86_64-linux.install.drvPath;

  disko =
    flake.packages.x86_64-linux.disko.drvPath;

  nvimConfigCheck =
    flake.checks.x86_64-linux.nvim-config.drvPath;

  helixConfigCheck =
    flake.checks.x86_64-linux.helix-config.drvPath;

  devToolsX86 =
    flake.packages.x86_64-linux.dev-tools.drvPath;

  verifyToolsX86 =
    flake.packages.x86_64-linux.verify-tools.drvPath;

  devToolsAarch64 =
    flake.packages.aarch64-linux.dev-tools.drvPath;

  verifyToolsAarch64 =
    flake.packages.aarch64-linux.verify-tools.drvPath;

  devShellX86 =
    flake.devShells.x86_64-linux.default.drvPath;

  verifyShellX86 =
    flake.devShells.x86_64-linux.verify.drvPath;

  devShellAarch64 =
    flake.devShells.aarch64-linux.default.drvPath;

  verifyShellAarch64 =
    flake.devShells.aarch64-linux.verify.drvPath;

  phase1AndWorkstationKernelParity =
    let
      p1Ver = flake.nixosConfigurations.workstation-phase1.config.boot.kernelPackages.kernel.version;
      wVer  = (flake.lib.mkWorkstation { system.grubPasswordHash = testGrubHash; }).config.boot.kernelPackages.kernel.version;
      minorOf = v: builtins.concatStringsSep "." (builtins.filter builtins.isString (builtins.split "\\." v));
      majorMinorOf = v:
        let parts = builtins.filter (x: builtins.isString x && x != "") (builtins.split "\\." v); in
        "${builtins.elemAt parts 0}.${builtins.elemAt parts 1}";
    in
    if majorMinorOf p1Ver == majorMinorOf wVer && minorOf p1Ver != "" then
      "kernel-parity:${majorMinorOf wVer}"
    else
      throw "Phase-1 (${p1Ver}) and Workstation (${wVer}) kernel major.minor skew detected!";

  clangCfiHost =
    let
      ws = flake.lib.mkWorkstation {
        system.grubPasswordHash = testGrubHash;
        host.kernelToolchain    = "clang-cfi";
        storage = {
          filesystem = "btrfs";
          boot = { loader = "limine"; layout = "split"; encryption = "none"; };
          unlock.policy = "single-prompt";
        };
      };
      sbVm = builtins.head ws.config.kikko.vars.normalizedVms;
      sbKernelDrv = ws.config.kikko.guest.uniqueVmProfiles.${sbVm.profileKey}.guestConfig.boot.kernelPackages.kernel.drvPath;
    in
    if sbKernelDrv != flake.packages.x86_64-linux.kernel-guest-dev-fast.drvPath then
      throw "host.kernelToolchain = clang-cfi unexpectedly altered Guest kernel .drvPath!"
    else
      ws.config.system.build.toplevel.drvPath;

  ephemeralDispVmAndMachineId =
    let
      ws = flake.lib.mkWorkstation {
        system = {
          grubPasswordHash = testGrubHash;
          machineId        = "whonix";
        };
        vms = {
          disp = guests.sandbox [ mixins.ephemeral ];
        };
      };
      dispVm  = builtins.head ws.config.kikko.vars.normalizedVms;
      dispCfg = ws.config.kikko.guest.uniqueVmProfiles.${dispVm.profileKey}.guestConfig;
    in
    if dispCfg.fileSystems."/".fsType != "tmpfs" || dispCfg.swapDevices != [] then
      throw "ephemeralDispVm did not configure RAM-only tmpfs root and zero swapDevices!"
    else if (dispCfg.environment.etc."machine-id".text or "") != "b08dfa6083e7567a1921a715000001fb\n" then
      throw "ephemeralDispVm did not propagate system.machineId into Guest /etc/machine-id!"
    else
      ws.config.system.build.toplevel.drvPath;

  antigravityAppVmUnfree =
    (flake.lib.mkWorkstation {
      system = {
        grubPasswordHash = testGrubHash;
        allowUnfree      = true;
      };
      appVms = {
        antigravity = guests.app-antigravity;
      };
    }).config.system.build.toplevel.drvPath;

  pentestHwReHardware =
    let
      ws = flake.lib.mkWorkstation {
        system = {
          grubPasswordHash = testGrubHash;
          allowUnfree      = true;
        };
        vms = {
          lab = guests.pentest-hw [
            (mixins.hardwarePassthrough { usb = [ "1d50:6089" ]; serial = [ "/dev/ttyUSB0" ]; })
            (mixins.tapNetwork { tapIface = "tap-lab0"; })
          ];
        };
      };
      labVm        = builtins.head ws.config.kikko.vars.normalizedVms;
      labKernelDrv = ws.config.kikko.guest.uniqueVmProfiles.${labVm.profileKey}.guestConfig.boot.kernelPackages.kernel.drvPath;
    in
    if labKernelDrv != flake.packages.x86_64-linux.kernel-guest-re-hardware.drvPath then
      throw "guests.pentest-hw Guest kernel diverged from packages.x86_64-linux.kernel-guest-re-hardware!"
    else
      ws.config.system.build.toplevel.drvPath;

  wave5FUsbGuardIntelMeiAndVirtiofsOptIn =
    let
      ws = flake.lib.mkWorkstation {
        system = {
          grubPasswordHash = testGrubHash;
          blockVmLanEgress = true;
        };
        host = {
          enableIntelMei = true;
          usbGuard = {
            enable               = true;
            presentDevicePolicy  = "allow";
            implicitPolicyTarget = "block";
            rules                = "allow id 1d6b:0002";
          };
        };
        vms = {
          fast = guests.sandbox [ mixins.virtiofsWorkspace ];
          minimal9p = guests.sandbox [ mixins.offline mixins.ninepWorkspace ];
        };
      };
    in
    if ws.config.security.polkit.enable != false then
      throw "USBGuard unexpectedly re-enabled Polkit!"
    else if ws.config.services.usbguard.enable != true || ws.config.services.usbguard.dbus.enable != false then
      throw "USBGuard Polkit-free service was not configured cleanly!"
    else
      ws.config.system.build.toplevel.drvPath;

  defaultHostPolkitClosureGuard =
    let
      ws      = flake.lib.mkWorkstation {
        system.grubPasswordHash = testGrubHash;
      };
      defCfg  = flake.nixosConfigurations.workstation.config;
      cfg     = ws.config;
      hasPol  = xs: builtins.any (n: builtins.match ".*polkit.*" n != null) xs;
      sysPkgs = map (p: p.pname or p.name or "") (cfg.environment.systemPackages or []);
      dbusP   = map (p: p.pname or p.name or "") (cfg.services.dbus.packages or []);
      units   = builtins.attrNames (cfg.systemd.units or {});
      wraps   = builtins.attrNames (cfg.security.wrappers or {});
      etcKeys = builtins.attrNames (cfg.environment.etc or {});
      forb    = cfg.system.forbiddenDependenciesRegexes or [];
    in
    if defCfg.security.polkit.enable != false || cfg.security.polkit.enable != false then
      throw "Default workstation unexpectedly enabled security.polkit!"
    else if !(builtins.elem "-polkit-" forb) || !(builtins.elem "-polkit-" (defCfg.system.forbiddenDependenciesRegexes or [])) then
      throw "Default workstation missing '-polkit-' in system.forbiddenDependenciesRegexes!"
    else if hasPol sysPkgs || hasPol dbusP || hasPol units || hasPol wraps || hasPol etcKeys then
      throw "Default workstation leaked polkit references into systemPackages/dbus/systemd/wrappers/etc!"
    else
      cfg.system.build.toplevel.drvPath;

  polkitEnabledWorkstation =
    let
      ws  = flake.lib.mkWorkstation {
        system.grubPasswordHash = testGrubHash;
        host.enablePolkit       = true;
      };
      cfg = ws.config;
    in
    if cfg.security.polkit.enable != true then
      throw "Opt-in host.enablePolkit = true did not enable security.polkit!"
    else if builtins.elem "-polkit-" (cfg.system.forbiddenDependenciesRegexes or []) then
      throw "Opt-in host.enablePolkit = true must not ban '-polkit-' in system.forbiddenDependenciesRegexes!"
    else
      cfg.system.build.toplevel.drvPath;

  omarchyIwdPolkitFree =
    let
      ws = flake.lib.mkWorkstation (
        vmLib.applyHostPreset vmLib.hostPresets.omarchyWifi {
          system.grubPasswordHash = testGrubHash;
        }
      );
      cfg  = ws.config;
      pkgs = map (p: p.pname or p.name or "") (cfg.environment.systemPackages or []);
    in
    if cfg.security.polkit.enable != false then
      throw "omarchyWifi (iwd) preset unexpectedly enabled Polkit!"
    else if !(builtins.elem "-polkit-" (cfg.system.forbiddenDependenciesRegexes or [])) then
      throw "omarchyWifi (iwd) preset missing '-polkit-' runtime closure ban!"
    else if cfg.networking.wireless.iwd.enable != true || cfg.networking.wireless.enable != false then
      throw "omarchyWifi preset did not activate networking.wireless.iwd exclusively!"
    else if cfg.networking.dhcpcd.enable != true || cfg.networking.networkmanager.enable != false then
      throw "omarchyWifi preset did not preserve dhcpcd + disabled NetworkManager!"
    else if !(builtins.elem "impala" pkgs) then
      throw "omarchyWifi preset missing impala TUI in systemPackages!"
    else
      cfg.system.build.toplevel.drvPath;

  desktopConveniencePreset =
    let
      ws = flake.lib.mkWorkstation (
        vmLib.applyHostPreset vmLib.hostPresets.desktopConvenience {
          system.grubPasswordHash = testGrubHash;
          host.usbGuard = {
            enable = true;
            dbus   = true;
          };
        }
      );
      cfg = ws.config;
    in
    if cfg.security.polkit.enable != true then
      throw "desktopConvenience preset did not enable security.polkit!"
    else if cfg.networking.networkmanager.enable != true || cfg.networking.networkmanager.dns != "none" then
      throw "desktopConvenience preset did not configure NetworkManager with dns = none!"
    else if cfg.networking.dhcpcd.enable != false then
      throw "desktopConvenience preset must disable dhcpcd under NetworkManager!"
    else if cfg.security.rtkit.enable != true || cfg.services.udisks2.enable != true || cfg.services.usbguard.dbus.enable != true then
      throw "desktopConvenience preset did not activate rtkit, udisks2, and usbguard.dbus!"
    else
      cfg.system.build.toplevel.drvPath;

  unpatchedEscapeHatchHost =
    let
      ws  = flake.lib.mkWorkstation {
        system.grubPasswordHash     = testGrubHash;
        host.enableHardenedPatchset = false;
      };
      k = ws.config.boot.kernelPackages.kernel;
    in
    if k.version != "6.18.63" || k.modDirVersion != "6.18.63" then
      throw "host.enableHardenedPatchset = false did not revert to unpatched 6.18.63 (got ${k.version})!"
    else
      ws.config.system.build.toplevel.drvPath;

  bareTemplateWorkstation =
    let
      sys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          ../templates/bare/disko.nix
          ../templates/bare/configuration.nix
        ];
      };
    in
    if sys.config.networking.hostName != "myhost" then
      throw "templates/bare hostName mismatch!"
    else if sys.config.services.openssh.enable != false then
      throw "templates/bare must keep sshd disabled by default!"
    else if (sys.config.boot.loader.grub.configurationLimit or 100) != 10 then
      throw "templates/bare must cap grub.configurationLimit to protect /boot ESP!"
    else
      sys.config.system.build.toplevel.drvPath;

  barePlusAllPhase2ABricks =
    let
      nm = flake.nixosModules;
      sys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          ../templates/bare/disko.nix
          ../templates/bare/configuration.nix
          nm.polkit-ban
          nm.mounts-softpanorama
          nm.pam-hardening
          nm.wifi-iwd-impala
          nm.net-dnscrypt-nftables
          nm.ssh-sftp-airlock
          nm.kernel-hardened
          nm.desktop-hyprland-seatd
          nm.vm-isolated-host
          {
            kikko.bricks.mountsSoftpanorama.banInputGroupUsers = [ "admin" ];
            kikko.bricks.wifiIwdImpala.users                   = [ "admin" ];
            kikko.bricks.desktopHyprlandSeatd.users            = [ "admin" ];
            kikko.bricks.kernelHardened.allowUnprivilegedUserns = true;
            kikko.bricks.sshSftpAirlock = {
              allowedUsers       = [ "admin" ];
              enableSftpDropbox  = true;
              sftpAuthorizedKeys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockTestKeyForFlakeMatrixEvalOnly000000000 test@kikko" ];
            };
            kikko.bricks.vmIsolatedHost.vms.sandbox = {
              uid       = 10100;
              sharedDir = "/home/admin/workspaces/sandbox";
              offline   = true;
            };
          }
        ];
      };
      cfg = sys.config;
    in
    if cfg.security.polkit.enable != false || !(builtins.elem "-polkit-[0-9]" (cfg.system.forbiddenDependenciesRegexes or [])) then
      throw "polkit-ban brick did not enforce Polkit ban on bare host!"
    else if cfg.networking.wireless.iwd.enable != true || cfg.networking.nftables.enable != true then
      throw "wifi-iwd-impala / net-dnscrypt-nftables bricks did not activate cleanly!"
    else if !(cfg.networking.nftables.tables ? kikko_filter) || !(cfg.networking.nftables.tables ? kikko_vm_egress) then
      throw "net-dnscrypt-nftables and vm-isolated-host nftables tables did not compose side-by-side!"
    else if cfg.services.dnscrypt-proxy.enable != true || cfg.services.chrony.enable != true then
      throw "net-dnscrypt-nftables did not enable dnscrypt-proxy + chrony!"
    else if cfg.systemd.services.sshd.wantedBy != [] then
      throw "ssh-sftp-airlock must keep sshd closed by default (wantedBy == [])!"
    else if (cfg.services.openssh.settings.DisableForwarding or false) != true || (cfg.users.users.sftp.hashedPassword or "") != "*" then
      throw "ssh-sftp-airlock missing DisableForwarding = true or sftp hashedPassword = *!"
    else if !(cfg.systemd.network.links ? "10-kikko-ether-mac") || !(flake.inputs.nixpkgs.lib.hasInfix "th dport { 53, 853 } reject" (cfg.networking.nftables.tables.kikko_filter.content or "")) then
      throw "net-dnscrypt-nftables missing systemd.network.links MAC policy or fail-closed direct DNS/DoT egress block!"
    else if cfg.programs.hyprland.enable != true || cfg.services.seatd.enable != true then
      throw "desktop-hyprland-seatd brick did not enable Polkit-free Hyprland + seatd!"
    else if !(cfg.systemd.services ? kikko-vm-sandbox) || !(cfg.systemd.services ? kikko-virtiofs-sandbox) then
      throw "vm-isolated-host brick did not synthesize isolated QEMU + virtiofsd units!"
    else if cfg.boot.kernelPackages.kernel.drvPath != flake.packages.x86_64-linux.kernel-host-btrfs.drvPath then
      throw "kernel-hardened brick drifted from packages.x86_64-linux.kernel-host-btrfs!"
    else if !(builtins.elem "lockdown" (cfg.security.lsm or [])) || !(builtins.elem "lockdown=confidentiality" (cfg.boot.kernelParams or [])) then
      throw "kernel-hardened brick did not wire security.lsm + lockdown=confidentiality cleanly!"
    else if (cfg.systemd.coredump.enable or true) != false || flake.inputs.nixpkgs.lib.hasInfix "net.ipv6.conf" (cfg.environment.etc."sysctl.d/60-nixos.conf".text or "") then
      throw "kernel-hardened brick left coredumps enabled or leaked unprefixed IPv6 sysctls under ipv6.disable=1!"
    else if (cfg.security.pam.services.login.allowNullPassword or true) != false || (cfg.security.pam.services.su.logFailures or true) != false then
      throw "pam-hardening brick left nullok on login or duplicate pam_faillock on su!"
    else if (cfg.systemd.services.kikko-vm-sandbox.serviceConfig.RestrictNamespaces or false) != true || (builtins.elem "/dev/vhost-vsock rw" (cfg.systemd.services.kikko-vm-sandbox.serviceConfig.DeviceAllow or [])) then
      throw "vm-isolated-host brick leaked RestrictNamespaces or ambient /dev/vhost-vsock on cid=null VM!"
    else if !(flake.inputs.nixpkgs.lib.hasInfix "0.0.0.0/8" (cfg.networking.nftables.tables.kikko_vm_egress.content or "")) then
      throw "vm-isolated-host brick missing 0.0.0.0/8 loopback reject in kikko_vm_egress!"
    else if cfg.boot.kernel.sysctl."-kernel.unprivileged_userns_clone" != 1 then
      throw "kernel-hardened brick did not honor allowUnprivilegedUserns = true!"
    else
      cfg.system.build.toplevel.drvPath;

  standaloneDiskoModulesMatrix =
    let
      lib  = flake.inputs.nixpkgs.lib;
      pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
      mkDiskoSys = name: extraCheck:
        let
          sys = flake.inputs.nixpkgs.lib.nixosSystem {
            system = "x86_64-linux";
            modules = [
              flake.inputs.disko.nixosModules.disko
              flake.diskoModules.${name}
              ../templates/bare/configuration.nix
            ];
          };
          cliMount = import (flake.inputs.disko + "/cli.nix") {
            inherit pkgs;
            diskoFile = flake.diskoModules.${name};
            mode      = "mount";
          };
          recMounts = flake.lib.brickCatalog.foundation.diskoModules.${name}.recovery.mounts;
          fs        = sys.config.fileSystems;
          mountsMatch = builtins.all (m:
            let
              mp = if m.target == "/mnt" then "/" else lib.removePrefix "/mnt" m.target;
            in
            (fs ? ${mp})
            && fs.${mp}.device == m.device
            && fs.${mp}.fsType == m.fsType
          ) recMounts;
        in
        if !mountsMatch then
          throw "brickCatalog recovery.mounts drifted from real Disko fileSystems for ${name}!"
        else if !(builtins.isString cliMount.drvPath) then
          throw "Standalone disko/cli.nix failed to evaluate ${name}!"
        else if !(extraCheck sys.config) then
          throw "Disko storage invariant check failed for ${name}!"
        else
          builtins.seq cliMount.drvPath sys.config.system.build.toplevel.drvPath;
      btrfsDrv = mkDiskoSys "btrfs-luks2" (c:
        (c.services.btrfs.autoScrub.enable or false) == true
        && builtins.elem "flush" (c.fileSystems."/boot".options or [])
      );
      ext4Drv  = mkDiskoSys "ext4-luks2" (c:
        builtins.elem "flush" (c.fileSystems."/boot".options or [])
      );
      xfsDrv   = mkDiskoSys "xfs-thin-lvm" (c:
        lib.hasInfix "thin_pool_autoextend_threshold = 80" (c.environment.etc."lvm/lvm.conf".text or "")
        && lib.hasInfix "thin_pool_autoextend_percent = 20" (c.environment.etc."lvm/lvm.conf".text or "")
      );
      zfsDrv   = mkDiskoSys "zfs-native" (c:
        (c.boot.zfs.devNodes or "") == "/dev/disk/by-partlabel"
        && (c.disko.devices.zpool.rpool.datasets.root.options.canmount or "") == "noauto"
        && (c.disko.devices.zpool.rpool.datasets.var.options.canmount or "") == "off"
      );
    in
    builtins.seq ext4Drv (builtins.seq xfsDrv (builtins.seq zfsDrv btrfsDrv));

  standaloneRustStaticTools =
    let
      names = [
        "kikko-fido2-broker"
        "kikko-fido2-guest"
        "kikko-wayland-relay"
        "kikko-vsock-gate"
        "kikko-guest-ipc"
        "kikko-serial-hub"
        "kikko-mcast-join"
      ];
      checkSys = sys:
        builtins.all (n:
          let p = flake.packages.${sys}.${n}; in
          (p.allowedReferences or null) == []
          && builtins.isString p.drvPath
        ) names;
    in
    if !(checkSys "x86_64-linux") || !(checkSys "aarch64-linux") then
      throw "Standalone static-PIE Rust packages missing allowedReferences = [] or failed eval!"
    else
      flake.packages.x86_64-linux.kikko-fido2-broker.drvPath;

  tuiContractJsonExport =
    let
      c   = flake.lib.tuiContract;
      raw = builtins.toJSON c;
    in
    if (c.schemaVersion or 0) != 1 then
      throw "flake.lib.tuiContract schemaVersion mismatch!"
    else if (c.bootstrapOverrideRel or "") != "kikko-bootstrap.json" then
      throw "flake.lib.tuiContract bootstrapOverrideRel mismatch!"
    else if builtins.length (c.host.kernelTiers or []) != 3 then
      throw "flake.lib.tuiContract expected 3 host kernel tiers!"
    else if builtins.length (c.host.themes or []) < 16 then
      throw "flake.lib.tuiContract expected >= 16 auto-discovered themes!"
    else if builtins.length (c.guests.sandboxes or []) < 30 || builtins.length (c.guests.appVms or []) < 10 then
      throw "flake.lib.tuiContract missing auto-discovered guests!"
    else if builtins.stringLength raw < 1000 then
      throw "flake.lib.tuiContract JSON unexpectedly empty!"
    else
      flake.packages.x86_64-linux.kikko-ipc-helpers.drvPath;

  brickCatalogJsonExport =
    let
      c   = flake.lib.brickCatalog;
      raw = builtins.toJSON c;
      p   = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
      containedPackagesOk = builtins.all (name:
        let
          ca    = c.isolation.containedApps.${name};
          aPkgs =
            if (ca.allowUnfreePackages or []) != [] then
              import flake.inputs.nixpkgs {
                system = "x86_64-linux";
                config.allowUnfreePredicate = pkg: builtins.elem (flake.inputs.nixpkgs.lib.getName pkg) ca.allowUnfreePackages;
              }
            else
              p;
        in
        builtins.all (pkgAttr: (aPkgs ? ${pkgAttr}) && builtins.isString aPkgs.${pkgAttr}.drvPath) ca.packages
      ) (builtins.attrNames (c.isolation.containedApps or {}));
    in
    if (c.schemaVersion or 0) != 2 then
      throw "flake.lib.brickCatalog schemaVersion mismatch (expected 2)!"
    else if builtins.length (builtins.attrNames (c.foundation.bricks or {})) != 9 || builtins.length (builtins.attrNames (c.isolation.bricks or {})) != 6 then
      throw "flake.lib.brickCatalog expected 9 foundation + 6 isolation bricks!"
    else if builtins.length (builtins.attrNames (c.isolation.containedApps or {})) != 4 then
      throw "flake.lib.brickCatalog expected 4 open containedApps!"
    else if !containedPackagesOk then
      throw "flake.lib.brickCatalog containedApps referenced missing or disallowed nixpkgs package attribute!"
    else if (c.bootstrapContract.installedBootstrapperOnHost or true) != false then
      throw "flake.lib.brickCatalog must preserve installedBootstrapperOnHost = false!"
    else if builtins.length (builtins.attrNames (c.appliances or {})) != 7 then
      throw "flake.lib.brickCatalog expected 7 transparent appliances!"
    else if builtins.stringLength raw < 2000 then
      throw "flake.lib.brickCatalog JSON unexpectedly empty!"
    else
      flake.packages.x86_64-linux.kikko-wayland-relay.drvPath;

  vmGuiWaylandStandaloneBrick =
    let
      sys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          ../templates/bare/disko.nix
          ../templates/bare/configuration.nix
          flake.nixosModules.polkit-ban
          flake.nixosModules.vm-gui-wayland
          {
            kikko.bricks.vmGuiWayland = {
              users = [ "admin" ];
              vms.dev = {
                cid              = 210;
                waylandPort      = 5210;
                clipboardMode    = "explicit";
                audio            = { enable = true; port = 6210; };
                fido2            = { enable = true; port = 7210; };
                urlBroker        = { enable = true; port = 9210; };
              };
            };
          }
        ];
      };
      cfg = sys.config;
      us  = cfg.systemd.user.services;
    in
    if cfg.security.polkit.enable != false then
      throw "vm-gui-wayland unexpectedly enabled Polkit!"
    else if !(us ? kikko-vm-wayland-dev) || !(us ? kikko-vm-audio-dev) || !(us ? kikko-fido2-prompt) || (us ? kikko-vm-fido2-dev) || !(us ? kikko-vm-url-gate-dev) then
      throw "vm-gui-wayland did not create expected Wayland/audio/fido2-prompt/URL systemd user units (or left un-isolated kikko-vm-fido2-dev)!"
    else if !(cfg.systemd.services ? kikko-fido2-dev) || (cfg.systemd.services.kikko-fido2-dev.serviceConfig.User or "") != "kikko-fido2" || (cfg.systemd.services.kikko-fido2-dev.serviceConfig.DevicePolicy or "") != "closed" || (cfg.systemd.services.kikko-fido2-dev.serviceConfig.DeviceAllow or []) != [ "char-hidraw rw" ] || (cfg.systemd.services.kikko-fido2-dev.serviceConfig.NoNewPrivileges or false) != true then
      throw "vm-gui-wayland did not privilege-separate FIDO2 broker into hardened kikko-fido2-dev system unit!"
    else if !(cfg.systemd.services ? kikko-waypipe-dev) || (cfg.systemd.services.kikko-waypipe-dev.serviceConfig.User or "") != "kikko-wp-40210" || (cfg.systemd.services.kikko-waypipe-dev.serviceConfig.ProtectHome or "") != "tmpfs" || (cfg.systemd.services.kikko-waypipe-dev.serviceConfig.DevicePolicy or "") != "closed" || (cfg.systemd.services.kikko-waypipe-dev.serviceConfig.PrivateNetwork or false) != true then
      throw "vm-gui-wayland did not isolate Host waypipe client into locked kikko-wp-40210 system unit!"
    else if (cfg.users.users."kikko-wp-40210".extraGroups or [ "bad" ]) != [] then
      throw "vm-gui-wayland isolated waypipe user leaked non-empty extraGroups!"
    else if builtins.elem "fido" cfg.users.users.admin.extraGroups || !(builtins.elem "kikko-fido2" cfg.users.users.admin.extraGroups) || !(builtins.elem "kikko-wp-40210" cfg.users.users.admin.extraGroups) || (cfg.users.users."kikko-fido2".extraGroups or []) != [ "fido" ] then
      throw "vm-gui-wayland leaked fido group to desktop user or failed to isolate fido onto kikko-fido2!"
    else if cfg.kikko.bricks.vmGuiWayland.packages.waylandRelay.drvPath != flake.packages.x86_64-linux.kikko-wayland-relay.drvPath then
      throw "vm-gui-wayland kikko-wayland-relay drifted from flake.packages.x86_64-linux.kikko-wayland-relay!"
    else
      cfg.system.build.toplevel.drvPath;

  appliancesMaterializedMatrix =
    let
      catalog = flake.lib.brickCatalog;
      lib     = flake.inputs.nixpkgs.lib;
      nm      = flake.nixosModules;
      dm      = flake.diskoModules;

      basePkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;

      materializeAppliance = name: reusePkgs: extraMod:
        let
          app       = catalog.appliances.${name};
          userAttrs = lib.foldl' lib.recursiveUpdate {} (
            map (optPath: lib.setAttrByPath (lib.splitString "." optPath) [ "admin" ]) app.userOptions
          );
        in
        flake.inputs.nixpkgs.lib.nixosSystem (
          (if reusePkgs then { pkgs = basePkgs; } else { system = "x86_64-linux"; })
          // {
            modules = [
              flake.inputs.disko.nixosModules.disko
              dm.${app.defaultDisko}
              ../templates/bare/configuration.nix
            ]
            ++ map (b: nm.${b}) app.bricks
            ++ [ userAttrs extraMod ];
          }
        );

      bareSys   = materializeAppliance "bare" true {};
      serverSys = materializeAppliance "server-airlock" true {};
      laptopSys = materializeAppliance "laptop-minimal" true {};
      hvSys     = materializeAppliance "hypervisor-minimal" true {
        kikko.bricks.vmIsolatedHost.vms.sandbox = {
          uid       = 10100;
          cid       = 100;
          sharedDir = "/home/admin/workspaces/sandbox";
          offline   = true;
        };
      };
      appHvSys  = materializeAppliance "app-hypervisor" false {
        imports = [ nm.kernel-hardened ];
        kikko.bricks.kernelHardened.allowUnprivilegedUserns = true;
        kikko.bricks.vmAppGuests.apps = {
          antigravity = {
            uid                 = 10200;
            cid                 = 200;
            allowUnfree         = true;
            allowUnfreePackages = [ "antigravity" ];
            sharedDir           = "/home/admin/Projects";
            clipboardMode       = "explicit";
            command             = "antigravity --enable-wayland-ime";
            packages            = p: [ p.antigravity ];
          };
          firefox = {
            uid           = 10201;
            cid           = 201;
            allowUnfree   = false;
            clipboardMode = "explicit";
            audio         = true;
            fido2         = true;
            urlBroker     = true;
            command       = "firefox";
            packages      = p: [ p.firefox ];
          };
        };
      };

      ahCfg   = appHvSys.config;
      agBuilt = ahCfg.kikko.bricks.vmAppGuests.builtApps.antigravity;
      ffBuilt = ahCfg.kikko.bricks.vmAppGuests.builtApps.firefox;
      agPkgs  = map (p: p.pname or p.name or "") (agBuilt.guestConfig.environment.systemPackages or []);
      ffPkgs  = map (p: p.pname or p.name or "") (ffBuilt.guestConfig.environment.systemPackages or []);
    in
    if (ahCfg.nixpkgs.config.allowUnfree or false) != false then
      throw "app-hypervisor leaked allowUnfree = true onto the Host!"
    else if ahCfg.security.polkit.enable != false || !(builtins.elem "-polkit-[0-9]" (ahCfg.system.forbiddenDependenciesRegexes or [])) then
      throw "app-hypervisor broke the Host Polkit ban!"
    else if !(builtins.elem "antigravity" agPkgs) || !(builtins.elem "firefox" ffPkgs) then
      throw "app-hypervisor Guest VMs missing antigravity or firefox packages!"
    else if agBuilt.guestConfig.security.polkit.enable != false || agBuilt.guestConfig.virtualisation.mountHostNixStore != false then
      throw "app-hypervisor Antigravity Guest violated Polkit or mountHostNixStore containment!"
    else if agBuilt.guestConfig.nix.enable != false || agBuilt.guestConfig.security.sudo.enable != false || (agBuilt.guestConfig.systemd.coredump.enable or true) != false then
      throw "app-hypervisor Antigravity Guest left nix-daemon, sudo, or coredumps enabled!"
    else if (ahCfg.systemd.services.kikko-vm-app-antigravity.serviceConfig.IPAddressDeny or "") != "any" || (ahCfg.systemd.services.kikko-vm-app-antigravity.serviceConfig.RestrictNamespaces or false) != true then
      throw "app-hypervisor passt-bridged Antigravity QEMU unit missing IPAddressDeny=any or RestrictNamespaces=true!"
    else if !(builtins.all (r: (r.runAs or "") == "root") (builtins.filter (r: builtins.elem "admin" (r.users or [])) (ahCfg.security.sudo.extraRules or []))) then
      throw "app-hypervisor sudo launch rules missing explicit runAs = root!"
    else if !(ffBuilt.guestConfig.systemd.services ? kikko-guest-audio) || !(ffBuilt.guestConfig.systemd.services ? kikko-guest-fido2) then
      throw "app-hypervisor Firefox Guest missing audio/FIDO2 AF_VSOCK services!"
    else if !(lib.hasInfix "hidraw" (ffBuilt.guestConfig.services.udev.extraRules or "")) then
      throw "app-hypervisor Firefox Guest missing /dev/hidraw* udev rule for FIDO2!"
    else if !(ahCfg.systemd.services ? kikko-vm-app-antigravity) || !(ahCfg.systemd.services ? kikko-virtiofs-app-antigravity) || !(ahCfg.systemd.services ? kikko-vfs-preflight-app-antigravity) || !(ahCfg.systemd.services ? kikko-passt-app-antigravity) || !(ahCfg.systemd.services ? kikko-vsock-app-antigravity) || !(ahCfg.systemd.services ? kikko-vsock-app-firefox) || !(ahCfg.systemd.services ? kikko-waypipe-antigravity) || !(ahCfg.systemd.services ? kikko-waypipe-firefox) then
      throw "app-hypervisor missing Host QEMU/virtiofsd/vfs-preflight/passt/vhost-device-vsock/isolated-waypipe units!"
    else if (ahCfg.systemd.services.kikko-waypipe-antigravity.serviceConfig.User or "") != "kikko-wp-40200" || (ahCfg.systemd.services.kikko-waypipe-antigravity.serviceConfig.ProtectHome or "") != "tmpfs" || (ahCfg.users.users."kikko-wp-40200".extraGroups or [ "bad" ]) != [] || (ahCfg.systemd.services.kikko-waypipe-antigravity.unitConfig.AssertPathExists or "") == "" then
      throw "app-hypervisor Antigravity Host waypipe client not isolated in zero-group kikko-wp-40200 unit with AssertPathExists!"
    else if !(builtins.elem "d /run/kikko-wp-antigravity 3770 root kikko-wp-40200 -" ahCfg.systemd.tmpfiles.rules) || !(builtins.elem "d /run/kikko-vsock-bridge-app-antigravity 3770 root kikko-vm-10200 -" ahCfg.systemd.tmpfiles.rules) then
      throw "app-hypervisor sticky-bit 3770 rendezvous directories not owned by root!"
    else if (ahCfg.kikko.bricks.vmIsolatedHost.qemuPackage.pname or "") != "qemu-host-cpu-only-for-vm-tests" then
      throw "app-hypervisor vm-isolated-host did not default to headless pkgs.qemu_test!"
    else if !(builtins.elem "kikko-vm-10100" (hvSys.config.users.users.admin.extraGroups or [])) then
      throw "hypervisor-minimal missing bridgeUsers group kikko-vm-10100 on admin!"
    else if !(agBuilt.guestConfig.systemd.services ? kikko-guest-waypipe) || (agBuilt.guestConfig.systemd.services ? kikko-guest-wayland-clip) || !(lib.hasInfix "--local-clipboard" (agBuilt.guestConfig.systemd.services.kikko-guest-waypipe.serviceConfig.ExecStart or "")) then
      throw "app-hypervisor explicit-clipboard Antigravity Guest must use decoupled kikko-guest-waypipe --local-clipboard (zero kikko-guest-wayland-clip)!"
    else if (agBuilt.guestConfig.fileSystems."/nix/.rw-store".fsType or "") != "tmpfs" then
      throw "app-hypervisor persistent Antigravity Guest /nix/.rw-store must remain volatile tmpfs!"
    else if builtins.elem "/dev/vhost-vsock rw" (ahCfg.systemd.services.kikko-vm-app-antigravity.serviceConfig.DeviceAllow or []) || builtins.elem "/dev/vhost-vsock rw" (ahCfg.systemd.services.kikko-vm-app-firefox.serviceConfig.DeviceAllow or []) then
      throw "app-hypervisor leaked shared /dev/vhost-vsock into QEMU under default vhost-user backend!"
    else if (ahCfg.systemd.services.kikko-virtiofs-app-antigravity.serviceConfig.ProtectProc or "") != "invisible" || (ahCfg.systemd.services.kikko-virtiofs-app-antigravity.serviceConfig.ProtectKernelTunables or false) != true then
      throw "app-hypervisor virtiofsd missing ProtectProc=invisible or ProtectKernelTunables=true!"
    else if !(ahCfg.systemd.services ? kikko-fido2-firefox) || (ahCfg.systemd.services.kikko-fido2-firefox.serviceConfig.User or "") != "kikko-fido2" || (ahCfg.systemd.services.kikko-fido2-firefox.serviceConfig.SupplementaryGroups or []) != [ "fido" "kikko-vm-10201" ] || (ahCfg.systemd.services.kikko-fido2-firefox.environment.KIKKO_EXPECTED_UID or "") != "10201" || (ahCfg.systemd.services.kikko-fido2-firefox.environment.KIKKO_ALLOW_UNIX_PEER or "") != "1" || (ahCfg.systemd.services.kikko-fido2-firefox.environment.KIKKO_FIDO2_PROMPT_SOCK or "") != "/run/kikko-fido2-prompt/prompt.sock" || builtins.elem "fido" (ahCfg.users.users.admin.extraGroups or []) then
      throw "app-hypervisor Firefox FIDO2 broker not privilege-separated onto kikko-fido2 with SO_PEERCRED & prompt-server IPC!"
    else if !(builtins.elem "d /run/kikko-fido2-prompt 3770 root kikko-fido2 -" ahCfg.systemd.tmpfiles.rules) || !(builtins.elem "d /run/kikko-fido2 0700 kikko-fido2 kikko-fido2 -" ahCfg.systemd.tmpfiles.rules) then
      throw "app-hypervisor missing sticky 3770 /run/kikko-fido2-prompt or 0700 /run/kikko-fido2 tmpfiles rules!"
    else if !(ahCfg.environment.etc ? "kikko/hypr-vm-borders.conf") || !(lib.hasInfix "windowrule = border_color" ahCfg.environment.etc."kikko/hypr-vm-borders.conf".text) || (lib.hasInfix "windowrulev2" ahCfg.environment.etc."kikko/hypr-vm-borders.conf".text) then
      throw "app-hypervisor /etc/kikko/hypr-vm-borders.conf missing Hyprland 0.55+ windowrule syntax!"
    else if !(lib.hasInfix "--translate-uid=squash-host:" (ahCfg.systemd.services.kikko-virtiofs-app-antigravity.serviceConfig.ExecStart or "")) then
      throw "app-hypervisor virtiofsd missing userns --translate-uid mapping!"
    else if !(lib.hasInfix "\"waypipeManagedBySystemd\":true" (agBuilt.guestConfig.environment.etc."kikko/guest-broker.json".text or "")) then
      throw "app-hypervisor Antigravity guest-broker.json missing waypipeManagedBySystemd=true!"
    else if (ahCfg.systemd.user.services.kikko-vm-wayland-antigravity.serviceConfig.NoNewPrivileges or false) != false then
      throw "app-hypervisor kikko-vm-wayland supervisor must omit NoNewPrivileges when isolateWaypipeUid=true so cleanup sudo/doas systemctl stop works!"
    else if !(ahCfg.systemd.user.services ? kikko-vm-wayland-antigravity) || !(ahCfg.systemd.user.services ? kikko-vm-wayland-firefox) || !(ahCfg.systemd.user.services ? kikko-fido2-prompt) || (ahCfg.systemd.user.services ? kikko-vm-fido2-firefox) || !(ahCfg.systemd.user.services ? kikko-vm-audio-firefox) then
      throw "app-hypervisor missing Host Wayland/fido2-prompt/audio user sidecar units (or left un-isolated kikko-vm-fido2-firefox)!"
    else if !(ahCfg.networking.nftables.tables ? kikko_filter) || !(ahCfg.networking.nftables.tables ? kikko_vm_egress) then
      throw "app-hypervisor missing composable nftables kikko_filter / kikko_vm_egress tables!"
    else if !(lib.hasInfix "ip daddr 127.0.0.1 meta l4proto { tcp, udp } th dport 53 accept" (ahCfg.networking.nftables.tables.kikko_vm_egress.content or "")) then
      throw "app-hypervisor kikko_vm_egress missing loopback port-53 DNS allow rule for passt!"
    else
      let
        reproDeferredSys = flake.inputs.nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            flake.inputs.disko.nixosModules.disko
            ../templates/bare/disko.nix
            ../templates/bare/configuration.nix
            nm.kernel-hardened
            {
              kikko.bricks.kernelHardened.signingMode = "reproducible-deferred";
            }
          ];
        };
        reproExternalSys = flake.inputs.nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            flake.inputs.disko.nixosModules.disko
            ../templates/bare/disko.nix
            ../templates/bare/configuration.nix
            nm.kernel-hardened
            {
              kikko.bricks.kernelHardened = {
                signingMode           = "reproducible-external";
                trustedCertFile       = ./fixtures/dummy-kmod-cert.pem;
                externalModulesSigned = true;
                signedKernelPackages  = basePkgs.linuxPackages_6_18;
              };
            }
          ];
        };
        reproExtDeferredSys = flake.inputs.nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            flake.inputs.disko.nixosModules.disko
            ../templates/bare/disko.nix
            ../templates/bare/configuration.nix
            nm.kernel-hardened
            {
              kikko.bricks.kernelHardened = {
                signingMode     = "reproducible-external";
                trustedCertFile = ./fixtures/dummy-kmod-cert.pem;
              };
            }
          ];
        };
        aarch64KernelSys = flake.inputs.nixpkgs.lib.nixosSystem {
          system = "aarch64-linux";
          modules = [
            flake.inputs.disko.nixosModules.disko
            ../templates/bare/disko.nix
            ../templates/bare/configuration.nix
            nm.kernel-hardened
          ];
        };
        sshIpv6Sys = flake.inputs.nixpkgs.lib.nixosSystem {
          pkgs    = basePkgs;
          modules = [
            flake.inputs.disko.nixosModules.disko
            ../templates/bare/disko.nix
            ../templates/bare/configuration.nix
            nm.ssh-sftp-airlock
            { kikko.bricks.sshSftpAirlock.disableIpv6 = false; }
          ];
        };
        rdKcfg  = reproDeferredSys.config.boot.kernelPackages.kernel.configfile.moduleStructuredConfig.intermediateNixConfig;
        reKcfg  = reproExtDeferredSys.config.boot.kernelPackages.kernel.configfile.moduleStructuredConfig.intermediateNixConfig;
        armKcfg = aarch64KernelSys.config.boot.kernelPackages.kernel.configfile.moduleStructuredConfig.intermediateNixConfig;
      in
      if !(lib.hasInfix "MODULE_SIG_ALL n" rdKcfg) || (lib.hasInfix "MODULE_SIG_KEY \"\"" rdKcfg) || !(reproDeferredSys.config.systemd.services ? kikko-kernel-lockdown) then
        throw "kernel-hardened reproducible-deferred mode leaked broken freeform \"\" or omitted post-udev Lockdown!"
      else if !(lib.hasInfix "MODULE_SIG_ALL n" reKcfg) || (lib.hasInfix "MODULE_SIG_KEY \"\"" reKcfg) || (builtins.getContext reKcfg) == {} || !(builtins.elem "lockdown=confidentiality" reproExternalSys.config.boot.kernelParams) then
        throw "kernel-hardened reproducible-external mode dropped Nix context on trustedCertFile or failed early-Lockdown toggle!"
      else if !(reproExtDeferredSys.config.systemd.services ? kikko-kernel-lockdown) || (builtins.elem "lockdown=confidentiality" reproExtDeferredSys.config.boot.kernelParams) then
        throw "kernel-hardened reproducible-external (externalModulesSigned=false) must defer Lockdown so unsigned Stage-1 dm-crypt boots!"
      else if !(lib.hasInfix "KVM y" armKcfg) || !(lib.hasInfix "INTEL_IOMMU? n" armKcfg) || !(lib.hasInfix "VMWARE_BALLOON? n" armKcfg) || !(lib.hasInfix "ARM64_PTR_AUTH? y" armKcfg) then
        throw "kernel-hardened aarch64-linux Kconfig failed to adapt x86-only symbols or ARM64 hardening!"
      else if !(builtins.any (a: (a.addr or "") == "[::]") (sshIpv6Sys.config.services.openssh.listenAddresses or [])) || (sshIpv6Sys.config.services.openssh.settings.AddressFamily or "") != "any" then
        throw "ssh-sftp-airlock IPv6 mode did not bracket [::] or set AddressFamily=any!"
      else
        builtins.seq reproDeferredSys.config.boot.kernelPackages.kernel.drvPath
          (builtins.seq reproExternalSys.config.boot.kernelPackages.kernel.drvPath
            (builtins.seq aarch64KernelSys.config.boot.kernelPackages.kernel.drvPath
              (builtins.seq sshIpv6Sys.config.system.build.toplevel.drvPath
                (builtins.seq bareSys.config.system.build.toplevel.drvPath
                  (builtins.seq serverSys.config.system.build.toplevel.drvPath
                    (builtins.seq laptopSys.config.system.build.toplevel.drvPath
                      (builtins.seq hvSys.config.system.build.toplevel.drvPath
                        (builtins.seq agBuilt.guestStoreImg.drvPath
                          (builtins.seq ffBuilt.guestStoreImg.drvPath
                            ahCfg.system.build.toplevel.drvPath)))))))));

  preAuditHardeningMatrix =
    let
      lib = flake.inputs.nixpkgs.lib;
      nm  = flake.nixosModules;
      mkDmSys = dm: flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          ../templates/bare/disko.nix
          ../templates/bare/configuration.nix
          nm.polkit-ban
          nm.mounts-softpanorama
          nm.pam-hardening
          nm.desktop-hyprland-seatd
          {
            services.homed.enable = true;
            services.userdbd.silenceHighSystemUsers = true;
            kikko.bricks.pamHardening.pwqualityEnable = true;
            kikko.bricks.desktopHyprlandSeatd = {
              users          = [ "admin" ];
              displayManager = dm;
            };
          }
        ];
      };
      dmChecks = dm:
        let
          c        = (mkDmSys dm).config;
          loginTxt = c.security.pam.services.login.text or "";
          dmPamOk  =
            if dm == "none" then
              !c.services.greetd.enable && !c.services.displayManager.ly.enable
            else if dm == "ly" then
              c.services.displayManager.ly.enable
              && !(c.services.displayManager.ly.x11Support or true)
              && lib.hasInfix "pam_faillock.so" (c.security.pam.services.ly.text or "")
              && lib.hasInfix "pam_securetty.so" (c.security.pam.services.ly.text or "")
            else
              c.services.greetd.enable
              && lib.hasInfix "pam_faillock.so" (c.security.pam.services.greetd.text or "")
              && lib.hasInfix "pam_securetty.so" (c.security.pam.services.greetd.text or "");
        in
        c.security.polkit.enable == false
        && c.services.xserver.enable == false
        && (builtins.filter (a: !a.assertion) c.assertions) == []
        && lib.hasInfix "pam_securetty.so" loginTxt
        && lib.hasInfix "pam_faillock.so" loginTxt
        && lib.hasInfix "pam_pwquality.so" loginTxt
        && (c.users.groups.proc.gid or 0) == 21
        && builtins.elem "proc" (c.systemd.services.dbus-broker.serviceConfig.SupplementaryGroups or [])
        && dmPamOk;

      unfreeLeakSys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          ../templates/bare/disko.nix
          ../templates/bare/configuration.nix
          nm.vm-isolated-host
          nm.vm-gui-wayland
          nm.vm-app-guests
          {
            nixpkgs.config.allowUnfreePredicate = _: true;
            kikko.bricks.vmAppGuests = {
              users = [ "admin" ];
              apps.leaktest = {
                uid         = 10250;
                cid         = 250;
                allowUnfree = false;
                command     = "antigravity";
                packages    = p: [ p.antigravity ];
              };
            };
          }
        ];
      };
      unfreeLeakBlocked = !(builtins.tryEval (builtins.deepSeq unfreeLeakSys.config.systemd.services.kikko-vm-app-leaktest.serviceConfig.ExecStart true)).success;

      badZfsSys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.zfs-native
          ../templates/bare/configuration.nix
          { kikko.disko.zfsHostId = "8425e349"; }
        ];
      };
      badZfsRejected = builtins.any (a: !a.assertion) badZfsSys.config.assertions;

      armDiskoDrv    = flake.packages.aarch64-linux.disko.drvPath;
      armDevNoX86Fd  = !(builtins.any (p: lib.hasInfix "OVMFFull" (p.name or "")) flake.packages.aarch64-linux.dev-tools.paths);

      # Phase 4: Verify FS-agnostic ephemeral-root evaluates cleanly across ALL 4 Disko layouts!
      mkEphemeralSys = layoutName: diskoMod: extraEph: flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          diskoMod
          ../templates/bare/configuration.nix
          nm.ephemeral-root
          {
            kikko.bricks.ephemeralRoot       = { layout = layoutName; } // extraEph;
            users.users.admin.hashedPassword = "$6$rounds=5000$test$test";
          }
        ];
      };
      ephBtrfs = (mkEphemeralSys "btrfs" flake.diskoModules.btrfs-luks2 {}).config;
      ephExt4  = (mkEphemeralSys "ext4"  flake.diskoModules.ext4-luks2  { persistMachineId = false; }).config;
      ephXfs   = (mkEphemeralSys "xfs"   flake.diskoModules.xfs-thin-lvm {}).config;
      ephZfs   = (mkEphemeralSys "zfs"   flake.diskoModules.zfs-native  {}).config;
      ephOk =
        builtins.all (c:
          (c.fileSystems."/".fsType or "") == "tmpfs"
          && (c.fileSystems."/persist".neededForBoot or false) == true
          && (c.fileSystems."/etc/nixos".device or "") == "/persist/static/nixos"
          && (c.fileSystems."/var/lib/nixos".device or "") == "/persist/state/var/lib/nixos"
          && (c.fileSystems."/var/lib/nixos".neededForBoot or false) == true
          && c.users.mutableUsers == false
          && c.boot.initrd.systemd.enable == true
          && (builtins.filter (a: !a.assertion) c.assertions) == []
        ) [ ephBtrfs ephExt4 ephXfs ephZfs ]
        && (ephBtrfs.fileSystems."/etc/machine-id".neededForBoot or false) == true
        && !(ephExt4.fileSystems ? "/etc/machine-id")
        && ephBtrfs.services.btrfs.autoScrub.fileSystems == [ "/persist" ]
        && (ephExt4.fileSystems."/nix".device or "") == "/persist/nix"
        && (ephExt4.fileSystems."/nix".neededForBoot or false) == true
        && (ephZfs.fileSystems."/persist".fsType or "") == "zfs"
        && builtins.any (a: !a.assertion) (flake.inputs.nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            flake.inputs.disko.nixosModules.disko
            flake.diskoModules.ext4-luks2
            ../templates/bare/configuration.nix
            nm.ephemeral-root
            { kikko.bricks.ephemeralRoot.extraStateDirs = [ "/etc/nixos" ]; users.users.admin.hashedPassword = "$6$rounds=5000$test$test"; }
          ];
        }).config.assertions;
    in
    if !(builtins.all dmChecks [ "none" "tuigreet" "ly" "agreety" ]) then
      throw "preAuditHardeningMatrix: displayManager / PAM / homed / dbus-broker proc check failed!"
    else if !unfreeLeakBlocked then
      throw "preAuditHardeningMatrix: Host allowUnfreePredicate leaked into free App Guest!"
    else if !badZfsRejected then
      throw "preAuditHardeningMatrix: zfs-native failed to reject colliding Minimal ISO hostId 8425e349!"
    else if !armDevNoX86Fd then
      throw "preAuditHardeningMatrix: packages.aarch64-linux.dev-tools pulled x86_64 OVMFFull!"
    else if !ephOk then
      throw "preAuditHardeningMatrix: ephemeral-root failed cross-layout verification (btrfs/ext4/xfs/zfs)!"
    else
      builtins.seq armDiskoDrv
        (builtins.seq ephBtrfs.system.build.toplevel.drvPath
          (builtins.seq ephExt4.system.build.toplevel.drvPath
            (builtins.seq ephXfs.system.build.toplevel.drvPath
              (builtins.seq ephZfs.system.build.toplevel.drvPath
                (mkDmSys "tuigreet").config.system.build.toplevel.drvPath))));

  studioWorkstationGpuPassthrough =
    let
      lib = flake.inputs.nixpkgs.lib;
      nm  = flake.nixosModules;
      sys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.btrfs-luks2
          ../templates/bare/configuration.nix
          nm.polkit-ban
          nm.mounts-softpanorama
          nm.pam-hardening
          nm.net-dnscrypt-nftables
          nm.wifi-iwd-impala
          nm.desktop-hyprland-seatd
          nm.kernel-hardened
          nm.vm-isolated-host
          nm.vm-gpu-passthrough
          {
            kikko.bricks.mountsSoftpanorama.banProcGroupUsers   = [ "admin" ];
            kikko.bricks.wifiIwdImpala.users                    = [ "admin" ];
            kikko.bricks.desktopHyprlandSeatd.users             = [ "admin" ];
            kikko.bricks.vmIsolatedHost.bridgeUsers             = [ "admin" ];
            kikko.bricks.kernelHardened.allowUnprivilegedUserns = true;
            kikko.bricks.kernelHardened.enableVfio              = true;
            kikko.bricks.kernelHardened.toolchain               = "clang-cfi";
            kikko.bricks.vmGpuPassthrough = {
              users = [ "admin" ];
              vms = {
                studio = {
                  uid           = 10300;
                  cid           = 300;
                  pciBdfs       = [ "0000:01:00.0" "0000:01:00.1" ];
                  gpuLeaseGroup = "dgpu-0";
                  memoryMiB     = 16384;
                  vcpus         = 8;
                  offline       = true;
                };
                comfyui = {
                  uid           = 10301;
                  cid           = 301;
                  pciBdfs       = [ "0000:01:00.0" "0000:01:00.1" ];
                  gpuLeaseGroup = "dgpu-0";
                  memoryMiB     = 12288;
                  vcpus         = 4;
                  offline       = false;
                };
              };
            };
          }
        ];
      };
      c       = sys.config;
      kcfg    = c.boot.kernelPackages.kernel.configfile.moduleStructuredConfig.intermediateNixConfig;
      rescue  = c.specialisation.rescue-no-vfio.configuration;
      svcs    = c.systemd.services;
      mkNegSys = extraMod: flake.inputs.nixpkgs.lib.nixosSystem {
        system  = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.ext4-luks2
          ../templates/bare/configuration.nix
          nm.vm-gpu-passthrough
          extraMod
        ];
      };
      hasFailedAssert = s: builtins.any (a: !a.assertion) s.config.assertions;
      negKvmfr = hasFailedAssert (mkNegSys { boot.kernelModules = [ "kvmfr" ]; });
      negAcs   = hasFailedAssert (mkNegSys { boot.kernelParams = [ "pcie_acs_override=downstream,multifunction" ]; });
      negIds   = hasFailedAssert (mkNegSys { boot.kernelParams = [ "vfio-pci.ids=10de:2684" ]; });
      negBdf   = hasFailedAssert (mkNegSys {
        kikko.bricks.vmGpuPassthrough.vms = {
          a = { uid = 10310; cid = 310; pciBdfs = [ "0000:01:00.0" ]; };
          b = { uid = 10311; cid = 311; pciBdfs = [ "0000:01:00.0" ]; };
        };
      });
      armVfioCfg = (flake.inputs.nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.ext4-luks2
          ../templates/bare/configuration.nix
          nm.kernel-hardened
          { kikko.bricks.kernelHardened.enableVfio = true; }
        ];
      }).config.boot.kernelPackages.kernel.configfile.moduleStructuredConfig.intermediateNixConfig;
      negRpId = hasFailedAssert (flake.inputs.nixpkgs.lib.nixosSystem {
        system  = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.ext4-luks2
          ../templates/bare/configuration.nix
          nm.vm-gui-wayland
          {
            kikko.bricks.vmGuiWayland = {
              users = [ "admin" ];
              vms.bad = { cid = 211; fido2 = { enable = true; allowedRpIds = [ "https://github.com" ]; }; };
            };
          }
        ];
      });
    in
    if (builtins.filter (a: !a.assertion) c.assertions) != [] || (builtins.filter (a: !a.assertion) rescue.assertions) != [] then
      throw "studioWorkstationGpuPassthrough (or its clang-cfi rescue specialisation) failed assertions!"
    else if !(lib.hasInfix "IOMMUFD y" kcfg) || !(lib.hasInfix "VFIO_DEVICE_CDEV y" kcfg) || !(lib.hasInfix "VFIO_PCI m" kcfg) || !(lib.hasInfix "VFIO_PCI_VGA? n" kcfg) || !(lib.hasInfix "KVM_VFIO y" kcfg) || !(lib.hasInfix "VFIO_NOIOMMU? n" kcfg) || !(lib.hasInfix "VFIO_PCI_VGA? n" armVfioCfg) then
      throw "kernel-hardened enableVfio did not enable IOMMUFD/VFIO_DEVICE_CDEV/VFIO_PCI/KVM_VFIO cleanly across x86_64 & aarch64!"
    else if !(builtins.elem "kikko-gpu-vm-comfyui.service" (svcs.kikko-gpu-vm-studio.conflicts or [])) || !(builtins.elem "kikko-vfio-preflight-studio.service" (svcs.kikko-vfio-preflight-comfyui.conflicts or [])) || (svcs.kikko-vfio-preflight-studio.unitConfig.StopWhenUnneeded or false) != true then
      throw "vm-gpu-passthrough missing gpuLeaseGroup Conflicts= (incl. preflight) or StopWhenUnneeded!"
    else if !(svcs ? kikko-gpu-passt-comfyui) || (svcs ? kikko-gpu-passt-studio) || (svcs.kikko-gpu-vm-comfyui.serviceConfig.PrivateNetwork or false) != true || !(lib.hasInfix "--map-host-loopback none" (svcs.kikko-gpu-passt-comfyui.serviceConfig.ExecStart or "")) || !(builtins.elem "127.0.0.0/8" (svcs.kikko-gpu-passt-comfyui.serviceConfig.IPAddressDeny or [])) then
      throw "vm-gpu-passthrough passt missing --map-host-loopback none, 127.0.0.0/8 IPAddressDeny, or QEMU PrivateNetwork=true!"
    else if (rescue.kikko.bricks.vmGpuPassthrough.enable or true) != false || (rescue.kikko.bricks.kernelHardened.tier or "") != "stock-6.18" || (rescue.kikko.bricks.kernelHardened.toolchain or "") != "gcc" || (rescue.kikko.bricks.kernelHardened.enableVfio or true) != false then
      throw "vm-gpu-passthrough specialisation.rescue-no-vfio did not strip VFIO and switch to stock-6.18/gcc!"
    else if !negKvmfr || !negAcs || !negIds || !negBdf || !negRpId then
      throw "vm-gpu-passthrough / vm-gui-wayland negative safety assertions failed!"
    else
      c.system.build.toplevel.drvPath;

  headlessSysGuiArchitectureB =
    let
      lib = flake.inputs.nixpkgs.lib;
      nm  = flake.nixosModules;
      sys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.btrfs-luks2
          ../templates/bare/configuration.nix
          nm.polkit-ban
          nm.mounts-softpanorama
          nm.pam-hardening
          nm.net-dnscrypt-nftables
          nm.wifi-iwd-impala
          nm.kernel-hardened
          nm.vm-isolated-host
          nm.vm-sys-gui
          {
            kikko.bricks.mountsSoftpanorama.banProcGroupUsers   = [ "admin" ];
            kikko.bricks.wifiIwdImpala.users                    = [ "admin" ];
            kikko.bricks.vmIsolatedHost.bridgeUsers             = [ "admin" ];
            kikko.bricks.kernelHardened.allowUnprivilegedUserns = true;
            kikko.bricks.kernelHardened.enableVfio              = true;
            kikko.bricks.kernelHardened.toolchain               = "clang-cfi";
            kikko.bricks.vmSysGui = {
              gpuBdfs           = [ "0000:01:00.0" "0000:01:00.1" ];
              usbControllerBdfs = [ "0000:06:00.3" ];
              appVms.firefox    = {
                uid         = 10201;
                cid         = 201;
                waylandPort = 5201;
                borderColor = "rgba(d79921ee) rgba(7c5c19aa)";
              };
            };
          }
        ];
      };
      c       = sys.config;
      gCfg    = c.kikko.bricks.vmSysGui.builtSysGui.guestConfig;
      gImg    = c.kikko.bricks.vmSysGui.builtSysGui.guestStoreImg;
      rescue  = c.specialisation.host-tty-rescue.configuration;
      svcs    = c.systemd.services;
      negDom0Gui = builtins.any (a: !a.assertion) (flake.inputs.nixpkgs.lib.nixosSystem {
        system  = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.ext4-luks2
          ../templates/bare/configuration.nix
          nm.desktop-hyprland-seatd
          nm.vm-sys-gui
        ];
      }).config.assertions;
      negDom0Wayland = builtins.any (a: !a.assertion) (flake.inputs.nixpkgs.lib.nixosSystem {
        system  = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.ext4-luks2
          ../templates/bare/configuration.nix
          nm.vm-gui-wayland
          nm.vm-sys-gui
        ];
      }).config.assertions;
      negLyNoPass = builtins.any (a: !a.assertion) (flake.inputs.nixpkgs.lib.nixosSystem {
        system  = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.ext4-luks2
          ../templates/bare/configuration.nix
          nm.vm-sys-gui
          { kikko.bricks.vmSysGui.displayManager = "ly"; }
        ];
      }).config.assertions;
    in
    if (builtins.filter (a: !a.assertion) c.assertions) != [] || (builtins.filter (a: !a.assertion) rescue.assertions) != [] then
      throw "headlessSysGuiArchitectureB failed assertions!"
    else if (c.programs.hyprland.enable or false) != false || (c.services.xserver.enable or false) != false then
      throw "headlessSysGuiArchitectureB leaked Hyprland or X11 onto Dom0!"
    else if !(lib.hasInfix "blacklist amdgpu" (c.boot.extraModprobeConfig or "")) then
      throw "headlessSysGuiArchitectureB did not blacklist native DRM drivers on Dom0!"
    else if (gCfg.programs.hyprland.enable or false) != true || (gCfg.services.seatd.enable or false) != true || (gCfg.security.polkit.enable or true) != false || (gCfg.nix.enable or true) != false then
      throw "sys-gui Guest did not run Polkit-free Hyprland + seatd without nix-daemon!"
    else if (gCfg.fileSystems."/".fsType or "") != "tmpfs" || (gCfg.networking.useDHCP or true) != false || !(gCfg.systemd.services ? kikko-sysgui-ready) || !(gCfg.systemd.user.services ? kikko-sysgui-app-firefox) then
      throw "sys-gui Guest is not ephemeral RAM-only, offline, or missing readiness/App bridge services!"
    else if !(svcs ? kikko-sys-gui-handoff) || !(svcs ? kikko-sys-gui) || !(svcs ? kikko-sys-gui-watchdog) || !(svcs ? kikko-sys-gui-console-restore) || !(svcs ? kikko-sysgui-bridge-firefox) then
      throw "headlessSysGuiArchitectureB missing handoff/VM/watchdog/restore/star-bridge units on Dom0!"
    else if (svcs.kikko-vsock-sys-gui.serviceConfig.UMask or "") != "0007" || !(builtins.elem "d /run/kikko-vsock-bridge-app-firefox 3770 root kikko-vm-10201 -" c.systemd.tmpfiles.rules) then
      throw "vm-sys-gui missing UMask=0007 on kikko-vsock-sys-gui or tmpfiles rule for /run/kikko-vsock-bridge-app-firefox!"
    else if (svcs.kikko-sysgui-bridge-firefox.serviceConfig.MemoryMax or "") != "16M" || (svcs.kikko-sysgui-bridge-firefox.serviceConfig.PrivateNetwork or false) != true || !(lib.hasInfix "--ch-target" (svcs.kikko-sysgui-bridge-firefox.serviceConfig.ExecStart or "")) then
      throw "kikko-sysgui-bridge-firefox is not a 16M PrivateNetwork zero-parser --ch-target star-bridge!"
    else if (rescue.kikko.bricks.vmSysGui.enable or true) != false || (rescue.kikko.bricks.kernelHardened.tier or "") != "stock-6.18" || (rescue.kikko.bricks.kernelHardened.toolchain or "") != "gcc" || (rescue.kikko.bricks.kernelHardened.enableVfio or true) != false || (lib.hasInfix "blacklist amdgpu" (rescue.boot.extraModprobeConfig or "")) || (builtins.elem "vfio_pci" (rescue.boot.kernelModules or [])) then
      throw "specialisation.host-tty-rescue leaked vmSysGui, GPU blacklists, or vfio_pci!"
    else if !negDom0Gui || !negDom0Wayland || !negLyNoPass then
      throw "vm-sys-gui negative assertions failed (desktop-hyprland-seatd / vm-gui-wayland / ly-without-password)!"
    else if (gCfg.kikko.bricks.desktopHyprlandSeatd.enableScreenLock or true) != false then
      throw "vm-sys-gui left hyprlock/hypridle enabled on passwordless '!' sys-gui account!"
    else
      builtins.seq gImg.drvPath c.system.build.toplevel.drvPath;

  # Option B Real-Nixpkgs Matrix: ephemeral-root+ssh-sftp-airlock, real standaloneDiskoNix across
  # detached LUKS2 headers (Limine & GRUB grub-luks2), bcachefs-luks2, custom xfs-thin-lvm-luks2,
  # zfs-native (+ reserved hostId negative guard), and pure-JSON planContract export.
  optionBMatrix =
    let
      lib = flake.inputs.nixpkgs.lib;
      nm  = flake.nixosModules;

      # 1. ephemeral-root + ssh-sftp-airlock + slim etc-overlay-audit (standalone & composed)
      ephSshSys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.btrfs-luks2
          ../templates/bare/configuration.nix
          nm.ssh-sftp-airlock
          nm.ephemeral-root
          nm.etc-overlay-audit
          {
            kikko.bricks.sshSftpAirlock.enableSftpDropbox = true;
            users.users.admin.hashedPassword = "$6$rounds=5000$test$test";
          }
        ];
      };
      cEphSsh = ephSshSys.config;

      etcOvOnlySys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.ext4-luks2
          ../templates/bare/configuration.nix
          nm.ssh-sftp-airlock
          nm.etc-overlay-audit
          {
            users.users.admin.hashedPassword = "$6$rounds=5000$test$test";
          }
        ];
      };
      cEtcOv = etcOvOnlySys.config;

      etcOvMutSys = flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          flake.diskoModules.ext4-luks2
          ../templates/bare/configuration.nix
          nm.etc-overlay-audit
          {
            kikko.bricks.etcOverlayAudit.mutable = true;
          }
        ];
      };
      cEtcOvMut = etcOvMutSys.config;

      # 2. Bespoke mkDiskoLayout evaluating REAL generated standaloneDiskoNix under locked disko + nixosSystem
      detLimineLayout = flake.lib.mkDiskoLayout {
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
      detGrubLayout = flake.lib.mkDiskoLayout {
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
      bchLayout = flake.lib.mkDiskoLayout {
        storage = {
          targetDisk = "/dev/nvme0n1";
          filesystem = "bcachefs";
          encryption.mode = "luks";
          boot = { loader = "limine"; layout = "split"; encryption = "none"; };
        };
      };
      xfsLayout = flake.lib.mkDiskoLayout {
        storage = {
          targetDisk = "/dev/nvme0n1";
          filesystem = "xfs";
          lvm = { enable = true; thinPool = true; volumes = { root.size = "50G"; home.size = "300G"; }; };
          encryption.mode = "luks";
          boot = { loader = "limine"; layout = "split"; encryption = "none"; };
        };
      };
      zfsLayout = flake.lib.mkDiskoLayout {
        storage = {
          targetDisk = "/dev/nvme0n1";
          filesystem = "zfs";
          encryption.mode = "native";
          zfs.hostId = "5e71c0de";
          boot = { loader = "limine"; layout = "split"; encryption = "none"; };
        };
      };
      mkStandaloneDiskoSys = name: lay: extraMod: flake.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          flake.inputs.disko.nixosModules.disko
          (builtins.toFile "${name}-disko.nix" lay.standaloneDiskoNix)
          ../templates/bare/configuration.nix
          extraMod
        ];
      };
      limineStockMod = {
        boot.loader.grub.enable = lib.mkForce false;
        boot.loader.efi.efiSysMountPoint = lib.mkForce "/boot";
        boot.loader.limine = { enable = true; efiSupport = true; biosSupport = false; validateChecksums = true; panicOnChecksumMismatch = true; };
      };
      grubSplitMod = {
        boot.loader.efi.efiSysMountPoint = lib.mkForce "/boot/efi";
        boot.loader.grub.enableCryptodisk = true;
      };
      cDetLim = (mkStandaloneDiskoSys "det-lim" detLimineLayout limineStockMod).config;
      cDetGrb = (mkStandaloneDiskoSys "det-grb" detGrubLayout grubSplitMod).config;
      cBch    = (mkStandaloneDiskoSys "bch" bchLayout limineStockMod).config;
      cXfs    = (mkStandaloneDiskoSys "xfs" xfsLayout limineStockMod).config;
      cZfs    = (mkStandaloneDiskoSys "zfs" zfsLayout limineStockMod).config;

      # 3. Negative guard: overriding zfsHostId to reserved placeholder a1b2c3d4 MUST fail assertion
      negZfsPlaceholder = builtins.any (a: !a.assertion) (mkStandaloneDiskoSys "zfs-bad" zfsLayout (limineStockMod // {
        kikko.disko.zfsHostId = "a1b2c3d4";
      })).config.assertions;

      # 4. Pure-JSON planContract export
      pcJson = builtins.toJSON flake.lib.planContract;
    in
    if (builtins.filter (a: !a.assertion) cEphSsh.assertions) != [] || (builtins.filter (a: !a.assertion) cEtcOv.assertions) != [] || (builtins.filter (a: !a.assertion) cEtcOvMut.assertions) != [] then
      throw "optionBMatrix: ephemeral-root / etc-overlay-audit failed NixOS assertions!"
    else if (builtins.head cEphSsh.services.openssh.hostKeys).path != "/persist/static/ssh/ssh_host_ed25519_key" then
      throw "optionBMatrix: ephemeral-root failed to win services.openssh.hostKeys over ssh-sftp-airlock and etc-overlay-audit!"
    else if (cEphSsh.fileSystems."/etc/nixos".device or "") != "/persist/static/nixos" || !(cEphSsh.system.etc.overlay.enable or false) || (cEphSsh.system.etc.overlay.mutable or true) then
      throw "optionBMatrix: composed ephemeral-root + etc-overlay-audit did not preserve /persist/static/nixos bind-mount or ro EROFS /etc!"
    else if (cEtcOv.fileSystems."/etc/nixos".device or "") != "/var/lib/kikko-nixos" || (builtins.head cEtcOv.services.openssh.hostKeys).path != "/var/lib/kikko-ssh/ssh_host_ed25519_key" then
      throw "optionBMatrix: standalone etc-overlay-audit missing /var/lib/kikko-nixos bind-mount or /var/lib/kikko-ssh hostKey!"
    else if !(cEtcOvMut.system.etc.overlay.enable or false) || !(cEtcOvMut.system.etc.overlay.mutable or false) then
      throw "optionBMatrix: mutable etc-overlay-audit did not enable mutable overlayfs!"
    else if !(lib.hasInfix "HostKey /persist/static/ssh/ssh_host_ed25519_key" (builtins.head cEphSsh.systemd.services.sshd-sftp.restartTriggers).text) then
      throw "optionBMatrix: sshd_config_sftp did not inherit persisted SSH hostKey path!"
    else if (builtins.filter (a: !a.assertion) cDetLim.assertions) != [] || (builtins.filter (a: !a.assertion) cDetGrb.assertions) != [] then
      throw "optionBMatrix: detached-header standaloneDiskoNix (Limine or GRUB grub-luks2) failed assertions!"
    else if (cDetLim.boot.initrd.luks.devices.crypted-root.header or "") != "/kikko-root-luks.hdr:/dev/disk/by-partlabel/disk-boot-esp" then
      throw "optionBMatrix: Limine detached-header Stage-1 crypttab header override missing!"
    else if (cDetGrb.boot.initrd.luks.devices.crypted-root.header or "") != "/kikko-root-luks.hdr:/dev/mapper/crypted-boot"
            || !(cDetGrb.boot.initrd.systemd.services ? "systemd-cryptsetup@crypted\\x2droot") then
      throw "optionBMatrix: GRUB grub-luks2 detached-header Stage-1 header or service ordering missing!"
    else if (builtins.filter (a: !a.assertion) cBch.assertions) != [] || (builtins.filter (a: !a.assertion) cXfs.assertions) != [] || (builtins.filter (a: !a.assertion) cZfs.assertions) != [] then
      throw "optionBMatrix: bespoke standaloneDiskoNix (bcachefs, xfs-thin-lvm, or zfs-native) failed assertions!"
    else if !(cBch.boot.supportedFilesystems.bcachefs or false) || !(builtins.elem "bcachefs" cBch.boot.initrd.kernelModules) then
      throw "optionBMatrix: bcachefs standaloneDiskoNix missing bcachefs filesystem or Stage-1 kernelModule!"
    else if (cXfs.disko.devices.lvm_vg.vg0.lvs.root.size or "") != "50G" || (cZfs.boot.zfs.devNodes or "") != "/dev/disk/by-partlabel" || !negZfsPlaceholder then
      throw "optionBMatrix: bespoke standaloneDiskoNix lost 50G XFS LV, ZFS devNodes, or reserved hostId assertion!"
    else if !(lib.hasInfix "option-b-plan-inspect-execute" pcJson) then
      throw "optionBMatrix: flake.lib.planContract failed pure-JSON serialization!"
    else
      builtins.seq cDetLim.system.build.toplevel.drvPath
        (builtins.seq cDetGrb.system.build.toplevel.drvPath
          (builtins.seq cBch.system.build.toplevel.drvPath
            (builtins.seq cXfs.system.build.toplevel.drvPath cZfs.system.build.toplevel.drvPath)));

  defaultWorkstationGuard =
    let
      wCfg = flake.nixosConfigurations.workstation.config;
      needsGrubHash =
        wCfg.kikko.vars.storagePlan.boot.loader == "grub"
        && (wCfg.kikko.vars.grubPasswordHash or "") == "";
    in
    if needsGrubHash then
      if !(builtins.tryEval wCfg.system.build.toplevel.drvPath).success
      then testGrubHash
      else throw "Expected nixosConfigurations.workstation to reject empty grubPasswordHash!"
    else
      wCfg.system.build.toplevel.drvPath;
}
