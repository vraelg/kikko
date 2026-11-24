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
    Recursively filter an attribute set down to `isJsonSafeValue` entries suitable
    for `builtins.toJSON`.

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  sanitizeForJson = attrs:
    lib.mapAttrs (
      _k: v:
        if builtins.isAttrs v then sanitizeForJson v else v
    ) (lib.filterAttrs (_k: isJsonSafeValue) attrs);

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
  ])) // {
    inherit privCmd grubUser tmpNoexec;
    inherit (storagePlan)
      targetDisk
      rootPartitionSize
      filesystem
      luksBootType
      luksRootSectorSize
      luksRootPayloadOffset
      avoidDoublePassword
      enableWorkspaceQuota;
    storageSummary = storagePlan.ctlSummary;
    pam            = pamCfg;
    serialConsole  = serialConsoleCfg;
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
        if !isHost && vmGitPager != null then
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
    gomplateBaseContext
    renderGomplateTree
    etcGomplateContext
    renderedEtcDir
    mkDotfilesGomplateContext
    mkRenderedDotfilesDir;
}
