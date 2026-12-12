# lib/default.nix
# =============================================================================
# Kikko Pure-Nix VM Library Entrypoint (`./lib`)
# =============================================================================
# Corollary to Void Linux's `common/` directory:
#   - `./lib/engine.nix`:    Core VM definition, group, merge, `install*` & fleet normalization engine
#   - `./lib/mixins.nix`:    Additive capability mixins (`vmLib.mixins.*`)
#   - `./lib/templates.nix`: Reusable `vmTemplate` building blocks (`vmLib.templates.*`)
#   - `../guests/`:          Self-contained Guest VM definitions (`guests.<name>/{default.nix,files,patches}`)
# =============================================================================

/**
  Public `vmLib` entrypoint assembling Kikko's VM evaluation engine (`./engine.nix`), additive capability mixins (`./mixins.nix`), reusable templates (`./templates.nix`), and discovered Guest VM definitions (`../guests`).

  # Type

  ```nix
  vmLibModule :: { lib :: AttrSet, pkgs ? AttrSet | null } -> AttrSet
  ```

  # Inputs

  `lib`
  : The `nixpkgs.lib` standard library attribute set.

  `pkgs`
  : Optional Nixpkgs package set (used by `normalizeFleet` to evaluate `pkgs: ...` lambdas in `extraPackages` when computing `profileKey`).

  # Examples

  ```nix
  vmLib = import ./lib { inherit lib pkgs; };
  ```
*/
{ lib
, pkgs ? null
}:

