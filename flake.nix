{
  description = "Kikko NixOS Workstation: btrfs on LUKS2, Hjem + nfnl Fennel Neovim + Gemini/Antigravity AI Workflows + Opt-In Steel Helix, and vim-preto Grayscale Hyprland Desktop";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    hjem = {
      url = "github:feel-co/hjem";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    herdr-src = {
      url = "github:herdrdev/herdr";
      flake = false;
    };
    ante-dist = {
      url = "https://github.com/AntigmaLabs/ante/releases/download/v0.3.5/ante-v0.3.5-linux-x86_64-musl.tar.gz";
      flake = false;
    };
    kwt-dist = {
      url = "https://github.com/kenn-io/kwt/releases/download/v0.7.0/kwt_0.7.0_linux_amd64.tar.gz";
      flake = false;
    };
    smart-splits-backend-tmux = {
      url = "github:smart-splits-nvim/backend-tmux";
      flake = false;
    };
    smart-splits-backend-zellij-lua = {
      url = "github:smart-splits-nvim/backend-zellij-lua";
      flake = false;
    };
    # Helix (Steel Scheme branch), Steel runtime, plugins & Janet nREPL/LSP tooling
    helix-steel-src = {
      url = "github:mattwparas/helix/steel-event-system";
      flake = false;
    };
    steel-src = {
      # Pinned to the exact `steel-core` commit in `helix-steel-src/Cargo.lock` & `scooter.hx/Cargo.lock`
      # so `hx` and all Rust cdylib plugins (`steel_nrepl`, `helix_file_watcher`, `scooter_hx`) share an identical ABI.
      url = "github:mattwparas/steel/24cd21598c091fb88bc10a6375a1ded25e677c37";
      flake = false;
    };
    hx-plugin-nrepl = {
      url = "github:waddie/nrepl.hx";
      flake = false;
    };
    hx-plugin-paredit = {
      url = "github:waddie/paredit.hx";
      flake = false;
    };
    nrepl-janet-src = {
      url = "github:waddie/nrepl-janet";
      flake = false;
    };
    janet-spork-src = {
      url = "github:janet-lang/spork";
      flake = false;
    };
    janet-cmd-src = {
      url = "github:CFiggers/cmd/b0a34d6e854578bd672d43303e80b9777af08b42";
      flake = false;
    };
    janet-lsp-src = {
      url = "github:CFiggers/janet-lsp";
      flake = false;
    };
    hx-plugin-smith = {
      url = "github:kn66/smith.hx";
      flake = false;
    };
    hx-plugin-vim = {
      url = "github:mattwparas/vim.hx";
      flake = false;
    };
    hx-plugin-file-watcher = {
      url = "github:mattwparas/helix-file-watcher";
      flake = false;
    };
    hx-plugin-grove = {
      url = "github:ivoronin/grove.hx";
      flake = false;
    };
    hx-plugin-codesnap = {
      url = "github:Vyrnexis/codesnap.hx";
      flake = false;
    };
    hx-plugin-tmux-navigator = {
      url = "github:piotrkwarcinski/hx-tmux-navigator";
      flake = false;
    };
    hx-plugin-context = {
      url = "https://codeberg.org/gwid/context.hx/archive/186a7f2062d45eba901f87e7151d0e4eece0603f.tar.gz";
      flake = false;
    };
    hx-plugin-breadcrumbs = {
      url = "https://codeberg.org/gwid/breadcrumbs.hx/archive/989886b1ab0485c3501ac3a716475a64a4191d9c.tar.gz";
      flake = false;
    };
    hx-plugin-scooter = {
      url = "github:thomasschafer/scooter.hx";
      flake = false;
    };
    hx-plugin-smooth-scroll = {
      url = "github:thomasschafer/smooth-scroll.hx";
      flake = false;
    };
    hx-plugin-matte = {
      url = "github:waddie/matte.hx";
      flake = false;
    };
    hx-plugin-extend-sibling = {
      url = "github:waddie/extend-sibling.hx";
      flake = false;
    };
    hx-plugin-flash = {
      url = "github:shybovycha/flash.hx";
      flake = false;
    };
    hx-dep-ui-utils = {
      url = "github:waddie/ui-utils.hx/b76558ddff6cd74a68148268c31c71ad4f8f5c75";
      flake = false;
    };
    hx-dep-run-command = {
      url = "github:waddie/run-command.scm/ed42a376c4761e10530981c34797e7dde8e5abef";
      flake = false;
    };
    hx-dep-repl-ui = {
      url = "github:waddie/repl-ui.hx/f274c26b23424929a38949c8e47fb2826e9eb2cb";
      flake = false;
    };
    hx-dep-ts-utils = {
      url = "github:waddie/ts-utils.hx/ea38be16925c0024ed9f3ca2340e0fee291b5439";
      flake = false;
    };
    hx-dep-devicons = {
      url = "github:ivoronin/devicons.hx/6e847c1e00850d98d69aca07e63cc81417a6959c";
      flake = false;
    };
    # Clojure dialects: Carp, ClojureDart & let-go
    carp-src = {
      url = "github:carp-lang/Carp";
      flake = false;
    };
    clojuredart-src = {
      url = "github:Tensegritics/ClojureDart";
      flake = false;
    };
    let-go-src = {
      url = "github:nooga/let-go";
      flake = false;
    };
    let-go-dist = {
      url = "https://github.com/nooga/let-go/releases/download/v1.13.0/let-go_1.13.0_linux_amd64.tar.gz";
      flake = false;
    };
  };

  outputs =
    inputs@{ self
    , nixpkgs
    , disko
    , hjem
    , ...
    }:
    let
      mkKikkoOverlay = allowPrebuiltBinaries:
        import ./pkgs {
          inherit inputs allowPrebuiltBinaries;
          repoRoot = ./.;
        };
      kikkoSourceOnlyOverlay = mkKikkoOverlay false;
      kikkoPrebuiltOverlay   = mkKikkoOverlay true;
      kikkoPackagesOverlay   = kikkoSourceOnlyOverlay;

      lib = nixpkgs.lib;
      mkPkgs = { allowPrebuiltBinaries ? false, allowUnfree ? false }:
        import nixpkgs {
          system = "x86_64-linux";
          config.allowUnfree = allowUnfree;
          overlays = [ (mkKikkoOverlay allowPrebuiltBinaries) ];
        };

      # Permissive probe pkgs only used to inspect top-level `system.{allowPrebuiltBinaries,allowUnfree}`
      # flags before re-importing `./kikko.nix` with the exact enforced policy (`pkgs`).
      pkgsProbe      = mkPkgs { allowPrebuiltBinaries = false; allowUnfree = true; };
      pkgsSourceOnly = mkPkgs { allowPrebuiltBinaries = false; allowUnfree = false; };
      vmLibProbe     = import ./lib { inherit lib; pkgs = pkgsProbe; };

      hasPkg = set: attr:
        builtins.isAttrs set && (set ? ${attr}) && (builtins.tryEval set.${attr}).success;

      tuiBootstrapOverrides =
        if builtins.pathExists ./kikko-bootstrap.json then
          let
            parsed = builtins.fromJSON (builtins.readFile ./kikko-bootstrap.json);
          in
          if builtins.isAttrs parsed then
            parsed
          else
            throw "kikko-bootstrap.json must contain a top-level JSON object ({ ... })."
        else
          {};

      mergeUserConfig = lhs: rhs:
        lib.recursiveUpdateUntil (
          path: l: r:
            !(builtins.isAttrs l && builtins.isAttrs r)
            || lib.isDerivation l
            || lib.isDerivation r
            || (l ? __functor)
            || (r ? __functor)
            || builtins.elem path [
              [ "vms" ]
              [ "appVms" ]
              [ "sandboxes" ]
              [ "fleet" "vms" ]
              [ "fleet" "appVms" ]
            ]
        ) lhs rhs;

      # Probe `system.{allowPrebuiltBinaries,allowUnfree}` (including any overrides in
      # `./kikko-bootstrap.json`) so `./kikko.nix` receives the exact `pkgs` instance
      # matching the user's policy (defaulting both to `false`).
      userConfigProbe = mergeUserConfig (import ./kikko.nix {
        inherit lib;
        pkgs   = pkgsProbe;
        vmLib  = vmLibProbe;
        guests = vmLibProbe.guests;
      }) tuiBootstrapOverrides;
      wantsPrebuilt = (userConfigProbe.system.allowPrebuiltBinaries or userConfigProbe.allowPrebuiltBinaries or false);
      wantsUnfree   = (userConfigProbe.system.allowUnfree or userConfigProbe.allowUnfree or false);
      pkgs = mkPkgs {
        allowPrebuiltBinaries = wantsPrebuilt;
        allowUnfree           = wantsUnfree;
      };
      vmLib  = import ./lib { inherit lib pkgs; };
      guests = vmLib.guests;
      userConfig = import ./kikko.nix {
        inherit lib pkgs vmLib guests;
      };

      baseEffectiveUserConfig = mergeUserConfig userConfig tuiBootstrapOverrides;

      # Unified `kikkoVars` normalizer recomputing `storagePlan`, `normalizedVms`,
      # `normalizedAppVms`, and `vmIds` consistently across `mkWorkstation` overrides
      # after strict schema validation (`vmLib.validateUserConfig`).
      mkKikkoVars = rawCfgInput0:
        let
          rawCfgInput      = vmLib.validateUserConfig rawCfgInput0;
          storageOverrides = rawCfgInput.storage or {};
          systemOverrides  = rawCfgInput.system  or {};
          fleetOverrides   = rawCfgInput.fleet   or {};
          flatOverrides    = removeAttrs rawCfgInput [ "storage" "system" "fleet" ];
          mergedUserConfig = storageOverrides // systemOverrides // fleetOverrides // flatOverrides // (
            lib.optionalAttrs ((rawCfgInput ? sandboxes) && !(rawCfgInput ? vms)) {
              vms = rawCfgInput.sandboxes;
            }
          );

          adminUser    = mergedUserConfig.adminUser    or "admin";
          devUser      = mergedUserConfig.devUser      or "dev";
          sftpUser     = mergedUserConfig.sftpUser     or "sftp";
          grubUser     = mergedUserConfig.grubUser     or "grub";
          winVmUser    = mergedUserConfig.winVmUser    or "kikko-win";
          winVmUid     = mergedUserConfig.winVmUid     or 20999;
          vmUserPrefix = mergedUserConfig.vmUserPrefix or "kikko-vm-";

          baseDefaults = {
            inherit adminUser devUser sftpUser grubUser winVmUser winVmUid vmUserPrefix vmLib guests;
            targetDisk            = "/dev/nvme0n1";
            espPartitionSize      = "550M";
            bootPartitionSize     = "2G";
            rootPartitionSize     = "100%";
            luksBoot              = vmLib.defaultLuksBootDict;
            luksRoot              = vmLib.defaultLuksRootDict;
            luksBootType          = "luks1";
            luksRootSectorSize    = 4096;
            luksRootPayloadOffset = 32768;
            avoidDoublePassword   = false;
            tmpNoexec             = true;
            bootstrap = {
              mode                    = "two-phase";
              phase                   = "full";
              maxRetries              = 8;
              retryInitialDelaySec    = 3;
              retryMaxDelaySec        = 60;
              netProbeTimeoutSec      = 90;
              netProbeUrl             = "https://cache.nixos.org/nix-cache-info";
              fileTransferRetries     = 6;
              stalledDownloadTimeout  = 20;
              connectTimeout          = 5;
              flakyNet                = false;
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
            };
            hostName              = "kikko";
            cpuVendor             = "intel";
            machineId             = null;
            grubPasswordHash      = "";
            adminPasswordHash     = null;
            devPasswordHash       = null;
            sftpPasswordHash      = null;
            rootPasswordHash      = null;
            sshAuthorizedKeys = {
              admin = [];
              sftp  = [];
            };
            pam                   = vmLib.defaultPamDict;
            serialConsole         = vmLib.defaultSerialConsoleDict;
            i18n                  = vmLib.defaultI18nDict;
            timeZone              = "America/New_York";
            locale                = "en_US.UTF-8";
            gitPager              = "delta";
            consoleKeyMap         = null;
            xkbLayout             = "us";
            xkbVariant            = "";
            xkbOptions            = "caps:backspace";
            inetInterface         = "wlan0";
            enableWifi            = true;
            airgap                = false;
            allowPrebuiltBinaries = false;
            allowUnfree           = false;
            sshPort               = 22;
            sshAutoStart          = false;
            sshPasswordAuth       = false;
            useDoas               = false;
            enableDoasSudoShim    = true;
            disableIpv6           = true;
            disableThunderbolt    = false;
            disableBluetooth      = true;
            randomizeMac          = true;
            blockVmLanEgress      = true;
            enableClassicIfnames  = true;
            enableNftIncludes     = false;
            strictOvercommit      = false;
            isolateVmUids         = true;
            fileMax               = 2097152;
            sysrqMask             = 0;
            swappiness            = 100;
            vmBaseStateDir        = "/var/lib/ai-vms";
            devWorkspacesDir      = "/home/${devUser}/workspaces";
            sftpChrootDir         = "/var/lib/sftp";
            vmCgroupCpuWeight     = 90;
            vmCgroupMemoryHigh    = "70%";
            vmCgroupMemoryMax     = "75%";
            vmCgroupMemorySwapMax = "4G";
            vmCgroupTasksMax      = 16384;
            vmSliceMemoryHigh     = "75%";
            vmSliceMemoryMax      = "80%";
            enableWorkspaceQuota  = true;

            host = vmLib.defineHost {
              kernel            = "hardened-lts";
              kernelToolchain   = "gcc";
              memoryAllocator   = "graphene-hardened-light";
              minimal           = false;
              extraShells       = [];
              enableXwayland    = true;
              windowsKvm        = false;
              disableSmt        = false;
              enableWebcam      = false;
              enableIntelMei    = false;
              enableKernelRust  = false;
              usbGuard = {
                enable               = false;
                presentDevicePolicy  = "allow";
                implicitPolicyTarget = "block";
                rules                = "";
              };
              dnscryptCache     = false;
              dnscryptForceTcp  = true;
              kernelPatches     = [];
              extraKernelParams = [];
              extraSysctl       = {};
              extraPackages     = [];
              packagePatches    = {};
              provision         = [];
              env               = {};
              shellAliases      = {};
              bootScript        = "";
              userInitScript    = "";
            };

            rootfs = {
              enable       = true;
              source       = ./rootfs;
              targets      = [ "host" ];
              rsyncFlags   = [ "-rlptDc" ];
              autoPatchelf = false;
              compileScdoc = true;
              build        = null;
              routes       = {};
            };

            vmTemplate = {};
            defaultVm  = guests.sandbox;
            appVms = {
              firefox     = guests.app-firefox;
              libreoffice = guests.app-libreoffice;
            };
            vms = {
              sandbox = guests.sandbox;
            };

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

          flatStorageFallbacks = lib.filterAttrs (
            k: _: (vmLib.storage.defaultStorageSpec ? ${k}) || k == "avoidDoublePassword"
          ) flatOverrides;
          effectiveStorageSpec = storageOverrides // flatStorageFallbacks;

          compiledStoragePlan = vmLib.storage.compileStoragePlan {
            storage          = effectiveStorageSpec;
            sftpChrootDir    = mergedUserConfig.sftpChrootDir    or baseDefaults.sftpChrootDir;
            vmBaseStateDir   = mergedUserConfig.vmBaseStateDir   or baseDefaults.vmBaseStateDir;
            devWorkspacesDir = mergedUserConfig.devWorkspacesDir or baseDefaults.devWorkspacesDir;
          };

          mergedSerialConsole =
            if builtins.isBool (mergedUserConfig.serialConsole or null) then
              baseDefaults.serialConsole // { host = mergedUserConfig.serialConsole; guests = mergedUserConfig.serialConsole; }
            else
              baseDefaults.serialConsole // (mergedUserConfig.serialConsole or {});

          effectiveBootstrap = baseDefaults.bootstrap // (mergedUserConfig.bootstrap or {});
          fbStockKernels     = (effectiveBootstrap.fallbackStockKernels or false) == true;
          fbBinaryFriendly   = (effectiveBootstrap.fallbackBinaryFriendly or false) == true;
          baseHostSpec       = vmLib.defineHost (mergedUserConfig.host or baseDefaults.host);
          effectiveHostSpec  =
            baseHostSpec
            // lib.optionalAttrs fbStockKernels {
              kernel        = "6.18";
              kernelPatches = [];
            }
            // lib.optionalAttrs fbBinaryFriendly {
              packagePatches = {};
            };

          rawKikkoVars = baseDefaults // mergedUserConfig // {
            _rawUserConfig        = rawCfgInput;
            storage               = effectiveStorageSpec;
            storagePlan           = compiledStoragePlan;
            host                  = effectiveHostSpec;
            bootstrap             = effectiveBootstrap;
            allowPrebuiltBinaries = if fbBinaryFriendly then true else (mergedUserConfig.allowPrebuiltBinaries or baseDefaults.allowPrebuiltBinaries);
            allowUnfree           = mergedUserConfig.allowUnfree or baseDefaults.allowUnfree;
            targetDisk            = compiledStoragePlan.targetDisk;
            bootDisk              = compiledStoragePlan.bootDisk;
            espPartitionSize      = compiledStoragePlan.espPartitionSize;
            bootPartitionSize     = compiledStoragePlan.bootPartitionSize;
            rootPartitionSize     = compiledStoragePlan.rootPartitionSize;
            tmpNoexec             = compiledStoragePlan.tmpNoexec;
            enableWorkspaceQuota  = compiledStoragePlan.enableWorkspaceQuota;
            filesystem            = compiledStoragePlan.filesystem;
            luksBoot              = compiledStoragePlan.luksBoot;
            luksRoot              = compiledStoragePlan.luksRoot;
            luksBootType          = compiledStoragePlan.luksBootType;
            luksRootSectorSize    = compiledStoragePlan.luksRootSectorSize;
            luksRootPayloadOffset = compiledStoragePlan.luksRootPayloadOffset;
            avoidDoublePassword   = compiledStoragePlan.avoidDoublePassword;
            pam                   =
              let
                rawPam = mergedUserConfig.pam or {};
              in
              baseDefaults.pam // rawPam // {
                pwquality = baseDefaults.pam.pwquality // (rawPam.pwquality or {});
              };
            serialConsole         = mergedSerialConsole;
            i18n                  = vmLib.normalizeI18nConfig (mergedUserConfig.i18n or baseDefaults.i18n);
            gitPager              = mergedUserConfig.gitPager or baseDefaults.gitPager;
            sshAuthorizedKeys     = baseDefaults.sshAuthorizedKeys // (mergedUserConfig.sshAuthorizedKeys or {});
            rootfs                = baseDefaults.rootfs            // (mergedUserConfig.rootfs or {});
            palette               = baseDefaults.palette           // (mergedUserConfig.palette or {});
          };

          normalizedVms = vmLib.normalizeFleet {
            vmsInput               = rawKikkoVars.vms;
            baseVmDict             = rawKikkoVars.defaultVm;
            allowEmpty             =
              (rawKikkoVars.host.minimal or false)
              || (builtins.elem (effectiveBootstrap.phase or "full") [ "phase1" "stage2a-host" "stage2b-host-full" ]);
            defaultSerialConsole   = rawKikkoVars.serialConsole.guests;
            defaultGitPager        = rawKikkoVars.gitPager;
            fallbackStockKernels   = fbStockKernels;
            fallbackBinaryFriendly = fbBinaryFriendly;
            inherit (rawKikkoVars) rootfs vmUserPrefix;
          };
          normalizedAppVms = vmLib.normalizeAppVms {
            appVmsInput            = rawKikkoVars.appVms or {};
            baseVmDict             = rawKikkoVars.defaultVm;
            defaultSerialConsole   = rawKikkoVars.serialConsole.guests;
            defaultGitPager        = rawKikkoVars.gitPager;
            fallbackStockKernels   = fbStockKernels;
            fallbackBinaryFriendly = fbBinaryFriendly;
            inherit (rawKikkoVars) rootfs vmUserPrefix;
          };
          vmIds     = map (v: v.id) normalizedVms;
        in
        rawKikkoVars // {
          inherit normalizedVms normalizedAppVms vmIds;
        };

      kikkoVars = mkKikkoVars baseEffectiveUserConfig;

      mkWorkstationFromRaw = rawCfg:
        let
          wsKikkoVars = mkKikkoVars rawCfg;
          wsOverlay   = mkKikkoOverlay (wsKikkoVars.allowPrebuiltBinaries or false);
          wsTypedSettings = {
            storage = {
              inherit (wsKikkoVars.storagePlan)
                targetDisk bootDisk portable espPartitionSize bootPartitionSize
                rootPartitionSize tmpNoexec allowDiscards suspendLock
                enableWorkspaceQuota filesystem detachedHeader;
              lvm        = lib.filterAttrs (k: _: builtins.elem k [ "enable" "vgName" "thinPool" "thinPoolName" "volumes" ]) wsKikkoVars.storagePlan.lvm;
              encryption = lib.filterAttrs (k: _: builtins.elem k [ "mode" "luksVersion" "allowUnencryptedNative" ]) wsKikkoVars.storagePlan.encryption;
              boot = {
                inherit (wsKikkoVars.storagePlan.boot) loader layout encryption maxGenerations;
                limine = lib.filterAttrs (k: _: builtins.elem k [ "biosSupport" "enableEditor" "secureBoot" "panicOnChecksumMismatch" ]) (wsKikkoVars.storagePlan.boot.limine or {});
              };
              unlock = {
                inherit (wsKikkoVars.storagePlan.unlock) policy;
                cryptenroll = lib.filterAttrs (k: _: builtins.elem k [ "method" "tpm2Pcrs" ]) (wsKikkoVars.storagePlan.unlock.cryptenroll or {});
              };
              luksBoot = lib.filterAttrs (k: _: builtins.elem k [ "type" "mapperName" "cipher" "keySize" "hash" "iterTimeMs" "payloadOffset" "sectorSize" ]) wsKikkoVars.storagePlan.luksBoot;
              luksRoot = lib.filterAttrs (k: _: builtins.elem k [ "mapperName" "cipher" "keySize" "pbkdf" "hash" "iterTimeMs" "pbkdfMemoryKiB" "pbkdfParallel" "payloadOffset" "sectorSize" ]) wsKikkoVars.storagePlan.luksRoot;
              zfs      = lib.filterAttrs (k: _: builtins.elem k [ "poolName" "hostId" "ashift" ]) wsKikkoVars.storagePlan.zfs;
            };
            bootstrap = wsKikkoVars.bootstrap;
            system = {
              inherit (wsKikkoVars)
                hostName cpuVendor machineId grubUser grubPasswordHash
                adminUser adminPasswordHash devUser devPasswordHash
                sftpUser sftpPasswordHash winVmUser winVmUid vmUserPrefix rootPasswordHash sshAuthorizedKeys
                timeZone locale gitPager consoleKeyMap
                xkbLayout xkbVariant xkbOptions inetInterface enableWifi
                airgap allowPrebuiltBinaries allowUnfree sshPort sshAutoStart sshPasswordAuth
                useDoas enableDoasSudoShim disableIpv6 disableThunderbolt
                disableBluetooth randomizeMac blockVmLanEgress enableClassicIfnames enableNftIncludes
                strictOvercommit isolateVmUids fileMax sysrqMask swappiness;
            };
            pam           = wsKikkoVars.pam;
            serialConsole = wsKikkoVars.serialConsole;
            host          = wsKikkoVars.host;
            vms           = wsKikkoVars.vms;
            appVms        = wsKikkoVars.appVms;
            palette       = wsKikkoVars.palette;
          };
        in
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = {
            kikkoVars = wsKikkoVars;
            inherit hjem;
          };
          modules = [
            {
              nixpkgs.overlays = [ wsOverlay ];
              kikko.settings   = wsTypedSettings;
            }
            disko.nixosModules.disko
            hjem.nixosModules.default
            ./disko-config.nix
            ./hardware-configuration.nix
            ./configuration.nix
          ];
        };

      mkWorkstation = extraVars:
        if extraVars == {} then mkWorkstationFromRaw baseEffectiveUserConfig
        else mkWorkstationFromRaw (mergeUserConfig baseEffectiveUserConfig extraVars);

      mkWorkstationForPhase = phase: extraVars:
        let
          merged =
            if extraVars == {} then baseEffectiveUserConfig
            else mergeUserConfig baseEffectiveUserConfig extraVars;
        in
        mkWorkstationFromRaw (vmLib.projectBootstrapPhase {
          inherit phase;
          userConfig = merged;
        });

      mkPhase1Workstation   = mkWorkstationForPhase "phase1";
      mkHostWorkstation     = mkWorkstationForPhase "stage2a-host";
      mkHostFullWorkstation = mkWorkstationForPhase "stage2b-host-full";

      diskoPkg        = disko.packages.x86_64-linux.disko;
      diskoPkgAarch64 = disko.packages.aarch64-linux.disko;

      effectiveOverlayPkgs =
        if (kikkoVars.allowPrebuiltBinaries or false) then pkgs else pkgsSourceOnly;

      collectOverlayFods = pkg:
        ((pkg.passthru or {}).extraFodSrcs or [])
        ++ lib.optional (pkg ? goModules) pkg.goModules
        ++ lib.optional (pkg ? cargoDeps) pkg.cargoDeps;

      # Compact flake inputs strictly needed for `install-iso` and `install-iso-phase1`
      # (avoids baking Guest editor/Clojure/AI inputs and heavy Rust/Go FODs
      # into the slim Phase-1 installer ISO).
      phase1FlakeInputStorePaths = [
        nixpkgs.outPath
        disko.outPath
        hjem.outPath
      ];

      # Complete flake inputs + overlay FODs reserved strictly for `install-iso-offline`.
      flakeInputStorePaths =
        (map (inp: inp.outPath) (
          builtins.filter (inp: builtins.isAttrs inp && (inp ? outPath))
            (builtins.attrValues (removeAttrs inputs (
              [ "self" ]
              ++ lib.optionals (!(kikkoVars.allowPrebuiltBinaries or false)) [ "ante-dist" "kwt-dist" "let-go-dist" ]
            )))
        ))
        ++ collectOverlayFods effectiveOverlayPkgs.kwt
        ++ collectOverlayFods effectiveOverlayPkgs.clj-pulse
        ++ collectOverlayFods effectiveOverlayPkgs.comview
        ++ collectOverlayFods effectiveOverlayPkgs.zigdoc
        ++ collectOverlayFods effectiveOverlayPkgs.let-go;

      installerRuntimePath = lib.makeBinPath (
        [
          diskoPkg
          pkgs.curl
          pkgs.iw
          pkgs.iproute2
          pkgs.jq
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gawk
          pkgs.util-linux
          pkgs.systemd
          pkgs.keyutils
          pkgs.cryptsetup
          pkgs.btrfs-progs
          pkgs.bcachefs-tools
          pkgs.dosfstools
          pkgs.e2fsprogs
          pkgs.xfsprogs
          pkgs.lvm2
          pkgs.thin-provisioning-tools
          pkgs.linuxquota
          pkgs.parted
          pkgs.gptfdisk
          pkgs.limine
          pkgs.nvme-cli
          pkgs.nixos-install-tools
          pkgs.git
        ]
        ++ lib.optional (hasPkg pkgs "zfs") pkgs.zfs
        ++ lib.optional (hasPkg pkgs "sbctl") pkgs.sbctl
        ++ lib.optional (hasPkg pkgs "nixos-facter") pkgs.nixos-facter
      );

      mkKikkoKernelPkg = p:
        p.writeShellScriptBin "kikko-kernel" ''
          export PATH="${lib.makeBinPath [ p.coreutils p.git ]}:$PATH"
          exec ${p.janet}/bin/janet ${./resources/bin/kikko-kernel.janet} "$@"
        '';

      mkKikkoSyncBundlePkg = p:
        p.writeShellScriptBin "kikko-sync-bundle" ''
          export PATH="${lib.makeBinPath ([ p.coreutils p.openssh p.git ] ++ lib.optional (hasPkg p "minisign") p.minisign)}:$PATH"
          exec ${p.janet}/bin/janet ${./resources/bin/kikko-sync-bundle.janet} "$@"
        '';

      mkKikkoHydratePkg = p:
        p.writeShellScriptBin "kikko-hydrate" ''
          export PATH="${lib.makeBinPath [ p.coreutils p.curl p.git p.jq ]}:$PATH"
          exec ${p.janet}/bin/janet ${./resources/bin/kikko-hydrate.janet} "$@"
        '';

      kikkoKernelPkgX86     = mkKikkoKernelPkg pkgs;
      kikkoSyncBundlePkgX86 = mkKikkoSyncBundlePkg pkgs;
      kikkoHydratePkgX86    = mkKikkoHydratePkg pkgs;

      # Lazy top-level `packages.x86_64-linux.kernel-*` & `kernel-*-bundle` matrix outputs
      # sharing exact `flake.lock` nixpkgs hashes with `nixosConfigurations.workstation`.
      kernelMatrixPackages = vmLib.kernels.mkKernelMatrixPackages pkgs;
      kernelMatrixBundles = lib.mapAttrs' (
        name: drv: lib.nameValuePair "${name}-bundle" drv
      ) (vmLib.kernels.mkKernelMatrixBundles pkgs);

      # Lazy top-level `packages.x86_64-linux.{*-source,source-overlay-bundle,guest-source-bundle}`
      # outputs sharing exact `.drvPath` hashes with `nixosConfigurations.workstation`
      # so CI / build hosts can pre-compile all source-built packages once and publish to any Nix cache.
      sourceOverlayPackages = {
        kwt-source       = pkgsSourceOnly.kwt;
        comview-source   = pkgsSourceOnly.comview;
        clj-pulse-source = pkgsSourceOnly.clj-pulse;
        zigdoc-source    = pkgsSourceOnly.zigdoc;
        let-go-source    = pkgsSourceOnly.let-go;
        carp-source      = pkgs.carp;
        source-overlay-bundle = pkgsSourceOnly.linkFarm "kikko-source-overlay-bundle" [
          { name = "kwt";       path = pkgsSourceOnly.kwt; }
          { name = "comview";   path = pkgsSourceOnly.comview; }
          { name = "clj-pulse"; path = pkgsSourceOnly.clj-pulse; }
          { name = "zigdoc";    path = pkgsSourceOnly.zigdoc; }
          { name = "let-go";    path = pkgsSourceOnly.let-go; }
        ];
        guest-source-bundle = pkgs.linkFarm "kikko-guest-source-bundle" [
          { name = "herdr";                 path = pkgs.herdr; }
          { name = "steel-helix";           path = pkgs.steel-helix; }
          { name = "helix-steel";           path = pkgs.helix-steel; }
          { name = "hx-nrepl-dylib";        path = pkgs.hx-nrepl-dylib; }
          { name = "hx-file-watcher-dylib"; path = pkgs.hx-file-watcher-dylib; }
          { name = "hx-scooter-dylib";      path = pkgs.hx-scooter-dylib; }
        ];
      };

      kikkoInstaller = pkgs.writeShellScriptBin "kikko-install" ''
        export PATH="${installerRuntimePath}:$PATH"
        export KIKKO_DISKO_BIN="${diskoPkg}/bin/disko"
        export KIKKO_DEFAULT_TARGET_DISK=${lib.escapeShellArg kikkoVars.targetDisk}
        export KIKKO_DEFAULT_PORTABLE="${if (kikkoVars.storagePlan.portable or false) then "1" else "0"}"
        export KIKKO_DEFAULT_MAX_RETRIES="${toString kikkoVars.bootstrap.maxRetries}"
        export KIKKO_DEFAULT_RETRY_INITIAL_DELAY="${toString kikkoVars.bootstrap.retryInitialDelaySec}"
        export KIKKO_DEFAULT_RETRY_MAX_DELAY="${toString kikkoVars.bootstrap.retryMaxDelaySec}"
        export KIKKO_DEFAULT_NET_PROBE_TIMEOUT_SEC="${toString kikkoVars.bootstrap.netProbeTimeoutSec}"
        export KIKKO_DEFAULT_NET_PROBE_URL=${lib.escapeShellArg kikkoVars.bootstrap.netProbeUrl}
        export KIKKO_DEFAULT_FILETRANSFER_RETRIES="${toString kikkoVars.bootstrap.fileTransferRetries}"
        export KIKKO_DEFAULT_STALLED_TIMEOUT="${toString kikkoVars.bootstrap.stalledDownloadTimeout}"
        export KIKKO_DEFAULT_CONNECT_TIMEOUT="${toString kikkoVars.bootstrap.connectTimeout}"
        export KIKKO_DEFAULT_FLAKY_NET="${if kikkoVars.bootstrap.flakyNet then "1" else "0"}"
        export KIKKO_DEFAULT_DISABLE_WIFI_POWERSAVE="${if kikkoVars.bootstrap.disableWifiPowerSave then "1" else "0"}"
        export KIKKO_DEFAULT_PAUSE_ON_EXHAUSTION="${if kikkoVars.bootstrap.pauseOnExhaustion then "1" else "0"}"
        export KIKKO_DEFAULT_EXTRA_CACHES=${lib.escapeShellArg (lib.concatStringsSep " " (kikkoVars.bootstrap.extraSubstituters or []))}
        export KIKKO_DEFAULT_EXTRA_TRUSTED_KEYS=${lib.escapeShellArg (lib.concatStringsSep " " (kikkoVars.bootstrap.extraTrustedPublicKeys or []))}
        export KIKKO_DEFAULT_IGNORE_UPSTREAM_CACHES="${if (kikkoVars.bootstrap.ignoreUpstreamSubstituters or false) then "1" else "0"}"
        export KIKKO_DEFAULT_ALLOW_UNSIGNED_CACHE="${if (kikkoVars.bootstrap.allowUnsignedSubstituters or false) then "1" else "0"}"
        export KIKKO_DEFAULT_AUGMENT="${if (kikkoVars.bootstrap.augment or false) then "1" else "0"}"
        export KIKKO_DEFAULT_BOOTSTRAP_MODE=${lib.escapeShellArg (kikkoVars.bootstrap.mode or "two-phase")}
        exec ${pkgs.bash}/bin/bash ${./resources/bin/kikko-install.sh} "$@"
      '';

      checkGrubHash =
        if (kikkoVars.grubPasswordHash or "") != "" then kikkoVars.grubPasswordHash
        else "grub.pbkdf2.sha512.10000.00.00";

      checkWorkstation = mkWorkstation {
        grubPasswordHash = checkGrubHash;
      };

      checkPhase1Workstation = mkPhase1Workstation {
        grubPasswordHash = checkGrubHash;
      };

      mkInstallIso = { bakeMode ? "none", bakeWorkstationStore ? false }:
        let
          resolvedBakeMode =
            if bakeMode != "none" then bakeMode
            else if bakeWorkstationStore then "full"
            else "none";
        in
        (nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = {
            inherit kikkoVars;
            kikkoIsoArgs = {
              repoSrc = self;
              inherit diskoPkg kikkoInstaller;
              flakeInputStorePaths =
                if resolvedBakeMode == "full" then flakeInputStorePaths
                else phase1FlakeInputStorePaths;
              bakeMode             = resolvedBakeMode;
              bakeWorkstationStore = resolvedBakeMode == "full";
              kikkoKernelPkg       = kikkoKernelPkgX86;
              kikkoSyncBundlePkg   = kikkoSyncBundlePkgX86;
              kikkoHydratePkg      = kikkoHydratePkgX86;
              workstationSystem    = checkWorkstation;
              phase1System         = checkPhase1Workstation;
            };
          };
          modules = [
            { nixpkgs.overlays = [ kikkoPackagesOverlay ]; }
            ./modules/iso
          ];
        }).config.system.build.isoImage;

      nvimConfigCheck =
        let
          kikkoGuest   = checkWorkstation.config.kikko.guest;
          sandboxSpecs = vmLib.normalizeFleet { vmsInput = { sandbox = guests.sandbox; }; };
          omniSpecs    = vmLib.normalizeFleet { vmsInput = { omni = guests.omni; }; };
          altLspSpecs  = vmLib.normalizeFleet {
            vmsInput = {
              alt = guests.omni {
                lsp.providers = {
                  c          = "ccls";
                  cpp        = "ccls";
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
            };
          };
          sandboxNvim  = kikkoGuest.mkCompiledNvimConfigForVm (builtins.head sandboxSpecs);
          omniNvim     = kikkoGuest.mkCompiledNvimConfigForVm (builtins.head omniSpecs);
          altLspNvim   = kikkoGuest.mkCompiledNvimConfigForVm (builtins.head altLspSpecs);
        in
        pkgs.runCommand "kikko-nvim-config-check" {
          nativeBuildInputs = [ pkgs.neovim-unwrapped ];
        } ''
          export HOME="$TMPDIR/home"
          export XDG_CONFIG_HOME="$TMPDIR/config"
          export XDG_DATA_HOME="$TMPDIR/data"
          export XDG_STATE_HOME="$TMPDIR/state"
          export XDG_CACHE_HOME="$TMPDIR/cache"

          for profile_pair in "sandbox:${sandboxNvim}" "omni:${omniNvim}" "alt-lsp:${altLspNvim}"; do
            profile_name="''${profile_pair%%:*}"
            profile_dir="''${profile_pair#*:}"
            rm -rf "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
            mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
            ln -s "$profile_dir" "$XDG_CONFIG_HOME/nvim"

            NVIM_LOG_FILE=/dev/null nvim --headless --listen "" -i NONE \
              -c 'lua local ok, err = xpcall(function() assert(vim.v.errmsg == "", "errmsg: " .. tostring(vim.v.errmsg)); assert(vim.g.colors_name == "preto", "expected preto colorscheme, got " .. tostring(vim.g.colors_name)); assert(package.loaded["lazy"] ~= nil, "expected lazy.nvim loaded"); assert(type(vim.lsp.config) == "table" or type(vim.lsp.enable) == "function", "expected native vim.lsp API") end, debug.traceback); if ok then vim.cmd("qall!") else io.stderr:write(tostring(err) .. "\n"); vim.cmd("cquit 1") end'
            echo "[PASS] Headless Neovim startup & vim-preto verification succeeded for profile: $profile_name"
          done

          touch "$out"
        '';

      helixConfigCheck =
        let
          kikkoGuest   = checkWorkstation.config.kikko.guest;
          sandboxSpecs = vmLib.normalizeFleet { vmsInput = { sandbox = guests.sandbox; }; };
          omniSpecs    = vmLib.normalizeFleet { vmsInput = { omni = guests.omni; }; };
          lispSpecs    = vmLib.normalizeFleet { vmsInput = { lisp = guests.lisp [ vmLib.mixins.helixVimMode vmLib.mixins.clojureLsp ]; }; };
          sandboxHx    = kikkoGuest.mkRenderedHelixConfigForVm (builtins.head sandboxSpecs);
          omniHx       = kikkoGuest.mkRenderedHelixConfigForVm (builtins.head omniSpecs);
          lispHx       = kikkoGuest.mkRenderedHelixConfigForVm (builtins.head lispSpecs);
        in
        pkgs.runCommand "kikko-helix-config-check" {
          nativeBuildInputs = [ pkgs.python3 ];
        } ''
          for profile_pair in "sandbox:${sandboxHx}" "omni:${omniHx}" "lisp:${lispHx}"; do
            profile_name="''${profile_pair%%:*}"
            profile_dir="''${profile_pair#*:}"
            python3 - "$profile_name" "$profile_dir" <<'PYEOF'
          import pathlib, sys, tomllib

          name, root = sys.argv[1], pathlib.Path(sys.argv[2])
          for rel in ("config.toml", "languages.toml", "themes/preto.toml"):
              p = root / rel
              assert p.is_file() and p.stat().st_size > 0, f"{name}: missing {rel}"
              data = tomllib.loads(p.read_text())
              assert isinstance(data, dict), f"{name}: invalid TOML root in {rel}"
          for rel in ("helix.scm", "init.scm"):
              p = root / rel
              assert p.is_file() and p.stat().st_size > 0, f"{name}: missing {rel}"
          PYEOF
            echo "[PASS] Rendered Helix TOML & Steel Scheme verification succeeded for profile: $profile_name"
          done
          touch "$out"
        '';

      # Multi-architecture local development, verification & `x86_64` VM bootstrap
      # testing toolchains (`devShells` for ephemeral `nix develop`, plus `dev-tools`
      # and `verify-tools` `buildEnv` packages for persistent `nix profile add`).
      devSystems = [ "x86_64-linux" "aarch64-linux" ];

      # Use Secure Boot + TPM 2.0 `OVMFFull.fd` on `x86_64-linux`, and native
      # `devPkgs.OVMF.fd` on `aarch64-linux` (never cross-importing `x86_64` OVMF into ARM64 closures).
      ovmfFullX86Fd = nixpkgs.legacyPackages.x86_64-linux.OVMFFull.fd;

      mkDevTooling = devSystem:
        let
          devPkgs = nixpkgs.legacyPackages.${devSystem};
          ovmfFd  = if devSystem == "x86_64-linux" then ovmfFullX86Fd else devPkgs.OVMF.fd;
          kikkoKernelPkg     = mkKikkoKernelPkg devPkgs;
          kikkoSyncBundlePkg = mkKikkoSyncBundlePkg devPkgs;
          kikkoHydratePkg    = mkKikkoHydratePkg devPkgs;

          # Core static/eval/C-IPC verification tools safe to install into
          # `~/.nix-profile` (avoids shadowing host desktop `bash`, `coreutils`,
          # `git`, or `nvim` binaries on non-NixOS workstations).
          verifyProfilePackages = [
            devPkgs.janet      # 5-stage verifier, Antigravity hooks & standalone Janet CLIs
            devPkgs.gomplate   # Upstream Go template renderer (`modules/host/gomplate.nix` & `scripts/check-gomplate.janet`)
            devPkgs.gcc        # Native C linker for host `cargo test` / `rustc` compilation
            devPkgs.pkgsStatic.buildPackages.rustc.out # Static-PIE musl Rust compiler (all 9 `rust/` binaries)
            devPkgs.pkgsStatic.buildPackages.cargo.out # Offline `--locked` Cargo test & build runner for `rust/`
            devPkgs.shellcheck # Static error linting (`-S error`) on `.sh` installer/bootstrap scripts
            devPkgs.lua5_5     # Hyprland 0.55 mock compositor harness (`scripts/check-hypr.janet`)
            devPkgs.just       # `Justfile` targets (`just verify`, `just check-docs`, `just install-git-hook`)
            devPkgs.jq         # JSON inspection (`tests/eval.nix`, `tests/flake-matrix.nix`, manifests)
            kikkoKernelPkg     # Custom kernel advisor, Kconfig differ & binary-cache matrix publisher
            kikkoSyncBundlePkg # Air-gapped sneakernet USB update bundle CLI
            kikkoHydratePkg    # Phase-2 post-install NVMe hydration & decoupled VM materializer CLI
          ];

          # Local `x86_64` VM bootstrap & storage/UEFI/TPM2 testing stack
          # (native KVM on `x86_64-linux`; multi-threaded TCG on `aarch64-linux`).
          vmTestProfilePackages = [
            devPkgs.qemu       # Full multi-target QEMU (`qemu-system-x86_64`, `qemu-img`, `--enable-tpm`)
            devPkgs.swtpm      # Virtual TPM 2.0 daemon for `systemd-cryptenroll` (`tpm2` / `tpm2+pin`)
            devPkgs.expect     # PTY/serial prompt automation for CLI/TUI/GRUB/LUKS tests
            devPkgs.socat      # QMP / `virtio-console` / serial UNIX socket scripting
            devPkgs.xorriso    # Custom ISO / seed-media assembly for unattended bootstrap tests
            devPkgs.mtools     # Rootless FAT32 ESP / seed-disk image manipulation
            ovmfFd             # Native UEFI firmware (`OVMFFull.fd` on x86_64, `OVMF.fd` on aarch64)
          ];

          # Extra hermetic utilities scoped strictly to `nix develop` devShells so
          # human reviewers on any bare Linux host have a self-contained test shell.
          shellOnlyPackages = [
            devPkgs.neovim-unwrapped # Headless Neovim smoke check (`scripts/check-nvim.janet`)
            devPkgs.bashInteractive  # `bash -n` syntax checks & `Justfile` recipes
            devPkgs.coreutils        # `id`, `sha256sum`, etc. (`scripts/lib/common.janet`)
            devPkgs.git              # Worktree SHA-256 digest & `just install-git-hook`
            devPkgs.openssh          # `ssh-keygen -Y sign/verify` detached provenance signatures
            devPkgs.gnugrep
            devPkgs.gnused
            devPkgs.gawk
            devPkgs.findutils
          ];

          verifyToolsPkg = devPkgs.buildEnv {
            name = "kikko-verify-tools";
            paths = verifyProfilePackages;
            pathsToLink = [ "/bin" "/share/man" "/share/bash-completion" "/share/fish" "/share/zsh" ];
            extraOutputsToInstall = [ "man" ];
          };

          devToolsPkg = devPkgs.buildEnv {
            name = "kikko-dev-tools";
            paths = verifyProfilePackages ++ vmTestProfilePackages;
            pathsToLink = [ "/bin" "/FV" "/share/man" "/share/bash-completion" "/share/fish" "/share/zsh" ];
            extraOutputsToInstall = [ "man" ];
          };

          kikkoCargoVendor = (if devSystem == "x86_64-linux" then pkgs else ipcPkgsAarch64).kikko-cargo-vendor;

          verifyShell = devPkgs.mkShell {
            name = "kikko-verify-shell";
            packages = verifyProfilePackages ++ shellOnlyPackages;
            KIKKO_CARGO_VENDOR_DIR = "${kikkoCargoVendor}";
          };

          devShell = devPkgs.mkShell ({
            name = "kikko-dev-shell";
            packages = verifyProfilePackages ++ vmTestProfilePackages ++ shellOnlyPackages;
            KIKKO_CARGO_VENDOR_DIR = "${kikkoCargoVendor}";
            KIKKO_OVMF_DIR = "${ovmfFd}/FV";
          } // (if devSystem == "x86_64-linux" then {
            KIKKO_OVMF_CODE    = "${ovmfFd}/FV/OVMF_CODE.fd";
            KIKKO_OVMF_VARS    = "${ovmfFd}/FV/OVMF_VARS.fd";
            KIKKO_OVMF_CODE_MS = "${ovmfFd}/FV/OVMF_CODE.ms.fd";
            KIKKO_OVMF_VARS_MS = "${ovmfFd}/FV/OVMF_VARS.ms.fd";
          } else {
            KIKKO_OVMF_CODE    = "${ovmfFd}/FV/QEMU_EFI.fd";
          }));
        in
        {
          inherit verifyToolsPkg devToolsPkg verifyShell devShell kikkoKernelPkg kikkoSyncBundlePkg kikkoHydratePkg;
        };

      devToolingBySystem = lib.genAttrs devSystems mkDevTooling;

      ipcPkgsAarch64 = import nixpkgs {
        system   = "aarch64-linux";
        overlays = [ (import ./pkgs/ipc-helpers.nix { repoRoot = ./.; }) ];
      };
      standaloneRustBinNames = [
        "kikko-fido2-broker"
        "kikko-fido2-guest"
        "kikko-wayland-relay"
        "kikko-vsock-gate"
        "kikko-guest-ipc"
        "kikko-serial-hub"
        "kikko-mcast-join"
      ];
      standaloneRustPkgsX86     = lib.genAttrs standaloneRustBinNames (n: pkgs.${n});
      standaloneRustPkgsAarch64 = lib.genAttrs standaloneRustBinNames (n: ipcPkgsAarch64.${n});
      brickCatalogVal           = import ./bricks/appliances.nix;
    in
    {
      /**
        Exported Kikko Guest VM combinator library, mixins, templates, `./guests` catalog (`import ./lib`), and workstation NixOS builder.
      */
      lib.vms                   = vmLib;
      lib.storage               = vmLib.storage;
      lib.diskoBuilder          = vmLib.diskoBuilder;
      lib.mkDiskoLayout         = vmLib.mkDiskoLayout;
      lib.kernels               = vmLib.kernels;
      lib.tuiContract           = vmLib.tuiContract;
      lib.brickCatalog          = brickCatalogVal;
      lib.planContract          = {
        schemaVersion        = 1;
        architecture         = "option-b-plan-inspect-execute";
        bootstrapStages      = [ "plan" "inspect" "execute" ];
        storage              = vmLib.storage.tuiSchema;
        goldenHostTopologies = vmLib.tuiContract.goldenHostTopologies;
        brickCatalog         = brickCatalogVal;
        host                 = vmLib.tuiContract.host;
        system               = vmLib.tuiContract.system;
      };
      lib.hostPresets           = vmLib.hostPresets;
      lib.goldenHostTopologies  = vmLib.goldenHostTopologies;
      lib.kernelRecommendation  = vmLib.kernels.recommendForConfig kikkoVars;
      lib.mkWorkstation         = mkWorkstation;
      lib.mkPhase1Workstation   = mkPhase1Workstation;
      lib.mkHostWorkstation     = mkHostWorkstation;
      lib.mkHostFullWorkstation = mkHostFullWorkstation;

      overlays = {
        default    = kikkoPackagesOverlay;
        sourceOnly = kikkoSourceOnlyOverlay;
        prebuilt   = kikkoPrebuiltOverlay;
      };

      packages = {
        x86_64-linux =
          {
            install             = kikkoInstaller;
            default             = kikkoInstaller;
            disko               = diskoPkg;
            kikko-kernel        = kikkoKernelPkgX86;
            kikko-sync-bundle   = kikkoSyncBundlePkgX86;
            kikko-hydrate       = kikkoHydratePkgX86;
            kikko-cargo-vendor  = pkgs.kikko-cargo-vendor;
            kikko-ipc-helpers   = pkgs.kikko-ipc-helpers;
            kikko-waypipe-guest = import ./pkgs/waypipe-local-clip.nix { pkgs = nixpkgs.legacyPackages.x86_64-linux; };
            install-iso         = mkInstallIso {
              bakeMode =
                if (kikkoVars.bootstrap.bakeIsoWorkstationStore or false) then "full"
                else if (kikkoVars.bootstrap.bakeIsoPhase1Store or false) then "phase1"
                else "none";
            };
            install-iso-phase1  = mkInstallIso { bakeMode = "phase1"; };
            install-iso-offline = mkInstallIso { bakeMode = "full"; };
            dev-tools           = devToolingBySystem.x86_64-linux.devToolsPkg;
            verify-tools        = devToolingBySystem.x86_64-linux.verifyToolsPkg;
          }
          // standaloneRustPkgsX86
          // sourceOverlayPackages
          // kernelMatrixPackages
          // kernelMatrixBundles;
        aarch64-linux = {
          default             = devToolingBySystem.aarch64-linux.devToolsPkg;
          disko               = diskoPkgAarch64;
          dev-tools           = devToolingBySystem.aarch64-linux.devToolsPkg;
          verify-tools        = devToolingBySystem.aarch64-linux.verifyToolsPkg;
          kikko-kernel        = devToolingBySystem.aarch64-linux.kikkoKernelPkg;
          kikko-sync-bundle   = devToolingBySystem.aarch64-linux.kikkoSyncBundlePkg;
          kikko-hydrate       = devToolingBySystem.aarch64-linux.kikkoHydratePkg;
          kikko-cargo-vendor  = ipcPkgsAarch64.kikko-cargo-vendor;
          kikko-ipc-helpers   = ipcPkgsAarch64.kikko-ipc-helpers;
          kikko-waypipe-guest = import ./pkgs/waypipe-local-clip.nix { pkgs = nixpkgs.legacyPackages.aarch64-linux; };
        } // standaloneRustPkgsAarch64;
      };

      devShells = lib.genAttrs devSystems (sys: {
        default = devToolingBySystem.${sys}.devShell;
        verify  = devToolingBySystem.${sys}.verifyShell;
      });

      checks = {
        x86_64-linux = {
          nvim-config  = nvimConfigCheck;
          helix-config = helixConfigCheck;
          vm-runtime   = import ./tests/vm-runtime.nix {
            pkgs              = nixpkgs.legacyPackages.x86_64-linux;
            kikkoIpcHelpers   = pkgs.kikko-ipc-helpers;
            kikkoWaypipeGuest = import ./pkgs/waypipe-local-clip.nix { pkgs = nixpkgs.legacyPackages.x86_64-linux; };
            bricks            = import ./bricks;
          };
        };
        aarch64-linux = {
          vm-runtime = import ./tests/vm-runtime.nix {
            pkgs              = nixpkgs.legacyPackages.aarch64-linux;
            kikkoIpcHelpers   = ipcPkgsAarch64.kikko-ipc-helpers;
            kikkoWaypipeGuest = import ./pkgs/waypipe-local-clip.nix { pkgs = nixpkgs.legacyPackages.aarch64-linux; };
            bricks            = import ./bricks;
          };
        };
      };

      apps = {
        x86_64-linux = {
          install = {
            type = "app";
            program = "${kikkoInstaller}/bin/kikko-install";
          };
          default = {
            type = "app";
            program = "${kikkoInstaller}/bin/kikko-install";
          };
          disko = {
            type = "app";
            program = "${diskoPkg}/bin/disko";
          };
          kikko-kernel = {
            type = "app";
            program = "${kikkoKernelPkgX86}/bin/kikko-kernel";
          };
          kikko-sync-bundle = {
            type = "app";
            program = "${kikkoSyncBundlePkgX86}/bin/kikko-sync-bundle";
          };
          kikko-hydrate = {
            type = "app";
            program = "${kikkoHydratePkgX86}/bin/kikko-hydrate";
          };
        };
        aarch64-linux = {
          disko = {
            type = "app";
            program = "${diskoPkgAarch64}/bin/disko";
          };
          kikko-kernel = {
            type = "app";
            program = "${devToolingBySystem.aarch64-linux.kikkoKernelPkg}/bin/kikko-kernel";
          };
          kikko-sync-bundle = {
            type = "app";
            program = "${devToolingBySystem.aarch64-linux.kikkoSyncBundlePkg}/bin/kikko-sync-bundle";
          };
          kikko-hydrate = {
            type = "app";
            program = "${devToolingBySystem.aarch64-linux.kikkoHydratePkg}/bin/kikko-hydrate";
          };
        };
      };

      nixosModules = import ./bricks;
      diskoModules = import ./bricks/disko;

      templates = {
        bare = {
          path        = ./templates/bare;
          description = "Radically simple, clunky, human-auditable encrypted NixOS starter (zero kikkoVars; manual 3-step Disko + nixos-install)";
        };
        default = {
          path        = ./templates/bare;
          description = "Radically simple, clunky, human-auditable encrypted NixOS starter (alias for templates.bare)";
        };
      };

      nixosConfigurations = {
        workstation           = mkWorkstationForPhase "full" {};
        workstation-phase1    = mkPhase1Workstation {};
        workstation-host      = mkHostWorkstation {};
        workstation-host-full = mkHostFullWorkstation {};
      };
    };
}
