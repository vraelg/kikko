# lib/engine.nix
# =============================================================================
# Kikko Pure-Nix VM Fleet Engine, Chimera `install*` Directives & Group Combinator
# =============================================================================

/**
  Core pure-Nix VM definition, Chimera `cbuild`-style `install*` provisioning directive, multi-VM group, and content-addressed fleet normalization engine.

  # Type

  ```nix
  engineModule :: { lib :: AttrSet, pkgs ? AttrSet | null } -> AttrSet
  ```

  # Inputs

  `lib`
  : The `nixpkgs.lib` standard library attribute set.

  `pkgs`
  : Optional Nixpkgs package set used by `normalizeFleet` to evaluate `pkgs: ...` lambdas in `extraPackages` when computing `profileKey`.
*/
{ lib, pkgs ? null }:

let
  # All 48 supported language keys in Kikko
  /**
    Canonical list of all 48 language toggle keys supported inside a Guest VM's `languages` attribute set.

    # Type

    ```nix
    allLanguageKeys :: [String]
    ```
  */
  allLanguageKeys = [
    "c" "cpp" "rust" "go" "python" "javascript" "zig" "lua" "fennel" "janet" "perl"
    "ada" "asm" "carp" "chicken" "clojure" "clojuredart" "clojurescript" "csharp" "d" "dart"
    "elixir" "elm" "erlang" "fsharp" "gambit" "gleam" "guile" "hare"
    "haskell" "haxe" "html" "hyprland" "java" "julia" "letgo" "mandrel" "nim"
    "objc" "ocaml" "php" "reason" "ruby" "sbcl" "scala" "sml" "swift" "v"
  ];

  # All 41 Nix-packaged LSP server keys in Kikko
  /**
    Canonical list of all 41 Nix-packaged language server toggle keys supported inside `lsp.servers`
    (every key corresponds to a real bundled LSP binary in Nixpkgs 26.05).

    # Type

    ```nix
    allLspServerKeys :: [String]
    ```
  */
  allLspServerKeys = [
    "asm" "c" "carp" "clojure" "clojuredart" "clojurescript" "cpp" "csharp" "css"
    "d" "dart" "elixir" "elm" "erlang" "fennel" "fsharp" "gleam" "go" "guile"
    "haskell" "html" "hyprland" "janet" "java" "javascript" "letgo" "lua" "mandrel"
    "nim" "objc" "ocaml" "perl" "php" "python" "reason" "ruby" "rust" "scala"
    "sml" "swift" "zig"
  ];

  /**
    Canonical map of programming languages with competing Language Server Protocol
    implementations to their allowed canonical provider identifiers under
    `lsp.providers.<lang>` (and string shorthands under `lsp.servers.<lang>`).

    # Type

    ```nix
    allLspProviderChoices :: AttrSet
    ```
  */
  allLspProviderChoices = {
    c          = [ "clangd" "ccls" ];
    clojure    = [ "clj-pulse" "clojure-lsp" ];
    cpp        = [ "clangd" "ccls" ];
    csharp     = [ "csharp-ls" "omnisharp" "roslyn" ];
    elixir     = [ "elixir-ls" "expert" ];
    html       = [ "vscode-html" "superhtml" ];
    javascript = [ "tsserver" "vtsls" "tsgo" ];
    lua        = [ "lua-ls" "emmylua-ls" ];
    nim        = [ "nimlangserver" "nimlsp" ];
    perl       = [ "pls" "perlnavigator" "perl-languageserver" ];
    php        = [ "phpactor" "intelephense" ];
    python     = [ "pyright" "basedpyright" "ty" "pyrefly" "zuban" "pylsp" "jedi" ];
    ruby       = [ "ruby-lsp" "solargraph" ];
  };

  /**
    Canonical default LSP provider selected for each multi-provider language key
    when `lsp.servers.<lang> = true` (defaulting Clojure and Clojure dialects to
    `clj-pulse`).

    # Type

    ```nix
    defaultLspProviders :: AttrSet
    ```
  */
  defaultLspProviders = {
    c          = "clangd";
    clojure    = "clj-pulse";
    cpp        = "clangd";
    csharp     = "csharp-ls";
    elixir     = "elixir-ls";
    html       = "vscode-html";
    javascript = "tsserver";
    lua        = "lua-ls";
    nim        = "nimlangserver";
    perl       = "pls";
    php        = "phpactor";
    python     = "pyright";
    ruby       = "ruby-lsp";
  };

  /**
    Maps dialect LSP server keys that share a provider family (`clojurescript`,
    `carp`, `clojuredart`, `letgo` -> `"clojure"`; `objc` -> `"c"`) to their
    canonical `allLspProviderChoices` key.

    # Type

    ```nix
    lspProviderFamilyOf :: AttrSet
    ```
  */
  lspProviderFamilyOf = {
    carp          = "clojure";
    clojuredart   = "clojure";
    clojurescript = "clojure";
    letgo         = "clojure";
    objc          = "c";
  };

  /**
    Ergonomic aliases mapping common upstream binary/package names (such as
    `typescript-language-server`, `lua-language-server`, `omnisharp-roslyn`,
    `python-lsp-server`, `jedi-language-server`) to Kikko's canonical
    `allLspProviderChoices` identifiers.

    # Type

    ```nix
    lspProviderAliases :: AttrSet
    ```
  */
  lspProviderAliases = {
    "clj_pulse"                    = "clj-pulse";
    "clojure_lsp"                  = "clojure-lsp";
    "clang-tools"                  = "clangd";
    "csharp_ls"                    = "csharp-ls";
    "omnisharp-roslyn"             = "omnisharp";
    "OmniSharp"                    = "omnisharp";
    "roslyn-ls"                    = "roslyn";
    "roslyn_ls"                    = "roslyn";
    "elixirls"                     = "elixir-ls";
    "vscode-html-language-server"  = "vscode-html";
    "vscode-langservers-extracted" = "vscode-html";
    "typescript-language-server"   = "tsserver";
    "ts_ls"                        = "tsserver";
    "typescript-go"                = "tsgo";
    "lua-language-server"          = "lua-ls";
    "lua_ls"                       = "lua-ls";
    "emmylua_ls"                   = "emmylua-ls";
    "nim_langserver"               = "nimlangserver";
    "nimls"                        = "nimlsp";
    "perlpls"                      = "pls";
    "PLS"                          = "pls";
    "PerlLanguageServer"           = "perl-languageserver";
    "perlls"                       = "perl-languageserver";
    "python-lsp-server"            = "pylsp";
    "jedi-language-server"         = "jedi";
    "jedi_language_server"         = "jedi";
    "ruby_lsp"                     = "ruby-lsp";
  };

  /**
    Canonical list of supported CLI Git pager / diff renderer choices selectable
    via `system.gitPager` (and overridable per Guest VM via `gitPager`).

    # Type

    ```nix
    allGitPagers :: [String]
    ```
  */
  allGitPagers = [
    "delta"
    "comview"
    "difftastic"
    "diffr"
    "diff-so-fancy"
    "less"
  ];

  /**
    Canonical list of multilingual language-pack keys under `i18n.packs` covering
    Asian scripts (CJK, Southeast Asian, Tibetan, South Asian), Hebrew, Arabic,
    and Russian.

    # Type

    ```nix
    allI18nPackKeys :: [String]
    ```
  */
  allI18nPackKeys = [
    "cjk"
    "southeastAsian"
    "tibetan"
    "southAsian"
    "hebrew"
    "arabic"
    "russian"
  ];

  /**
    Canonical defaults for Kikko multilingual desktop and Guest VM language
    support (`i18n` in `kikko.nix`: fonts, glibc UTF-8 locales, fontconfig
    fallback chains, Host Wayland `fcitx5` IME, and LibreOffice Hunspell dicts).
    Disabled by default to keep base closures lean; set `i18n = true;` or
    enable individual `i18n.packs.*` flags as needed.

    # Type

    ```nix
    defaultI18nDict :: AttrSet
    ```
  */
  defaultI18nDict = {
    enable            = false;
    inputMethod       = false;
    packs             = lib.genAttrs allI18nPackKeys (_: false);
    extraInputMethods = [];
  };

  /**
    Normalizes a user-supplied `i18n` configuration attribute set against
    `defaultI18nDict`, preserving partial `packs` overrides cleanly. Passing
    `true` opts into all language packs and Wayland `fcitx5` IME at once.

    # Type

    ```nix
    normalizeI18nConfig :: AttrSet | Bool | null -> AttrSet
    ```

    # Inputs

    `raw`
    : Optional partial `i18n` configuration dictionary or boolean shorthand from `kikko.nix`.
  */
  normalizeI18nConfig = raw:
    if raw == false || raw == null then
      defaultI18nDict
    else if raw == true then
      defaultI18nDict // {
        enable      = true;
        inputMethod = true;
        packs       = lib.genAttrs allI18nPackKeys (_: true);
      }
    else if builtins.isAttrs raw then
      defaultI18nDict // raw // {
        packs =
          if !(raw ? packs) || raw.packs == null then defaultI18nDict.packs
          else if raw.packs == true then lib.genAttrs allI18nPackKeys (_: true)
          else if raw.packs == false then lib.genAttrs allI18nPackKeys (_: false)
          else if builtins.isAttrs raw.packs then defaultI18nDict.packs // raw.packs
          else raw.packs;
      }
    else
      defaultI18nDict;

  /**
    Canonicalizes an LSP provider string (resolving aliases from `lspProviderAliases`)
    and validates it against `allLspProviderChoices.<family>`, throwing an actionable
    error if unsupported.

    # Type

    ```nix
    canonicalizeLspProvider :: String -> String -> String -> String
    ```

    # Inputs

    `ctxLabel`
    : Diagnostic prefix (e.g. `"kikkoVars.vms.sandbox"`).

    `langKey`
    : Language or dialect key (`"clojure"`, `"python"`, `"letgo"`, etc.).

    `rawVal`
    : Raw provider identifier or alias string.
  */
  canonicalizeLspProvider = ctxLabel: langKey: rawVal:
    let
      fam     = lspProviderFamilyOf.${langKey} or langKey;
      allowed = allLspProviderChoices.${fam} or null;
      canon   = lspProviderAliases.${rawVal} or rawVal;
    in
    if allowed == null then
      throw "${ctxLabel}: Language '${langKey}' does not have configurable competing LSP providers (set `lsp.servers.${langKey}` to `true` or `false`)."
    else if builtins.elem canon allowed then
      canon
    else
      throw "${ctxLabel}: Unsupported LSP provider '${toString rawVal}' for '${langKey}' (expected one of: ${lib.concatStringsSep ", " allowed}).";

  /**
    Promotes any string shorthand in an incremental `lsp` delta (`lsp.servers.<lang> = "<provider>"`)
    into normalized boolean `lsp.servers.<lang>` plus canonical `lsp.providers.<family>` so
    subsequent `mergeVmDicts` overrides always honor last-writer-wins semantics.

    # Type

    ```nix
    promoteLspDelta :: AttrSet -> AttrSet
    ```

    # Inputs

    `rawLsp`
    : Partial `lsp` attribute set from a VM delta or mixin.
  */
  promoteLspDelta = rawLsp:
    if !(builtins.isAttrs rawLsp) then
      rawLsp
    else
      let
        rawServers   = if builtins.isAttrs (rawLsp.servers or null) then rawLsp.servers else {};
        rawProviders = if builtins.isAttrs (rawLsp.providers or null) then rawLsp.providers else {};

        step = acc: k:
          let
            v = rawServers.${k};
          in
          if builtins.isString v then
            if builtins.elem v [ "none" "off" "false" "" ] then
              {
                servers   = acc.servers // { ${k} = false; };
                providers = acc.providers;
              }
            else
              let
                fam   = lspProviderFamilyOf.${k} or k;
                canon = canonicalizeLspProvider "kikkoVars.lsp" k v;
              in
              {
                servers   = acc.servers // { ${k} = true; };
                providers = acc.providers // { ${fam} = canon; };
              }
          else
            {
              servers   = acc.servers // { ${k} = v; };
              providers = acc.providers;
            };

        promoted = builtins.foldl' step { servers = {}; providers = {}; } (builtins.attrNames rawServers);
        canonExplicitProviders = builtins.foldl' (acc: k:
          let
            fam = lspProviderFamilyOf.${k} or k;
            v   = rawProviders.${k};
          in
          if !(allLspProviderChoices ? ${fam}) then
            # Preserve unknown provider keys untouched so `normalizeLspConfig`
            # reports the canonical VM-scoped `Unknown lsp.providers key(s)` error.
            acc // { ${k} = v; }
          else
            acc // {
              ${fam} =
                if builtins.isString v then
                  canonicalizeLspProvider "kikkoVars.lsp" k v
                else
                  v;
            }
        ) {} (builtins.attrNames rawProviders);
      in
      rawLsp
      // lib.optionalAttrs (rawLsp ? servers) { servers = promoted.servers; }
      // lib.optionalAttrs ((rawLsp ? providers) || promoted.providers != {}) {
        providers = promoted.providers // canonExplicitProviders;
      };

  /**
    Validates and normalizes a complete Guest VM `lsp` attribute set (`enable`,
    `treesitter`, boolean `servers`, and canonical `providers`) against
    `allLspServerKeys` and `allLspProviderChoices`.

    # Type

    ```nix
    normalizeLspConfig :: { ctxLabel ? String, lsp :: AttrSet } -> AttrSet
    ```

    # Inputs

    `args`
    : Record containing `lsp` and optional diagnostic label `ctxLabel`.
  */
  normalizeLspConfig = { ctxLabel ? "kikkoVars.lsp", lsp }:
    let
      promoted      = promoteLspDelta (if builtins.isAttrs lsp then lsp else {});
      rawServers    = (lib.genAttrs allLspServerKeys (_: true)) // (promoted.servers or {});
      rawProviders  = defaultLspProviders // (promoted.providers or {});

      badServerKeys = builtins.filter (k: !(builtins.elem k allLspServerKeys)) (builtins.attrNames rawServers);
      badServerTypes = builtins.filter (k: !(builtins.isBool rawServers.${k})) (builtins.attrNames rawServers);
      badProviderKeys = builtins.filter (k: !(allLspProviderChoices ? ${k})) (builtins.attrNames rawProviders);

      _checkServers =
        if badServerKeys != [] then
          throw "${ctxLabel}: Unknown lsp.servers key(s): ${lib.concatStringsSep ", " badServerKeys}."
        else if badServerTypes != [] then
          throw "${ctxLabel}: lsp.servers.${builtins.head badServerTypes} must be a boolean or supported LSP provider string."
        else
          null;

      _checkProviderKeys =
        if badProviderKeys != [] then
          throw "${ctxLabel}: Unknown lsp.providers key(s): ${lib.concatStringsSep ", " badProviderKeys} (allowed: ${lib.concatStringsSep ", " (builtins.attrNames allLspProviderChoices)})."
        else
          null;

      validatedProviders = lib.mapAttrs (k: v:
        if !(builtins.isString v) then
          throw "${ctxLabel}: lsp.providers.${k} must be a string (expected one of: ${lib.concatStringsSep ", " allLspProviderChoices.${k}})."
        else
          canonicalizeLspProvider ctxLabel k v
      ) (builtins.seq _checkProviderKeys rawProviders);
    in
    builtins.seq _checkServers (
      promoted // {
        enable     = promoted.enable or true;
        treesitter = promoted.treesitter or true;
        servers    = rawServers;
        providers  = validatedProviders;
      }
    );

  # Full 48-key `languages` dictionary with all keys set to `false` (or `true`)
  /**
    Full 48-key `languages` attribute set with every language key initialized to `false`.

    # Type

    ```nix
    mkAllFalseLangs :: AttrSet
    ```
  */
  mkAllFalseLangs = lib.genAttrs allLanguageKeys (_: false);

  /**
    Full 48-key `languages` attribute set with every language key initialized to `true`.

    # Type

    ```nix
    mkAllTrueLangs :: AttrSet
    ```
  */
  mkAllTrueLangs  = lib.genAttrs allLanguageKeys (_: true);

  /**
    Canonical list of flat top-level Guest VM domain stack keys under `domains`
    (paired with the nested `domains.remote.{filen,localsend,syncthing,tailscale}` sub-tree).

    # Type

    ```nix
    allFlatDomainKeys :: [String]
    ```
  */
  allFlatDomainKeys = [
    "ai" "dba" "embedded" "gamedev" "netadmin" "office" "pentest"
    "qa" "robotics" "streaming" "ux" "video" "webdev" "webmaster"
  ];

  /**
    Canonical list of isolated remote/sync capability keys under `domains.remote`.

    # Type

    ```nix
    allRemoteDomainKeys :: [String]
    ```
  */
  allRemoteDomainKeys = [
    "filen" "localsend" "syncthing" "tailscale"
  ];

  /**
    Complete `domains` attribute set with every Guest VM domain and `domains.remote.*` toggle initialized to `false`.

    # Type

    ```nix
    mkAllFalseDomains :: AttrSet
    ```
  */
  mkAllFalseDomains = (lib.genAttrs allFlatDomainKeys (_: false)) // {
    remote = lib.genAttrs allRemoteDomainKeys (_: false);
  };

  /**
    Complete `domains` attribute set with every Guest VM domain and `domains.remote.*` toggle initialized to `true`.

    # Type

    ```nix
    mkAllTrueDomains :: AttrSet
    ```
  */
  mkAllTrueDomains = (lib.genAttrs allFlatDomainKeys (_: true)) // {
    remote = lib.genAttrs allRemoteDomainKeys (_: true);
  };

  # Additive language helper: sets ONLY the specified language keys to `true`
  # (omitting other keys so multiple partial dictionaries union cleanly under `lib.recursiveUpdate`)
  /**
    Builds a partial `languages` attribute set enabling only `keys` (`true`) while omitting all other keys so multiple mixins union monotonically under `lib.recursiveUpdate`.

    # Type

    ```nix
    enableLangs :: [String] -> AttrSet
    ```

    # Inputs

    `keys`
    : List of language names from `allLanguageKeys` to set to `true`.

    # Examples

    ```nix
    enableLangs [ "c" "rust" ]
    # => { c = true; rust = true; }
    ```
  */
  enableLangs = keys:
    lib.genAttrs keys (_: true);

  # Full 48-key `languages` dictionary with only `enabledList` (+ lean default Lua/Fennel) set to `true`
  /**
    Builds a complete 48-key `languages` attribute set resetting unmentioned languages to `false` and enabling `enabledList` plus the lean Guest default `"lua"` and `"fennel"`.

    # Type

    ```nix
    mkLangAttrset :: [String] -> AttrSet
    ```

    # Inputs

    `enabledList`
    : List of language keys to enable alongside `"lua"` and `"fennel"`.

    # Examples

    ```nix
    (mkLangAttrset [ "c" ]).c
    # => true
    ```
  */
  mkLangAttrset = enabledList:
    mkAllFalseLangs // (enableLangs (enabledList ++ [ "lua" "fennel" ]));

  /**
    Host-wide `AF_VSOCK` port (`CID 2`, port `9900`) on which `kikko-url-broker`
    listens for validated `http://` / `https://` cross-realm URL open requests
    from Sandbox and App VMs.

    # Type

    ```nix
    brokerVsockPort :: Int
    ```
  */
  brokerVsockPort = 9900;

  # ---------------------------------------------------------------------------
  # Canonical Baseline VM Definition Dictionary (`defaultVmDict`)
  # ---------------------------------------------------------------------------
  /**
    Canonical baseline Guest VM specification dictionary defining default storage caps (`64` GiB disk/quota, `16` GiB swap), `75%` CPU/RAM burst ceilings, isolated `storeBackend` (`"squashfs"`), Linux Wayland/X11 GUI forwarding, mediated peripheral defaults (`audio`, `fido2`, `broker`), pragmatic default languages, `"hardened-lts"` kernel, and SLIRP networking.

    # Type

    ```nix
    defaultVmDict :: AttrSet
    ```
  */
  defaultVmDict = {
    name              = "sandbox";
    description       = "Kikko Sandbox Guest VM";
    hypervisor        = "qemu-kvm"; # VMM backend: "qemu-kvm" (default), "microvm" (QEMU x86 microvm), "cloud-hypervisor" (Rust VMM + virtiofsd), or "crosvm" (Rust VMM + virtio-gpu cross-domain)
    storeBackend      = "squashfs"; # Isolated Guest `/nix/.ro-store` backend: "squashfs" (default virtio-blk), "erofs" (fast LZ4HC virtio-blk), or "hardlink-virtiofs" (closure-scoped reflink/hardlink dir via virtiofsd; NEVER shares Host `/nix/store`)
    workspaceBackend  = "virtiofs"; # Host<->Guest workspace & `extraShares` transport: "virtiofs" (default sandboxed `virtiofsd --sandbox=namespace --seccomp=kill` + `memfd` DAX) or "9p" (opt-in legacy in-process QEMU `virtio-9p` via `vmLib.mixins.ninepWorkspace`)
    diskSizeGiB       = 64;
    swapFileGiB       = 16;
    workspaceQuotaGiB = 64;
    maxCpuPercent     = 75;
    maxRamPercent     = 75;

    gui = {
      enable       = true;      # Guest-to-Host Wayland GUI forwarding (`waypipe` over `virtio-vsock`, `gui-run` & Host `vmgui`)
      accel        = "waypipe"; # "waypipe" (default `AF_VSOCK` forwarding, zero Guest DRM) or "crosvm-gpu" (`virtio-gpu` cross-domain + `wayland-proxy-virtwl` on `crosvm` App VMs)
      clipboard    = "shared";  # "shared" (Wayland focus-scoped clipboard) or "explicit" (disable passive clipboard sync; transfer explicitly via `kikko-clip`)
      x11Bridge    = true;      # `cage` + `xwayland` bridge in Guest VM for legacy X11 apps (`gui-run --x11`)
      headlessShot = true;      # `gui-headless-shot` (`cage` + `grim` headless compositor) for AI agent PNG capture
      windows = {
        enable = false;         # Wine (`wineWow64Packages.waylandFull`), `wine-gui`, and `winetricks` for Windows (.exe) GUI apps
        dxvk   = true;          # Direct3D 9/10/11/12 -> Vulkan translation (`dxvk` + `vkd3d`)
        binfmt = true;          # Register Windows PE (`MZ`) `binfmt_misc` in Guest VM kernel
      };
    };

    audio = {
      enable = false; # Mediated PipeWire-Pulse audio playback over `AF_VSOCK` (zero Guest kernel `CONFIG_SOUND`, zero TCP sockets)
      mic    = false; # Default-deny microphone capture (`Perm.NONE` on `Audio/Source*` via WirePlumber unless `true`)
    };

    fido2 = {
      enable       = false; # Mediated CTAPHID (`0xF1D0`, 64-byte HID frames) proxy over `AF_VSOCK` via Guest `/dev/uhid` (PIV/OpenPGP/OTP stay unreachable)
      confirmTouch = true;  # Prompt on Host Wayland (`fuzzel --dmenu` + `fnott`) before relaying `MakeCredential` / `GetAssertion` ceremonies
    };

    broker = {
      openUrls  = true; # Install Guest `kikko-open` (`$BROWSER` / `xdg-open` shim) forwarding `https?://` URLs over `AF_VSOCK` to Host `kikko-url-broker` -> `app-firefox`
      clipboard = true; # Enable explicit Host<->Guest `kikko-clip push` / `kikko-clip pull` transfer channel over `AF_VSOCK`
    };

    ai = {
      gemini = true;  # Install Apache-2.0 `pkgs.gemini-cli` (`gemini`) as default Guest terminal AI coding agent (`AI_AGENT = "gemini"`)
      ante   = false; # Opt-in closed-source AntigmaLabs `ante` CLI (requires `system.allowPrebuiltBinaries = true`)
    };

    languages = {
      ada           = false; # Ada / SPARK (gnat, gprbuild, alire)
      asm           = false; # Assembly (nasm, yasm, fasm + gas/llvm-mc)
      c             = false; # C (GCC, Clang, LLVM, LLD, Mold, CMake, Meson, Ninja, Autotools, GDB, LLDB)
      carp          = false; # Carp (statically typed Clojure-inspired Lisp compiling to C: carp, carp-header-parse, clang)
      chicken       = false; # Chicken Scheme (chicken, csc, csi, chicken-install)
      clojure       = false; # Clojure (clojure, babashka, leiningen, clj-kondo, neil; LSP: clj-pulse | clojure-lsp)
      clojuredart   = false; # ClojureDart (Tensegritics ClojureDart cljd CLI + clojure + dart + flutter)
      clojurescript = false; # ClojureScript (shadow-cljs, nbb, clojure, nodejs_22; LSP: clj-pulse | clojure-lsp)
      cpp           = false; # C++ (GCC/Clang C++23/26, Boost, Catch2, GTest, fmt, spdlog, nlohmann_json, cppcheck, IWYU, Valgrind)
      csharp        = false; # C# / .NET (dotnet-sdk; LSP: csharp-ls | omnisharp | roslyn)
      d             = false; # D (ldc, dmd, dub, dtools, dfmt, serve-d)
      dart          = false; # Dart + Flutter (dart, flutter)
      elixir        = false; # Elixir (elixir, mix, hex; LSP: elixir-ls | expert)
      elm           = false; # Elm (elm, elm-format, elm-test, elm-review, elm-json)
      erlang        = false; # Erlang/OTP (erl, rebar3)
      fennel        = true;  # Fennel (fennel; shared with Host)
      fsharp        = false; # F# + Fable (dotnet-sdk, fable, fantomas, fsautocomplete, nodejs_22)
      gambit        = false; # Gambit Scheme (gambit, gsi, gsc)
      gleam         = false; # Gleam (gleam + erlang runtime)
      go            = false; # Go (go)
      guile         = false; # GNU Guile Scheme (guile_3_0, guile-hall)
      hare          = false; # Hare (hare, harec, qbe)
      haskell       = false; # Haskell (ghc, cabal-install, stack)
      haxe          = false; # Haxe (haxe, neko, hashlink)
      html          = false; # HTML5 / CSS3 / Tailwind / Emmet (superhtml, vscode-langservers-extracted, tailwindcss-language-server, emmet-language-server, prettier)
      hyprland      = false; # Hyprland Core C++ + QuickShell + Qt6/QML
      janet         = false; # Janet (opt-in Guest toolchain: janet, janet-spork, nrepl-janet, janet-lsp)
      java          = false; # Java (jdk25)
      javascript    = false; # JavaScript / TypeScript (nodejs_22, pnpm, yarn, corepack, typescript, biome; LSP: tsserver | vtsls | tsgo)
      julia         = false; # Julia (julia-bin)
      letgo         = false; # let-go (Go-hosted Clojure dialect & bytecode VM with goroutines/channels & nREPL: lg + go; native clj-pulse LSP)
      lua           = true;  # Lua 5.4, Lua 5.5 & LuaJIT (shared with Host; LSP: lua-ls | emmylua-ls)
      mandrel       = false; # Mandrel / GraalVM CE (native-image + static glibc/zlib)
      nim           = false; # Nim (nim, nimble; LSP: nimlangserver | nimlsp)
      objc          = false; # Objective-C / Objective-C++ (clang, gnustep-base, gnustep-make, libobjc, cctools)
      ocaml         = false; # OCaml (ocaml, opam, dune_3, findlib, utop)
      perl          = false; # Perl 5 + Raku (opt-in Guest toolchain; LSP: pls | perlnavigator | perl-languageserver)
      php           = false; # PHP 8.4 (php84, composer, phpstan, psalm, php-cs-fixer; LSP: phpactor | intelephense)
      python        = false; # Python 3 (python3, uv, pip, virtualenv; LSP: pyright | basedpyright | ty | pyrefly | zuban | pylsp | jedi + ruff)
      reason        = false; # ReasonML (reason + ocaml toolchain)
      ruby          = false; # Ruby (ruby, bundler, rubocop; LSP: ruby-lsp | solargraph)
      rust          = false; # Rust (rustc, cargo, rustfmt, clippy)
      sbcl          = false; # Common Lisp (sbcl, roswell)
      scala         = false; # Scala (scala, sbt, mill, scala-cli, coursier, scalafmt, metals)
      sml           = false; # Standard ML (smlnj, polyml, lunarml, mlton)
      swift         = false; # Swift + Apple/iOS Tooling (swift, swiftpm, sourcekit-lsp, cctools, rcodesign)
      v             = false; # V (vlang)
      zig           = false; # Zig (zig, zigdoc, ziglint)
    };

    domains = {
      ai        = false; # AI / ML / CV / NN / RL / Local LLM (PyTorch, OpenCV, Scikit-Learn, Gymnasium, ONNX, Ollama, llama.cpp, JupyterLab)
      dba       = false; # Database Administration (PostgreSQL, MariaDB, SQLite, Valkey/Redis, DuckDB, ClickHouse, pgcli/usql/lazysql/harlequin/sqlfluff/dbmate/atlas)
      embedded  = false; # Embedded Firmware & SBC Dev (OpenOCD, probe-rs-tools, dfu-util, esptool, picotool, avrdude, stm32flash, PlatformIO, Zephyr west, dtc, U-Boot, sigrok, tio)
      gamedev   = false; # Game Development (Godot 4, Raylib, SDL2/SDL3, LÖVE, Tiled, LibreSprite/Aseprite, Blender, glslang/shaderc/SPIR-V)
      netadmin  = false; # Network Administration (Wireshark/tshark/termshark, tcpdump, nmap, mtr, iperf3, ipcalc, bandwhich, trippy, doggo, FRR, WireGuard, SNMP)
      office    = false; # Office & Document Productivity (LibreOffice Fresh, Hunspell, Xournal++, PDF Arranger, poppler-utils, qpdf, Pandoc)
      pentest   = false; # DefCon Security Research & Pentesting (Metasploit, Burp/ZAP/mitmproxy/Caido, Nuclei/ffuf/sqlmap, Ghidra/Rizin/iaito/gef, Hashcat/John, Impacket/NetExec/BloodHound, SDR/flashrom)
      qa        = false; # QA, Load & Fuzz Testing (Playwright, k6, Vegeta, Locust, Hurl, Hypothesis, Bats, Hyperfine, Trivy)
      remote = {
        filen     = false; # End-to-end encrypted Filen cloud drive CLI/desktop inside isolated VM
        localsend = false; # LocalSend LAN peer-to-peer file transfer inside isolated VM
        syncthing = false; # Continuous P2P folder synchronization daemon/CLI inside isolated VM
        tailscale = false; # Userspace-networking Tailscale mesh VPN (`tailscaled --tun=userspace-networking`) scoped strictly to the VM
      };
      robotics  = false; # Robotics & Control Systems (MuJoCo, Bullet/PyBullet, Eigen, PCL, OpenCV, URDF, PyMAVLink, Zenoh, can-utils)
      streaming = false; # Online Video Streaming & Broadcast (OBS Studio + wlrobs/vkcapture/pipewire/websocket, Streamlink, FFmpeg-full, yt-dlp, mpv, v4l-utils)
      ux        = false; # UX, Accessibility & Design Systems (Lighthouse, Playwright visual diff, Inkscape, Krita, GIMP, ImageMagick, WebP/AVIF)
      video     = false; # Non-Linear Video & Audio Editing (Kdenlive, Shotcut, FFmpeg-full, MediaInfo, MKVToolNix, HandBrake, Frei0r, Audacity, SoX)
      webdev    = false; # Full-Stack Webdev Tooling + 23 Vendored Starter Templates in `/usr/share/kikko/templates/webdev/<stack>`
      webmaster = false; # Website Uptime/TLS/DNS Monitoring, HTTP Servers & Alerting (Prometheus + Blackbox + Alertmanager, Gatus, Uptime Kuma, msmtp/swaks/Mailpit, Caddy, Nginx, step-cli/Certbot, GoAccess, Lychee, hey/siege)
    };

    lsp = {
      enable     = true;
      treesitter = true;
      servers    = lib.genAttrs allLspServerKeys (_: true);
      providers  = defaultLspProviders;
    };

    gitPager = null; # `null` inherits `system.gitPager` ("delta" | "comview" | "difftastic" | "diffr" | "diff-so-fancy" | "less")

    helix = {
      enable  = false; # Opt-in experimental Steel-enabled Helix editor (`hx`, decoupled from default builds; opt in via `vmLib.mixins.helix` / `helix.enable = true`)
      vimMode = false; # When `true`, activate `vim.hx` modal keybindings (`set-vim-keybindings!`) at startup
    };

    cross = {
      enable   = false;
      qemuUser = true;
      binfmt   = true;
      zigbuild = true;
      windows = {
        msvcSdk   = true;
        packaging = true;
      };
      targets = {
        aarch64    = true;
        riscv64    = true;
        arm        = true;
        x86_64Musl = true;
        i686       = false;
        ppc64le    = false;
        s390x      = false;
        mipsel     = false;
        mingw      = false;
        avr        = false;
        wasi       = true;
      };
    };

    extraPackages     = [];
    packagePatches    = {}; # Per-package patch map (`{ httpx = [ ./patches/fix.patch ]; waypipe = ./patches/vsock.patch; }`) compiled to a Guest `pkgs` overlay
    provision         = []; # List of declarative Chimera-inspired provisioning directives: `[ (installFile ./etc/myapp.conf { mode = 644; patches = [ ./patches/local.patch ]; }) (installBin ./scripts/tool.sh) ... ]`
    rootfs            = null; # Optional per-VM boolean (`true`/`false`) or path override for `./rootfs` rootfs tree rsync
    serialConsole     = null; # `null` = inherit fleet `serialConsole.guests` default (`true`); set `true`/`false` (or `mixins.{serialConsole,noSerialConsole}`) per VM
    kernel            = "hardened-lts"; # Kernel selector: "hardened-lts" (default: Linux 6.18 LTS + PlagueOS Kconfig), "re-hardware" (USB/serial/CAN/mac80211/kprobes/ftrace/debugfs/userfaultfd), "6.18" ("lts"), "6.12", "latest", "hardened", "zen", "xanmod", "rt", or `pkgs: ...`
    strictGuestKernel = false; # When `true` (or on App VMs), enforce full strict KSPP Guest kernel (confidentiality lockdown + init_on_free + ZERO_CALL_USED_REGS); `false` on dev Sandboxes uses lean `dev-fast` Guest kernel
    ephemeral         = false; # Disposable DispVM mode (`vmLib.mixins.ephemeral`): RAM-only `tmpfs` `/` + `/nix/.rw-store`, zero `root.ext4.img`, zero `/var/swapfile`, zero CoW residue on shutdown
    hardware = {
      usb     = []; # Opt-in QEMU xHCI USB device passthrough (`[ "1234:5678" ]`, validated `VVVV:PPPP` hex)
      serial  = []; # Opt-in Host USB-UART/JTAG/SWD serial passthrough (`[ "/dev/ttyUSB0" "/dev/ttyACM0" ]`)
      vfioPci = []; # Opt-in VFIO PCI BDF passthrough (`[ "0000:03:00.0" ]`, validated `DDDD:BB:DD.F`)
    };
    kernelPatches     = []; # Extra Linux kernel patches (`[ ./patches/0001-kvm.patch ]` or `{ name, patch, extraStructuredConfig }`) wired into `boot.kernelPatches`
    extraKernelParams = []; # Extra Guest kernel cmdline flags (void-mklive `-C` equivalent)
    extraSysctl       = {}; # Extra Guest `/proc/sys` tunables (`boot.kernel.sysctl`)
    env               = {}; # Extra Guest environment variables (`environment.sessionVariables`)
    shellAliases      = {}; # Extra Guest shell aliases (`environment.shellAliases`)
    bootScript        = ""; # Optional root provisioning script executed on Guest VM boot (void-mklive `-S`/hook equivalent)
    userInitScript    = ""; # Optional `dev` user provisioning script executed on Guest VM boot
    extraShares       = []; # Extra Host->Guest VirtIO directories: `[ { hostPath = "/data"; guestMountPoint = "/mnt/data"; readOnly = true; } ]`
    network = {
      mode            = "passt"; # "passt" (default: out-of-process rootless NAT with `--no-map-gw --map-host-loopback none`), "slirp" (legacy in-process QEMU user NAT), "tap" (opt-in L2 TAP device for packet injection/pcap), or "offline" / "airgap" / "none" (`-nic none` air-gapped VM)
      forwardPorts    = [];      # Host-to-Guest TCP/UDP port forwards: `[ { host = 8080; guest = 8080; } ]`
      devPreviewPorts = [];      # Opt-in Guest-to-Host `127.0.0.1:<port>` preview ports over AF_VSOCK (e.g. `[ 3000 8000 ]` on `app-firefox` for `http://localhost:3000`)
      tapIface        = "";      # Optional pre-created Host TAP interface name (`^[a-zA-Z0-9_-]{1,15}$`) when `mode = "tap"` (defaults to deterministic `ktap<hash>`)
      tapBridge       = "";      # Optional Host L2 bridge name metadata (`^[a-zA-Z0-9_-]{1,15}$`) when `mode = "tap"`
    };
  };

  /**
    Canonical Host hypervisor customization dictionary (`kikkoVars.host`) strictly scoped
    to Host-valid options (kernel, cmdline, sysctl, extra packages, package patches,
    `install*` provisioning directives, session environment, shell aliases, and root/user
    boot hooks) while forbidding Guest-only VM fields (`languages`, `lsp`, `gui`, `cross`,
    `network`, `extraShares`, `diskSizeGiB`, `hypervisor`, etc.).

    # Type

    ```nix
    defaultHostDict :: AttrSet
    ```
  */
  defaultHostDict = {
    kernel            = "hardened-lts";
    kernelToolchain   = "gcc"; # Custom kernel compiler toolchain: "gcc" (default, max out-of-tree kmod compat) | "clang-cfi" (LLVM Clang + LLD + ThinLTO + CONFIG_CFI_CLANG KCFI)
    enableHardenedPatchset = true; # Apply pinned upstream `anthraxx/linux-hardened` patchset (`v6.18.63-hardened1`) to `"hardened-lts"`/`"balanced"` kernels (set `false` as an explicit escape hatch if a `nixpkgs` bump briefly outruns `anthraxx/linux-hardened`)
    memoryAllocator   = "graphene-hardened-light"; # Host glibc preload allocator: "graphene-hardened-light" (default) | "graphene-hardened" | "scudo" | "libc"
    theme             = "preto"; # Default cross-application Host desktop theme (`kikko-theme`: `preto`, `tokyo-night`, `catppuccin`, `gruvbox`, `kanagawa`, `nord`, ...)
    minimal           = false;   # Stripped-down headless/TTY-only Host mode (omits Hyprland, XWayland, PipeWire, seatd, fcitx5, extra shells, desktop UX)
    enablePolkit      = false;   # Opt-in Host Polkit authorization daemon (`security.polkit.enable`); default `false` bans `-polkit-` from the Host runtime closure
    networkBackend    = "wpa_supplicant"; # Host networking stack: "wpa_supplicant" (default, Polkit-free + dhcpcd) | "iwd" (Polkit-free Omarchy-style iwd + impala + dhcpcd) | "networkmanager" (requires enablePolkit = true)
    rtkit             = false;   # Opt-in RealtimeKit (`security.rtkit.enable`) for PipeWire RT scheduling (requires `host.enablePolkit = true`)
    udisks2           = false;   # Opt-in `services.udisks2` for unprivileged removable-media mounting/LUKS unlock (requires `host.enablePolkit = true`)
    enableXwayland    = true;    # Enable rootless XWayland legacy X11 bridge on Hyprland (ignored when `minimal = true`; set `false` for pure Wayland Host)
    windowsKvm        = false;   # Enable Polkit-free licensed Windows 10/11 QEMU/KVM + OVMF SecureBoot + TPM 2.0 + VirtIO + loopback FreeRDP (`kikko-win-vm`)
    disableSmt        = false;   # Opt-in SMT/Hyper-Threading disable (`nosmt=force`, `mds=full,nosmt`, `tsx_async_abort=full,nosmt`, `l1tf=full,force`)
    enableWebcam      = false;   # Opt-in Host USB UVC webcam (`MEDIA_SUPPORT`/`uvcvideo`) on `strict-hardened` without switching to `"balanced"`
    enableIntelMei    = false;   # Opt-in Intel Management Engine Interface (`INTEL_MEI`/`INTEL_MEI_ME`) for `fwupd` CSME updates & Intel 11th-15th gen S0ix residency
    enableKernelRust  = false;   # Opt-in Rust-in-kernel (`CONFIG_RUST=y`, unblocking `DRM_PANIC_SCREEN_QR_CODE` / `DRM_NOVA` / `NOVA_CORE`); disabled by default to avoid pulling rustc/bindgen into kernel builds
    usbGuard = {
      enable               = false;   # Opt-in Polkit-free USBGuard Host USB authorization daemon (`services.usbguard`, `dbus.enable = false` default)
      dbus                 = false;   # Opt-in USBGuard D-Bus authorization service (`services.usbguard.dbus.enable`; requires `host.enablePolkit = true`)
      presentDevicePolicy  = "allow"; # Boot-time policy for already-attached USB devices: "allow" | "block" | "reject" | "keep" | "apply-policy"
      implicitPolicyTarget = "block"; # Hotplug default for unrecognized USB devices: "block" | "reject" | "allow"
      rules                = "";      # Optional explicit USBGuard allow/block rules (`/etc/usbguard/rules.conf`)
    };
    dnscryptCache     = false;   # Opt-in local in-memory DNS response cache in `dnscrypt-proxy` (`false` = paranoid default)
    dnscryptForceTcp  = true;    # Force DNSCrypt/DoH upstream queries over TCP (`true` = paranoid default; set `false` for lower-latency UDP DNSCrypt)
    extraShells       = [];      # Opt-in extra Host shells (`"nushell"`, `"elvish"` — omitted by default so Host stays lean with Bash + Fish)
    gpu = {
      driver                = "auto";   # "auto" | "modesetting" | "intel" | "amd" | "nvidia" | "nvidia-open" | "none"
      hardwareVideoAccel    = true;     # Wire VA-API / Intel media driver (`intel-media-driver`, `vpl-gpu-rt`) / AMD Mesa VA-API / Nvidia VA-API
      nvidiaPackage         = "stable"; # "stable" | "beta" | "production" (resolved under `boot.kernelPackages.nvidiaPackages`)
      nvidiaSettings        = false;    # X11 `nvidia-settings` GUI (default false on Wayland)
      nvidiaPowerManagement = false;    # Nvidia suspend/resume VRAM preservation (`hardware.nvidia.powerManagement.enable`)
      prime = {
        enable      = false;
        mode        = "offload"; # "offload" | "sync" | "reverse-sync"
        nvidiaBusId = "";        # e.g. "PCI:1:0:0"
        intelBusId  = "";        # e.g. "PCI:0:2:0"
        amdgpuBusId = "";        # e.g. "PCI:5:0:0"
      };
    };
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

  /**
    Validates and normalizes a Host customization dictionary (`kikkoVars.host`),
    throwing an evaluation error if Guest-only VM attributes, VM functors, or unknown keys are supplied.

    # Type

    ```nix
    defineHost :: AttrSet -> AttrSet
    ```

    # Inputs

    `spec`
    : Host customization attribute set containing keys from `defaultHostDict`.

    # Examples

    ```nix
    vmLib.defineHost {
      kernel = "hardened-lts";
      extraKernelParams = [ "quiet" ];
    }
    ```
  */
  defineHost = spec:
    let
      _checkType =
        if !(builtins.isAttrs spec) || (spec ? _kikkoVm) || (spec ? _kikkoVmGroup) then
          throw "vmLib.defineHost: Expected a Host customization attribute set (not a Guest VM functor)."
        else
          null;
      unknownKeys = builtins.filter (k: !(defaultHostDict ? ${k})) (builtins.attrNames spec);
      _checkKeys =
        if unknownKeys != [] then
          throw "vmLib.defineHost: Unsupported Host attribute(s) [${lib.concatStringsSep ", " unknownKeys}] (allowed: ${lib.concatStringsSep ", " (builtins.attrNames defaultHostDict)}; Guest-only options belong on Guest VMs and root overlays belong in top-level `rootfs`)."
        else
          null;
      rawGpu =
        if !(spec ? gpu) || spec.gpu == null then {}
        else if builtins.isAttrs spec.gpu then
          let
            badGpu = builtins.filter (k: !(defaultHostDict.gpu ? ${k})) (builtins.attrNames spec.gpu);
          in
          if badGpu != [] then
            throw "vmLib.defineHost: Unsupported host.gpu attribute(s) [${lib.concatStringsSep ", " badGpu}] (allowed: ${lib.concatStringsSep ", " (builtins.attrNames defaultHostDict.gpu)})."
          else spec.gpu
        else
          throw "vmLib.defineHost: host.gpu must be an attribute set ({ driver = \"...\"; ... }), got ${builtins.typeOf spec.gpu}.";
      rawPrime =
        if !(rawGpu ? prime) || rawGpu.prime == null then {}
        else if builtins.isAttrs rawGpu.prime then
          let
            badPrime = builtins.filter (k: !(defaultHostDict.gpu.prime ? ${k})) (builtins.attrNames rawGpu.prime);
          in
          if badPrime != [] then
            throw "vmLib.defineHost: Unsupported host.gpu.prime attribute(s) [${lib.concatStringsSep ", " badPrime}] (allowed: ${lib.concatStringsSep ", " (builtins.attrNames defaultHostDict.gpu.prime)})."
          else rawGpu.prime
        else
          throw "vmLib.defineHost: host.gpu.prime must be an attribute set ({ enable = ...; }), got ${builtins.typeOf rawGpu.prime}.";
      rawUsbGuard =
        if !(spec ? usbGuard) || spec.usbGuard == null then {}
        else if builtins.isAttrs spec.usbGuard then
          let
            badUg = builtins.filter (k: !(defaultHostDict.usbGuard ? ${k})) (builtins.attrNames spec.usbGuard);
          in
          if badUg != [] then
            throw "vmLib.defineHost: Unsupported host.usbGuard attribute(s) [${lib.concatStringsSep ", " badUg}] (allowed: ${lib.concatStringsSep ", " (builtins.attrNames defaultHostDict.usbGuard)})."
          else spec.usbGuard
        else
          throw "vmLib.defineHost: host.usbGuard must be an attribute set ({ enable = ...; }), got ${builtins.typeOf spec.usbGuard}.";
    in
    builtins.seq _checkType (builtins.seq _checkKeys (defaultHostDict // spec // {
      gpu = defaultHostDict.gpu // rawGpu // {
        prime = defaultHostDict.gpu.prime // rawPrime;
      };
      usbGuard = defaultHostDict.usbGuard // rawUsbGuard;
      packagePatches = mergePackagePatches defaultHostDict.packagePatches (spec.packagePatches or {});
    }));

  # ---------------------------------------------------------------------------
  # Storage (`lib/storage.nix`), PAM, Serial Console & Account Hash Validation
  # ---------------------------------------------------------------------------
  /**
    Pure-Nix storage topology planner, Softpanorama mount-policy compiler, LVM
    calculator, constraint solver, and TUI schema module (`./storage.nix`).

    # Type

    ```nix
    storageLib :: AttrSet
    ```
  */
  storageLib = import ./storage.nix { inherit lib; };

  inherit (storageLib)
    defaultLuksBootDict
    defaultLuksRootDict
    defaultStorageSpec
    compileStoragePlan;

  /**
    Canonical defaults for Host PAM & OpenSSH `UsePAM` hardening (`pam` in `kikko.nix`).

    # Type

    ```nix
    defaultPamDict :: AttrSet
    ```
  */
  defaultPamDict = {
    sshUsePam           = false;      # Voidvault posture: `UsePAM no` in `/etc/ssh/sshd_config` (set `true` for PAM `session`/`faillock`/`u2f` on SSH)
    denyRootConsole     = true;       # Enforce `/etc/securetty` (`pam_securetty.so noconsole`) + `/etc/security/access.conf` (`pam_access.so`)
    wheelOnlySu         = true;       # Restrict `su` strictly to `:wheel` (`pam_wheel.so`)
    faillockEnable      = true;       # Enable `pam_faillock.so` brute-force lockout (`/etc/security/faillock.conf`)
    faillockDeny        = 5;
    faillockIntervalSec = 900;
    faillockUnlockSec   = 900;
    failDelayMicros     = 2000000;    # 2s delay on failed authentication (`pam_faildelay.so`)
    umask               = "0027";     # Session file-creation mask (`pam_umask.so` & `/etc/login.defs`)
    u2fEnable           = false;      # Optional hardware FIDO2/U2F PAM login/sudo authentication (`pam_u2f.so`)
    u2fControl          = "required";
    passwordHash        = "yescrypt"; # Password hash algorithm in `/etc/pam.d/passwd` & `/etc/login.defs`: "yescrypt" | "sha512"
    passwordRounds      = null;       # Optional cost/rounds (`1..11` for yescrypt, `5000..10000000` for sha512, e.g. 700000)
    passwordMaxDays     = 99999;      # Maximum password age in days (`99999` = never expire by default)
    passwordMinDays     = 0;          # Minimum days between password changes (`PASS_MIN_DAYS`)
    passwordWarnAge     = 7;          # Days before expiry to warn (`PASS_WARN_AGE`)
    pwqualityEnable     = false;      # Opt-in `pam_pwquality.so` password length/entropy rules (`/etc/security/pwquality.conf`)
    pwquality = {
      minlen         = 14;            # Minimum password length
      minclass       = 3;             # Minimum character classes (0..4: lower/upper/digit/other)
      dcredit        = 0;             # Digit credit (< 0 requires at least |n| digits)
      ucredit        = 0;             # Uppercase credit
      lcredit        = 0;             # Lowercase credit
      ocredit        = 0;             # Symbol/other credit
      maxrepeat      = 3;             # Max consecutive identical characters (0 = unlimited)
      difok          = 4;             # Min characters differing from previous password
      retry          = 3;             # Prompts before failing `passwd`
      enforceForRoot = true;          # Apply complexity policy to `root` password changes too
    };
  };

  /**
    Canonical defaults for Host and Guest VM serial console access (`serialConsole` in `kikko.nix`).

    # Type

    ```nix
    defaultSerialConsoleDict :: AttrSet
    ```
  */
  defaultSerialConsoleDict = {
    host     = false;   # Host physical/IPMI UART (`ttyS0` GRUB2 + kernel `console=` + `serial-getty@ttyS0`)
    guests   = true;    # Fleet-wide Guest/App VM `ttyS0` UART default (overridable per VM via `serialConsole` / `mixins.noSerialConsole`)
    hostPort = "ttyS0";
    hostBaud = 115200;
    hostUnit = 0;
  };

  /**
    Pre-bootstrap sanity validator checking `storage` (`espPartitionSize`, `bootPartitionSize`,
    `rootPartitionSize`, `luksBoot`, `luksRoot`, and sector-size invariants), `system` usernames
    and pre-computed `crypt(3)` account password hashes, `pam` policy, and `serialConsole` settings,
    returning a list of actionable human-readable diagnostic messages (`[]` when valid).

    # Type

    ```nix
    validateStorageAndAuthConfig :: AttrSet -> [String]
    ```

    # Inputs

    `cfg`
    : Merged `kikkoVars` attribute set evaluated prior to Disko / `nixos-install`.
  */
  validateStorageAndAuthConfig = cfg:
    let
      validPosixUser = u:
        builtins.isString u
        && builtins.match "^[a-z_][a-z0-9_-]{0,31}$" u != null;
      validCryptHash = h:
        h == null
        || h == "*"
        || h == "!"
        || (
          builtins.isString h
          && builtins.match "^\\$(y|gy|7|6|5|2b|2y)\\$[A-Za-z0-9./$=-]{16,}$" h != null
        );

      compiledStorage = storageLib.resolveStoragePlan cfg;

      adminU = cfg.adminUser or "admin";
      devU   = cfg.devUser   or "dev";
      sftpU  = cfg.sftpUser  or "sftp";
      winVmU = cfg.winVmUser or "kikko-win";
      winVmUidVal = cfg.winVmUid or 20999;
      vmUserPref  = cfg.vmUserPrefix or "kikko-vm-";
      validVmUserPref = builtins.isString vmUserPref && builtins.match "^[a-z_][a-z0-9_-]{0,19}$" vmUserPref != null;
      vmWsGroupName = if validVmUserPref then "${vmUserPref}ws" else "kikko-vm-ws";
      matchesPrefixUid = pref: s:
        let plen = builtins.stringLength pref; slen = builtins.stringLength s; in
        builtins.isString pref && builtins.isString s
        && slen > plen
        && builtins.substring 0 plen s == pref
        && builtins.match "^[0-9]+$" (builtins.substring plen (slen - plen) s) != null;
      grubU  = cfg.grubUser  or "grub";
      baseReservedNames = [
        "root" adminU devU sftpU
        "proc" "kvm" "wheel" "users" "vmconsole" "fido" "dnscrypt-proxy"
        "seat" "video" "audio" "input" "render" "nobody"
      ];
      reservedWinVmNames = baseReservedNames ++ [ vmWsGroupName ];

      rawPam = if builtins.isAttrs (cfg.pam or null) then cfg.pam else {};
      pamCfg = defaultPamDict // rawPam // {
        pwquality = defaultPamDict.pwquality // (if builtins.isAttrs (rawPam.pwquality or null) then rawPam.pwquality else {});
      };
      scCfg  =
        if builtins.isBool (cfg.serialConsole or null) then
          defaultSerialConsoleDict // { host = cfg.serialConsole; guests = cfg.serialConsole; }
        else
          defaultSerialConsoleDict // (cfg.serialConsole or {});

      unknownFromSet = allowed: rawSet:
        if builtins.isAttrs rawSet then
          builtins.filter (k: !(builtins.elem k allowed)) (builtins.attrNames rawSet)
        else
          [];

      allowedBootstrapKeys = [
        "mode" "phase"
        "maxRetries" "retryInitialDelaySec" "retryMaxDelaySec" "netProbeTimeoutSec"
        "netProbeUrl" "fileTransferRetries" "stalledDownloadTimeout" "connectTimeout"
        "flakyNet" "extraSubstituters" "extraTrustedPublicKeys"
        "ignoreUpstreamSubstituters" "persistSubstitutersToHost" "allowUnsignedSubstituters"
        "augment" "disableWifiPowerSave" "pauseOnExhaustion"
        "bakeIsoWorkstationStore" "bakeIsoPhase1Store"
        "fallbackStockKernels" "fallbackBinaryFriendly"
      ];
      allowedPamKeys    = builtins.attrNames defaultPamDict;
      allowedSerialKeys = builtins.attrNames defaultSerialConsoleDict;
      allowedRootfsKeys = [
        "enable" "source" "targets" "rsyncFlags" "autoPatchelf" "compileScdoc" "build" "routes"
      ];
      allowedSystemKeys = [
        "hostName" "cpuVendor" "machineId" "grubUser" "grubPasswordHash"
        "adminUser" "adminPasswordHash" "devUser" "devPasswordHash"
        "sftpUser" "sftpPasswordHash" "winVmUser" "winVmUid" "vmUserPrefix" "rootPasswordHash" "sshAuthorizedKeys"
        "pam" "serialConsole" "i18n" "gitPager" "timeZone" "locale" "consoleKeyMap"
        "xkbLayout" "xkbVariant" "xkbOptions" "inetInterface"
        "enableWifi" "airgap" "allowPrebuiltBinaries" "allowUnfree"
        "sshPort" "sshAutoStart" "sshPasswordAuth" "useDoas" "enableDoasSudoShim"
        "disableIpv6" "disableThunderbolt" "disableBluetooth" "randomizeMac" "blockVmLanEgress"
        "enableClassicIfnames" "enableNftIncludes" "strictOvercommit"
        "fileMax" "sysrqMask" "swappiness" "vmBaseStateDir" "devWorkspacesDir"
        "sftpChrootDir" "vmCgroupCpuWeight" "vmCgroupMemoryHigh" "vmCgroupMemoryMax"
        "vmCgroupMemorySwapMax" "vmCgroupTasksMax" "vmSliceMemoryHigh" "vmSliceMemoryMax"
        "enableWorkspaceQuota" "isolateVmUids"
      ];
      allowedI18nKeys     = builtins.attrNames defaultI18nDict;
      allowedI18nPackKeys = allI18nPackKeys;
      allowedTopKeys =
        [ "storage" "bootstrap" "system" "i18n" "fleet" "sandboxes" "host" "rootfs" "vmTemplate" "defaultVm" "appVms" "vms" "palette" ]
        ++ allowedSystemKeys
        ++ (builtins.attrNames defaultStorageSpec)
        ++ [ "avoidDoublePassword" "luksBootType" "luksRootSectorSize" "luksRootPayloadOffset" ];

      bootCfg          = if builtins.isAttrs (cfg.bootstrap or null) then cfg.bootstrap else {};
      bootMode         = bootCfg.mode or "two-phase";
      bootPhase        = bootCfg.phase or "full";
      extraSubs        = bootCfg.extraSubstituters or [];
      extraKeys        = bootCfg.extraTrustedPublicKeys or [];
      ignoreUpstream   = bootCfg.ignoreUpstreamSubstituters or false;
      persistSubs      = bootCfg.persistSubstitutersToHost or true;
      allowUnsigned    = bootCfg.allowUnsignedSubstituters or false;
      augmentMode      = bootCfg.augment or false;
      bakeIsoPhase1    = bootCfg.bakeIsoPhase1Store or false;
      fbStockKernels   = bootCfg.fallbackStockKernels or false;
      fbBinaryFriendly = bootCfg.fallbackBinaryFriendly or false;
      hasHttpSub       = builtins.isList extraSubs && builtins.any (u: builtins.isString u && (lib.hasPrefix "http://" u || lib.hasPrefix "https://" u)) extraSubs;
      hostCfg          = if builtins.isAttrs (cfg.host or null) then cfg.host else {};
      hostDisableSmt   = hostCfg.disableSmt or false;
      hostMinimal      = hostCfg.minimal or false;
      hostEnableXway   = hostCfg.enableXwayland or true;
      rawHostGpu       = if builtins.isAttrs (hostCfg.gpu or null) then hostCfg.gpu else {};
      rawHostPrime     = if builtins.isAttrs (rawHostGpu.prime or null) then rawHostGpu.prime else {};
      rawHostUsbGuard  = if builtins.isAttrs (hostCfg.usbGuard or null) then hostCfg.usbGuard else {};
      hostGpu          = defaultHostDict.gpu // rawHostGpu // {
        prime = defaultHostDict.gpu.prime // rawHostPrime;
      };
      hostUsbGuard     = defaultHostDict.usbGuard // rawHostUsbGuard;
      allowedGpuKeys   = builtins.attrNames defaultHostDict.gpu;
      allowedPrimeKeys = builtins.attrNames defaultHostDict.gpu.prime;
      allowedUgKeys    = builtins.attrNames defaultHostDict.usbGuard;
      allowedPwqKeys   = builtins.attrNames defaultPamDict.pwquality;
      badGpuKeys       = unknownFromSet allowedGpuKeys rawHostGpu;
      badPrimeKeys     = unknownFromSet allowedPrimeKeys rawHostPrime;
      badUgKeys        = unknownFromSet allowedUgKeys rawHostUsbGuard;
      badPwqKeys       = if builtins.isAttrs (rawPam.pwquality or null) then unknownFromSet allowedPwqKeys rawPam.pwquality else [];
      pwqCfg           = pamCfg.pwquality;
      cpuVendorVal     = cfg.cpuVendor or "intel";
      machineIdVal     = cfg.machineId or null;
      validMachineId   =
        machineIdVal == null
        || machineIdVal == "whonix"
        || (
          builtins.isString machineIdVal
          && builtins.match "^[0-9a-f]{32}$" machineIdVal != null
          && machineIdVal != "00000000000000000000000000000000"
        );
      pamHash          = pamCfg.passwordHash or "yescrypt";
      pamRounds        = pamCfg.passwordRounds or null;
      pamMaxDays       = pamCfg.passwordMaxDays or 99999;
      pamMinDays       = pamCfg.passwordMinDays or 0;
      pamWarnAge       = pamCfg.passwordWarnAge or 7;

      rawUserCfg       = cfg._rawUserConfig or {};
      rawI18n          =
        if rawUserCfg ? i18n then rawUserCfg.i18n
        else if (rawUserCfg.system or {}) ? i18n then rawUserCfg.system.i18n
        else (cfg.i18n or defaultI18nDict);
      i18nCfg          = normalizeI18nConfig rawI18n;
      gitPagerVal      = cfg.gitPager or "delta";

      badTopKeys       = unknownFromSet allowedTopKeys (cfg._rawUserConfig or {});
      badSystemKeys    = unknownFromSet allowedSystemKeys ((cfg._rawUserConfig or {}).system or {});
      badBootstrapKeys = unknownFromSet allowedBootstrapKeys (cfg.bootstrap or {});
      badPamKeys       = if builtins.isAttrs (cfg.pam or null) then unknownFromSet allowedPamKeys cfg.pam else [];
      badSerialKeys    = if builtins.isAttrs (cfg.serialConsole or null) then unknownFromSet allowedSerialKeys cfg.serialConsole else [];
      badI18nKeys      = if builtins.isAttrs rawI18n then unknownFromSet allowedI18nKeys rawI18n else [];
      badI18nPackKeys  = if builtins.isAttrs rawI18n && builtins.isAttrs (rawI18n.packs or null) then unknownFromSet allowedI18nPackKeys rawI18n.packs else [];
      badRootfsKeys    = if builtins.isAttrs (cfg.rootfs or null) then unknownFromSet allowedRootfsKeys cfg.rootfs else [];
    in
    compiledStorage.errors
    ++ lib.optional (badTopKeys != [])
      "kikko.nix contains unknown top-level option(s): ${lib.concatStringsSep ", " badTopKeys}."
    ++ lib.optional (badSystemKeys != [])
      "kikko.nix `system` contains unknown option(s): ${lib.concatStringsSep ", " badSystemKeys}."
    ++ lib.optional (badBootstrapKeys != [])
      "kikko.nix `bootstrap` contains unknown option(s): ${lib.concatStringsSep ", " badBootstrapKeys}."
    ++ lib.optional (badPamKeys != [])
      "kikko.nix `pam` contains unknown option(s): ${lib.concatStringsSep ", " badPamKeys}."
    ++ lib.optional (badSerialKeys != [])
      "kikko.nix `serialConsole` contains unknown option(s): ${lib.concatStringsSep ", " badSerialKeys}."
    ++ lib.optional (badI18nKeys != [])
      "kikko.nix `i18n` contains unknown option(s): ${lib.concatStringsSep ", " badI18nKeys}."
    ++ lib.optional (badI18nPackKeys != [])
      "kikko.nix `i18n.packs` contains unknown language pack(s): ${lib.concatStringsSep ", " badI18nPackKeys} (allowed: ${lib.concatStringsSep ", " allowedI18nPackKeys})."
    ++ lib.optional (badRootfsKeys != [])
      "kikko.nix `rootfs` contains unknown option(s): ${lib.concatStringsSep ", " badRootfsKeys}."
    ++ lib.optional (!validPosixUser grubU)
      "system.grubUser ('${toString grubU}') must match ^[a-z_][a-z0-9_-]{0,31}$."
    ++ lib.optional (!validPosixUser adminU || adminU == "root")
      "system.adminUser ('${toString adminU}') must be a valid non-root POSIX username."
    ++ lib.optional (!validPosixUser devU || devU == "root")
      "system.devUser ('${toString devU}') must be a valid non-root POSIX username."
    ++ lib.optional (!validPosixUser sftpU || sftpU == "root")
      "system.sftpUser ('${toString sftpU}') must be a valid non-root POSIX username."
    ++ lib.optional (adminU == devU || adminU == sftpU || devU == sftpU)
      "system.{adminUser,devUser,sftpUser} ('${adminU}', '${devU}', '${sftpU}') must be distinct account names."
    ++ lib.optional (!validVmUserPref || builtins.elem vmWsGroupName baseReservedNames || builtins.any (u: matchesPrefixUid vmUserPref u) [ adminU devU sftpU ])
      "system.vmUserPrefix (${builtins.toJSON vmUserPref}) must match ^[a-z_][a-z0-9_-]{0,19}$ and not collide with reserved system groups/accounts or Host accounts."
    ++ lib.optional (!(builtins.isInt winVmUidVal) || winVmUidVal < 20700 || winVmUidVal > 59999)
      "system.winVmUid (${builtins.toJSON winVmUidVal}) must be an integer in 20700..59999 (disjoint from Nixpkgs <1000, normal users, VM UIDs 10000..20699, and systemd >=60000)."
    ++ lib.optional (!validPosixUser winVmU || (validVmUserPref && matchesPrefixUid vmUserPref winVmU) || builtins.elem winVmU reservedWinVmNames)
      "system.winVmUser (${builtins.toJSON winVmU}) must be a valid POSIX username distinct from root, Host accounts, reserved system groups, and '${if validVmUserPref then vmUserPref else "kikko-vm-"}<uid>'."
    ++ lib.optional (!validCryptHash (cfg.adminPasswordHash or null))
      "system.adminPasswordHash must be null, \"*\", \"!\", or a salted crypt(3) hash starting with $y$, $6$, $5$, or $2b$ (generate via `mkpasswd -m yescrypt`; plaintext passwords are rejected)."
    ++ lib.optional (!validCryptHash (cfg.devPasswordHash or null))
      "system.devPasswordHash must be null, \"*\", \"!\", or a salted crypt(3) hash starting with $y$, $6$, $5$, or $2b$ (plaintext passwords are rejected)."
    ++ lib.optional (!validCryptHash (cfg.sftpPasswordHash or null))
      "system.sftpPasswordHash must be null, \"*\", \"!\", or a salted crypt(3) hash starting with $y$, $6$, $5$, or $2b$ (plaintext passwords are rejected)."
    ++ lib.optional (!validCryptHash (cfg.rootPasswordHash or null))
      "system.rootPasswordHash must be null, \"*\", \"!\", or a salted crypt(3) hash starting with $y$, $6$, $5$, or $2b$ (plaintext passwords are rejected)."
    ++ lib.optional (!(pamCfg.sshUsePam or false) && (cfg.adminPasswordHash or null) == "!" && (((cfg.sshAuthorizedKeys or {}).admin or []) != []))
      "system.adminPasswordHash = \"!\" conflicts with system.sshAuthorizedKeys.admin when pam.sshUsePam = false (`UsePAM no`): OpenSSH rejects `!`-locked shadow entries even for public-key logins; use \"*\" instead of \"!\" to disable password login while allowing SSH keys."
    ++ lib.optional ((cfg.sftpPasswordHash or null) == "!" && (((cfg.sshAuthorizedKeys or {}).sftp or []) != []))
      "system.sftpPasswordHash = \"!\" conflicts with system.sshAuthorizedKeys.sftp: Kikko's chrooted SFTP airlock (`UsePAM no`) rejects `!`-locked shadow entries even for public-key logins; use \"*\" instead of \"!\"."
    ++ lib.optional (!(builtins.isBool (pamCfg.sshUsePam or null)) || !(builtins.isBool (pamCfg.denyRootConsole or null)) || !(builtins.isBool (pamCfg.wheelOnlySu or null)) || !(builtins.isBool (pamCfg.faillockEnable or null)) || !(builtins.isBool (pamCfg.u2fEnable or null)))
      "pam.{sshUsePam,denyRootConsole,wheelOnlySu,faillockEnable,u2fEnable} must be booleans."
    ++ lib.optional (!(builtins.isString (pamCfg.umask or "")) || builtins.match "^0[0-7]{3}$" pamCfg.umask == null)
      "pam.umask ('${toString (pamCfg.umask or "")}') must be a 4-digit octal string such as \"0027\" or \"0077\"."
    ++ lib.optional (!(builtins.elem (pamCfg.u2fControl or "") [ "required" "requisite" "sufficient" "optional" ]))
      "pam.u2fControl ('${toString (pamCfg.u2fControl or "")}') must be \"required\", \"requisite\", \"sufficient\", or \"optional\"."
    ++ lib.optional (!(builtins.isInt (pamCfg.faillockDeny or null)) || pamCfg.faillockDeny < 1 || pamCfg.faillockDeny > 100)
      "pam.faillockDeny (${toString (pamCfg.faillockDeny or "")}) must be an integer between 1 and 100."
    ++ lib.optional (!(builtins.isInt (pamCfg.faillockIntervalSec or null)) || pamCfg.faillockIntervalSec < 60)
      "pam.faillockIntervalSec (${toString (pamCfg.faillockIntervalSec or "")}) must be >= 60 seconds."
    ++ lib.optional (!(builtins.isInt (pamCfg.faillockUnlockSec or null)) || pamCfg.faillockUnlockSec < 0)
      "pam.faillockUnlockSec (${toString (pamCfg.faillockUnlockSec or "")}) must be >= 0 seconds (0 = until admin `faillock --reset`)."
    ++ lib.optional (!(builtins.isInt (pamCfg.failDelayMicros or null)) || pamCfg.failDelayMicros < 0 || pamCfg.failDelayMicros > 30000000)
      "pam.failDelayMicros (${toString (pamCfg.failDelayMicros or "")}) must be between 0 and 30000000 microseconds."
    ++ lib.optional (!(builtins.elem pamHash [ "yescrypt" "sha512" ]))
      "pam.passwordHash ('${toString pamHash}') must be \"yescrypt\" or \"sha512\"."
    ++ lib.optional (pamRounds != null && (!(builtins.isInt pamRounds) || (pamHash == "yescrypt" && (pamRounds < 1 || pamRounds > 11)) || (pamHash == "sha512" && (pamRounds < 5000 || pamRounds > 10000000))))
      "pam.passwordRounds (${toString pamRounds}) must be null, 1..11 for \"yescrypt\" cost factor, or 5000..10000000 for \"sha512\"."
    ++ lib.optional (!(builtins.isInt pamMaxDays) || !(builtins.isInt pamMinDays) || !(builtins.isInt pamWarnAge) || pamMinDays < 0 || pamMaxDays < pamMinDays || pamWarnAge < 0)
      "pam.{passwordMaxDays,passwordMinDays,passwordWarnAge} must be non-negative integers with passwordMaxDays >= passwordMinDays."
    ++ lib.optional (!(builtins.elem bootMode [ "two-phase" "single-phase" ]))
      "bootstrap.mode ('${toString bootMode}') must be \"two-phase\" or \"single-phase\"."
    ++ lib.optional (!(builtins.elem bootPhase [ "full" "phase1" "stage2a-host" "stage2b-host-full" ]))
      "bootstrap.phase ('${toString bootPhase}') must be \"full\", \"phase1\", \"stage2a-host\", or \"stage2b-host-full\"."
    ++ lib.optional (!(builtins.isBool ignoreUpstream) || !(builtins.isBool persistSubs) || !(builtins.isBool allowUnsigned) || !(builtins.isBool augmentMode) || !(builtins.isBool bakeIsoPhase1) || !(builtins.isBool fbStockKernels) || !(builtins.isBool fbBinaryFriendly))
      "bootstrap.{ignoreUpstreamSubstituters,persistSubstitutersToHost,allowUnsignedSubstituters,augment,bakeIsoPhase1Store,fallbackStockKernels,fallbackBinaryFriendly} must be booleans."
    ++ lib.optional (!(builtins.isList extraSubs) || !(builtins.all (u: builtins.isString u && u != "") extraSubs))
      "bootstrap.extraSubstituters must be a list of non-empty substituter URI strings."
    ++ lib.optional (!(builtins.isList extraKeys) || !(builtins.all (k: builtins.isString k && k != "") extraKeys))
      "bootstrap.extraTrustedPublicKeys must be a list of non-empty public-key strings."
    ++ lib.optional (ignoreUpstream && builtins.isList extraSubs && extraSubs == [])
      "bootstrap.ignoreUpstreamSubstituters = true requires at least one custom binary cache in bootstrap.extraSubstituters (cannot disable cache.nixos.org with zero replacements)."
    ++ lib.optional (ignoreUpstream && hasHttpSub && !allowUnsigned && builtins.isList extraKeys && extraKeys == [])
      "bootstrap.ignoreUpstreamSubstituters = true with HTTP(S) substituters requires bootstrap.extraTrustedPublicKeys (or set bootstrap.allowUnsignedSubstituters = true explicitly)."
    ++ lib.optional (!(builtins.isBool (cfg.enableWifi or true)) || !(builtins.isBool (cfg.airgap or false)) || !(builtins.isBool (cfg.allowPrebuiltBinaries or false)) || !(builtins.isBool (cfg.allowUnfree or false)) || !(builtins.isBool (cfg.blockVmLanEgress or true)))
      "system.{enableWifi,airgap,allowPrebuiltBinaries,allowUnfree,blockVmLanEgress} must be booleans."
    ++ lib.optional (
      let es = (cfg.host or {}).extraShells or []; in
      !(builtins.isList es) || !(lib.all (s: builtins.elem s [ "nushell" "elvish" ]) es)
    )
      "host.extraShells must be a list containing only \"nushell\" and/or \"elvish\"."
    ++ lib.optional (!(builtins.elem cpuVendorVal [ "intel" "amd" "auto" ]))
      "system.cpuVendor ('${toString cpuVendorVal}') must be \"intel\", \"amd\", or \"auto\"."
    ++ lib.optional (!validMachineId)
      "system.machineId ('${toString machineIdVal}') must be null, \"whonix\", or a non-zero 32-character lowercase hexadecimal string."
    ++ lib.optional (!(builtins.isBool hostDisableSmt) || !(builtins.isBool hostMinimal) || !(builtins.isBool (hostCfg.enablePolkit or false)) || !(builtins.isBool (hostCfg.enableHardenedPatchset or true)) || !(builtins.isBool (hostCfg.rtkit or false)) || !(builtins.isBool (hostCfg.udisks2 or false)) || !(builtins.isBool hostEnableXway) || !(builtins.isBool (hostCfg.enableWebcam or false)) || !(builtins.isBool (hostCfg.enableIntelMei or false)) || !(builtins.isBool (hostCfg.enableKernelRust or false)) || !(builtins.isBool (hostCfg.dnscryptCache or false)) || !(builtins.isBool (hostCfg.dnscryptForceTcp or true)))
      "host.{disableSmt,minimal,enablePolkit,enableHardenedPatchset,rtkit,udisks2,enableXwayland,enableWebcam,enableIntelMei,enableKernelRust,dnscryptCache,dnscryptForceTcp} must be booleans."
    ++ lib.optional (!(builtins.elem (hostCfg.networkBackend or "wpa_supplicant") [ "wpa_supplicant" "iwd" "networkmanager" ]))
      "host.networkBackend ('${toString (hostCfg.networkBackend or "")}') must be \"wpa_supplicant\", \"iwd\", or \"networkmanager\"."
    ++ lib.optional ((hostCfg.networkBackend or "wpa_supplicant") == "networkmanager" && !(hostCfg.enablePolkit or false))
      "host.networkBackend = \"networkmanager\" requires host.enablePolkit = true (use \"wpa_supplicant\" or \"iwd\" for Polkit-free Wi-Fi)."
    ++ lib.optional ((hostCfg.rtkit or false) && !(hostCfg.enablePolkit or false))
      "host.rtkit = true requires host.enablePolkit = true."
    ++ lib.optional ((hostCfg.udisks2 or false) && !(hostCfg.enablePolkit or false))
      "host.udisks2 = true requires host.enablePolkit = true."
    ++ lib.optional (badUgKeys != [])
      "host.usbGuard contains unknown option(s): ${lib.concatStringsSep ", " badUgKeys}."
    ++ lib.optional (!(builtins.isBool (hostUsbGuard.enable or false)) || !(builtins.isBool (hostUsbGuard.dbus or false)))
      "host.usbGuard.{enable,dbus} must be booleans."
    ++ lib.optional ((hostUsbGuard.dbus or false) && !(hostCfg.enablePolkit or false))
      "host.usbGuard.dbus = true requires host.enablePolkit = true."
    ++ lib.optional (!(builtins.elem (hostUsbGuard.presentDevicePolicy or "allow") [ "allow" "block" "reject" "keep" "apply-policy" ]))
      "host.usbGuard.presentDevicePolicy ('${toString (hostUsbGuard.presentDevicePolicy or "")}') must be one of: allow, block, reject, keep, apply-policy."
    ++ lib.optional (!(builtins.elem (hostUsbGuard.implicitPolicyTarget or "block") [ "block" "reject" "allow" ]))
      "host.usbGuard.implicitPolicyTarget ('${toString (hostUsbGuard.implicitPolicyTarget or "")}') must be one of: block, reject, allow."
    ++ lib.optional (!(builtins.isString (hostUsbGuard.rules or "")))
      "host.usbGuard.rules must be a string."
    ++ lib.optional (!(builtins.elem (hostCfg.kernelToolchain or "gcc") [ "gcc" "clang-cfi" ]))
      "host.kernelToolchain ('${toString (hostCfg.kernelToolchain or "")}') must be \"gcc\" or \"clang-cfi\"."
    ++ lib.optional (!(builtins.elem (hostCfg.memoryAllocator or "graphene-hardened-light") [ "graphene-hardened-light" "graphene-hardened" "scudo" "libc" ]))
      "host.memoryAllocator ('${toString (hostCfg.memoryAllocator or "")}') must be \"graphene-hardened-light\", \"graphene-hardened\", \"scudo\", or \"libc\"."
    ++ lib.optional (badGpuKeys != [])
      "host.gpu contains unknown option(s): ${lib.concatStringsSep ", " badGpuKeys}."
    ++ lib.optional (badPrimeKeys != [])
      "host.gpu.prime contains unknown option(s): ${lib.concatStringsSep ", " badPrimeKeys}."
    ++ lib.optional (!(builtins.elem (hostGpu.driver or "") [ "auto" "modesetting" "intel" "amd" "nvidia" "nvidia-open" "none" ]))
      "host.gpu.driver ('${toString (hostGpu.driver or "")}') must be one of: auto, modesetting, intel, amd, nvidia, nvidia-open, none."
    ++ lib.optional (!(builtins.isBool (hostGpu.hardwareVideoAccel or null)) || !(builtins.isBool (hostGpu.nvidiaSettings or null)) || !(builtins.isBool (hostGpu.nvidiaPowerManagement or null)))
      "host.gpu.{hardwareVideoAccel,nvidiaSettings,nvidiaPowerManagement} must be booleans."
    ++ lib.optional (!(builtins.elem (hostGpu.nvidiaPackage or "") [ "stable" "beta" "production" ]))
      "host.gpu.nvidiaPackage ('${toString (hostGpu.nvidiaPackage or "")}') must be \"stable\", \"beta\", or \"production\"."
    ++ lib.optional (!(builtins.isBool (hostGpu.prime.enable or null)))
      "host.gpu.prime.enable must be a boolean."
    ++ lib.optional (!(builtins.elem (hostGpu.prime.mode or "") [ "offload" "sync" "reverse-sync" ]))
      "host.gpu.prime.mode ('${toString (hostGpu.prime.mode or "")}') must be \"offload\", \"sync\", or \"reverse-sync\"."
    ++ lib.optional ((hostGpu.prime.enable or false) && !(builtins.elem (hostGpu.driver or "") [ "nvidia" "nvidia-open" ]))
      "host.gpu.prime.enable = true requires host.gpu.driver = \"nvidia\" or \"nvidia-open\"."
    ++ lib.optional ((hostGpu.prime.enable or false) && ((hostGpu.prime.nvidiaBusId or "") == "" || ((hostGpu.prime.intelBusId or "") == "" && (hostGpu.prime.amdgpuBusId or "") == "") || ((hostGpu.prime.intelBusId or "") != "" && (hostGpu.prime.amdgpuBusId or "") != "")))
      "host.gpu.prime.enable = true requires non-empty nvidiaBusId and exactly one of intelBusId or amdgpuBusId (e.g. \"PCI:1:0:0\")."
    ++ lib.optional (!(builtins.isBool (pamCfg.pwqualityEnable or null)))
      "pam.pwqualityEnable must be a boolean."
    ++ lib.optional (badPwqKeys != [])
      "pam.pwquality contains unknown option(s): ${lib.concatStringsSep ", " badPwqKeys}."
    ++ lib.optional (!(builtins.isInt (pwqCfg.minlen or null)) || pwqCfg.minlen < 6 || pwqCfg.minlen > 128)
      "pam.pwquality.minlen (${toString (pwqCfg.minlen or "")}) must be an integer between 6 and 128."
    ++ lib.optional (!(builtins.isInt (pwqCfg.minclass or null)) || pwqCfg.minclass < 0 || pwqCfg.minclass > 4)
      "pam.pwquality.minclass (${toString (pwqCfg.minclass or "")}) must be an integer between 0 and 4."
    ++ lib.optional (!(builtins.isInt (pwqCfg.dcredit or null)) || !(builtins.isInt (pwqCfg.ucredit or null)) || !(builtins.isInt (pwqCfg.lcredit or null)) || !(builtins.isInt (pwqCfg.ocredit or null)))
      "pam.pwquality.{dcredit,ucredit,lcredit,ocredit} must be integers."
    ++ lib.optional (!(builtins.isInt (pwqCfg.maxrepeat or null)) || pwqCfg.maxrepeat < 0 || !(builtins.isInt (pwqCfg.difok or null)) || pwqCfg.difok < 0 || !(builtins.isInt (pwqCfg.retry or null)) || pwqCfg.retry < 1 || pwqCfg.retry > 10)
      "pam.pwquality.{maxrepeat,difok} must be >= 0 and pam.pwquality.retry must be between 1 and 10."
    ++ lib.optional (!(builtins.isBool (pwqCfg.enforceForRoot or null)))
      "pam.pwquality.enforceForRoot must be a boolean."
    ++ lib.optional (!(builtins.isBool (scCfg.host or null)) || !(builtins.isBool (scCfg.guests or null)))
      "serialConsole.{host,guests} must be booleans."
    ++ lib.optional (!(builtins.isString (scCfg.hostPort or "")) || builtins.match "^tty(S[0-9]+|USB[0-9]+|AMA[0-9]+|ACM[0-9]+)$" scCfg.hostPort == null)
      "serialConsole.hostPort ('${toString (scCfg.hostPort or "")}') must be a valid UART TTY name (e.g. \"ttyS0\", \"ttyS1\", \"ttyUSB0\")."
    ++ lib.optional (!(builtins.elem (scCfg.hostBaud or 0) [ 9600 19200 38400 57600 115200 ]))
      "serialConsole.hostBaud (${toString (scCfg.hostBaud or "")}) must be one of 9600, 19200, 38400, 57600, or 115200."
    ++ lib.optional (!(builtins.isInt (scCfg.hostUnit or null)) || scCfg.hostUnit < 0 || scCfg.hostUnit > 3)
      "serialConsole.hostUnit (${toString (scCfg.hostUnit or "")}) must be an integer COM port index between 0 and 3."
    ++ lib.optional (!(builtins.isBool (cfg.isolateVmUids or true)))
      "system.isolateVmUids must be a boolean."
    ++ lib.optional (!(builtins.isBool (cfg.randomizeMac or true)))
      "system.randomizeMac must be a boolean."
    ++ lib.optional (!(builtins.isString gitPagerVal) || !(builtins.elem gitPagerVal allGitPagers))
      "system.gitPager ('${toString gitPagerVal}') must be one of: ${lib.concatStringsSep ", " allGitPagers}."
    ++ lib.optional (!(builtins.isBool rawI18n || builtins.isAttrs rawI18n))
      "i18n must be a boolean or an attribute set (`{ enable, inputMethod, packs, extraInputMethods }`)."
    ++ lib.optional ((builtins.isAttrs rawI18n) && (!(builtins.isBool (i18nCfg.enable or null)) || !(builtins.isBool (i18nCfg.inputMethod or null))))
      "i18n.{enable,inputMethod} must be booleans."
    ++ lib.optional ((builtins.isAttrs rawI18n) && (!(builtins.isAttrs (i18nCfg.packs or null)) || !(builtins.all builtins.isBool (builtins.attrValues i18nCfg.packs))))
      "i18n.packs must be an attribute set of boolean language-pack toggles."
    ++ lib.optional ((builtins.isAttrs rawI18n) && (!(builtins.isList (i18nCfg.extraInputMethods or null)) || !(builtins.all (x: builtins.isString x && x != "") i18nCfg.extraInputMethods)))
      "i18n.extraInputMethods must be a list of non-empty Fcitx5 input-method identifier strings.";

  # ---------------------------------------------------------------------------
  # `provision = [ ... ]` & Chimera `cbuild`-Inspired `install*` Directives
  # ---------------------------------------------------------------------------
  /**
    Normalizes an integer or string file permission mode (e.g. `644`, `755`, `"644"`, `"0644"`) into a canonical 4-digit octal string (`"0644"`, `"0755"`).

    # Type

    ```nix
    normalizeMode :: Int | String -> String
    ```

    # Inputs

    `mode`
    : Three- or four-digit octal permission integer (`644`, `755`) or string (`"0644"`).

    # Examples

    ```nix
    normalizeMode 644
    # => "0644"
    ```
  */
  normalizeMode = mode:
    let
      s = toString mode;
    in
    if builtins.isInt mode then
      if builtins.stringLength s == 3 then "0${s}" else s
    else if builtins.stringLength s == 3 && builtins.match "[0-7]{3}" s != null then
      "0${s}"
    else
      s;

  /**
    Absolute string prefix of the repository root directory with trailing slash.

    # Type

    ```nix
    repoRootPrefix :: String
    ```
  */
  repoRootPrefix = "${toString ../.}/";

  # Strips repository root prefix, `./rootfs/`, and `./guests/<name>/files/` so relative
  # path literals inside `kikko.nix` OR `./guests/<name>/default.nix` map cleanly to `/...`
  /**
    Strips the repository root prefix, `./rootfs/`, and `./guests/<name>/files/` from a path or string so relative path literals resolve cleanly to destination rootfs paths without a leading slash.

    # Type

    ```nix
    cleanRelPath :: Path | String -> String
    ```

    # Inputs

    `p`
    : Nix path literal or relative/absolute path string.

    # Examples

    ```nix
    cleanRelPath "./rootfs/etc/myapp.conf"
    # => "etc/myapp.conf"
    ```
  */
  cleanRelPath = p:
    let
      s0 = toString p;
      s1 =
        if lib.hasPrefix repoRootPrefix s0 then
          lib.removePrefix repoRootPrefix s0
        else if lib.hasPrefix "./" s0 then
          lib.removePrefix "./" s0
        else
          s0;
      guestsFilesMatch = builtins.match "guests/[^/]+/files/(.+)" s1;
      s2 =
        if lib.hasPrefix "rootfs/" s1 then
          lib.removePrefix "rootfs/" s1
        else if guestsFilesMatch != null then
          builtins.elemAt guestsFilesMatch 0
        else if lib.hasPrefix "files/" s1 then
          lib.removePrefix "files/" s1
        else
          s1;
      s3 = if lib.hasPrefix "/" s2 then lib.removePrefix "/" s2 else s2;
    in
    s3;

  /**
    Constructs a single normalized provisioning directive record (`_kikkoDirective`) from raw options, inferring man-page sections, font subdirectories, shell completion paths, and systemd unit paths.

    # Type

    ```nix
    mkSingleInstallDirective :: AttrSet -> AttrSet
    ```

    # Inputs

    `rawOpts`
    : Raw directive options (`_directiveKind`, `source`/`src`, `text`, `target`/`dir`, `mode`, `user`, `group`, `patches`, `build`, etc.).
  */
  mkSingleInstallDirective = rawOpts:
    let
      kind       = rawOpts._directiveKind or "installFile";
      source     = rawOpts.source or rawOpts.src or null;
      text       = rawOpts.text or null;
      relPath    = if source != null then cleanRelPath source else (cleanRelPath (rawOpts.name or "asset"));
      baseName   = builtins.baseNameOf relPath;
      customName = rawOpts.name or null;
      entryName  = if customName != null then customName else baseName;

      # 1. `installMan`: Auto-detect man section category (`1`..`8`) from filename or `cat`/`section`
      manBaseNoScd = lib.removeSuffix ".scd" entryName;
      manSecMatch  = builtins.match ".*\\.([1-9][a-zA-Z]*)" manBaseNoScd;
      manSection =
        if (rawOpts.cat or rawOpts.section or null) != null then
          toString (rawOpts.cat or rawOpts.section)
        else if manSecMatch != null then
          builtins.head manSecMatch
        else
          "1";

      # 2. `installFont`: Optional `family` subdirectory under `/usr/local/share/fonts`
      fontFamilySub =
        if (rawOpts.family or null) != null then
          builtins.replaceStrings [ " " ] [ "-" ] (lib.toLower (toString rawOpts.family))
        else
          null;

      # 3. `installCompletion`: Auto-route by `shell` ("bash", "zsh", "fish", "nushell")
      inferredShell =
        if lib.hasSuffix ".bash" baseName then "bash"
        else if lib.hasSuffix ".zsh" baseName || lib.hasPrefix "_" baseName then "zsh"
        else if lib.hasSuffix ".fish" baseName then "fish"
        else if lib.hasSuffix ".nu" baseName then "nushell"
        else "bash";
      shell = lib.toLower (toString (rawOpts.shell or inferredShell));
      compBaseTool =
        let
          rawComp = if customName != null then customName else (lib.removePrefix "_" baseName);
          s1 = lib.removeSuffix ".bash" rawComp;
          s2 = lib.removeSuffix ".zsh" s1;
          s3 = lib.removeSuffix ".fish" s2;
          s4 = lib.removeSuffix ".nu" s3;
          s5 = lib.removeSuffix ".completion" s4;
        in
        s5;
      completionTarget =
        if shell == "bash" then
          "/usr/local/share/bash-completion/completions/${compBaseTool}"
        else if shell == "zsh" then
          "/usr/local/share/zsh/site-functions/_${lib.removePrefix "_" compBaseTool}"
        else if shell == "fish" then
          "/usr/local/share/fish/vendor_completions.d/${lib.removeSuffix ".fish" compBaseTool}.fish"
        else if shell == "nushell" || shell == "nu" then
          "/usr/local/share/nushell/vendor/autoload/${lib.removeSuffix ".nu" compBaseTool}.nu"
        else
          throw "Kikko installCompletion: Unsupported shell '${shell}' (expected 'bash', 'zsh', 'fish', or 'nushell').";

      # 4. `installService`: System or user (`*.user` / `userService = true`) systemd unit
      isUserService =
        (rawOpts.userService or false)
        || (lib.hasSuffix ".user.service" entryName)
        || (lib.hasSuffix ".user.timer" entryName)
        || (lib.hasSuffix ".user" entryName);
      unitName =
        if lib.hasSuffix ".user.service" entryName then
          "${lib.removeSuffix ".user.service" entryName}.service"
        else if lib.hasSuffix ".user.timer" entryName then
          "${lib.removeSuffix ".user.timer" entryName}.timer"
        else if lib.hasSuffix ".user" entryName then
          "${lib.removeSuffix ".user" entryName}.service"
        else if
          lib.hasSuffix ".service" entryName
          || lib.hasSuffix ".timer" entryName
          || lib.hasSuffix ".socket" entryName
          || lib.hasSuffix ".path" entryName
          || lib.hasSuffix ".target" entryName
        then
          entryName
        else
          "${entryName}.service";
      serviceDir = rawOpts.dir or (if isUserService then "/etc/systemd/user" else "/etc/systemd/system");

      # 5. `installTmpfiles` & `installSysusers`: Auto-ensure `.conf` suffix
      confFileName = if lib.hasSuffix ".conf" entryName then entryName else "${entryName}.conf";

      # Resolve effective target directory & target path
      dir =
        if (rawOpts.dir or rawOpts.targetDir or null) != null then
          rawOpts.dir or rawOpts.targetDir
        else if kind == "installMan" then
          "/usr/local/share/man/man${manSection}"
        else if kind == "installFont" then
          if fontFamilySub != null then "/usr/local/share/fonts/${fontFamilySub}" else "/usr/local/share/fonts"
        else if kind == "installService" then
          serviceDir
        else if kind == "installTmpfiles" then
          "/etc/tmpfiles.d"
        else if kind == "installSysusers" then
          "/etc/sysusers.d"
        else
          null;

      hasGlob = (rawOpts.glob or null) != null && (rawOpts.glob or false) != false;

      rawTarget =
        rawOpts.target
        or rawOpts.dest
        or rawOpts.destination
        or (
          if kind == "installCompletion" then
            completionTarget
          else if kind == "installService" then
            "${lib.removeSuffix "/" serviceDir}/${unitName}"
          else if kind == "installTmpfiles" then
            "/etc/tmpfiles.d/${confFileName}"
          else if kind == "installSysusers" then
            "/etc/sysusers.d/${confFileName}"
          else if kind == "installDir" || kind == "installLink" then
            if builtins.isString source && lib.hasPrefix "/" source then source else "/${relPath}"
          else if dir != null then
            if hasGlob || (kind == "installFont" && customName == null && fontFamilySub != null) then
              lib.removeSuffix "/" dir
            else
              "${lib.removeSuffix "/" dir}/${entryName}"
          else
            "/${relPath}"
        );

      defaultMode =
        if kind == "installBin" || kind == "installDir" || dir == "/usr/local/bin" || dir == "/usr/bin" || dir == "/bin" || (rawOpts.executable or false) then
          755
        else
          644;
      mode = normalizeMode (rawOpts.mode or defaultMode);
    in
    {
      _kikkoDirective = kind;
      name            = entryName;
      inherit
        source
        text
        relPath
        mode
        shell
        unitName
        isUserService;
      target       = rawTarget;
      linkTarget   = rawOpts.linkTarget or rawOpts.pointsTo or null;
      glob         = rawOpts.glob or null;
      symlinks     = rawOpts.symlinks or true;
      enable       = rawOpts.enable or false;
      start        = rawOpts.start or false;
      user         = rawOpts.user or rawOpts.owner or null;
      group        = rawOpts.group or null;
      extract      = rawOpts.extract or false;
      autoPatchelf = rawOpts.autoPatchelf or false;
      strip        = rawOpts.strip or false;
      compileScdoc = rawOpts.compileScdoc or false;
      patches      = toListOrSingle (rawOpts.patches or rawOpts.patch or []);
      build        = rawOpts.build or rawOpts.transform or null;
      targets      = rawOpts.targets or null;
      __functor    = _self: extraOpts:
        if builtins.isAttrs extraOpts then
          mkInstallDirective (rawOpts // extraOpts)
        else
          throw "Kikko ${kind}: Unexpected extra argument '${toString extraOpts}'.";
    };

  /**
    Constructs either a single provisioning directive or a `_kikkoDirectiveBatch` when `source` is a list of paths.

    # Type

    ```nix
    mkInstallDirective :: AttrSet -> AttrSet
    ```

    # Inputs

    `rawOpts`
    : Directive options with a single `source` path or list of `source` paths.
  */
  mkInstallDirective = rawOpts:
    let
      src = rawOpts.source or rawOpts.src or null;
    in
    if builtins.isList src then
      {
        _kikkoDirectiveBatch = map (s: mkSingleInstallDirective (rawOpts // { source = s; })) src;
        __functor = _self: extraOpts:
          if builtins.isAttrs extraOpts then
            mkInstallDirective (rawOpts // extraOpts)
          else
            throw "Kikko ${rawOpts._directiveKind or "installFile"}: Expected options attribute set after list of sources.";
      }
    else
      mkSingleInstallDirective rawOpts;

  /**
    Creates a curried, `__functor`-callable Chimera `cbuild`-style `install*` directive builder supporting `(installX ./src)`, `(installX ./src { ... })`, `(installX [ ./a ./b ] { ... })`, and `(installX { source = ...; })`.

    # Type

    ```nix
    mkDirectiveBuilder :: String -> AttrSet -> AttrSet
    ```

    # Inputs

    `kind`
    : Directive tag string (e.g. `"installFile"`, `"installBin"`, `"installFont"`).

    `defaultOpts`
    : Default directive options (`mode`, `dir`, `extract`, `compileScdoc`, `symlinks`).
  */
  mkDirectiveBuilder = kind: defaultOpts: {
    _kikkoDirectiveFn = kind;
    __functor = _self: arg1:
      if builtins.isAttrs arg1 && !(lib.isDerivation arg1) && !(arg1 ? __functor) then
        mkInstallDirective (defaultOpts // { _directiveKind = kind; } // arg1)
      else
        {
          _kikkoPartialDirective = true;
          _directiveKind = kind;
          source = arg1;
          inherit defaultOpts;
          __functor = _partialSelf: arg2:
            if builtins.isAttrs arg2 && !(arg2 ? _kikkoDirectiveFn) && !(arg2 ? _kikkoPartialDirective) then
              mkInstallDirective (defaultOpts // { _directiveKind = kind; source = arg1; } // arg2)
            else if builtins.isString arg2 && kind == "installLink" then
              mkInstallDirective (defaultOpts // { _directiveKind = kind; source = arg1; target = toString arg1; linkTarget = arg2; })
            else if builtins.isString arg2 && kind == "installCompletion" then
              mkInstallDirective (defaultOpts // { _directiveKind = kind; source = arg1; shell = arg2; })
            else
              throw "Kikko ${kind}: Expected an options attribute set `{ mode = 644; ... }` as second argument.";
        };
  };

  /**
    Installs one or more regular files (`0644` by default) to an inferred or explicit destination path (`target` or `dir`).

    # Type

    ```nix
    installFile :: (Path | String | [Path] | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installFile ./etc/myapp.conf { mode = 644; }
    ```
  */
  installFile       = mkDirectiveBuilder "installFile"       {};

  /**
    Installs a file or directory tree (`0644`, preserving symlinks by default) into a destination directory (`dir` or `target`).

    # Type

    ```nix
    installFiles :: (Path | String | [Path] | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installFiles ./assets/icons { dir = "/usr/local/share/icons"; }
    ```
  */
  installFiles      = mkDirectiveBuilder "installFiles"      { mode = 644; symlinks = true; };

  /**
    Creates a directory on the target rootfs (`0755` by default) with optional `mode`, `user`, and `group` ownership.

    # Type

    ```nix
    installDir :: (String | Path | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installDir "/var/cache/kikko" { mode = 750; user = "dev"; group = "users"; }
    ```
  */
  installDir        = mkDirectiveBuilder "installDir"        { mode = 755; };

  /**
    Installs one or more executable binaries or scripts (`0755`) into `/usr/local/bin` (or custom `dir`).

    # Type

    ```nix
    installBin :: (Path | String | [Path] | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installBin ./scripts/my-helper.sh
    ```
  */
  installBin        = mkDirectiveBuilder "installBin"        { mode = 755; dir = "/usr/local/bin"; };

  /**
    Installs shared or static libraries (`0644`) into `/usr/local/lib` with optional `{ autoPatchelf = true; }`.

    # Type

    ```nix
    installLib :: (Path | String | [Path] | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installLib ./vendor/libfoo.so { autoPatchelf = true; }
    ```
  */
  installLib        = mkDirectiveBuilder "installLib"        { mode = 644; dir = "/usr/local/lib"; };

  /**
    Installs manual pages (`0644`) into `/usr/local/share/man/man<1..8>`, auto-detecting the section number and compiling `.scd` sources via `scdoc`.

    # Type

    ```nix
    installMan :: (Path | String | [Path] | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installMan ./docs/my-helper.1.scd
    ```
  */
  installMan        = mkDirectiveBuilder "installMan"        { mode = 644; compileScdoc = true; };

  /**
    Installs documentation files (`0644`) into `/usr/local/share/doc`.

    # Type

    ```nix
    installDoc :: (Path | String | [Path] | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installDoc ./docs/README.md
    ```
  */
  installDoc        = mkDirectiveBuilder "installDoc"        { mode = 644; dir = "/usr/local/share/doc"; };

  /**
    Installs configuration files (`0644`) into `/etc` (or custom `dir`, e.g. `{ dir = "/etc/postgresql"; }`).

    # Type

    ```nix
    installConf :: (Path | String | [Path] | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installConf ./files/myapp.conf
    ```
  */
  installConf       = mkDirectiveBuilder "installConf"       { mode = 644; dir = "/etc"; };

  /**
    Installs software license files (`0644`) into `/usr/local/share/licenses`.

    # Type

    ```nix
    installLicense :: (Path | String | [Path] | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installLicense ./LICENSE
    ```
  */
  installLicense    = mkDirectiveBuilder "installLicense"    { mode = 644; dir = "/usr/local/share/licenses"; };

  /**
    Installs font files or unpacks font archives (`.zip`, `.7z`, `.tar.*`) into `/usr/local/share/fonts` (or `/usr/local/share/fonts/<family>`) and refreshes Fontconfig cache.

    # Type

    ```nix
    installFont :: (Path | String | [Path] | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installFont ./fonts/BerkeleyMono.zip { family = "Berkeley Mono"; }
    ```
  */
  installFont       = mkDirectiveBuilder "installFont"       { mode = 644; extract = true; };

  /**
    Creates a symbolic link at `dest` pointing to `linkTarget`.

    # Type

    ```nix
    installLink :: String -> (String | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installLink "/usr/local/bin/vi" "/run/current-system/sw/bin/nvim"
    ```
  */
  installLink       = mkDirectiveBuilder "installLink"       {};

  /**
    Installs a shell completion file into the canonical vendor completion directory for `"bash"`, `"zsh"`, `"fish"`, or `"nushell"`.

    # Type

    ```nix
    installCompletion :: (Path | String) -> (String | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installCompletion ./completions/my-helper.zsh "zsh"
    ```
  */
  installCompletion = mkDirectiveBuilder "installCompletion" { mode = 644; };

  /**
    Installs a systemd system unit (`/etc/systemd/system`) or user unit (`/etc/systemd/user`) and optionally enables/starts it (`{ enable = true; start = true; }`).

    # Type

    ```nix
    installService :: (Path | String | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installService ./services/my-daemon.service { enable = true; }
    ```
  */
  installService    = mkDirectiveBuilder "installService"    { mode = 644; };

  /**
    Installs a `systemd-tmpfiles` configuration file into `/etc/tmpfiles.d/<name>.conf` and invokes `systemd-tmpfiles --create` on activation.

    # Type

    ```nix
    installTmpfiles :: (Path | String | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installTmpfiles ./tmpfiles/myapp.conf
    ```
  */
  installTmpfiles   = mkDirectiveBuilder "installTmpfiles"   { mode = 644; };

  /**
    Installs a `systemd-sysusers` configuration file into `/etc/sysusers.d/<name>.conf` and invokes `systemd-sysusers` on activation.

    # Type

    ```nix
    installSysusers :: (Path | String | AttrSet) -> AttrSet
    ```

    # Examples

    ```nix
    installSysusers ./sysusers/myapp.conf
    ```
  */
  installSysusers   = mkDirectiveBuilder "installSysusers"   { mode = 644; };

  /**
    Normalizes a `provision` list (supporting parenthesized `(installFile ./a { ... })`, unparenthesized flat token sequences, batches, and plain option sets) into flat directive records without `__functor`.

    # Type

    ```nix
    parseProvisionDirectives :: ([AttrSet] | AttrSet) -> [AttrSet]
    ```

    # Inputs

    `rawList`
    : List of provisioning directives (or single directive) from `provision`.
  */
  parseProvisionDirectives = rawList:
    let
      items = if builtins.isList rawList then rawList else [ rawList ];
      len = builtins.length items;
      isDirectiveFn = x: builtins.isAttrs x && (x ? _kikkoDirectiveFn);
      isPartialDirective = x: builtins.isAttrs x && (x ? _kikkoPartialDirective);
      isCompletedDirective = x: builtins.isAttrs x && (x ? _kikkoDirective);
      isDirectiveBatch = x: builtins.isAttrs x && (x ? _kikkoDirectiveBatch);
      isPlainOpts = x:
        builtins.isAttrs x
        && !(lib.isDerivation x)
        && !(isDirectiveFn x)
        && !(isPartialDirective x)
        && !(isCompletedDirective x)
        && !(isDirectiveBatch x);

      unwrapEntry = entry:
        if isDirectiveBatch entry then
          map (d: removeAttrs d [ "__functor" ]) entry._kikkoDirectiveBatch
        else
          [ (removeAttrs entry [ "__functor" ]) ];

      step = idx: acc:
        if idx >= len then
          acc
        else
          let
            cur = builtins.elemAt items idx;
          in
          if isCompletedDirective cur || isDirectiveBatch cur then
            step (idx + 1) (acc ++ (unwrapEntry cur))
          else if isPartialDirective cur then
            if (idx + 1) < len && isPlainOpts (builtins.elemAt items (idx + 1)) then
              step (idx + 2) (acc ++ (unwrapEntry (cur (builtins.elemAt items (idx + 1)))))
            else
              step (idx + 1) (acc ++ (unwrapEntry (cur {})))
          else if isDirectiveFn cur then
            if (idx + 1) >= len then
              throw "Kikko: Directive function '${cur._kikkoDirectiveFn}' at end of `provision` list is missing its path argument."
            else
              let
                arg1 = builtins.elemAt items (idx + 1);
              in
              if isPlainOpts arg1 && ((arg1 ? source) || (arg1 ? src) || (arg1 ? target)) then
                step (idx + 2) (acc ++ (unwrapEntry (cur arg1)))
              else if (idx + 2) < len && (isPlainOpts (builtins.elemAt items (idx + 2)) || builtins.isString (builtins.elemAt items (idx + 2))) then
                step (idx + 3) (acc ++ (unwrapEntry (cur arg1 (builtins.elemAt items (idx + 2)))))
              else
                step (idx + 2) (acc ++ (unwrapEntry (cur arg1 {})))
          else if isPlainOpts cur then
            step (idx + 1) (acc ++ (unwrapEntry (mkInstallDirective cur)))
          else
            throw "Kikko: Unexpected element in `provision` directive list at index ${toString idx}. Expected `installFile ./path/to/file { mode = 644; }`.";
    in
    step 0 [];

  /**
    Removes Kikko's internal metaprogramming keys (`__functor`, `_kikkoVm`, `_kikkoVmGroup`, `_vms`, `_delta`, `mixins`, `template`, `templates`) from a VM dictionary prior to evaluation.

    # Type

    ```nix
    stripInternalAttrs :: AttrSet -> AttrSet
    ```

    # Inputs

    `attrs`
    : Raw or callable VM dictionary.
  */
  stripInternalAttrs = attrs:
    removeAttrs attrs [
      "__functor" "_kikkoVm" "_kikkoVmGroup" "_vms" "_delta" "mixins"
      "template" "templates"
    ];

  /**
    Coerces `null` to `[]`, keeps lists unchanged, and wraps scalar values into a single-element list.

    # Type

    ```nix
    toListOrSingle :: Any -> [Any]
    ```

    # Inputs

    `v`
    : `null`, list, or singleton value.
  */
  toListOrSingle = v:
    if v == null then []
    else if builtins.isList v then v
    else [ v ];

  /**
    Normalizes a single patch entry (a bare `.patch` path, `pkgs.fetchpatch` derivation,
    or `{ patch, name ?, strip ?, flags ? }` attribute set) into a canonical record.

    # Type

    ```nix
    normalizePatchSpec :: (Path | Derivation | String | AttrSet) -> {
      patch :: Path | Derivation | String,
      name :: String,
      strip :: Int,
      flags :: [String],
    }
    ```

    # Inputs

    `p`
    : Patch file path, derivation, or attribute set specifying `patch` plus optional `name`, `strip` (default `1`), and `flags`.
  */
  normalizePatchSpec = p:
    if builtins.isAttrs p && !(lib.isDerivation p) && (p ? patch) then
      {
        patch = p.patch;
        name  = p.name or (builtins.baseNameOf (toString p.patch));
        strip = p.strip or 1;
        flags = p.flags or [];
      }
    else
      {
        patch = p;
        name  =
          if builtins.isPath p || builtins.isString p then
            builtins.baseNameOf (toString p)
          else
            (p.name or "patch");
        strip = 1;
        flags = [];
      };

  /**
    Applies one or more patches to a Nixpkgs derivation via `overrideAttrs`, appending
    standard `-p1` patches to `old.patches` (`patchPhase`) and custom `strip`/`flags`
    patches to `old.postPatch`, while recording `_kikkoAppliedPatches` in `passthru`
    for content-addressed `profileKey` hashing.

    # Type

    ```nix
    applyPatchesToPkg :: Package -> (Path | Derivation | AttrSet | [Any]) -> Package
    ```

    # Inputs

    `pkg`
    : Target Nixpkgs derivation supporting `overrideAttrs`.

    `rawPatches`
    : Single patch or list of patches (`./patches/fix.patch`, `fetchpatch`, or `{ patch, strip, flags }`).
  */
  applyPatchesToPkg = pkg: rawPatches:
    let
      specs = map normalizePatchSpec (lib.flatten (toListOrSingle rawPatches));
      standardPatches = map (s: s.patch) (builtins.filter (s: s.strip == 1 && s.flags == []) specs);
      customPatches   = builtins.filter (s: s.strip != 1 || s.flags != []) specs;
      customPostPatch = lib.concatMapStringsSep "\n" (s:
        "patch --batch --forward -p${toString s.strip} ${lib.escapeShellArgs s.flags} < \"${s.patch}\""
      ) customPatches;
    in
    if specs == [] then
      pkg
    else if !(builtins.isAttrs pkg && (pkg ? overrideAttrs)) then
      throw "Kikko patchPkg: Target package '${pkg.name or (toString pkg)}' does not support `overrideAttrs`."
    else
      pkg.overrideAttrs (old:
        (lib.optionalAttrs (standardPatches != []) {
          patches = (old.patches or []) ++ standardPatches;
        })
        // (lib.optionalAttrs (customPatches != []) {
          postPatch =
            (if (old.postPatch or "") != "" then "${old.postPatch}\n" else "")
            + customPostPatch;
        })
        // {
          passthru = (old.passthru or {}) // {
            _kikkoAppliedPatches = ((old.passthru or {})._kikkoAppliedPatches or []) ++ specs;
          };
        }
      );

  /**
    Void/Nix shorthand combinator patching a package in `extraPackages` without
    manual `overrideAttrs` boilerplate. Accepts a `pkgs` attribute path string
    (e.g. `"httpx"` or `"python3Packages.httpx"`), a `pkgs -> Package` function,
    or a concrete derivation, plus a single patch or list of patches.

    # Type

    ```nix
    patchPkg :: (String | Package | (AttrSet -> Package)) -> (Path | Derivation | AttrSet | [Any]) -> (Package | AttrSet)
    ```

    # Inputs

    `pkgTarget`
    : Package attribute path string in `pkgs` (evaluated lazily), `pkgs -> Package` function, or derivation.

    `rawPatches`
    : Single patch path/spec or list of patches (e.g. `./patches/0001-custom-pool.patch`).

    # Examples

    ```nix
    extraPackages = with vmLib; [
      (patchPkg "httpx" ./patches/0001-custom-pool.patch)
      (patchPkg "ripgrep" [ ./patches/pcre2.patch ./patches/preto-ansi.patch ])
    ];
    ```
  */
  patchPkg = pkgTarget: rawPatches:
    let
      specs = map normalizePatchSpec (lib.flatten (toListOrSingle rawPatches));
    in
    if builtins.isString pkgTarget then
      {
        _kikkoPatchedPkg = true;
        pkgAttr          = pkgTarget;
        patches          = specs;
        __functor        = _self: pkgsArg:
          let
            targetDrv = lib.attrByPath (lib.splitString "." pkgTarget)
              (throw "Kikko patchPkg: Package '${pkgTarget}' not found in pkgs.")
              pkgsArg;
          in
          applyPatchesToPkg targetDrv specs;
      }
    else if lib.isFunction pkgTarget then
      {
        _kikkoPatchedPkg = true;
        pkgAttr          = "fn-pkg";
        patches          = specs;
        __functor        = _self: pkgsArg:
          applyPatchesToPkg (pkgTarget pkgsArg) specs;
      }
    else
      applyPatchesToPkg pkgTarget specs;

  /**
    Additively merges two `packagePatches` attribute sets per package key, concatenating
    patch lists while allowing an explicit `[]` or `null` in `overMap` to clear inherited patches.

    # Type

    ```nix
    mergePackagePatches :: AttrSet -> AttrSet -> AttrSet
    ```

    # Inputs

    `baseMap`
    : Base `packagePatches` attribute set.

    `overMap`
    : Override `packagePatches` attribute set.
  */
  mergePackagePatches = baseMap: overMap:
    let
      allKeys = lib.unique ((builtins.attrNames baseMap) ++ (builtins.attrNames overMap));
    in
    builtins.foldl' (acc: k:
      let
        hasOver = overMap ? ${k};
        overVal = overMap.${k} or null;
        mergedList =
          if hasOver && (overVal == null || overVal == []) then
            []
          else
            (lib.flatten (toListOrSingle (baseMap.${k} or [])))
            ++ (lib.flatten (toListOrSingle (if hasOver then overVal else [])));
      in
      if mergedList == [] then acc
      else acc // { ${k} = mergedList; }
    ) {} allKeys;

  /**
    Updates a nested attribute path in `attrSet` using shallow `//` updates at each
    level so leaf Nix derivations are replaced cleanly without `lib.recursiveUpdate`
    merging internal derivation attributes.

    # Type

    ```nix
    updateAttrByPath :: [String] -> (Any -> Any) -> AttrSet -> AttrSet
    ```
  */
  updateAttrByPath = pathParts: fn: attrSet:
    let
      headPart  = builtins.head pathParts;
      tailParts = builtins.tail pathParts;
      curVal    = attrSet.${headPart} or (throw "Kikko packagePatches: Attribute '${headPart}' not found.");
    in
    if tailParts == [] then
      attrSet // { ${headPart} = fn curVal; }
    else
      attrSet // { ${headPart} = updateAttrByPath tailParts fn curVal; };

  /**
    Compiles a declarative `packagePatches` attribute set (`{ httpx = [ ./patches/fix.patch ]; "python3Packages.uvicorn" = ./patches/uds.patch; }`)
    into a Nixpkgs overlay (`final: prev: ...`), using `overrideScope` automatically
    on scoped package sets (`python3Packages`, `luaPackages`, `perlPackages`, etc.)
    and `updateAttrByPath` on plain nested sets (`vimPlugins`, etc.).

    # Type

    ```nix
    mkPackagePatchesOverlay :: AttrSet -> (AttrSet -> AttrSet -> AttrSet)
    ```

    # Inputs

    `patchMap`
    : Mapping from top-level or dotted `pkgs` attribute names to a patch or list of patches.

    # Examples

    ```nix
    pkgs.extend (vmLib.mkPackagePatchesOverlay {
      waypipe = ./patches/vsock-keepalive.patch;
    })
    ```
  */
  mkPackagePatchesOverlay = patchMap:
    final: prev:
      let
        activePatchMap = lib.filterAttrs (_k: v: (lib.flatten (toListOrSingle v)) != []) patchMap;
        groupedByTop = builtins.foldl' (acc: fullKey:
          let
            parts  = lib.splitString "." fullKey;
            topKey = builtins.head parts;
            subKey = lib.concatStringsSep "." (builtins.tail parts);
            entry  = { inherit fullKey parts subKey; patches = activePatchMap.${fullKey}; };
          in
          acc // { ${topKey} = (acc.${topKey} or []) ++ [ entry ]; }
        ) {} (builtins.attrNames activePatchMap);
        pythonDirectEntries = builtins.filter (e: e.subKey == "") (groupedByTop.python3 or []);
        pythonPkgsEntries   = builtins.filter (e: e.subKey != "" && builtins.length e.parts == 2) (groupedByTop.python3Packages or []);
        pythonOverride =
          lib.optionalAttrs (pythonPkgsEntries != [] && (prev ? python3) && (prev.python3 ? override)) (
            let
              basePython =
                builtins.foldl' (cur: e: applyPatchesToPkg cur e.patches) prev.python3 pythonDirectEntries;
              kikkoPyOverrides = _pyFinal: pyPrev:
                builtins.listToAttrs (map (e: {
                  name  = e.subKey;
                  value = applyPatchesToPkg
                    (pyPrev.${e.subKey} or (throw "Kikko packagePatches: Package '${e.fullKey}' not found in pkgs.python3Packages."))
                    e.patches;
                }) pythonPkgsEntries);
            in
            {
              python3 = basePython.override (old: {
                packageOverrides =
                  let
                    prevOv = old.packageOverrides or (prev.python3.packageOverrides or (_: _: {}));
                  in
                  if lib ? composeExtensions then
                    lib.composeExtensions prevOv kikkoPyOverrides
                  else
                    (pyFinal: pyPrev:
                      let a = prevOv pyFinal pyPrev; in
                      a // kikkoPyOverrides pyFinal (pyPrev // a));
              });
              python3Packages = final.python3.pkgs;
            }
          );
        otherGroups =
          if pythonOverride != {} then removeAttrs groupedByTop [ "python3Packages" "python3" ] else groupedByTop;
      in
      pythonOverride
      // lib.mapAttrs (topKey: entries:
        let
          directEntries = builtins.filter (e: e.subKey == "") entries;
          nestedEntries = builtins.filter (e: e.subKey != "") entries;
          baseTopVal    = prev.${topKey} or (throw "Kikko packagePatches: Top-level attribute '${topKey}' not found in pkgs.");
          patchedTop    =
            builtins.foldl' (cur: e: applyPatchesToPkg cur e.patches) baseTopVal directEntries;
        in
        if nestedEntries == [] then
          patchedTop
        else if builtins.isAttrs patchedTop && (patchedTop ? overrideScope) && builtins.all (e: builtins.length e.parts == 2) nestedEntries then
          patchedTop.overrideScope (_subFinal: subPrev:
            builtins.listToAttrs (map (e: {
              name  = e.subKey;
              value = applyPatchesToPkg
                (subPrev.${e.subKey} or (throw "Kikko packagePatches: Package '${e.fullKey}' not found in pkgs.${topKey}."))
                e.patches;
            }) nestedEntries)
          )
        else if builtins.isAttrs patchedTop then
          builtins.foldl' (curSet: e:
            updateAttrByPath (builtins.tail e.parts) (origPkg: applyPatchesToPkg origPkg e.patches) curSet
          ) patchedTop nestedEntries
        else
          throw "Kikko packagePatches: Cannot patch nested attribute under non-attrset '${topKey}'."
      ) otherGroups;

  /**
    Normalizes a list (or single item) of kernel patches—accepting bare `.patch`
    paths/derivations (`./patches/0001-vsock.patch`) as well as full NixOS
    `{ name ?, patch, extraStructuredConfig ?, extraConfig ? }` attribute sets—into
    canonical `boot.kernelPatches` records.

    # Type

    ```nix
    normalizeKernelPatches :: (Path | Derivation | AttrSet | [Any]) -> [{ name :: String, patch :: Path | Derivation, ... }]
    ```

    # Inputs

    `rawKernelPatches`
    : Single kernel patch path/record or list of kernel patches.
  */
  normalizeKernelPatches = rawKernelPatches:
    map (kp:
      if builtins.isAttrs kp && !(lib.isDerivation kp) && (kp ? patch) then
        kp // {
          name = kp.name or (builtins.baseNameOf (toString kp.patch));
        }
      else
        {
          name  =
            if builtins.isPath kp || builtins.isString kp then
              builtins.baseNameOf (toString kp)
            else
              (kp.name or "kernel-patch");
          patch = kp;
        }
    ) (lib.flatten (toListOrSingle rawKernelPatches));

  # Deep-merge two pure-Nix VM dictionaries, concatenating list-valued extension fields
  /**
    Deep-merges `override` onto `base` via `lib.recursiveUpdate` while concatenating list/map/script extension fields (`extraPackages`, `packagePatches`, `provision`, `kernelPatches`, `extraKernelParams`, `extraShares`, `bootScript`, `userInitScript`) and stripping internal functor metadata.

    # Type

    ```nix
    mergeVmDicts :: AttrSet -> AttrSet -> AttrSet
    ```

    # Inputs

    `base`
    : Base VM specification dictionary.

    `override`
    : Partial override, mixin, or template dictionary.

    # Examples

    ```nix
    mergeVmDicts defaultVmDict { diskSizeGiB = 128; languages.rust = true; }
    ```
  */
  mergeVmDicts = base: override:
    let
      cleanBase = stripInternalAttrs base;
      cleanOver = stripInternalAttrs override;
      concatListField = field:
        (toListOrSingle (cleanBase.${field} or [])) ++ (toListOrSingle (cleanOver.${field} or []));
      mergedExtraPackages     = concatListField "extraPackages";
      mergedPackagePatches    = mergePackagePatches (cleanBase.packagePatches or {}) (cleanOver.packagePatches or {});
      mergedProvision         = (parseProvisionDirectives (cleanBase.provision or [])) ++ (parseProvisionDirectives (cleanOver.provision or []));
      mergedKernelPatches     = concatListField "kernelPatches";
      mergedExtraKernelParams = concatListField "extraKernelParams";
      mergedExtraShares       = concatListField "extraShares";
      mergedForwardPorts      =
        (toListOrSingle ((cleanBase.network or {}).forwardPorts or []))
        ++ (toListOrSingle ((cleanOver.network or {}).forwardPorts or []));
      mergedDevPreviewPorts   = lib.unique (
        (toListOrSingle ((cleanBase.network or {}).devPreviewPorts or []))
        ++ (toListOrSingle ((cleanOver.network or {}).devPreviewPorts or []))
      );
      mergedHwUsb = lib.unique (
        (toListOrSingle ((cleanBase.hardware or {}).usb or []))
        ++ (toListOrSingle ((cleanOver.hardware or {}).usb or []))
      );
      mergedHwSerial = lib.unique (
        (toListOrSingle ((cleanBase.hardware or {}).serial or []))
        ++ (toListOrSingle ((cleanOver.hardware or {}).serial or []))
      );
      mergedHwVfioPci = lib.unique (
        (toListOrSingle ((cleanBase.hardware or {}).vfioPci or []))
        ++ (toListOrSingle ((cleanOver.hardware or {}).vfioPci or []))
      );
      mergedBootScript =
        lib.concatStringsSep "\n" (builtins.filter (s: s != "") [ (cleanBase.bootScript or "") (cleanOver.bootScript or "") ]);
      mergedUserInitScript =
        lib.concatStringsSep "\n" (builtins.filter (s: s != "") [ (cleanBase.userInitScript or "") (cleanOver.userInitScript or "") ]);
      cleanedForRecursive =
        let
          rawClean = removeAttrs cleanOver [ "packagePatches" ];
        in
        if rawClean ? lsp && builtins.isAttrs rawClean.lsp then
          rawClean // { lsp = promoteLspDelta rawClean.lsp; }
        else
          rawClean;
      baseWithoutPatches  =
        let
          rawBase = removeAttrs cleanBase [ "packagePatches" ];
        in
        if rawBase ? lsp && builtins.isAttrs rawBase.lsp then
          rawBase // { lsp = promoteLspDelta rawBase.lsp; }
        else
          rawBase;
      baseMerged          = lib.recursiveUpdate baseWithoutPatches cleanedForRecursive;
    in
    baseMerged
    // (lib.optionalAttrs ((cleanBase ? packagePatches) || (cleanOver ? packagePatches) || (mergedPackagePatches != {})) {
      packagePatches  = mergedPackagePatches;
    })
    // (lib.optionalAttrs (mergedExtraPackages != [])     { extraPackages     = mergedExtraPackages; })
    // (lib.optionalAttrs (mergedProvision != [])         { provision         = mergedProvision; })
    // (lib.optionalAttrs (mergedKernelPatches != [])     { kernelPatches     = mergedKernelPatches; })
    // (lib.optionalAttrs (mergedExtraKernelParams != []) { extraKernelParams = lib.unique mergedExtraKernelParams; })
    // (lib.optionalAttrs (mergedExtraShares != [])       { extraShares       = mergedExtraShares; })
    // (lib.optionalAttrs (mergedForwardPorts != [] || mergedDevPreviewPorts != []) {
      network =
        (baseMerged.network or {})
        // lib.optionalAttrs (mergedForwardPorts != []) { forwardPorts = mergedForwardPorts; }
        // lib.optionalAttrs (mergedDevPreviewPorts != []) { devPreviewPorts = mergedDevPreviewPorts; };
    })
    // (lib.optionalAttrs (mergedHwUsb != [] || mergedHwSerial != [] || mergedHwVfioPci != []) {
      hardware =
        (baseMerged.hardware or {})
        // {
          usb     = mergedHwUsb;
          serial  = mergedHwSerial;
          vfioPci = mergedHwVfioPci;
        };
    })
    // (lib.optionalAttrs (mergedBootScript != "")        { bootScript        = mergedBootScript; })
    // (lib.optionalAttrs (mergedUserInitScript != "")    { userInitScript    = mergedUserInitScript; });

  # Fold a list of partial/mixin dictionaries onto an initial dictionary
  /**
    Left-folds a nested or flat list of mixin/delta dictionaries onto `base` using `mergeVmDicts`, automatically extracting `_delta` when an item is a callable `mkVm` definition.

    # Type

    ```nix
    combineDicts :: AttrSet -> [AttrSet] -> AttrSet
    ```

    # Inputs

    `base`
    : Starting VM dictionary (e.g. `{}` or `defaultVmDict`).

    `dictList`
    : List (or nested lists) of partial VM dictionaries, mixins, or callable VM definitions.
  */
  combineDicts = base: dictList:
    builtins.foldl' (
      acc: item:
        let
          delta = if item ? _delta then item._delta else item;
        in
        mergeVmDicts acc delta
    ) base (lib.flatten dictList);

  # Expand any `mixins = [ ... ];`, `template = ...;`, or `templates = [ ... ];` inside a dictionary
  /**
    Expands inline `mixins`, `template`, and `templates` attributes inside `spec` by merging them underneath `spec`'s remaining fields.

    # Type

    ```nix
    resolveMixinsAttr :: AttrSet -> AttrSet
    ```

    # Inputs

    `spec`
    : VM specification dictionary optionally containing `mixins`, `template`, or `templates`.
  */
  resolveMixinsAttr = spec:
    let
      mixinList =
        (if spec ? mixins && builtins.isList spec.mixins then spec.mixins else [])
        ++ (if spec ? template then (if builtins.isList spec.template then spec.template else [ spec.template ]) else [])
        ++ (if spec ? templates && builtins.isList spec.templates then spec.templates else []);
      cleaned = removeAttrs spec [ "mixins" "template" "templates" ];
    in
    if mixinList != [] then
      combineDicts {} (mixinList ++ [ cleaned ])
    else
      cleaned;

  # ---------------------------------------------------------------------------
  # Callable Pure-Nix VM Dictionary Wrapper (`mkVm`)
  # ---------------------------------------------------------------------------
  # Supports juxtaposition with:
  #   - A list of explicit sub-names (`[ "alpha" "bravo" ]` / `[ "client" "server" ]`)
  #     to clone the VM across dotted namespace keys (`<key>.alpha`, `<key>.bravo`)
  #   - `vmTemplate`, an override dictionary `{ ... }`, or another `guests.<name>`
  #   - A list of additive mixin attribute sets (`[ mixins.rust mixins.gui ]`)
  /**
    Wraps a `base` VM dictionary and additive `delta` into a callable `__functor` Guest VM definition that can be juxtaposed with explicit instance sub-name lists (`[ "alpha" "bravo" ]`), `vmTemplate`, mixins, override attribute sets, or other `guests.<name>` definitions in any order.

    # Type

    ```nix
    mkVm :: { base ? AttrSet, delta ? AttrSet } -> AttrSet
    ```

    # Inputs

    `base`
    : Base VM specification dictionary (defaults to `defaultVmDict`).

    `delta`
    : Partial override dictionary stored separately as `_delta` for additive chaining.

    # Examples

    ```nix
    (mkVm { delta = { name = "rust"; languages.rust = true; }; }) [ "work" "agent" ]
    ```
  */
  mkVm =
    { base ? defaultVmDict
    , delta ? {}
    }:
    let
      resolvedDelta = resolveMixinsAttr delta;
      effectiveName = resolvedDelta.name or base.name or "sandbox";
      fullSpec = mergeVmDicts base (resolvedDelta // {
        name        = effectiveName;
        description = resolvedDelta.description or base.description or "Kikko Sandbox VM (${effectiveName})";
      });

      callable = fullSpec // {
        _kikkoVm = true;
        _delta   = resolvedDelta;

        __functor = _self: arg:
          if builtins.isInt arg then
            throw "kikkoVars.vms: Numeric VM multiplication (`guests.<name> ${toString arg}`) is not supported. Pass an explicit list of instance names instead, e.g. `sandbox = guests.sandbox [ \"alpha\" \"bravo\" ];` (expanding to `sandbox.alpha`, `sandbox.bravo`)."
          else if builtins.isString arg then
            mkVm { inherit base; delta = resolvedDelta // { name = arg; }; }
          else if builtins.isList arg then
            if arg != [] && builtins.all builtins.isString arg then
              mkVm { inherit base; delta = resolvedDelta // { instances = arg; }; }
            else if builtins.all (x: builtins.isAttrs x || builtins.isList x) arg then
              mkVm { inherit base; delta = combineDicts resolvedDelta arg; }
            else
              throw "kikkoVars.vms: List passed to Guest VM definition must be either a non-empty list of instance name strings (`[ \"alpha\" \"bravo\" ]`) or a list of mixin attribute sets."
          else if builtins.isAttrs arg then
            let
              argDelta =
                if arg ? _delta then
                  removeAttrs arg._delta [ "name" "description" "instances" ]
                else
                  resolveMixinsAttr arg;
            in
            mkVm { inherit base; delta = mergeVmDicts resolvedDelta argDelta; }
          else
            throw "kikkoVars.vms: Guest VM definition called with unsupported argument type (${builtins.typeOf arg}). Expected a list of instance names (`[ \"alpha\" \"bravo\" ]`), vmTemplate, mixin list, or dictionary.";
      };
    in
    callable;

  # ---------------------------------------------------------------------------
  # Multi-VM Group ("Metapackage + Subpackages") Combinator (`vmLib.group`)
  # ---------------------------------------------------------------------------
  # Allows a single `./guests/<name>/default.nix` directory to define multiple
  # VMs that work together in unison (`vms = { db = ...; worker = ...; }`) while also
  # exposing each individual VM as an attribute (`guests.<name>.db`, `guests.<name>.worker`):
  #   - `pair = guests.my-pair;`                      -> deploys `pair.db` + `pair.worker`
  #   - `pair = guests.my-pair [ "staging" "prod" ];` -> deploys `pair.staging.db` .. `pair.prod.worker`
  #   - `pair = guests.my-pair vmTemplate;`           -> applies `vmTemplate` to every VM in the group
  #   - `db   = guests.my-pair.db;`                   -> deploys only `db`
  /**
    Constructs a callable multi-VM unison group (`_kikkoVmGroup`) bundling multiple named VMs that deploy together under a shared dotted namespace while exposing individual members as sub-attributes.

    # Type

    ```nix
    mkVmGroup :: (AttrSet | [AttrSet]) -> AttrSet
    ```

    # Inputs

    `spec`
    : Attribute set `{ vms = { db = ...; worker = ...; }; ... }` or list of member VM definitions.

    # Examples

    ```nix
    vmLib.group { vms = { inherit db worker; }; inherit db worker; }
    ```
  */
  mkVmGroup = spec:
    let
      rawVms =
        if builtins.isList spec then spec
        else if builtins.isAttrs (spec.vms or []) then
          lib.mapAttrsToList (
            k: v: if v ? __functor then v { name = k; } else ({ name = k; } // v)
          ) spec.vms
        else
          (spec.vms or []);
      instances = if builtins.isAttrs spec then (spec.instances or null) else null;
      extraSubAttrs =
        if builtins.isAttrs spec then
          removeAttrs spec [ "vms" "instances" "_kikkoVmGroup" "_vms" "__functor" ]
        else
          {};
      applyToMembers = arg:
        map (v: if v ? __functor then v arg else mergeVmDicts v arg) rawVms;
    in
    extraSubAttrs // {
      _kikkoVmGroup = true;
      _vms          = rawVms;
    } // (lib.optionalAttrs (instances != null) { inherit instances; }) // {
      __functor = _self: arg:
        if builtins.isInt arg then
          throw "kikkoVars.vms: Numeric VM group multiplication is not supported. Pass an explicit list of instance names instead, e.g. `cluster = guests.my-pair [ \"staging\" \"prod\" ];`."
        else if builtins.isList arg && arg != [] && builtins.all builtins.isString arg then
          mkVmGroup (extraSubAttrs // { vms = rawVms; instances = arg; })
        else if builtins.isAttrs arg || builtins.isList arg then
          mkVmGroup (extraSubAttrs // { vms = applyToMembers arg; } // (lib.optionalAttrs (instances != null) { inherit instances; }))
        else
          throw "kikkoVars.vms: VM group called with unsupported argument type (${builtins.typeOf arg}).";
    };

  # ---------------------------------------------------------------------------
  # Normalization & Content-Addressed Profile Deduplication Engine
  # ---------------------------------------------------------------------------
  # ---------------------------------------------------------------------------
  # Deterministic Hash-to-Integer Allocator (`allocateHashOffsets`)
  # ---------------------------------------------------------------------------
  # Derives collision-free integers for Linux kernel interfaces (`vhost-vsock`
  # `guest-cid` / port and `bcachefs` project quota `projid`) directly from each
  # VM's explicit string ID rather than positional list indices.
  /**
    Lookup table mapping ASCII hexadecimal characters (`0`..`9`, `a`..`f`, `A`..`F`) to integer values `0`..`15`.

    # Type

    ```nix
    hexDigitVal :: AttrSet
    ```
  */
  hexDigitVal = {
    "0" = 0;  "1" = 1;  "2" = 2;  "3" = 3;
    "4" = 4;  "5" = 5;  "6" = 6;  "7" = 7;
    "8" = 8;  "9" = 9;  "a" = 10; "b" = 11;
    "c" = 12; "d" = 13; "e" = 14; "f" = 15;
    "A" = 10; "B" = 11; "C" = 12; "D" = 13;
    "E" = 14; "F" = 15;
  };

  /**
    Converts a hexadecimal string prefix into a non-negative Nix integer.

    # Type

    ```nix
    hexPrefixToInt :: String -> Int
    ```

    # Inputs

    `hexStr`
    : Hexadecimal string (e.g. a 6-character SHA-256 prefix).
  */
  hexPrefixToInt = hexStr:
    builtins.foldl' (acc: ch: acc * 16 + (hexDigitVal.${ch} or 0)) 0 (lib.stringToCharacters hexStr);

  /**
    Deterministically allocates collision-free integer offsets in `0 .. (modulus - 1)` for `ids` via SHA-256 hashing (`"${namespace}:${id}"`) with linear probing, keeping `vhost-vsock` CIDs/ports and `bcachefs` project IDs stable across fleet edits.

    # Type

    ```nix
    allocateHashOffsets :: { namespace ? String, modulus ? Int, ids :: [String] } -> AttrSet
    ```

    # Inputs

    `namespace`
    : Domain-separation prefix for SHA-256 hashing (defaults to `"kikko-vm"`).

    `modulus`
    : Size of the integer offset ring (defaults to `50000`).

    `ids`
    : Ordered list of unique VM or App VM string identifiers.

    # Examples

    ```nix
    allocateHashOffsets { ids = [ "sandbox.alpha" "win" ]; }
    ```
  */
  allocateHashOffsets =
    { namespace ? "kikko-vm"
    , modulus ? 50000
    , ids
    }:
    let
      probe = usedSet: candidate:
        let
          wrapped = lib.mod candidate modulus;
          k = toString wrapped;
        in
        if !(usedSet ? ${k}) then wrapped
        else probe usedSet (wrapped + 1);

      step = state: id:
        let
          h6 = builtins.substring 0 6 (builtins.hashString "sha256" "${namespace}:${id}");
          initial = lib.mod (hexPrefixToInt h6) modulus;
          chosen = probe state.used initial;
        in
        {
          used = state.used // { ${toString chosen} = true; };
          byId = state.byId // { ${id} = chosen; };
        };
    in
    (builtins.foldl' step { used = {}; byId = {}; } ids).byId;

  /**
    Validates that `key` is a well-formed VM identifier composed of one or more `.`-delimited alphanumeric/hyphen/underscore segments (`[a-zA-Z0-9][a-zA-Z0-9_-]*`).

    # Type

    ```nix
    isValidVmKey :: String -> Bool
    ```

    # Inputs

    `key`
    : Candidate VM or namespace identifier string.
  */
  isValidVmKey = key:
    (builtins.match "^[a-zA-Z0-9][a-zA-Z0-9_-]*(\\.[a-zA-Z0-9][a-zA-Z0-9_-]*)*$" key) != null;

  /**
    Exhaustive list of valid top-level VM specification schema keys used to distinguish a single VM dictionary from a nested namespace of VMs.

    # Type

    ```nix
    knownVmSchemaKeys :: [String]
    ```
  */
  knownVmSchemaKeys = lib.unique (
    (builtins.attrNames defaultVmDict)
    ++ [
      "instances"
      "mixins"
      "template"
      "templates"
      "appCommand"
      "desktopName"
    ]
  );

  /**
    Expands, validates, and normalizes `vmsInput` into ordered VM records enriched with explicit `id`, `groupKey`, hash-derived `guestCid`/`vsockPort`/`projId`, parsed `provision` directives, and a 16-character content-addressed `profileKey` for SquashFS deduplication.

    # Type

    ```nix
    normalizeFleet :: { vmsInput :: AttrSet | String | [AttrSet], baseVmDict ? AttrSet, rootfs ? AttrSet | null, presets ? AttrSet, roles ? AttrSet } -> [AttrSet]
    ```

    # Inputs

    `vmsInput`
    : User fleet attribute set (`{ <name> = <spec>; }`), preset/role string, or list of singleton VM dicts.

    `baseVmDict`
    : Baseline VM specification merged beneath every VM (defaults to `defaultVmDict`).

    `rootfs`
    : Optional `kikkoVars.rootfs` routing config factored into `profileKey`.

    `presets`
    : Map of named fleet presets (`solo`, `lazy`, `classic`, etc.).

    `roles`
    : Map of named Guest VM role definitions (`sandbox`, `systems`, etc.).

    `vmUserPrefix`
    : POSIX username prefix for isolated per-VM hypervisor accounts (`<vmUserPrefix><vmUid>`, default `"kikko-vm-"`).
  */
  normalizeFleet =
    { vmsInput
    , baseVmDict ? defaultVmDict
    , rootfs ? null
    , presets ? {}
    , roles ? {}
    , allowAppVmBackends ? false
    , allowEmpty ? false
    , defaultSerialConsole ? true
    , defaultGitPager ? "delta"
    , fallbackStockKernels ? false
    , fallbackBinaryFriendly ? false
    , vmUserPrefix ? "kikko-vm-"
    }:
    let
      resolvedInput =
        if builtins.isString vmsInput then
          presets.${vmsInput} or {
            ${vmsInput} = roles.${vmsInput} or (throw "kikkoVars.vms: Unknown preset or VM '${vmsInput}'.");
          }
        else if builtins.isAttrs vmsInput && ((vmsInput._kikkoVm or false) || (vmsInput._kikkoVmGroup or false)) then
          { ${vmsInput.name or "sandbox"} = vmsInput; }
        else
          vmsInput;

      # Distinguish a nested namespace `{ alpha = guests.sandbox; bravo = ...; }`
      # from a single plain VM specification dictionary `{ diskSizeGiB = 128; ... }`.
      isNamespaceAttrset = key: entry:
        let
          keys = builtins.attrNames entry;
          vals = builtins.attrValues entry;
          hasCallableVmChild = lib.any (v: builtins.isAttrs v && ((v._kikkoVm or false) || (v._kikkoVmGroup or false))) vals;
          allKeysKnownSchema = builtins.all (k: builtins.elem k knownVmSchemaKeys) keys;
          noKeysKnownSchema  = builtins.all (k: !(builtins.elem k knownVmSchemaKeys)) keys;
          allValsAttrs       = builtins.all builtins.isAttrs vals;
        in
        if (entry._kikkoVm or false) || (entry._kikkoVmGroup or false) then
          false
        else if keys == [] then
          false
        else if hasCallableVmChild then
          true
        else if allKeysKnownSchema then
          false
        else if noKeysKnownSchema && allValsAttrs then
          true
        else
          let
            unknownKeys = builtins.filter (k: !(builtins.elem k knownVmSchemaKeys)) keys;
          in
          throw "kikkoVars.vms.${key}: Unknown VM attribute(s) ${builtins.toJSON unknownKeys}. Expected valid VM schema fields or a nested namespace of VMs (`{ alpha = guests.sandbox; ... }`).";

      # Expand a named attribute-set entry `key = entry;` into `{ id, groupKey, spec }` records:
      #   - Singleton: `win = guests.windows-dev;` -> `win`
      #   - Named clone list: `sandbox = guests.sandbox [ "client" "server" ];` -> `sandbox.client`, `sandbox.server`
      #   - Nested attrset: `sandbox.client = ...; sandbox.server = ...;` -> `sandbox.client`, `sandbox.server`
      expandKeyedEntryWithRoot = rootGroup: key: entry:
        let
          _check =
            if !(isValidVmKey key) then
              throw "kikkoVars.vms: Invalid VM key '${key}'. Dot-separated segments must match [a-zA-Z0-9][a-zA-Z0-9_-]*."
            else if !builtins.isAttrs entry then
              throw "kikkoVars.vms.${key}: Expected a VM dictionary (`{ ... }`), `guests.<name>`, or nested VM namespace, got ${builtins.typeOf entry}."
            else null;
        in
        if builtins.seq _check (isNamespaceAttrset key entry) then
          lib.concatMap (subKey: expandKeyedEntryWithRoot rootGroup "${key}.${subKey}" entry.${subKey}) (builtins.attrNames entry)
        else if (entry._kikkoVmGroup or false) then
          let
            groupInstances = entry.instances or null;
            subVms = entry._vms or [];
            mkMemberBaseId = prefix: sub:
              let
                subName = lib.removePrefix "${rootGroup}-" (lib.removePrefix "${rootGroup}." (sub.name or "vm"));
                fullId = "${prefix}.${subName}";
              in
              if !(isValidVmKey fullId) then
                throw "kikkoVars.vms.${key}: Invalid group member ID '${fullId}'."
              else
                fullId;
            prefixes =
              if groupInstances == null then [ key ]
              else map (inst: "${key}.${inst}") groupInstances;
          in
          lib.concatMap (prefix:
            lib.concatMap (sub:
              let
                rawSub = stripInternalAttrs (resolveMixinsAttr sub);
                subInstances = rawSub.instances or null;
                subSpec = removeAttrs rawSub [ "instances" ];
                subBaseId = mkMemberBaseId prefix subSpec;
              in
              if subInstances == null then
                [ { id = subBaseId; groupKey = rootGroup; spec = subSpec // { name = subSpec.name or subBaseId; }; } ]
              else
                map (inst:
                  let fullId = "${subBaseId}.${inst}"; in
                  if !(isValidVmKey fullId) then
                    throw "kikkoVars.vms.${key}: Invalid VM instance ID '${fullId}'."
                  else {
                    id = fullId;
                    groupKey = rootGroup;
                    spec = subSpec // { name = subSpec.name or subBaseId; };
                  }
                ) subInstances
            ) subVms
          ) prefixes
        else
          let
            rawSpec = stripInternalAttrs (resolveMixinsAttr entry);
            instances = rawSpec.instances or null;
            spec = removeAttrs rawSpec [ "instances" ];
            roleName = entry.name or spec.name or rootGroup;
            specWithRole = spec // { name = roleName; };
          in
          if instances == null then
            [ { id = key; groupKey = rootGroup; spec = specWithRole; } ]
          else if !builtins.isList instances || !(builtins.all builtins.isString instances) then
            throw "kikkoVars.vms.${key}: `instances` must be a list of explicit sub-name strings, e.g. `[ \"alpha\" \"bravo\" ]`."
          else
            map (subName:
              let fullId = "${key}.${subName}"; in
              if !(isValidVmKey fullId) then
                throw "kikkoVars.vms.${key}: Invalid instance sub-name '${subName}' in '${fullId}'. Segments must match [a-zA-Z0-9][a-zA-Z0-9_-]*."
              else {
                id = fullId;
                groupKey = rootGroup;
                spec = specWithRole;
              }
            ) instances;

      expandKeyedEntry = key: entry:
        expandKeyedEntryWithRoot key key entry;

      # Also accept a list of singleton VMs (e.g. `appVms = [ guests.app-firefox ... ]`) keyed by `spec.name`
      expandListInput = rawList:
        let
          flattenEntry = item:
            if !builtins.isAttrs item then
              throw "kikkoVars.vms: Every element must be a VM dictionary (`{ ... }`) or VM group."
            else if (item._kikkoVmGroup or false) then
              let
                grpInstances = item.instances or null;
                members      = item._vms or [];
              in
              if grpInstances == null then
                lib.concatMap flattenEntry members
              else if !builtins.isList grpInstances || !(builtins.all builtins.isString grpInstances) then
                throw "kikkoVars.vms: VM group `instances` must be a list of strings."
              else
                lib.concatMap (grpInst:
                  lib.concatMap (m:
                    map (e: e // { id = "${grpInst}.${e.id}"; }) (flattenEntry m)
                  ) members
                ) grpInstances
            else
              let
                rawSpec = stripInternalAttrs (resolveMixinsAttr item);
                instances = rawSpec.instances or null;
                spec = removeAttrs rawSpec [ "instances" ];
                nm = spec.name or "sandbox";
              in
              if instances == null then
                [ { id = nm; groupKey = nm; spec = spec // { name = nm; }; } ]
              else
                map (subName: {
                  id = "${nm}.${subName}";
                  groupKey = nm;
                  spec = spec // { name = nm; };
                }) instances;
        in
        lib.concatMap flattenEntry (lib.flatten rawList);

      expandedEntries =
        if builtins.isAttrs resolvedInput then
          lib.concatMap (k: expandKeyedEntry k resolvedInput.${k}) (builtins.attrNames resolvedInput)
        else if builtins.isList resolvedInput then
          expandListInput resolvedInput
        else
          throw "kikkoVars.vms: Expected an attribute set `{ <name> = <spec>; }`, a preset, or a VM dictionary (got ${builtins.typeOf resolvedInput}).";

      totalCount = builtins.length expandedEntries;
      _checkNonEmpty =
        if (!allowEmpty) && totalCount < 1 then
          throw "kikkoVars.vms: At least 1 Guest VM must be defined in `kikkoVars.vms` (got 0)."
        else null;

      expandedIds = map (e: e.id) expandedEntries;
      _checkUniqueIds =
        builtins.foldl' (seen: id:
          if seen ? ${id} then
            throw "kikkoVars.vms: Duplicate VM ID '${id}' after replica expansion. Rename one of the colliding keys in `vms = { ... };`."
          else
            seen // { ${id} = true; }
        ) {} expandedIds;

      hashOffsets = allocateHashOffsets {
        namespace = "kikko-vm";
        modulus   = 50000;
        ids       = builtins.seq _checkNonEmpty (builtins.seq _checkUniqueIds expandedIds);
      };
      uidOffsets = allocateHashOffsets {
        namespace = "kikko-vm-uid";
        modulus   = 10000;
        ids       = builtins.seq _checkNonEmpty (builtins.seq _checkUniqueIds expandedIds);
      };

      materializeSlot = idx0: entry:
        let
          index           = idx0 + 1;
          inherit (entry) id groupKey spec;
          slotOffset      = hashOffsets.${id};
          guestCid        = 1000  + slotOffset;
          vsockPort       = 10000 + slotOffset;
          projId          = 1000  + slotOffset;
          vmUid           = 10000 + uidOffsets.${id};
          vmUser          = "${vmUserPrefix}${toString vmUid}";
          rawMerged       = mergeVmDicts baseVmDict spec;
          merged          =
            rawMerged
            // lib.optionalAttrs fallbackStockKernels {
              kernel        = "6.18";
              kernelPatches = [];
            }
            // lib.optionalAttrs fallbackBinaryFriendly {
              helix = (rawMerged.helix or defaultVmDict.helix) // {
                enable = false;
              };
              languages = (rawMerged.languages or defaultVmDict.languages) // {
                carp = false;
              };
              packagePatches = {};
            };
          parsedProvision = parseProvisionDirectives (merged.provision or []);

          sourceFingerprint = src:
            if src == null then ""
            else if builtins.isPath src && (toString src != "/") && builtins.pathExists src then
              let
                parentEntries = builtins.readDir (builtins.dirOf src);
                entryType = parentEntries.${builtins.baseNameOf src} or "";
              in
              if entryType == "regular" then
                builtins.hashFile "sha256" src
              else if entryType == "directory" then
                let
                  dirListing = builtins.readDir src;
                in
                builtins.hashString "sha256" (
                  lib.concatMapStringsSep "\n" (
                    n:
                      let
                        childKind = dirListing.${n};
                        childPath = src + "/${n}";
                        childHash =
                          if childKind == "regular" then builtins.hashFile "sha256" childPath
                          else if childKind == "directory" then sourceFingerprint childPath
                          else if childKind == "symlink" then
                            let ev = builtins.tryEval (builtins.hashFile "sha256" childPath); in
                            if ev.success then "symlink:${ev.value}" else "symlink:${toString childPath}"
                          else childKind;
                      in
                      "${n}:${childKind}:${childHash}"
                  ) (builtins.attrNames dirListing)
                )
              else
                toString src
            else if builtins.isString src then
              src
            else
              (src.outPath or src.name or "drv");

          patchEntryFingerprint = p:
            let
              norm = normalizePatchSpec p;
            in
            "${norm.name}:${sourceFingerprint norm.patch}:${toString norm.strip}:${lib.concatStringsSep "," norm.flags}";

          expandedExtraPackages =
            lib.flatten (
              map (p:
                if builtins.isAttrs p && (p._kikkoPatchedPkg or false) && pkgs == null then
                  p
                else if lib.isFunction p && pkgs != null then
                  (p pkgs)
                else
                  p
              ) (toListOrSingle (merged.extraPackages or []))
            );
          extraPackageNames =
            map (p:
              if builtins.isString p then p
              else if builtins.isAttrs p && (p._kikkoPatchedPkg or false) then
                "${p.pkgAttr}:patches=[${lib.concatStringsSep ";" (map patchEntryFingerprint (p.patches or []))}]"
              else if lib.isFunction p then "fn-pkg:${id}"
              else
                let
                  baseName = p.outPath or p.name or p.pname or "pkg";
                  applied  = p._kikkoAppliedPatches or ((p.passthru or {})._kikkoAppliedPatches or []);
                in
                if applied == [] then baseName
                else "${baseName}:patches=[${lib.concatStringsSep ";" (map patchEntryFingerprint applied)}]"
            ) expandedExtraPackages;

          packagePatchSpecs =
            lib.mapAttrs (
              _pkgKey: rawList: map patchEntryFingerprint (lib.flatten (toListOrSingle rawList))
            ) (merged.packagePatches or {});

          normalizedKernelPatches = normalizeKernelPatches (merged.kernelPatches or []);
          kernelPatchSpecs =
            map (kp:
              let
                cfgJson = builtins.toJSON {
                  extraStructuredConfig = kp.extraStructuredConfig or null;
                  extraConfig           = kp.extraConfig or null;
                };
              in
              "${kp.name}:${sourceFingerprint kp.patch}:${cfgJson}"
            ) normalizedKernelPatches;

          provisionDirectiveSpecs =
            map (d:
              let
                patchFps = lib.concatStringsSep ";" (map patchEntryFingerprint (d.patches or []));
                rawBuild = d.build or null;
                buildFp =
                  if rawBuild == null then null
                  else if builtins.isString rawBuild then rawBuild
                  else if lib.isFunction rawBuild then "<fn-build:${id}>"
                  else if builtins.isAttrs rawBuild && ((rawBuild.type or "") == "derivation") then
                    "<drv-build:${rawBuild.pname or rawBuild.name or "pkg"}>"
                  else "<custom-build>";
                metaJson = builtins.toJSON {
                  text         = d.text or null;
                  user         = d.user or null;
                  group        = d.group or null;
                  enable       = d.enable or null;
                  start        = d.start or null;
                  build        = buildFp;
                  extract      = d.extract or null;
                  glob         = d.glob or null;
                  autoPatchelf = d.autoPatchelf or null;
                  symlinks     = d.symlinks or null;
                  strip        = d.strip or null;
                  compileScdoc = d.compileScdoc or null;
                  targets      = d.targets or null;
                };
              in
              "${d._kikkoDirective or "installFile"}:${sourceFingerprint (d.source or null)}:${d.relPath or ""}:${d.target or ""}:${d.linkTarget or ""}:${toString (d.mode or "")}:${metaJson}:patches=[${patchFps}]"
            ) parsedProvision;
          kernelId =
            if builtins.isString (merged.kernel or "hardened-lts") then
              merged.kernel
            else if builtins.isAttrs (merged.kernel or null) then
              (merged.kernel.kernel.outPath or merged.kernel.outPath or merged.kernel.name or "custom-kernel:${id}")
            else
              "custom-kernel:${id}";
          extraShareMounts =
            map (s: "${s.hostPath}->${s.guestMountPoint}:${lib.boolToString (s.readOnly or true)}") (merged.extraShares or []);

          vmTargetTags = lib.unique [ "all-vms" "vms" "all" id groupKey merged.name ];
          matchesThisVm = targets: lib.any (t: builtins.elem t vmTargetTags) targets;
          rootfsRouteForVm =
            if (merged.rootfs or null) != null then
              toString merged.rootfs
            else if rootfs == null || !(rootfs.enable or true) then
              false
            else
              {
                main = matchesThisVm (rootfs.targets or [ "host" ]);
                routes = lib.mapAttrs (
                  _k: r: matchesThisVm (r.targets or [])
                ) (rootfs.routes or {});
              };

          guiAccel         = merged.gui.accel or "waypipe";
          guiClipboard     = merged.gui.clipboard or "shared";
          storeBackend     = merged.storeBackend or "squashfs";
          rawWorkspaceBack = merged.workspaceBackend or "virtiofs";

          _checkGuiAccel =
            if builtins.elem guiAccel [ "waypipe" "crosvm-gpu" ] then
              null
            else
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: Unsupported gui.accel '${toString guiAccel}' (expected 'waypipe' or 'crosvm-gpu').";

          _checkGuiClipboard =
            if builtins.elem guiClipboard [ "shared" "explicit" ] then
              null
            else
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: Unsupported gui.clipboard '${toString guiClipboard}' (expected 'shared' or 'explicit').";

          _checkStoreBackend =
            if builtins.elem storeBackend [ "squashfs" "erofs" "hardlink-virtiofs" ] then
              null
            else
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: Unsupported storeBackend '${toString storeBackend}' (expected 'squashfs', 'erofs', or 'hardlink-virtiofs').";

          _checkWorkspaceBackend =
            if builtins.elem rawWorkspaceBack [ "9p" "virtiofs" ] then
              null
            else
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: Unsupported workspaceBackend '${toString rawWorkspaceBack}' (expected '9p' or 'virtiofs').";

          rawHypervisorId = merged.hypervisor or "qemu-kvm";
          hypervisorId =
            if allowAppVmBackends && guiAccel == "crosvm-gpu" && rawHypervisorId == "qemu-kvm" then
              "crosvm"
            else
              rawHypervisorId;

          workspaceBackend =
            if builtins.elem hypervisorId [ "cloud-hypervisor" "crosvm" ] then
              "virtiofs"
            else
              builtins.seq _checkWorkspaceBackend rawWorkspaceBack;

          _checkHypervisor =
            builtins.seq _checkGuiAccel (
              builtins.seq _checkGuiClipboard (
                builtins.seq _checkStoreBackend (
                  builtins.seq _checkWorkspaceBackend (
                    if allowAppVmBackends then
                      (if !(builtins.elem hypervisorId [ "qemu-kvm" "microvm" "cloud-hypervisor" "crosvm" ]) then
                        throw "kikkoVars.appVms.${id}: Unsupported hypervisor '${toString hypervisorId}' (expected 'qemu-kvm', 'microvm', 'cloud-hypervisor', or 'crosvm')."
                       else if guiAccel == "crosvm-gpu" && hypervisorId != "crosvm" then
                        throw "kikkoVars.appVms.${id}: gui.accel = 'crosvm-gpu' requires hypervisor = 'crosvm' (got '${toString hypervisorId}')."
                       else
                        null)
                    else
                      (if guiAccel == "crosvm-gpu" then
                        throw "kikkoVars.vms.${id}: gui.accel = 'crosvm-gpu' applies only to `appVms` running on 'crosvm'; Sandbox Guest VMs keep DRM disabled and use 'waypipe'."
                       else if hypervisorId == "qemu-kvm" then
                        null
                       else
                        throw "kikkoVars.vms.${id}: Sandbox Guest VMs use 'qemu-kvm' (got '${toString hypervisorId}'; 'microvm', 'cloud-hypervisor', and 'crosvm' apply to `appVms`).")
                  )
                )
              )
            );

          netMode = merged.network.mode or "passt";
          rawTapIface  = (merged.network or {}).tapIface or "";
          rawTapBridge = (merged.network or {}).tapBridge or "";
          resolvedTapIface =
            if netMode != "tap" then ""
            else if rawTapIface != "" then rawTapIface
            else "ktap${builtins.substring 0 8 (builtins.hashString "sha256" id)}";
          _checkNetMode =
            if !(builtins.elem netMode [ "slirp" "passt" "tap" "offline" "airgap" "none" ]) then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: Unsupported network.mode '${toString netMode}' (expected 'slirp', 'passt', 'tap', 'offline', 'airgap', or 'none')."
            else if netMode == "tap" && hypervisorId != "qemu-kvm" then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: network.mode = 'tap' requires hypervisor = 'qemu-kvm' (got '${toString hypervisorId}')."
            else if rawTapIface != "" && (!(builtins.isString rawTapIface) || builtins.match "^[a-zA-Z0-9_-]{1,15}$" rawTapIface == null) then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: network.tapIface '${toString rawTapIface}' must match ^[a-zA-Z0-9_-]{1,15}$."
            else if rawTapBridge != "" && (!(builtins.isString rawTapBridge) || builtins.match "^[a-zA-Z0-9_-]{1,15}$" rawTapBridge == null) then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: network.tapBridge '${toString rawTapBridge}' must match ^[a-zA-Z0-9_-]{1,15}$."
            else
              null;

          rawHw        = merged.hardware or defaultVmDict.hardware;
          hwUsb        = lib.unique (rawHw.usb or []);
          hwSerial     = lib.unique (rawHw.serial or []);
          hwVfioPci    = lib.unique (rawHw.vfioPci or []);
          hasAnyHw     = hwUsb != [] || hwSerial != [] || hwVfioPci != [];
          _checkHardware =
            if !(builtins.isAttrs rawHw) then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: hardware must be an attribute set ({ usb, serial, vfioPci })."
            else if hasAnyHw && hypervisorId != "qemu-kvm" then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: hardware.{usb,serial,vfioPci} passthrough requires hypervisor = 'qemu-kvm' (got '${toString hypervisorId}')."
            else if !(builtins.isList hwUsb) || !(lib.all (u: builtins.isString u && builtins.match "^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$" u != null) hwUsb) then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: every entry in hardware.usb must match VVVV:PPPP hex (e.g. '1d50:6089')."
            else if !(builtins.isList hwSerial) || !(lib.all (s: builtins.isString s && builtins.match "^/dev/(ttyUSB|ttyACM)[0-9]+$" s != null) hwSerial) then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: every entry in hardware.serial must match ^/dev/(ttyUSB|ttyACM)[0-9]+$."
            else if !(builtins.isList hwVfioPci) || !(lib.all (p: builtins.isString p && builtins.match "^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\\.[0-7]$" p != null) hwVfioPci) then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: every entry in hardware.vfioPci must match PCI BDF DDDD:BB:DD.F (e.g. '0000:03:00.0')."
            else
              null;

          isEphemeral = merged.ephemeral or false;
          _checkEphemeral =
            if builtins.isBool isEphemeral then null
            else throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: ephemeral must be a boolean.";
          effectiveSwapFileGiB = if isEphemeral then 0 else merged.swapFileGiB;

          _checkSwapVsDisk =
            if builtins.isInt effectiveSwapFileGiB && builtins.isInt merged.diskSizeGiB
               && effectiveSwapFileGiB >= 0 && effectiveSwapFileGiB < merged.diskSizeGiB then
              null
            else
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: swapFileGiB (${toString effectiveSwapFileGiB}) must be >= 0 and strictly less than diskSizeGiB (${toString merged.diskSizeGiB}).";

          resolvedSerialConsole =
            if (merged.serialConsole or null) == null then defaultSerialConsole else merged.serialConsole;
          _checkSerialConsole =
            if builtins.isBool resolvedSerialConsole then
              null
            else
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: serialConsole must be null or a boolean (got ${builtins.typeOf resolvedSerialConsole}).";

          resolvedGitPager =
            if (merged.gitPager or null) == null then defaultGitPager else merged.gitPager;
          _checkGitPager =
            if builtins.isString resolvedGitPager && builtins.elem resolvedGitPager allGitPagers then
              null
            else
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: Unsupported gitPager '${toString resolvedGitPager}' (expected null or one of: ${lib.concatStringsSep ", " allGitPagers}).";

          normalizedLsp = normalizeLspConfig {
            ctxLabel = "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}";
            lsp      = merged.lsp or defaultVmDict.lsp;
          };

          audioVsockPort      = 110000 + slotOffset;
          fido2VsockPort      = 210000 + slotOffset;
          clipboardVsockPort  = 310000 + slotOffset;
          devPreviewVsockPort = 410000 + slotOffset;

          rawDevPreviewPorts  = lib.unique ((merged.network or {}).devPreviewPorts or []);
          _checkDevPreviewPorts =
            if !(builtins.isList rawDevPreviewPorts) || builtins.length rawDevPreviewPorts > 16 then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: network.devPreviewPorts must be a list of at most 16 unprivileged TCP port integers (1024..65535)."
            else if !(lib.all (p: builtins.isInt p && p >= 1024 && p <= 65535) rawDevPreviewPorts) then
              throw "kikkoVars.${if allowAppVmBackends then "appVms" else "vms"}.${id}: every entry in network.devPreviewPorts must be an integer port in 1024..65535."
            else
              true;

          isAppVm            = allowAppVmBackends || ((merged.appCommand or "") != "");

          profileIdentity = {
            hypervisor       = builtins.seq _checkHypervisor hypervisorId;
            storeBackend     = builtins.seq _checkStoreBackend (builtins.seq _checkSwapVsDisk storeBackend);
            workspaceBackend = workspaceBackend;
            serialConsole    = builtins.seq _checkSerialConsole resolvedSerialConsole;
            gitPager      = builtins.seq _checkGitPager resolvedGitPager;
            lsp           = normalizedLsp;
            inherit isAppVm;
            devPreviewPorts = builtins.seq _checkDevPreviewPorts rawDevPreviewPorts;
            strictGuestKernel = (merged.strictGuestKernel or false) || isAppVm;
            ephemeral     = builtins.seq _checkEphemeral isEphemeral;
            swapFileGiB   = effectiveSwapFileGiB;
            appCommand    = merged.appCommand or "";
            inherit (merged)
              languages
              domains
              helix
              gui
              audio
              fido2
              broker
              ai
              cross
              extraKernelParams
              extraSysctl
              env
              shellAliases
              bootScript
              userInitScript;
            inherit
              extraPackageNames
              packagePatchSpecs
              provisionDirectiveSpecs
              kernelId
              kernelPatchSpecs
              extraShareMounts
              rootfsRouteForVm;
          };
          profileKey = builtins.substring 0 16 (builtins.hashString "sha256" (builtins.toJSON profileIdentity));
        in
        merged // {
          inherit
            id
            groupKey
            index
            isAppVm
            guestCid
            vsockPort
            audioVsockPort
            fido2VsockPort
            clipboardVsockPort
            devPreviewVsockPort
            brokerVsockPort
            projId
            vmUid
            vmUser
            profileKey;
          hypervisor       = builtins.seq _checkHypervisor hypervisorId;
          storeBackend     = builtins.seq _checkStoreBackend storeBackend;
          workspaceBackend = workspaceBackend;
          serialConsole    = builtins.seq _checkSerialConsole resolvedSerialConsole;
          gitPager      = builtins.seq _checkGitPager resolvedGitPager;
          lsp           = normalizedLsp;
          ephemeral     = builtins.seq _checkEphemeral isEphemeral;
          swapFileGiB   = effectiveSwapFileGiB;
          hardware      = builtins.seq _checkHardware {
            usb     = hwUsb;
            serial  = hwSerial;
            vfioPci = hwVfioPci;
          };
          network       = builtins.seq _checkNetMode (builtins.seq _checkDevPreviewPorts (merged.network // {
            mode            = netMode;
            devPreviewPorts = rawDevPreviewPorts;
            tapIface        = resolvedTapIface;
            tapBridge       = rawTapBridge;
          }));
          provision     = parsedProvision;
          kernelPatches = normalizedKernelPatches;
          description   = spec.description or "Kikko Sandbox VM '${id}' (${merged.name})";
        };
    in
    lib.imap0 materializeSlot expandedEntries;

  /**
    Normalizes compartmentalized desktop GUI `appVmsInput` (`{ firefox = guests.app-firefox; }` or list) into `app-<alias>` records enriched with collision-free `appCid` (`200..899`), `appVsockPort` (`5200..5899`), `audioVsockPort` (`6200..6899`), `fido2VsockPort` (`7200..7899`), `clipboardVsockPort` (`8200..8899`), and `appProjId` (`60000..60699`).

    # Type

    ```nix
    normalizeAppVms :: { appVmsInput :: AttrSet | [AttrSet], baseVmDict ? AttrSet, rootfs ? AttrSet | null, presets ? AttrSet, roles ? AttrSet } -> [AttrSet]
    ```

    # Inputs

    `appVmsInput`
    : User `appVms` attribute set or list of App VM definitions (`{}` or `[]` yields `[]`).

    `baseVmDict`
    : Baseline VM specification merged underneath every App VM (defaults to `defaultVmDict`).

    `rootfs`
    : Optional `kikkoVars.rootfs` routing config factored into `profileKey`.

    `presets`
    : Map of named presets forwarded to `normalizeFleet`.

    `roles`
    : Map of named Guest VM role definitions forwarded to `normalizeFleet`.

    `vmUserPrefix`
    : POSIX username prefix for isolated per-VM hypervisor accounts (`<vmUserPrefix><vmUid>`, default `"kikko-vm-"`).
  */
  normalizeAppVms =
    { appVmsInput
    , baseVmDict ? defaultVmDict
    , rootfs ? null
    , presets ? {}
    , roles ? {}
    , defaultSerialConsole ? true
    , defaultGitPager ? "delta"
    , fallbackStockKernels ? false
    , fallbackBinaryFriendly ? false
    , vmUserPrefix ? "kikko-vm-"
    }:
    let
      rawNormalized =
        if appVmsInput == [] || appVmsInput == {} then []
        else normalizeFleet {
          vmsInput           = appVmsInput;
          allowAppVmBackends = true;
          inherit baseVmDict rootfs presets roles defaultSerialConsole defaultGitPager fallbackStockKernels fallbackBinaryFriendly vmUserPrefix;
        };
      appKeys = map (vm:
        let base = lib.removePrefix "app-" vm.id; in "app-${base}"
      ) rawNormalized;
      _checkUniqueAppKeys =
        builtins.foldl' (seen: ak:
          if seen ? ${ak} then
            throw "kikkoVars.appVms: Duplicate normalized App VM key '${ak}' (avoid declaring both '${lib.removePrefix "app-" ak}' and '${ak}')."
          else
            seen // { ${ak} = true; }
        ) {} appKeys;
      appHashOffsets = allocateHashOffsets {
        namespace = "kikko-app";
        modulus   = 700;
        ids       = builtins.seq _checkUniqueAppKeys appKeys;
      };
    in
    builtins.seq _checkUniqueAppKeys (map (vm:
      let
        shortAlias         = lib.removePrefix "app-" vm.id;
        appKey             = "app-${shortAlias}";
        offset             = appHashOffsets.${appKey};
        appCid             = 200   + offset;
        appVsockPort       = 5200  + offset;
        audioVsockPort      = 6200  + offset;
        fido2VsockPort      = 7200  + offset;
        clipboardVsockPort  = 8200  + offset;
        devPreviewVsockPort = 9200  + offset;
        appProjId           = 60000 + offset;
        vmUid               = 20000 + offset;
        vmUser              = "${vmUserPrefix}${toString vmUid}";
      in
      vm // {
        inherit
          appKey
          shortAlias
          brokerVsockPort
          appCid
          appVsockPort
          audioVsockPort
          fido2VsockPort
          clipboardVsockPort
          devPreviewVsockPort
          appProjId
          vmUid
          vmUser;
        guestCid  = appCid;
        vsockPort = appVsockPort;
        projId    = appProjId;
      }
    ) rawNormalized);