let
  /**
    Core Guest VM evaluation, `install*` directive, merge, group, and fleet normalization engine (`./engine.nix`).

    # Type

    ```nix
    engine :: AttrSet
    ```
  */
  engine       = import ./engine.nix { inherit lib pkgs; };
  schema       = import ./schema.nix { inherit lib; };
  storage      = engine.storageLib;
  diskoBuilder = import ./disko-builder.nix { inherit lib; };
  kernels      = import ./kernels.nix { inherit lib; };
  mixins       = import ./mixins.nix { inherit lib engine; };
  templates    = import ./templates.nix { inherit engine; };

  /**
    Core `vmLib` subset passed into `../guests` prior to guest catalog discovery to prevent module import cycles.

    # Type

    ```nix
    baseVmLib :: AttrSet
    ```
  */
  baseVmLib = engine // {
    /**
      Additive capability mixin attribute set (`./mixins.nix`).

      # Type

      ```nix
      mixins :: AttrSet
      ```
    */
    mixins = mixins;

    /**
      Reusable `vmTemplate` overlays (`./templates.nix`).

      # Type

      ```nix
      templates :: AttrSet
      ```
    */
    templates = templates;

    /**
      Ergonomic alias for `vmLib.mixins`.

      # Type

      ```nix
      bundles :: AttrSet
      ```
    */
    bundles = mixins;

    /**
      Pure-Nix storage topology planner, Softpanorama mount-policy compiler, LVM
      volume calculator, and TUI schema generator (`./storage.nix`).

      # Type

      ```nix
      storage :: AttrSet
      ```
    */
    storage = storage;

    /**
      Zero-`kikkoVars` bespoke Disko layout and LiveUSB recovery compiler (`./disko-builder.nix`).

      # Type

      ```nix
      diskoBuilder :: AttrSet
      ```
    */
    diskoBuilder = diskoBuilder;

    /**
      One-call bespoke Disko device-tree, standalone `./disko.nix`, and recovery-spec compiler.

      # Type

      ```nix
      mkDiskoLayout :: AttrSet -> AttrSet
      ```
    */
    mkDiskoLayout = diskoBuilder.mkDiskoLayout;

    /**
      Pure-Nix kernel hardening tier catalog, Kconfig option pitch registry,
      algorithmic Kconfig diff engine, and `packages.x86_64-linux.kernel-*`
      binary-cache matrix builder (`./kernels.nix`).

      # Type

      ```nix
      kernels :: AttrSet
      ```
    */
    kernels = kernels;
  };

  /**
    Full Guest VM catalog and `presets` discovered from `../guests/default.nix`.

    # Type

    ```nix
    guestsCatalog :: AttrSet
    ```
  */
  guestsCatalog = import ../guests {
    inherit lib pkgs;
    vmLib = baseVmLib;
  };

  /**
    Attribute set of standalone Guest VM role definitions excluding `presets` and `discoveredGuests`.

    # Type

    ```nix
    roleSet :: AttrSet
    ```
  */
  roleSet   = removeAttrs guestsCatalog [ "presets" "discoveredGuests" ];

  /**
    Attribute set of ready-made fleet presets (`solo`, `lazy`, `classic`, `guiWorkstation`, `specialist`, `omni`, and aliases).

    # Type

    ```nix
    presetSet :: AttrSet
    ```
  */
  presetSet = guestsCatalog.presets;

  /**
    Auto-discovered sorted list of built-in desktop color theme slugs from `../resources/themes`.

    # Type

    ```nix
    availableThemes :: [String]
    ```
  */
  availableThemes =
    let
      entries = builtins.readDir ../resources/themes;
    in
    builtins.sort (a: b: a < b) (
      builtins.filter (k: entries.${k} == "directory") (builtins.attrNames entries)
    );

  /**
    Pure-JSON bootstrap & configuration contract (`flake.lib.tuiContract`) consumed by
    future external CLI/TUI installers (e.g., KikkoScript `kk`) via `nix eval --json .#lib.tuiContract`
    so interactive wizards never scrape `.nix` files with regexes and write strictly `./kikko-bootstrap.json`.

    # Type

    ```nix
    tuiContract :: AttrSet
    ```
  */
  tuiContract =
    let
      discoveredNames = builtins.sort (a: b: a < b) (builtins.attrNames guestsCatalog.discoveredGuests);
      isAppSpec = spec: (spec.isAppVm or false) || ((spec.appCommand or "") != "");
      hasUnfreePkg = spec:
        let ep = spec.extraPackages or []; in
        builtins.isList ep && builtins.any (p: builtins.isString p && builtins.elem p [ "antigravity" "obsidian" "burpsuite" "caido-desktop" ]) ep;
      enabledKeys = attrSet:
        builtins.sort (a: b: a < b) (
          builtins.filter (k: (attrSet.${k} or false) == true) (builtins.attrNames attrSet)
        );
      summarizeSandbox = key:
        let
          spec    = guestsCatalog.discoveredGuests.${key};
          domains = spec.domains or {};
          flatDom = removeAttrs domains [ "remote" ];
          remDom  = domains.remote or {};
        in
        {
          inherit key;
          name              = spec.name or key;
          description       = spec.description or "";
          kernel            = if builtins.isString (spec.kernel or null) then spec.kernel else "custom";
          strictGuestKernel = spec.strictGuestKernel or false;
          hypervisor        = spec.hypervisor or "qemu-kvm";
          storeBackend      = spec.storeBackend or "squashfs";
          workspaceBackend  = spec.workspaceBackend or "virtiofs";
          networkMode       = (spec.network or {}).mode or "passt";
          ephemeral         = spec.ephemeral or false;
          guiEnable         = (spec.gui or {}).enable or true;
          requiresUnfree    = hasUnfreePkg spec;
          enabledLanguages  = enabledKeys (spec.languages or {});
          enabledDomains    =
            (enabledKeys flatDom)
            ++ map (r: "remote.${r}") (enabledKeys remDom);
        };
      summarizeAppVm = key:
        let
          spec = guestsCatalog.discoveredGuests.${key};
        in
        {
          inherit key;
          name           = spec.name or key;
          shortAlias     = lib.removePrefix "app-" (spec.name or key);
          desktopName    = spec.desktopName or (spec.name or key);
          description    = spec.description or "";
          hypervisor     = spec.hypervisor or "qemu-kvm";
          guiAccel       = (spec.gui or {}).accel or "waypipe";
          clipboardMode  = (spec.gui or {}).clipboard or "shared";
          networkMode    = (spec.network or {}).mode or "passt";
          audioEnable    = (spec.audio or {}).enable or false;
          audioMic       = (spec.audio or {}).mic or false;
          fido2Enable    = (spec.fido2 or {}).enable or false;
          requiresUnfree = hasUnfreePkg spec;
        };
      sandboxNames = builtins.filter (k: !(isAppSpec guestsCatalog.discoveredGuests.${k})) discoveredNames;
      appVmNames   = builtins.filter (k: isAppSpec guestsCatalog.discoveredGuests.${k}) discoveredNames;
      canonicalPresetNames = builtins.sort (a: b: a < b) (builtins.attrNames presetSet);
      kernelTiers = map (tierKey:
        let t = kernels.hostTierCatalog.${tierKey}; in
        {
          inherit (t) id hostKernelValue title summary cacheNote;
        }
      ) [ "strict-hardened" "balanced" "stock-6-18" ];
      goldenTopos = map (k:
        let g = engine.goldenHostTopologies.${k}; in
        {
          id          = k;
          description = g.description or k;
          storage     = g.storage or {};
        }
      ) (builtins.sort (a: b: a < b) (builtins.attrNames engine.goldenHostTopologies));
    in
    {
      schemaVersion        = 1;
      bootstrapOverrideRel = storage.tuiSchema.bootstrapOverrideRel;
      storage              = storage.tuiSchema;
      goldenHostTopologies = goldenTopos;
      host = {
        inherit kernelTiers;
        kernelToolchains = [ "gcc" "clang-cfi" ];
        memoryAllocators = [ "graphene-hardened-light" "graphene-hardened" "scudo" "libc" ];
        networkBackends  = [ "wpa_supplicant" "iwd" "networkmanager" ];
        gpuDrivers       = [ "auto" "modesetting" "intel" "amd" "nvidia" "nvidia-open" "none" ];
        gpuPrimeModes    = [ "offload" "sync" "reverse-sync" ];
        themes           = availableThemes;
        extraShells      = [ "nushell" "elvish" ];
        presets          = [ "minimal" "hypervisor" "omarchyWifi" "desktopConvenience" ];
        defaults = {
          inherit (engine.defaultHostDict)
            kernel
            kernelToolchain
            enableHardenedPatchset
            memoryAllocator
            theme
            minimal
            enablePolkit
            networkBackend
            rtkit
            udisks2
            enableXwayland
            windowsKvm
            disableSmt
            enableWebcam
            enableIntelMei
            enableKernelRust
            usbGuard
            dnscryptCache
            dnscryptForceTcp
            gpu;
        };
      };
      system = {
        cpuVendors     = [ "intel" "amd" "auto" ];
        gitPagers      = [ "delta" "comview" "difftastic" "diffr" "diff-so-fancy" "less" ];
        i18nPacks      = [ "cjk" "southeastAsian" "tibetan" "southAsian" "hebrew" "arabic" "russian" ];
        bootstrapModes = [ "two-phase" "single-phase" ];
        defaults = {
          hostName              = "kikko";
          cpuVendor             = "intel";
          adminUser             = "admin";
          devUser               = "dev";
          sftpUser              = "sftp";
          grubUser              = "grub";
          timeZone              = "America/New_York";
          locale                = "en_US.UTF-8";
          gitPager              = "delta";
          xkbLayout             = "us";
          xkbOptions            = "caps:backspace";
          inetInterface         = "wlan0";
          enableWifi            = true;
          airgap                = false;
          allowPrebuiltBinaries = false;
          allowUnfree           = false;
          useDoas               = false;
          disableIpv6           = true;
          disableThunderbolt    = false;
          disableBluetooth      = true;
          randomizeMac          = true;
          blockVmLanEgress      = true;
          isolateVmUids         = true;
        };
      };
      guests = {
        sandboxes       = map summarizeSandbox sandboxNames;
        appVms          = map summarizeAppVm appVmNames;
        presets         = canonicalPresetNames;
        languages       = engine.allLanguageKeys;
        defaultLangs    = enabledKeys engine.defaultVmDict.languages;
        domains         = engine.allFlatDomainKeys;
        remoteDomains   = [ "filen" "localsend" "syncthing" "tailscale" ];
      };
    };

  /**
    Normalizes a user-declared `vms` fleet (`{ <name> = <spec>; }`, preset name, or list) with `presets` and `roles` pre-bound from `../guests`.

    # Type

    ```nix
    normalizeFleet :: { vmsInput :: AttrSet | String | [AttrSet], baseVmDict ? AttrSet, rootfs ? AttrSet | null } -> [AttrSet]
    ```

    # Inputs

    `vmsInput`
    : Fleet attribute set (`{ sandbox = guests.sandbox [ "alpha" "bravo" ]; }`), preset name string, or list of VM specs.

    `baseVmDict`
    : Baseline VM specification merged underneath every entry (defaults to `engine.defaultVmDict`).

    `rootfs`
    : Optional `kikkoVars.rootfs` routing configuration used when computing `profileKey`.

    `vmUserPrefix`
    : POSIX username prefix for isolated per-VM hypervisor accounts (`<vmUserPrefix><vmUid>`, default `"kikko-vm-"`).

    # Examples

    ```nix
    vmLib.normalizeFleet { vmsInput = { main = vmLib.guests.sandbox; }; }
    ```
  */
  normalizeFleet =
    { vmsInput
    , baseVmDict ? engine.defaultVmDict
    , rootfs ? null
    , allowEmpty ? false
    , defaultSerialConsole ? true
    , defaultGitPager ? "delta"
    , fallbackStockKernels ? false
    , fallbackBinaryFriendly ? false
    , vmUserPrefix ? "kikko-vm-"
    }:
    engine.normalizeFleet {
      inherit vmsInput baseVmDict rootfs allowEmpty defaultSerialConsole defaultGitPager fallbackStockKernels fallbackBinaryFriendly vmUserPrefix;
      presets = presetSet;
      roles   = roleSet;
    };

  /**
    Normalizes compartmentalized GUI `appVms` (`{ firefox = guests.app-firefox; }` or list) into `app-<alias>` records enriched with deterministic `appCid` (`200..899`), `appVsockPort` (`5200..5899`), and `appProjId` (`60000..60699`).

    # Type

    ```nix
    normalizeAppVms :: { appVmsInput :: AttrSet | [AttrSet], baseVmDict ? AttrSet, rootfs ? AttrSet | null } -> [AttrSet]
    ```

    # Inputs

    `appVmsInput`
    : User `appVms` attribute set or list of App VM blueprints (empty `{}` or `[]` returns `[]`).

    `baseVmDict`
    : Baseline VM specification merged beneath every App VM (defaults to `engine.defaultVmDict`).

    `rootfs`
    : Optional `kikkoVars.rootfs` routing configuration used when computing `profileKey`.

    `vmUserPrefix`
    : POSIX username prefix for isolated per-VM hypervisor accounts (`<vmUserPrefix><vmUid>`, default `"kikko-vm-"`).
  */
  normalizeAppVms =
    { appVmsInput
    , baseVmDict ? engine.defaultVmDict
    , rootfs ? null
    , defaultSerialConsole ? true
    , defaultGitPager ? "delta"
    , fallbackStockKernels ? false
    , fallbackBinaryFriendly ? false
    , vmUserPrefix ? "kikko-vm-"
    }:
    engine.normalizeAppVms {
      inherit appVmsInput baseVmDict rootfs defaultSerialConsole defaultGitPager fallbackStockKernels fallbackBinaryFriendly vmUserPrefix;
      presets = presetSet;
      roles   = roleSet;
    };
