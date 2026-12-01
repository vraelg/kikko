# modules/host/gomplate.nix
# =============================================================================
# Kikko Gomplate Context Sanitization & Directory Tree Renderers
# =============================================================================
/**
  Constructs JSON-safe `gomplate` template contexts and build-time directory tree
  renderers (`renderGomplateTree`, `renderedEtcDir`, `mkRenderedDotfilesDir`)
  shared across the Kikko Host hypervisor and Guest VM profiles.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, repoRoot
, kikkoVars
, storagePlan
, pamCfg
, serialConsoleCfg
, privCmd
, grubUser
, tmpNoexec
, languages
, lsp
, helix
, gui
, cross
}:

let
  /**
    Predicate testing whether a Nix value can be serialized directly via `builtins.toJSON`
    for `gomplate` template contexts (excluding derivations, functions, functors, and
    internal provisioning directive records).

    # Type

    ```nix
    Any -> Bool
    ```
  */
  isJsonSafeValue = v:
    builtins.isString v
    || builtins.isInt v
    || builtins.isFloat v
    || builtins.isBool v
    || (builtins.isList v && builtins.all isJsonSafeValue v)
    || (
      builtins.isAttrs v
      && !(lib.isDerivation v)
      && !(v ? __functor)
      && !(v ? _kikkoDirectiveFn)
      && !(v ? _kikkoPartialDirective)
    );

  /**
    Recursively sanitize any Nix value (`AttrSet`, `List`, or JSON primitive)
    by stripping non-JSON-safe entries (`isJsonSafeValue`).

    # Type

    ```nix
    Any -> Any
    ```
  */
  sanitizeJsonValue = v:
    if builtins.isAttrs v then
      sanitizeForJson v
    else if builtins.isList v then
      map sanitizeJsonValue (builtins.filter isJsonSafeValue v)
    else
      v;

  /**
    Recursively filter an attribute set down to `isJsonSafeValue` entries suitable
    for `builtins.toJSON`.

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  sanitizeForJson = attrs:
    lib.mapAttrs (
      _k: sanitizeJsonValue
    ) (lib.filterAttrs (_k: isJsonSafeValue) attrs);

  facterReportPath = repoRoot + "/hardware-facter.json";
  rawFacterData =
    if (storagePlan.portable or false) then
      null
    else if builtins.isAttrs (kikkoVars._facterReportOverride or null) then
      kikkoVars._facterReportOverride
    else if builtins.pathExists facterReportPath then
      let
        parsed = builtins.tryEval (builtins.fromJSON (builtins.readFile facterReportPath));
      in
      if parsed.success && builtins.isAttrs parsed.value then parsed.value else null
    else
      null;

  safeFacterStr = fallback: v:
    if builtins.isString v && v != "" then v
    else if builtins.isAttrs v && builtins.isString (v.name or null) && v.name != "" then v.name
    else if builtins.isList v && v != [] && builtins.isString (builtins.head v) then builtins.head v
    else fallback;

  hexDigitVal = {
    "0" = 0; "1" = 1; "2" = 2; "3" = 3; "4" = 4; "5" = 5; "6" = 6; "7" = 7;
    "8" = 8; "9" = 9; "a" = 10; "b" = 11; "c" = 12; "d" = 13; "e" = 14; "f" = 15;
  };

  hexToInt = s:
    builtins.foldl' (acc: ch: acc * 16 + (hexDigitVal.${ch} or 0)) 0
      (lib.stringToCharacters (lib.toLower s));

  sysfsBusIdToPrime = raw:
    if !(builtins.isString raw) || raw == "" then ""
    else
      let
        m = builtins.match "^([0-9A-Fa-f]{4}:)?([0-9A-Fa-f]{1,2}):([0-9A-Fa-f]{1,2})\\.([0-9A-Fa-f])$" raw;
      in
      if m == null then ""
      else "PCI:${toString (hexToInt (builtins.elemAt m 1))}:${toString (hexToInt (builtins.elemAt m 2))}:${toString (hexToInt (builtins.elemAt m 3))}";

  /**
    Parse a raw `nixos-facter` JSON report attribute set (or `null`) into a
    deterministic, JSON-safe hardware summary consumed by both Host GPU auto-selection
    (`modules/host/default.nix`) and Gomplate templates (`RECOVERY.md.tmpl`).

    # Type

    ```nix
    (AttrSet | null) -> AttrSet
    ```

    # Inputs

    `report`
    : Parsed `hardware-facter.json` attribute set, or `null` when absent / portable mode.
  */
  parseFacterReport = report:
    if report == null || !(builtins.isAttrs report) then {
      hasFacter          = false;
      cpuVendor          = if (storagePlan.portable or false) then "auto" else (kikkoVars.cpuVendor or "intel");
      hasIntelGpu        = false;
      hasAmdGpu          = false;
      hasNvidiaGpu       = false;
      isHybridGpu        = false;
      detectedGpuSummary = "unknown";
      nvidiaPrimeBusId   = "";
      intelPrimeBusId    = "";
      amdPrimeBusId      = "";
      gpus               = [];
      blockDevices       = [];
    } else
      let
        hw = if builtins.isAttrs (report.hardware or null) then report.hardware else {};
        rawGpus = if builtins.isList (hw.graphics_card or null) then hw.graphics_card else [];
        rawDisks = if builtins.isList (hw.disk or null) then hw.disk else [];
        rawCpus = if builtins.isList (hw.cpu or null) then hw.cpu else [];
        firstCpuVendor =
          if rawCpus != [] && builtins.isAttrs (builtins.head rawCpus) then
            safeFacterStr (kikkoVars.cpuVendor or "intel") ((builtins.head rawCpus).vendor_name or null)
          else
            (kikkoVars.cpuVendor or "intel");

        classifyGpu = g:
          let
            vendor     = safeFacterStr "unknown" (g.vendor_name or (g.vendor or null));
            model      = safeFacterStr "unknown" (g.device_name or (g.model or null));
            driver     = safeFacterStr "unknown" (g.driver or (g.driver_modules or null));
            busId      = safeFacterStr "" (g.sysfs_bus_id or (g.bus_id or null));
            primeBusId = sysfsBusIdToPrime busId;
            vendorId   = if builtins.isInt (g.vendor_id or null) then g.vendor_id else 0;
            vLow       = lib.toLower vendor;
            dLow       = lib.toLower driver;
            isIntel =
              vendorId == 32902
              || lib.hasInfix "intel" vLow
              || builtins.elem dLow [ "i915" "xe" ];
            isAmd =
              vendorId == 4098
              || lib.hasInfix "amd" vLow
              || lib.hasInfix "advanced micro devices" vLow
              || lib.hasInfix "ati technologies" vLow
              || builtins.elem dLow [ "amdgpu" "radeon" ];
            isNvidia =
              vendorId == 4318
              || lib.hasInfix "nvidia" vLow
              || builtins.elem dLow [ "nvidia" "nouveau" ];
            vendorClass =
              if isNvidia then "nvidia"
              else if isAmd then "amd"
              else if isIntel then "intel"
              else "other";
          in {
            inherit vendor model driver busId primeBusId vendorClass;
          };

        gpus = map classifyGpu (builtins.filter builtins.isAttrs rawGpus);
        hasIntelGpu  = builtins.any (g: g.vendorClass == "intel") gpus;
        hasAmdGpu    = builtins.any (g: g.vendorClass == "amd") gpus;
        hasNvidiaGpu = builtins.any (g: g.vendorClass == "nvidia") gpus;
        isHybridGpu  =
          (hasNvidiaGpu && (hasIntelGpu || hasAmdGpu))
          || (hasIntelGpu && hasAmdGpu);
        detectedGpuSummary =
          if hasNvidiaGpu && hasIntelGpu then "hybrid-intel-nvidia"
          else if hasNvidiaGpu && hasAmdGpu then "hybrid-amd-nvidia"
          else if hasIntelGpu && hasAmdGpu then "hybrid-intel-amd"
          else if hasNvidiaGpu then "nvidia"
          else if hasAmdGpu then "amd"
          else if hasIntelGpu then "intel"
          else "unknown";
        firstPrimeFor = cls:
          let
            matches = builtins.filter (g: g.vendorClass == cls && g.primeBusId != "") gpus;
          in
          if matches != [] then (builtins.head matches).primeBusId else "";
      in {
        hasFacter          = true;
        cpuVendor          = firstCpuVendor;
        inherit hasIntelGpu hasAmdGpu hasNvidiaGpu isHybridGpu detectedGpuSummary gpus;
        nvidiaPrimeBusId   = firstPrimeFor "nvidia";
        intelPrimeBusId    = firstPrimeFor "intel";
        amdPrimeBusId      = firstPrimeFor "amd";
        blockDevices = map (d: {
          vendor = safeFacterStr "unknown" (d.vendor_name or (d.vendor or null));
          model  = safeFacterStr "unknown" (d.device_name or (d.model or null));
          driver = safeFacterStr "unknown" (d.driver or (d.driver_modules or null));
        }) (builtins.filter builtins.isAttrs rawDisks);
      };

  /**
    Active parsed `hardware-facter.json` summary for this workstation (`hasFacter = false`
    in portable mode or when no facter report is present).

    # Type

    ```nix
    AttrSet
    ```
  */
  hardwareReportSummary = parseFacterReport rawFacterData;

  /**
    Sanitized JSON-serializable `kikkoVars` context passed into `gomplate` renderers
    (stripping derivations, functors, and password hashes / SSH key lists).

    # Type

    ```nix
    AttrSet
    ```
  */
  gomplateBaseContext = (sanitizeForJson (removeAttrs kikkoVars [
    "vms"
    "normalizedVms"
    "normalizedAppVms"
    "rootfs"
    "vmTemplate"
    "appVms"
    "guests"
    "vmLib"
    "storagePlan"
    "grubPasswordHash"
    "adminPasswordHash"
    "devPasswordHash"
    "sftpPasswordHash"
    "rootPasswordHash"
    "sshAuthorizedKeys"
    "_rawUserConfig"
    "_facterReportOverride"
  ])) // {
    inherit privCmd grubUser tmpNoexec;
    inherit (storagePlan)
      targetDisk
      portable
      rootPartitionSize
      filesystem
      luksBootType
      luksRootSectorSize
      luksRootPayloadOffset
      avoidDoublePassword
      enableWorkspaceQuota;
    storageSummary     = storagePlan.ctlSummary;
    pam                = pamCfg;
    serialConsole      = serialConsoleCfg;
    airgap             = kikkoVars.airgap or false;
    enableWifi         = (kikkoVars.enableWifi or true) && !(kikkoVars.airgap or false);
    hostMinimal        = (kikkoVars.host or {}).minimal or false;
    hostGpu            = { driver = "auto"; hardwareVideoAccel = true; } // sanitizeForJson ((kikkoVars.host or {}).gpu or {});
    effectiveCpuVendor = if (storagePlan.portable or false) then "auto" else (kikkoVars.cpuVendor or "intel");
    hardwareReport     = hardwareReportSummary;
  };

  /**
    Guest-scoped JSON-serializable `gomplate` context stripping Host-specific
    storage/disk/network/bootstrap/hostname fields (`targetDisk`, `storagePlan`,
    `cpuVendor`, `hostName`, `inetInterface`, `bootstrap`, etc.) so changing
    target disk or hostname during offline installation never invalidates Guest
    dotfile or AOT Neovim store caches.

    # Type

    ```nix
    AttrSet
    ```
  */
  gomplateGuestBaseContext = sanitizeForJson {
    inherit privCmd;
    serialConsole       = serialConsoleCfg;
    adminUser           = kikkoVars.adminUser or "admin";
    devUser             = kikkoVars.devUser or "dev";
    disableIpv6         = kikkoVars.disableIpv6 or true;
    useDoas             = kikkoVars.useDoas or false;
    enableDoasSudoShim  = kikkoVars.enableDoasSudoShim or true;
    timeZone            = kikkoVars.timeZone or "America/New_York";
    locale              = kikkoVars.locale or "en_US.UTF-8";
    gitPager            = kikkoVars.gitPager or "delta";
    xkbLayout           = kikkoVars.xkbLayout or "us";
    xkbVariant          = kikkoVars.xkbVariant or "";
    xkbOptions          = kikkoVars.xkbOptions or "caps:backspace";
    palette             = kikkoVars.palette or {};
  };

  /**
    Copy a directory tree into the Nix store while rendering every `<file>.tmpl`
    template via `gomplate` (`<% ... %>` delimiters, `--missing-key error`) against
    a JSON `context` attribute set and stripping the `.tmpl` suffix.

    # Type

    ```nix
    { name :: String, src :: Path, context :: AttrSet } -> Derivation
    ```
  */
  renderGomplateTree = { name, src, context }:
    pkgs.runCommand name {
      nativeBuildInputs = [ pkgs.gomplate pkgs.findutils ];
      jsonData = builtins.toJSON context;
      passAsFile = [ "jsonData" ];
    } ''
      cp -r ${src} "$out"
      chmod -R u+w "$out"
      while IFS= read -r -d ''' tmpl; do
        gomplate \
          --left-delim '<%' \
          --right-delim '%>' \
          --missing-key error \
          --context .="file://$jsonDataPath?type=application/json" \
          --file "$tmpl" \
          --out "''${tmpl%.tmpl}"
        rm -f "$tmpl"
      done < <(find "$out" -type f -name '*.tmpl' -print0)
    '';

  /**
    Complete `gomplate` context passed when rendering `./resources/etc` (`renderedEtcDir`).

    # Type

    ```nix
    AttrSet
    ```
  */
  etcGomplateContext = gomplateBaseContext // {
    falseBin = "${pkgs.coreutils}/bin/false";
  };

  /**
    Rendered `./resources/etc` configuration tree (`nftables.conf` and modular
    WireGuard `nftables/wireguard` snippets) evaluated with `etcGomplateContext`.

    # Type

    ```nix
    Derivation
    ```
  */
  renderedEtcDir = renderGomplateTree {
    name = "kikko-rendered-etc";
    src = repoRoot + "/resources/etc";
    context = etcGomplateContext;
  };

  /**
    Construct the JSON-serializable `gomplate` context for `./resources/dotfiles`
    for either the neutered Host (`isHost = true`) or a Guest VM profile (`isHost = false`).

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  mkDotfilesGomplateContext =
    { isHost ? false
    , pluginPackPath ? ""
    , vmLanguages ? languages
    , vmLsp ? lsp
    , vmHelix ? helix
    , vmGui ? gui
    , vmCross ? cross
    , vmGitPager ? null
    }:
    let
      effectiveGitPager =
        if vmGitPager != null then
          vmGitPager
        else
          (kikkoVars.gitPager or "delta");
    in
    (if isHost then gomplateBaseContext else gomplateGuestBaseContext) // {
      inherit isHost pluginPackPath;
      gitPager  = effectiveGitPager;
      languages = vmLanguages;
      gui = vmGui;
      cross = vmCross;
      lsp = vmLsp // {
        enable    = if isHost then false else vmLsp.enable;
        providers = (lsp.providers or {}) // (vmLsp.providers or {});
      };
      helix = {
        enable  = if isHost then false else (vmHelix.enable or true);
        vimMode = if isHost then false else (vmHelix.vimMode or false);
      };
    };

  /**
    Render `./resources/dotfiles` via `gomplate` for either the neutered Host
    (`isHost = true`: Vim + Hyprland, zero Neovim/Helix/LSP/AI agents) or a specific
    Guest VM profile (`isHost = false`: tailored to `vmLanguages`, `vmLsp`, `vmHelix`, `vmGui`, and `vmCross`).

    # Type

    ```nix
    {
      isHost ? Bool,
      pkgsSet ? AttrSet,
      profileTag ? String,
      pluginPackPath ? String,
      vmLanguages ? AttrSet,
      vmLsp ? AttrSet,
      vmHelix ? AttrSet,
      vmGui ? AttrSet,
      vmCross ? AttrSet,
      vmGitPager ? String | null,
    } -> Derivation
    ```
  */
  mkRenderedDotfilesDir =
    { isHost ? false
    , pkgsSet ? pkgs
    , profileTag ? (if isHost then "host" else "guest")
    , pluginPackPath ? ""
    , vmLanguages ? languages
    , vmLsp ? lsp
    , vmHelix ? helix
    , vmGui ? gui
    , vmCross ? cross
    , vmGitPager ? null
    }:
    let
      _ = pkgsSet;
    in
    renderGomplateTree {
      name = "kikko-rendered-dotfiles-${profileTag}";
      src = repoRoot + "/resources/dotfiles";
      context = mkDotfilesGomplateContext {
        inherit isHost pluginPackPath vmLanguages vmLsp vmHelix vmGui vmCross vmGitPager;
      };
    };
in
{
  inherit
    isJsonSafeValue
    sanitizeForJson
    parseFacterReport
    hardwareReportSummary
    gomplateBaseContext
    renderGomplateTree
    etcGomplateContext
    renderedEtcDir
    mkDotfilesGomplateContext
    mkRenderedDotfilesDir;
}
