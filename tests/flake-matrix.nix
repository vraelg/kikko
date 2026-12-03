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
      wsHostKernelDrv = ws.config.boot.kernelPackages.kernel.drvPath;
      matHostKernelDrv = flake.packages.x86_64-linux.kernel-host-btrfs.drvPath;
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