in
baseVmLib // {
  inherit normalizeFleet normalizeAppVms;

  /**
    Self-contained Guest VM blueprint catalog discovered from `../guests/` (`guests.<name>` and `guests.presets.<name>`).

    # Type

    ```nix
    guests :: AttrSet
    ```
  */
  guests  = guestsCatalog;

  /**
    Map of Guest VM role definitions (`guests` without `presets`).

    # Type

    ```nix
    role :: AttrSet
    ```
  */
  role    = roleSet;

  /**
    Ready-made attribute-set fleet presets (`solo`, `lazy`, `classic`, `guiWorkstation`, `specialist`, `omni`).

    # Type

    ```nix
    presets :: AttrSet
    ```
  */
  presets = presetSet;

  /**
    Strict pure-Nix configuration schema validator module (`./schema.nix`).

    # Type

    ```nix
    schema :: AttrSet
    ```
  */
  inherit schema;

  /**
    Strictly validate a raw workstation configuration attribute set (`kikko.nix` or `mkWorkstation`).

    # Type

    ```nix
    validateUserConfig :: AttrSet -> AttrSet
    ```
  */
  inherit (schema) validateUserConfig;

  /**
    Deep-merge a Host + Fleet preset (`vmLib.hostPresets.{minimal,hypervisor}`) onto
    a user `kikko.nix` attribute set without clobbering sibling `host.*` or `i18n.*` keys
    (unlike shallow `//`).

    # Type

    ```nix
    applyHostPreset :: AttrSet -> AttrSet -> AttrSet
    ```

    # Examples

    ```nix
    vmLib.applyHostPreset vmLib.hostPresets.minimal {
      host.kernel = "6.18";
      storage.targetDisk = "/dev/nvme0n1";
    }
    ```
  */
  applyHostPreset = preset: baseCfg:
    lib.recursiveUpdateUntil (
      path: l: r:
        !(builtins.isAttrs l && builtins.isAttrs r)
        || lib.isDerivation l
        || lib.isDerivation r
        || (l ? __functor)
        || (r ? __functor)
        || builtins.elem path [ [ "vms" ] [ "appVms" ] ]
    ) baseCfg preset;

  /**
    Top-level Host + Fleet profile presets composable via `vmLib.applyHostPreset`:
    - `minimal`: pure hardened TTY-only NixOS Host with zero desktop and zero VMs;
    - `hypervisor`: minimal headless hypervisor Host paired with one Sandbox VM;
    - `omarchyWifi`: Polkit-free Omarchy-style Wi-Fi stack (`host.networkBackend = "iwd"` + `impala` TUI + `kikko-wifi` D-Bus group);
    - `desktopConvenience`: opt-in desktop ergonomics enabling `enablePolkit = true`, `networkBackend = "networkmanager"` (`dns = "none"` preserving `dnscrypt-proxy`), `rtkit = true`, and `udisks2 = true`.

    Each preset declares only a minimal `host = { ... }` delta so `applyHostPreset` and
    `mkWorkstation` preserve custom `host.kernel`, `host.gpu`, `host.extraPackages`, and
    unrelated fleet keys.

    # Type

    ```nix
    hostPresets :: { minimal :: AttrSet, hypervisor :: AttrSet, omarchyWifi :: AttrSet, desktopConvenience :: AttrSet }
    ```

    # Examples

    ```nix
    # Inside kikko.nix (deep-merge preserving host.kernel / host.extraPackages):
    vmLib.applyHostPreset vmLib.hostPresets.minimal { ... }
    # Polkit-free Omarchy-style iwd + impala Wi-Fi on full workstation:
    vmLib.applyHostPreset vmLib.hostPresets.omarchyWifi { ... }
    # Opt-in Polkit + NetworkManager + rtkit + udisks2 desktop ergonomics:
    vmLib.applyHostPreset vmLib.hostPresets.desktopConvenience { ... }
    ```
  */
  hostPresets = {
    minimal = {
      host = {
        minimal = true;
      };
      i18n = {
        enable      = false;
        inputMethod = false;
      };
      appVms = {};
      vms    = {};
    };
    hypervisor = {
      host = {
        minimal = true;
      };
      i18n = {
        enable      = false;
        inputMethod = false;
      };
      appVms = {};
      vms = {
        main = roleSet.sandbox;
      };
    };
    omarchyWifi = {
      host = {
        networkBackend = "iwd";
      };
    };
    desktopConvenience = {
      host = {
        enablePolkit   = true;
        networkBackend = "networkmanager";
        rtkit          = true;
        udisks2        = true;
      };
    };
  };

  # Top-level preset & role shortcuts (`vmLib.classic`, `vmLib.lazy`, `vmLib.solo`, etc.)

  /**
    Default baseline Guest VM definition (`guests.sandbox`).

    # Type

    ```nix
    default :: AttrSet
    ```
  */
  default        = roleSet.default;

  /**
    Baseline Kikko Sandbox Guest VM definition (`guests.sandbox`).

    # Type

    ```nix
    sandbox :: AttrSet
    ```
  */
  sandbox        = roleSet.sandbox;

  /**
    Minimal C-only headless Guest VM definition (`guests.minimal`).

    # Type

    ```nix
    minimal :: AttrSet
    ```
  */
  minimal        = roleSet.minimal;

  /**
    Single daily-driver VM preset (`{ main = guests.sandbox; }`).

    # Type

    ```nix
    solo :: AttrSet
    ```
  */
  solo           = presetSet.solo;

  /**
    Alias for `vmLib.presets.solo`.

    # Type

    ```nix
    one :: AttrSet
    ```
  */
  one            = presetSet.one;

  /**
    Three-VM batteries-included Linux + Windows Wine GUI preset (`sandbox.work`, `sandbox.agent`, `sandbox.scratch`).

    # Type

    ```nix
    lazy :: AttrSet
    ```
  */
  lazy           = presetSet.lazy;

  /**
    Classic 10-VM homogeneous sandbox fleet preset (`sandbox.alpha`..`sandbox.juliet`).

    # Type

    ```nix
    classic :: AttrSet
    ```
  */
  classic        = presetSet.classic;

  /**
    Alias for `vmLib.presets.classic`.

    # Type

    ```nix
    ten :: AttrSet
    ```
  */
  ten            = presetSet.ten;

  /**
    Five-VM Linux Wayland/X11 + Windows Wine GUI testing fleet preset (`gui.alpha`..`charlie`, `wine.alpha`..`bravo`).

    # Type

    ```nix
    guiWorkstation :: AttrSet
    ```
  */
  guiWorkstation = presetSet.guiWorkstation;

  /**
    Ten-VM role-specialized polyglot fleet preset (`systems`, `web`, `hyprland`, `functional`, `enterprise`, `cross`, `windows`).

    # Type

    ```nix
    specialist :: AttrSet
    ```
  */
  specialist     = presetSet.specialist;

  /**
    Alias for `vmLib.presets.specialist`.

    # Type

    ```nix
    atelier :: AttrSet
    ```
  */
  atelier        = presetSet.atelier;

  /**
    Ten-VM maximalist fleet preset enabling all 43 languages, Wine GUI, and cross-compilation (`omni.alpha`..`omni.juliet`).

    # Type

    ```nix
    omni :: AttrSet
    ```
  */
  omni           = presetSet.omni;

  /**
    Alias for `vmLib.presets.omni`.

    # Type

    ```nix
    maximal :: AttrSet
    ```
  */
  maximal        = presetSet.maximal;

  /**
    Wraps a plain VM specification attribute set as a callable `mkVm` functor (or returns an already-callable VM unchanged).

    # Type

    ```nix
    vm :: AttrSet -> AttrSet
    ```

    # Inputs

    `spec`
    : Plain VM override dictionary or callable `mkVm` specification.

    # Examples

    ```nix
    (vmLib.vm { diskSizeGiB = 128; }) [ "alpha" "bravo" ]
    ```
  */
  vm     = spec: if spec ? __functor then spec else engine.define spec;

  /**
    Pure-JSON bootstrap & configuration contract (`flake.lib.tuiContract`) for external CLI/TUI wizards.

    # Type

    ```nix
    tuiContract :: AttrSet
    ```
  */
  inherit tuiContract;

  /**
    Looks up a named fleet preset in `vmLib.presets`, throwing a descriptive error if unknown.

    # Type

    ```nix
    preset :: String -> AttrSet
    ```

    # Inputs

    `name`
    : Name of the preset (`"solo"`, `"lazy"`, `"classic"`, `"guiWorkstation"`, `"specialist"`, `"omni"`).

    # Examples

    ```nix
    vmLib.preset "specialist"
    ```
  */
  preset = name: presetSet.${name} or (throw "vmLib.preset: Unknown preset '${name}'.");
}
