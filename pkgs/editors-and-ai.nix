# pkgs/editors-and-ai.nix
# =============================================================================
# Steel Helix Editor + 15 Plugins, Neovim Smart-Splits Backends & AI Harnesses
# =============================================================================
/**
  Constructs Kikko's Guest editor and AI coding agent derivations (`steel-helix`,
  `helix-steel`, `helixSteelPlugins`, ABI-aligned Rust cdylibs, `smart-splits`
  Neovim multiplexer backends, `ante`, `herdr`, and `kwt`).

  # Type

  ```nix
  { inputs :: AttrSet, allowPrebuiltBinaries ? Bool } -> AttrSet -> AttrSet -> AttrSet
  ```

  # Inputs

  `ctx`
  : Flake inputs record and optional prebuilt-binary policy (`{ inputs, allowPrebuiltBinaries ? false }`).

  `final`
  : Fixed-point `pkgs` overlay result.

  `prev`
  : Previous `pkgs` layer.
*/
{ inputs, allowPrebuiltBinaries ? false }:
final: prev:
let
  inherit (inputs)
    ante-dist
    herdr-src
    kwt-dist
    smart-splits-backend-tmux
    smart-splits-backend-zellij-lua
    helix-steel-src
    steel-src
    hx-plugin-nrepl
    hx-plugin-paredit
    hx-plugin-smith
    hx-plugin-vim
    hx-plugin-file-watcher
    hx-plugin-grove
    hx-plugin-codesnap
    hx-plugin-tmux-navigator
    hx-plugin-context
    hx-plugin-breadcrumbs
    hx-plugin-scooter
    hx-plugin-smooth-scroll
    hx-plugin-matte
    hx-plugin-extend-sibling
    hx-plugin-flash
    hx-dep-ui-utils
    hx-dep-run-command
    hx-dep-repl-ui
    hx-dep-ts-utils
    hx-dep-devicons;

  hasPkg = set: attr:
    builtins.isAttrs set && (set ? ${attr}) && (builtins.tryEval set.${attr}).success;

  steelCoreRev        = "24cd21598c091fb88bc10a6375a1ded25e677c37";
  steelCoreOutputHash = "sha256-o8/8x5B+ZXOBlf3+s74hvN/pDXl0ed2xKyYh9hs5aRI=";

  nreplAlignedCargoLock =
    let
      orig = builtins.readFile "${hx-plugin-nrepl}/Cargo.lock";
      updated = builtins.replaceStrings
        [ "d92320e4040e11d3b1cd06a3a3dda3dbd4fbaa2d" ]
        [ steelCoreRev ]
        orig;
    in
    assert updated != orig;
    builtins.toFile "steel-nrepl-Cargo.lock" updated;

  fileWatcherAlignedCargoLock =
    let
      orig = builtins.readFile "${hx-plugin-file-watcher}/Cargo.lock";
      revUpdated =
        builtins.replaceStrings
          [
            "b67efd5c262962226424148bb87abefaf4109c5a"
            "name = \"steel-core\"\nversion = \"0.8.2\""
            "name = \"steel-derive\"\nversion = \"0.8.2\""
            "name = \"steel-gen\"\nversion = \"0.8.2\""
            "name = \"steel-parser\"\nversion = \"0.8.2\""
          ]
          [
            steelCoreRev
            "name = \"steel-core\"\nversion = \"0.8.3\""
            "name = \"steel-derive\"\nversion = \"0.8.3\""
            "name = \"steel-gen\"\nversion = \"0.8.3\""
            "name = \"steel-parser\"\nversion = \"0.8.3\""
          ]
          orig;
      quickscopeUpdated =
        builtins.replaceStrings
          [
            "name = \"steel-quickscope\"\nversion = \"0.3.2\"\nsource = \"git+https://github.com/mattwparas/steel.git#${steelCoreRev}\"\ndependencies = [\n \"indexmap 2.14.0\",\n \"smallvec\",\n]"
          ]
          [
            "name = \"steel-quickscope\"\nversion = \"0.3.3\"\nsource = \"git+https://github.com/mattwparas/steel.git#${steelCoreRev}\"\ndependencies = [\n \"indexmap 2.14.0\",\n \"rustc-hash\",\n \"smallvec\",\n]"
          ]
          revUpdated;
    in
    assert revUpdated != orig;
    assert quickscopeUpdated != revUpdated;
    builtins.toFile "helix-file-watcher-Cargo.lock" quickscopeUpdated;

  clojureContextQuery = final.writeText "clojure.tsq" ''
    ;; vi:ft=tsq

    (list_lit
      .
      (sym_lit) @keyword
      (#any-of? @keyword "ns")
      .
      (sym_lit) @namespace) @context

    (list_lit
      .
      (sym_lit) @keyword.function
      (#any-of? @keyword.function "defn" "defn-" "defmacro" "defmulti" "defmethod" "deftest")
      .
      (sym_lit) @function) @context

    (list_lit
      .
      (sym_lit) @keyword
      (#any-of? @keyword "defprotocol" "defrecord" "deftype" "definterface")
      .
      (sym_lit) @type) @context

    (list_lit
      .
      (sym_lit) @keyword
      (#any-of? @keyword "def" "defonce")
      .
      (sym_lit) @constant) @context

    (list_lit
      .
      (sym_lit) @keyword.control
      (#any-of? @keyword.control "fn" "let" "loop" "binding" "with-open" "doseq" "for")) @context
  '';

  janetContextQuery = final.writeText "janet.tsq" ''
    ;; vi:ft=tsq

    (par_tup_lit
      .
      (sym_lit) @keyword.function
      (#any-of? @keyword.function "defn" "defn-" "defmacro" "defmacro-" "varfn")
      .
      (sym_lit) @function) @context

    (par_tup_lit
      .
      (sym_lit) @keyword
      (#any-of? @keyword "def" "def-" "var" "var-" "defglobal" "varglobal" "defdyn")
      .
      (sym_lit) @constant) @context

    (par_tup_lit
      .
      (sym_lit) @keyword.control
      (#any-of? @keyword.control "fn" "let" "loop" "each" "for" "match" "case" "cond" "compwhen" "with" "with-dyns")) @context
  '';

  fennelContextQuery = final.writeText "fennel.tsq" ''
    ;; vi:ft=tsq

    (fn_form
      "fn" @keyword.function
      name: [
        (symbol) @function
        (multi_symbol
          member: (symbol_fragment) @function .)
      ]) @context

    (lambda_form
      name: [
        (symbol) @function
        (multi_symbol
          member: (symbol_fragment) @function .)
      ]) @context

    (macro_form) @context
    (let_form) @context
    (each_form) @context
    (for_form) @context
  '';

  helixSteelCogEntries = [
    { name = "nrepl.hx";            src = hx-plugin-nrepl; }
    { name = "paredit.hx";          src = hx-plugin-paredit; }
    { name = "smith.hx";            src = hx-plugin-smith; }
    { name = "vim-hx";              src = hx-plugin-vim; }
    { name = "helix-file-watcher";  src = hx-plugin-file-watcher; }
    { name = "grove";               src = hx-plugin-grove; }
    { name = "codesnap";            src = hx-plugin-codesnap; }
    { name = "hx-tmux-navigator";   src = hx-plugin-tmux-navigator; }
    { name = "breadcrumbs";         src = hx-plugin-breadcrumbs; }
    { name = "scooter";             src = hx-plugin-scooter; }
    { name = "smooth-scroll";       src = hx-plugin-smooth-scroll; }
    { name = "matte.hx";            src = hx-plugin-matte; }
    { name = "extend-sibling.hx";   src = hx-plugin-extend-sibling; }
    { name = "ui-utils.hx";         src = hx-dep-ui-utils; }
    { name = "run-command";         src = hx-dep-run-command; }
    { name = "repl-ui.hx";          src = hx-dep-repl-ui; }
    { name = "ts-utils.hx";         src = hx-dep-ts-utils; }
    { name = "devicons";            src = hx-dep-devicons; }
  ];

  allHelixCogNames =
    (map (e: e.name) helixSteelCogEntries)
    ++ [ "context" "flash.hx" ];

  allHelixDylibNames = [
    "libsteel_nrepl.so"
    "libhelix_file_watcher.so"
    "libscooter_hx.so"
  ];

  helixSteelRuntime = final.runCommand "helix-steel-runtime" {} ''
    mkdir -p "$out"
    cp -r --no-preserve=mode ${helix-steel-src}/runtime/. "$out/"
    rm -rf "$out/grammars"
    ln -s "${final.helix.runtime}/grammars" "$out/grammars"
    if [ -d "$out/queries/scheme" ] && [ ! -e "$out/queries/steel" ]; then
      ln -s scheme "$out/queries/steel"
    fi
  '';
in
{
  ante =
    if (hasPkg prev "ante") && ((prev.ante.meta.homepage or "") == "https://github.com/AntigmaLabs/ante") then
      prev.ante
    else if !allowPrebuiltBinaries then
      throw "pkgs.ante is distributed by AntigmaLabs as a closed-source binary preview without public CLI source (BINARY-TERMS.md). Set system.allowPrebuiltBinaries = true to enable prebuilt binaries, or rely on source-built `herdr` and `kwt`."
    else final.stdenv.mkDerivation {
      pname = "ante";
      version = "0.3.5";
      src = ante-dist;
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      installPhase = ''
        runHook preInstall
        install -Dm0755 "$(find . -maxdepth 2 -type f -name ante | head -n 1)" "$out/bin/ante"
        runHook postInstall
      '';
      passthru.isPrebuiltBinary = true;
      meta = {
        description = "Ante multi-agent terminal coding harness";
        homepage = "https://github.com/AntigmaLabs/ante";
        mainProgram = "ante";
        platforms = [ "x86_64-linux" ];
      };
    };

  herdr =
    if hasPkg prev "herdr" then prev.herdr
    else final.callPackage "${herdr-src}/nix/package.nix" {
      zig_0_16 =
        if hasPkg final "zig_0_16" then final.zig_0_16
        else if hasPkg final "zig_0_15" then final.zig_0_15
        else final.zig;
    };

  kwt =
    let
      kwtVersion = "0.7.0";
      kwtSrc = final.fetchFromGitHub {
        owner = "kenn-io";
        repo  = "kwt";
        tag   = "v${kwtVersion}";
        hash  = "sha256-gE5ATuWg5HUmI4OdRy9aWuCNJ880a7h3QtY1HZNfGI8=";
      };
      buildGo127 = final.buildGoModule.override {
        go = if hasPkg final "go_1_27" then final.go_1_27 else final.go;
      };
    in
    if hasPkg prev "kwt" then prev.kwt
    else if allowPrebuiltBinaries then final.stdenv.mkDerivation {
      pname = "kwt";
      version = kwtVersion;
      src = kwt-dist;
      sourceRoot = ".";
      dontConfigure = true;
      dontBuild = true;
      nativeBuildInputs = [ final.autoPatchelfHook ];
      installPhase = ''
        runHook preInstall
        install -Dm0755 "$(find . -maxdepth 2 -type f -name kwt | head -n 1)" "$out/bin/kwt"
        runHook postInstall
      '';
      passthru.isPrebuiltBinary = true;
      meta = {
        description = "Git worktree manager CLI for parallel agent branches";
        homepage = "https://github.com/kenn-io/kwt";
        mainProgram = "kwt";
        platforms = [ "x86_64-linux" ];
      };
    }
    else buildGo127 {
      pname = "kwt";
      version = kwtVersion;
      src = kwtSrc;
      vendorHash = "sha256-pgAgvBqV0wXq51mQSO5FNgigRsX+s27CMOS+GHA2ypc=";
      subPackages = [ "cmd/kwt" ];
      ldflags = [
        "-s" "-w"
        "-X" "go.kenn.io/kwt/internal/cmd.version=v${kwtVersion}"
      ];
      doCheck = false;
      passthru = {
        isPrebuiltBinary = false;
        extraFodSrcs = [ kwtSrc ];
      };
      meta = {
        description = "Git worktree manager CLI for parallel agent branches";
        homepage = "https://github.com/kenn-io/kwt";
        mainProgram = "kwt";
        platforms = final.lib.platforms.linux;
      };
    };

  steel-helix = final.rustPlatform.buildRustPackage {
    pname = "steel-helix";
    version = "0.8.3-24cd215";
    src = steel-src;
    cargoLock = {
      lockFile = "${steel-src}/Cargo.lock";
    };
    nativeBuildInputs = [
      final.makeBinaryWrapper
      final.pkg-config
      final.rustPlatform.bindgenHook
      final.installShellFiles
    ];
    buildInputs = [
      final.curl
      final.libgit2
      final.oniguruma
      final.openssl
      final.sqlite
      final.zlib
    ];
    postPatch = ''
      rm -f .cargo/config.toml
    '';
    cargoBuildFlags = [
      "--package" "steel-interpreter"
      "--package" "cargo-steel-lib"
      "--package" "steel-language-server"
      "--package" "steel-forge"
    ];
    doCheck = false;
    env = {
      OPENSSL_NO_VENDOR = "1";
      RUSTONIG_SYSTEM_LIBONIG = "1";
      STEEL_HOME = "${placeholder "out"}/lib/steel";
    };
    postInstall = ''
      mkdir -p "$out/lib/steel"
      substituteInPlace crates/forge/installer/download.scm \
        --replace-fail '"cargo-steel-lib"' "\"$out/bin/cargo-steel-lib\""
      pushd cogs
      "$out/bin/steel" install.scm
      popd
      if [ -f "$out/lib/steel/bin/repl-connect" ]; then
        mv "$out/lib/steel/bin/repl-connect" "$out/bin/"
      fi
      rm -rf "$out/lib/steel/bin"
      installShellCompletion --cmd steel \
        --bash <("$out/bin/steel" completions bash) \
        --fish <("$out/bin/steel" completions fish) \
        --zsh <("$out/bin/steel" completions zsh)
    '';
    postFixup = ''
      for bin in steel steel-language-server forge cargo-steel-lib; do
        if [ -x "$out/bin/$bin" ]; then
          wrapProgram "$out/bin/$bin" --set-default STEEL_HOME "$out/lib/steel"
        fi
      done
    '';
    meta = {
      description = "Steel Scheme interpreter, forge cog manager, and LSP matched to helix-steel ABI";
      mainProgram = "steel";
    };
  };

  helix-steel = final.rustPlatform.buildRustPackage {
    pname = "helix-steel";
    version = "25.07-steel-2026-11";
    src = helix-steel-src;
    cargoLock = {
      lockFile = "${helix-steel-src}/Cargo.lock";
      outputHashes = {
        "steel-core-0.8.3" = steelCoreOutputHash;
      };
    };
    nativeBuildInputs = [
      final.installShellFiles
      final.makeBinaryWrapper
    ];
    cargoBuildFlags = [
      "--package" "helix-term"
      "--features" "steel,git"
    ];
    doCheck = false;
    env = {
      HELIX_DISABLE_AUTO_GRAMMAR_BUILD = "1";
      HELIX_DEFAULT_RUNTIME = helixSteelRuntime;
    };
    postInstall = ''
      installShellCompletion contrib/completion/hx.bash contrib/completion/hx.fish contrib/completion/hx.zsh
      mkdir -p "$out/share/applications" "$out/share/icons/hicolor/256x256/apps"
      cp contrib/Helix.desktop "$out/share/applications/"
      cp contrib/helix.png "$out/share/icons/hicolor/256x256/apps/"
      wrapProgram "$out/bin/hx" \
        --set-default HELIX_RUNTIME "${helixSteelRuntime}" \
        --set-default STEEL_HOME "${final.steel-helix}/lib/steel"
    '';
    meta = {
      description = "Helix modal editor with experimental Steel (Scheme) plugin runtime";
      mainProgram = "hx";
    };
  };

  hx-nrepl-dylib = final.rustPlatform.buildRustPackage {
    pname = "hx-nrepl-dylib";
    version = "0.7.6";
    src = hx-plugin-nrepl;
    cargoLock = {
      lockFile = nreplAlignedCargoLock;
      outputHashes = {
        "steel-core-0.8.3" = steelCoreOutputHash;
      };
    };
    postPatch = ''
      cp --no-preserve=mode ${nreplAlignedCargoLock} Cargo.lock
    '';
    cargoBuildFlags = [ "--package" "steel-nrepl" ];
    doCheck = false;
    installPhase = ''
      runHook preInstall
      so_path="$(find target -type f -name 'libsteel_nrepl.so' -print -quit)"
      test -n "$so_path"
      install -Dm0755 "$so_path" "$out/lib/libsteel_nrepl.so"
      runHook postInstall
    '';
    meta = {
      description = "Steel FFI native nREPL backend cdylib for Helix nrepl.hx";
      platforms = final.lib.platforms.linux;
    };
  };

  hx-file-watcher-dylib = final.rustPlatform.buildRustPackage {
    pname = "hx-file-watcher-dylib";
    version = "0.1.0";
    src = hx-plugin-file-watcher;
    cargoLock = {
      lockFile = fileWatcherAlignedCargoLock;
      outputHashes = {
        "steel-core-0.8.3" = steelCoreOutputHash;
      };
    };
    postPatch = ''
      cp --no-preserve=mode ${fileWatcherAlignedCargoLock} Cargo.lock
    '';
    doCheck = false;
    installPhase = ''
      runHook preInstall
      so_path="$(find target -type f -name 'libhelix_file_watcher.so' -print -quit)"
      test -n "$so_path"
      install -Dm0755 "$so_path" "$out/lib/libhelix_file_watcher.so"
      runHook postInstall
    '';
    meta = {
      description = "Steel FFI native filesystem watcher cdylib for Helix";
      platforms = final.lib.platforms.linux;
    };
  };

  hx-scooter-dylib = final.rustPlatform.buildRustPackage {
    pname = "hx-scooter-dylib";
    version = "0.3.0";
    src = hx-plugin-scooter;
    cargoLock = {
      lockFile = "${hx-plugin-scooter}/Cargo.lock";
      outputHashes = {
        "steel-core-0.8.3" = steelCoreOutputHash;
      };
    };
    cargoBuildFlags = [ "--package" "scooter-hx-engine" ];
    doCheck = false;
    installPhase = ''
      runHook preInstall
      so_path="$(find target -type f -name 'libscooter_hx.so' -print -quit)"
      test -n "$so_path"
      install -Dm0755 "$so_path" "$out/lib/libscooter_hx.so"
      runHook postInstall
    '';
    meta = {
      description = "Steel FFI native project search-and-replace cdylib for Helix scooter.hx";
      platforms = final.lib.platforms.linux;
    };
  };

  helixSteelPlugins = final.runCommand "helix-steel-plugins" {
    passthru = {
      cogNames   = allHelixCogNames;
      dylibNames = allHelixDylibNames;
    };
  } (''
    mkdir -p "$out/cogs" "$out/native"
  '' + final.lib.concatMapStringsSep "\n" (entry: ''
    ln -s ${entry.src} "$out/cogs/${entry.name}"
  '') helixSteelCogEntries + ''
    mkdir -p "$out/cogs/context/queries"
    cp -r --no-preserve=mode ${hx-plugin-context}/. "$out/cogs/context/"
    cp --no-preserve=mode ${clojureContextQuery} "$out/cogs/context/queries/clojure.tsq"
    cp --no-preserve=mode ${janetContextQuery} "$out/cogs/context/queries/janet.tsq"
    cp --no-preserve=mode ${fennelContextQuery} "$out/cogs/context/queries/fennel.tsq"

    mkdir -p "$out/cogs/flash.hx"
    cp -r --no-preserve=mode ${hx-plugin-flash}/. "$out/cogs/flash.hx/"
    cat > "$out/cogs/flash.hx/cog.scm" <<'EOF'
    (define package-name 'flash.hx)
    (define version "0.1.0")
    (define dependencies '())
    EOF

    ln -s ${final.hx-nrepl-dylib}/lib/libsteel_nrepl.so "$out/native/libsteel_nrepl.so"
    ln -s ${final.hx-file-watcher-dylib}/lib/libhelix_file_watcher.so "$out/native/libhelix_file_watcher.so"
    ln -s ${final.hx-scooter-dylib}/lib/libscooter_hx.so "$out/native/libscooter_hx.so"
  '');

  vimPlugins = prev.vimPlugins // {
    smart-splits-backend-tmux =
      if hasPkg prev.vimPlugins "smart-splits-backend-tmux" then prev.vimPlugins.smart-splits-backend-tmux
      else if hasPkg prev.vimPlugins "backend-tmux" then prev.vimPlugins.backend-tmux
      else final.vimUtils.buildVimPlugin {
        pname = "smart-splits-backend-tmux";
        version = "unstable";
        src = smart-splits-backend-tmux;
      };
    smart-splits-backend-zellij-lua =
      if hasPkg prev.vimPlugins "smart-splits-backend-zellij-lua" then prev.vimPlugins.smart-splits-backend-zellij-lua
      else if hasPkg prev.vimPlugins "backend-zellij-lua" then prev.vimPlugins.backend-zellij-lua
      else final.vimUtils.buildVimPlugin {
        pname = "smart-splits-backend-zellij-lua";
        version = "unstable";
        src = smart-splits-backend-zellij-lua;
      };
  };
}