in
{
  inherit
    allLanguageKeys
    allLspServerKeys
    allLspProviderChoices
    defaultLspProviders
    lspProviderFamilyOf
    lspProviderAliases
    allGitPagers
    allI18nPackKeys
    defaultI18nDict
    normalizeI18nConfig
    canonicalizeLspProvider
    promoteLspDelta
    normalizeLspConfig
    allFlatDomainKeys
    allRemoteDomainKeys
    mkAllFalseLangs
    mkAllTrueLangs
    mkAllFalseDomains
    mkAllTrueDomains
    enableLangs
    mkLangAttrset
    brokerVsockPort
    defaultVmDict
    defaultHostDict
    storageLib
    defaultStorageSpec
    compileStoragePlan
    defaultLuksBootDict
    defaultLuksRootDict
    defaultPamDict
    defaultSerialConsoleDict
    defineHost
    validateStorageAndAuthConfig
    normalizeMode
    cleanRelPath
    installFile
    installFiles
    installDir
    installBin
    installLib
    installMan
    installDoc
    installConf
    installLicense
    installFont
    installLink
    installCompletion
    installService
    installTmpfiles
    installSysusers
    parseProvisionDirectives
    stripInternalAttrs
    normalizePatchSpec
    applyPatchesToPkg
    patchPkg
    mergePackagePatches
    mkPackagePatchesOverlay
    normalizeKernelPatches
    mergeVmDicts
    combineDicts
    resolveMixinsAttr
    mkVm
    mkVmGroup
    allocateHashOffsets
    normalizeFleet
    normalizeAppVms;

  /**
    Merges a list of partial VM override or mixin attribute sets into a single plain attribute set (`combineDicts {}`).

    # Type

    ```nix
    mergeVmAttrsList :: [AttrSet] -> AttrSet
    ```

    # Inputs

    `dictList`
    : List of partial VM dictionaries or mixins.
  */
  mergeVmAttrsList = combineDicts {};

  /**
    Defines a standalone callable Guest VM specification (`mkVm`) over `defaultVmDict` (returning already-wrapped `mkVm`/`mkVmGroup` values unchanged).

    # Type

    ```nix
    define :: AttrSet -> AttrSet
    ```

    # Inputs

    `spec`
    : Partial VM override dictionary (or existing callable VM/group).

    # Examples

    ```nix
    vmLib.define { name = "custom"; languages.rust = true; }
    ```
  */
  define    = spec: if (spec ? __functor) && (spec ? _kikkoVm || spec ? _kikkoVmGroup) then spec else mkVm { base = defaultVmDict; delta = spec; };

  /**
    Combines a list of mixins and partial VM dictionaries over `defaultVmDict` into a single callable `mkVm` definition.

    # Type

    ```nix
    combine :: [AttrSet] -> AttrSet
    ```

    # Inputs

    `dictList`
    : List of mixins, templates, or override dictionaries.

    # Examples

    ```nix
    vmLib.combine [ vmLib.mixins.minimalGui vmLib.mixins.rust { instances = [ "alpha" "bravo" ]; } ]
    ```
  */
  combine   = dictList: mkVm { base = defaultVmDict; delta = combineDicts {} dictList; };

  /**
    Alias for `mkVmGroup` constructing a callable multi-VM unison group (`_kikkoVmGroup`).

    # Type

    ```nix
    group :: (AttrSet | [AttrSet]) -> AttrSet
    ```

    # Inputs

    `spec`
    : Group specification `{ vms = { ... }; ... }` or list of member VMs.
  */
  group     = mkVmGroup;

  /**
    Clones `vmSpec` across an explicit list of instance sub-name strings (`[ "alpha" "bravo" ]`).

    # Type

    ```nix
    replicate :: [String] -> AttrSet -> AttrSet
    ```

    # Inputs

    `n`
    : Non-empty list of explicit instance sub-name strings.

    `vmSpec`
    : Callable or plain VM specification to instantiate across `n`.
  */
  replicate = n: vmSpec: if vmSpec ? __functor then vmSpec n else (mkVm { base = defaultVmDict; delta = vmSpec; }) n;

  /**
    Alias for `vmLib.replicate`.

    # Type

    ```nix
    times :: [String] -> AttrSet -> AttrSet
    ```
  */
  times     = n: vmSpec: if vmSpec ? __functor then vmSpec n else (mkVm { base = defaultVmDict; delta = vmSpec; }) n;

  /**
    Mechanically projects a user workstation configuration (`kikko.nix` + overrides)
    onto a specific multi-phase bootstrap stage while preserving the exact final
    `storage`, `system`, `pam`, `serialConsole`, and `bootstrap` substituter/retry
    settings bit-for-bit:

    - `"phase1"`: Expedited, 100% `cache.nixos.org`-backed minimal encrypted base
      (stock `"6.18"` LTS + out-of-tree `bcachefs`/`zfs_2_4`, `host.minimal = true`,
      `gpu.driver = "none"`, `prime.enable = false`, `rootfs.enable = false`,
      zero Guest/App VMs) to exit LiveUSB volatility in minutes.
    - `"stage2a-host"`: Full Host desktop/GPU/themes/docs on stock `"6.18"` LTS with
      zero Guest/App VMs (decoupled from custom kernel compilation and Guest VM builds).
    - `"stage2b-host-full"`: Full Host desktop with user's custom hardened Host kernel
      and Host `packagePatches`, still decoupled from Guest/App VMs.
    - `"full"`: Complete workstation including all configured Sandbox and App VMs.

    # Type

    ```nix
    projectBootstrapPhase :: { phase :: String, userConfig :: AttrSet } -> AttrSet
    ```

    # Inputs

    `args`
    : Attribute set containing `phase` (`"phase1" | "stage2a-host" | "stage2b-host-full" | "full"`)
      and `userConfig` (merged workstation configuration).
  */
  projectBootstrapPhase = { phase ? "full", userConfig ? {} }:
    let
      rawHost  = if builtins.isAttrs (userConfig.host or null) then userConfig.host else {};
      rawGpu   = if builtins.isAttrs (rawHost.gpu or null) then rawHost.gpu else {};
      rawPrime = if builtins.isAttrs (rawGpu.prime or null) then rawGpu.prime else {};
      rawBoot  = if builtins.isAttrs (userConfig.bootstrap or null) then userConfig.bootstrap else {};
      rawRfs   = if builtins.isAttrs (userConfig.rootfs or null) then userConfig.rootfs else {};
      stripVms = cfg:
        (removeAttrs cfg [ "sandboxes" ])
        // {
          vms    = {};
          appVms = {};
        }
        // lib.optionalAttrs (builtins.isAttrs (cfg.fleet or null)) {
          fleet = (removeAttrs cfg.fleet [ "vms" "appVms" ]) // { vms = {}; appVms = {}; };
        };
    in
    if phase == "phase1" then
      (stripVms userConfig) // {
        host = rawHost // {
          minimal         = true;
          enablePolkit    = false;
          networkBackend  = "wpa_supplicant";
          rtkit           = false;
          udisks2         = false;
          usbGuard        = defaultHostDict.usbGuard;
          kernel                 = "6.18";
          kernelToolchain        = "gcc";
          enableHardenedPatchset = false;
          kernelPatches          = [];
          windowsKvm     = false;
          packagePatches = {};
          extraPackages  = [];
          provision      = [];
          bootScript     = "";
          userInitScript = "";
          gpu = rawGpu // {
            driver = "none";
            prime  = rawPrime // { enable = false; };
          };
        };
        rootfs = rawRfs // { enable = false; };
        bootstrap = rawBoot // {
          fallbackStockKernels   = true;
          fallbackBinaryFriendly = true;
          phase                  = "phase1";
        };
      }
    else if phase == "stage2a-host" then
      (stripVms userConfig) // {
        host = rawHost // {
          kernel                 = "6.18";
          kernelToolchain        = "gcc";
          enableHardenedPatchset = false;
          kernelPatches          = [];
          windowsKvm     = false;
          packagePatches = {};
        };
        bootstrap = rawBoot // {
          fallbackStockKernels = true;
          phase                = "stage2a-host";
        };
      }
    else if phase == "stage2b-host-full" then
      (stripVms userConfig) // {
        host = rawHost // {
          windowsKvm = false;
        };
        bootstrap = rawBoot // {
          phase = "stage2b-host-full";
        };
      }
    else if phase == "full" then
      userConfig // {
        bootstrap = rawBoot // {
          phase = "full";
        };
      }
    else
      throw "vmLib.projectBootstrapPhase: Unknown phase '${toString phase}' (expected \"phase1\", \"stage2a-host\", \"stage2b-host-full\", or \"full\").";

  /**
    Tier-1 Golden Host storage & boot topologies recommended for primary bare-metal
    deployments and prioritized in Kikko's automated evaluation and boot matrices.

    # Type

    ```nix
    goldenHostTopologies :: AttrSet
    ```
  */
  goldenHostTopologies = {
    btrfs-luks2-grub = {
      tier        = "tier1";
      description = "Default 100% in-tree 4K LUKS2 Btrfs root (subvolumes + simple quotas) + encrypted GRUB LUKS1 /boot (two-prompts, early-boot lockdown)";
      storage = {
        filesystem      = "btrfs";
        encryption.mode = "luks";
        boot            = { loader = "grub"; layout = "split"; encryption = "grub-luks1"; };
        unlock.policy   = "two-prompts";
      };
    };
    btrfs-luks2-limine = {
      tier        = "tier1";
      description = "4K LUKS2 Btrfs root + Limine Secure Boot FAT32 /boot ESP (single-prompt or TPM2+PIN)";
      storage = {
        filesystem      = "btrfs";
        encryption.mode = "luks";
        boot            = { loader = "limine"; layout = "split"; encryption = "none"; limine.secureBoot = true; };
        unlock.policy   = "single-prompt";
      };
    };
    xfs-thinlvm-cryptenroll = {
      tier        = "tier1";
      description = "4K LUKS2 XFS + 5-LV 90%FREE dm-thin LVM (`dmeventd` + `lvcreate -s`) + Limine + TPM2+PIN cryptenroll";
      storage = {
        filesystem      = "xfs";
        lvm             = { enable = true; vgName = "vg0"; thinPool = true; };
        encryption.mode = "luks";
        boot            = { loader = "limine"; layout = "split"; encryption = "none"; };
        unlock          = { policy = "cryptenroll"; cryptenroll = { method = "tpm2+pin"; tpm2Pcrs = "0+7"; }; };
      };
    };
    zfs-native-limine = {
      tier        = "tier1";
      description = "OpenZFS 2.4 native AES-256-GCM encryption + Limine split /boot (out-of-tree zfs_2_4)";
      storage = {
        filesystem      = "zfs";
        encryption.mode = "native";
        boot            = { loader = "limine"; layout = "split"; encryption = "none"; };
        unlock.policy   = "single-prompt";
        zfs             = { poolName = "rpool"; ashift = 12; };
      };
    };
  };

  /**
    Short alias for `vmLib.replicate`.

    # Type

    ```nix
    x :: [String] -> AttrSet -> AttrSet
    ```
  */
  x         = n: vmSpec: if vmSpec ? __functor then vmSpec n else (mkVm { base = defaultVmDict; delta = vmSpec; }) n;
}
