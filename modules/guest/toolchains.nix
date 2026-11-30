# modules/guest/toolchains.nix
# =============================================================================
# Kikko Guest 50-Language Toolchains, 49 LSPs, 15 Domains & Cross Sysroots
# =============================================================================
/**
  Synthesizes Kikko's strictly Guest-isolated polyglot software stacks across
  50 programming languages (`languages.*`), 49 LSP servers (`lsp.servers.*`),
  15 domain stacks (`domains.*`), and 11 cross-compilation sysroot targets
  (`cross.*`), using `tryEval`-safe attribute probing (`hasPkg`) so Nixpkgs
  deprecation/rename `throw` aliases never break fleet evaluation.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ basePkgs
, lib
, kikkoVars
}:

let
  /**
    Safely test whether `pkgsSet` provides a non-throwing attribute `attr`
    (protecting against `nixos-26.05` `throw` aliases where `pkgsSet ? attr` is `true`).

    # Type

    ```nix
    AttrSet -> String -> Bool
    ```
  */
  hasPkg = pkgsSet: attr:
    builtins.isAttrs pkgsSet
    && (pkgsSet ? ${attr})
    && (builtins.tryEval pkgsSet.${attr}).success;

  /**
    Return `[ pkgsSet.${attr} ]` when `hasPkg pkgsSet attr` holds, else `[]`.

    # Type

    ```nix
    AttrSet -> String -> [Package]
    ```
  */
  optPkg = pkgsSet: attr:
    lib.optional (hasPkg pkgsSet attr) pkgsSet.${attr};

  /**
    Assemble a cross-compilation toolchain and target sysroot bundle (`bin/` links
    plus `share/kikko-sysroots/<name>/{include,lib,bin}`) from a Nixpkgs cross `ccPkg`
    and optional target libraries.

    # Type

    ```nix
    {
      name :: String,
      ccPkg :: Package,
      voidPrefixes ? [String],
      extraTargetPkgs ? [Package],
    } -> Derivation
    ```
  */
  mkCrossToolchain = { name, ccPkg, voidPrefixes ? [], extraTargetPkgs ? [] }:
    let
      bintoolsBin = ccPkg.bintools.bintools_bin or ccPkg.bintools.bintools or ccPkg.bintools or null;
      expandedTargetOutputs = lib.unique (lib.concatMap (p:
        [ p ]
        ++ lib.optional (lib ? getDev) (lib.getDev p)
        ++ lib.optional (lib ? getLib) (lib.getLib p)
        ++ lib.optional (lib ? getBin) (lib.getBin p)
      ) extraTargetPkgs);
    in
    basePkgs.runCommand "kikko-cross-${name}" {} ''
      mkdir -p "$out/bin" "$out/share/kikko-sysroots/${name}/include" "$out/share/kikko-sysroots/${name}/lib" "$out/share/kikko-sysroots/${name}/bin"
      ${lib.optionalString (voidPrefixes != []) ''
        printf '%s\n' ${lib.escapeShellArgs voidPrefixes} > "$out/share/kikko-sysroots/${name}/void-triplets.txt"
      ''}
      ${lib.optionalString (bintoolsBin != null) ''
        for bin in ${bintoolsBin}/bin/*; do
          if [ -x "$bin" ]; then
            ln -sf "$bin" "$out/bin/$(basename "$bin")"
          fi
        done
      ''}
      for bin in ${ccPkg}/bin/*; do
        if [ -x "$bin" ]; then
          ln -sf "$bin" "$out/bin/$(basename "$bin")"
        fi
      done
      for p in ${lib.escapeShellArgs expandedTargetOutputs}; do
        if [ -d "$p/include" ]; then
          cp -rsf "$p/include/"* "$out/share/kikko-sysroots/${name}/include/" 2>/dev/null || true
        fi
        if [ -d "$p/lib" ]; then
          cp -rsf "$p/lib/"* "$out/share/kikko-sysroots/${name}/lib/" 2>/dev/null || true
        fi
        if [ -d "$p/bin" ]; then
          cp -rsf "$p/bin/"*.dll "$out/share/kikko-sysroots/${name}/bin/" 2>/dev/null || true
        fi
      done
    '';

  /**
    Statically linked `qemu-user` wrapper derivation exposing both `qemu-<arch>` and
    `qemu-<arch>-static` binaries for `binfmt_misc` foreign-ELF execution inside Guest VMs.

    # Type

    ```nix
    Derivation
    ```
  */
  qemuUserStaticPkg =
    let
      baseQemuUser = basePkgs.pkgsStatic.qemu-user or basePkgs.qemu-user or basePkgs.qemu;
    in
    basePkgs.runCommand "kikko-qemu-user-static" {} ''
      mkdir -p "$out/bin"
      for bin in ${baseQemuUser}/bin/qemu-*; do
        if [ -x "$bin" ]; then
          bname=$(basename "$bin")
          ln -sf "$bin" "$out/bin/$bname"
          case "$bname" in
            *-static) ;;
            *) ln -sf "$bin" "$out/bin/''${bname}-static" ;;
          esac
        fi
      done
    '';

  /**
    Evaluate the gated language, LSP, domain, and cross-compilation package lists
    for a normalized Guest `vmSpec` against `pkgs`.

    # Type

    ```nix
    AttrSet -> AttrSet
    ```
  */
  mkGuestToolchainPackages =
    { pkgs
    , languages
    , lsp
    , domains
    , remoteDomains
    , cross
    , gui
    , enableHelix
    , isAppVm ? false
    , vmGitPager ? null
    , mkI18nHunspellDicts ? (_: [])
    }:
    let
      lspProviders = {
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
      } // (lsp.providers or {});
      effectiveGitPager   = if vmGitPager != null then vmGitPager else (kikkoVars.gitPager or "delta");
      needsCBuildChain    = languages.c || languages.cpp || languages.objc || languages.carp || languages.jank || languages.jolt;
      gmakeCompatPkg      = pkgs.runCommand "kikko-gmake-compat" {} ''
        mkdir -p "$out/bin"
        ln -s "${pkgs.gnumake}/bin/make" "$out/bin/gmake"
      '';

      enableCrossQemuUser     = cross.enable && (cross.qemuUser or true);
      enableCrossElfBinfmt    = enableCrossQemuUser && (cross.binfmt or true);
      enableCrossZigbuild     = cross.enable && (cross.zigbuild or true) && languages.rust && languages.zig && (hasPkg pkgs "cargo-zigbuild");
      enableCrossMingw        = cross.enable && cross.targets.mingw;
      enableCrossMsvcSdk      = enableCrossMingw && (cross.windows.msvcSdk or true);
      enableCrossWinPackaging = enableCrossMingw && (cross.windows.packaging or true);

      # Accumulate all enabled Python libraries across `languages.python` and `domains.*`
      # into a single `python3.withPackages` environment so `python3` resolves every
      # library on `sys.path` AND exposes console entrypoints (`jupyter-lab`, `west`, `locust`, etc.).
      pythonLibAttrs = lib.unique (
        lib.optionals languages.python [ "pip" "virtualenv" ]
        ++ lib.optionals (domains.qa or false) [ "hypothesis" "locust" "playwright" ]
        ++ lib.optionals (domains.pentest or false) [ "impacket" ]
        ++ lib.optionals (domains.ai or false) [
          "gymnasium" "huggingface-hub" "jupyterlab" "numpy" "onnxruntime" "opencv4"
          "pandas" "polars" "safetensors" "scikit-learn" "scipy" "tensorboard"
          "torch" "torchvision" "transformers"
        ]
        ++ lib.optionals (domains.robotics or false) [ "opencv4" "pybullet" "pymavlink" ]
        ++ lib.optionals (domains.embedded or false) [ "west" ]
      );
      guestPythonEnv =
        if !languages.python && pythonLibAttrs == [] then
          []
        else if (hasPkg pkgs "python3") && (pkgs.python3 ? withPackages) then
          [ (pkgs.python3.withPackages (ps: lib.concatMap (a: optPkg ps a) pythonLibAttrs)) ]
        else
          (optPkg pkgs "python3")
          ++ lib.concatMap (a: optPkg (pkgs.python3Packages or {}) a) pythonLibAttrs;

      allowPrebuiltBinaries  = kikkoVars.allowPrebuiltBinaries or true;
      fallbackBinaryFriendly = (kikkoVars.bootstrap or {}).fallbackBinaryFriendly or false;

      guestDevPackages =
        lib.optionals (!isAppVm) (
          lib.optional allowPrebuiltBinaries pkgs.ante
          ++ lib.optional (!fallbackBinaryFriendly) pkgs.herdr
          ++ (with pkgs; [
            blas
            glib
            gmp
            icu
            kwt
            lapack
            libev
            libevent
            libffi
            libgit2
            libmpc
            libuv
            libxml2
            libxslt
            libyaml
            linuxHeaders
            mise
            mpfr
            neovim
            oniguruma
            patchelf
            pcre2
            pkg-config
            readline
            sqlite
            tinymist
            tree-sitter
            typst
            usage
            zlib
          ])
        )
        ++ lib.optionals (!isAppVm && enableHelix) (
          [
            pkgs.helix-steel
            pkgs.steel-helix
            pkgs.parinfer-rust
            pkgs.scooter
            pkgs.silicon
          ]
          ++ optPkg pkgs "codesnap"
          ++ lib.optional (gui.enable or true) pkgs.wl-clipboard
        )
        ++ lib.optionals languages.ada (
          [ pkgs.gnat pkgs.gprbuild ]
          ++ optPkg pkgs "alire"
        )
        ++ lib.optionals languages.asm (with pkgs; [
          fasm nasm yasm
        ])
        ++ lib.optionals needsCBuildChain (
          (with pkgs; [
            autoconf automake bear bison ccache clang clang-tools cmake flex gcc gdb
            gnum4 gnumake libtool lld lldb llvm meson mold ninja sccache
          ])
          ++ [ gmakeCompatPkg ]
        )
        ++ lib.optionals languages.carp [ pkgs.carp ]
        ++ lib.optionals languages.cpp (
          (with pkgs; [
            boost catch2_3 cppcheck fmt gtest include-what-you-use nlohmann_json spdlog valgrind
          ])
          ++ optPkg pkgs "conan"
        )
        ++ lib.optionals languages.chicken [ pkgs.chicken ]
        ++ lib.optionals (languages.clojure || languages.clojurescript || languages.clojuredart || languages.jolt) (
          (with pkgs; [ clojure babashka leiningen clj-kondo neil ])
          ++ optPkg pkgs "cljfmt"
        )
        ++ lib.optionals languages.clojuredart [ pkgs.clojuredart ]
        ++ lib.optionals languages.clojurescript (
          optPkg pkgs "nbb"
          ++ optPkg pkgs "shadow-cljs"
        )
        ++ lib.optionals (languages.csharp || languages.fsharp) [
          (pkgs.dotnet-sdk_9 or pkgs.dotnet-sdk_8 or pkgs.dotnet-sdk)
        ]
        ++ lib.optionals languages.d (with pkgs; [
          dfmt dmd dtools dub ldc
        ])
        ++ lib.optionals (languages.dart || languages.clojuredart) (with pkgs; [
          dart flutter
        ])
        ++ lib.optionals languages.elm (with pkgs.elmPackages; [
          elm elm-format elm-json elm-review elm-test
        ])
        ++ lib.optionals (languages.erlang || languages.elixir || languages.gleam) (with pkgs; [
          erlang rebar3
        ])
        ++ lib.optionals languages.elixir [ pkgs.elixir ]
        ++ lib.optionals languages.fennel (optPkg pkgs "fnlfmt")
        ++ lib.optionals languages.fsharp (
          optPkg pkgs "fable"
          ++ optPkg pkgs "fantomas"
        )
        ++ lib.optionals (languages.gambit || languages.jolt) [ pkgs.gambit ]
        ++ lib.optionals languages.gleam  [ pkgs.gleam ]
        ++ lib.optionals (languages.go || languages.letgo) [ pkgs.go ]
        ++ lib.optionals languages.guile (
          [ (pkgs.guile_3_0 or pkgs.guile) ]
          ++ optPkg pkgs "guile-hall"
        )
        ++ lib.optionals languages.hare (
          [ pkgs.hare pkgs.qbe ]
          ++ optPkg pkgs "harec"
        )
        ++ lib.optionals languages.haskell (with pkgs; [
          cabal-install ghc stack
        ])
        ++ lib.optionals languages.haxe (
          (with pkgs; [ hashlink haxe neko ])
          ++ lib.optional (!(languages.javascript || languages.clojurescript || languages.fsharp)) pkgs.nodejs_22
        )
        ++ lib.optionals languages.html (
          optPkg pkgs "superhtml"
          ++ optPkg pkgs "prettier"
        )
        ++ lib.optionals languages.hyprland (
          (with pkgs; [
            aquamarine
            cairo
            hwdata
            hyprcursor
            hyprgraphics
            hyprlang
            hyprutils
            hyprwayland-scanner
            libdisplay-info
            libdrm
            libGL
            libglvnd
            libinput
            libliftoff
            libxkbcommon
            mesa
            pango
            pixman
            qt6.qt5compat
            qt6.qtbase
            qt6.qtdeclarative
            qt6.qtmultimedia
            qt6.qtshadertools
            qt6.qtsvg
            qt6.qttools
            qt6.qtwayland
            re2
            seatd
            tomlplusplus
            udev
            vulkan-headers
            vulkan-loader
            wayland
            wayland-protocols
            wayland-scanner
            libxcb
            libxcb-util
            libxcb-errors
            libxcb-render-util
            libxcb-wm
            xwayland
          ])
          ++ optPkg pkgs "quickshell"
          ++ optPkg pkgs "hyprland-qtutils"
          ++ optPkg pkgs "hyprland-qt-support"
        )
        ++ lib.optionals languages.janet (
          [ pkgs.janet ]
          ++ optPkg pkgs "janet-spork"
          ++ optPkg pkgs "nrepl-janet"
        )
        ++ lib.optionals languages.jank [ pkgs.jank ]
        ++ lib.optionals (languages.java || languages.clojuredart || (languages.scala && !languages.mandrel)) [ pkgs.jdk25 ]
        ++ lib.optionals (languages.javascript || languages.clojurescript || languages.fsharp) (with pkgs; [
          biome corepack_22 nodejs_22 pnpm typescript yarn
        ])
        ++ lib.optionals languages.jolt [
          pkgs.jolt
          pkgs.chez
        ]
        ++ lib.optionals languages.julia [ (pkgs.julia-bin or pkgs.julia) ]
        ++ lib.optionals languages.letgo [ pkgs.let-go ]
        ++ lib.optionals languages.mandrel [
          pkgs.graalvmPackages.graalvm-ce
          pkgs.glibc.static
          pkgs.zlib.static
        ]
        ++ lib.optionals languages.nim (
          [ pkgs.nim ]
          ++ optPkg pkgs "nimble"
        )
        ++ lib.optionals languages.objc (
          optPkg pkgs "gnustep-base"
          ++ optPkg pkgs "gnustep-make"
          ++ optPkg pkgs "libobjc"
        )
        ++ lib.optionals (languages.ocaml || languages.reason) (with pkgs; [
          ocaml opam dune_3 ocamlPackages.findlib ocamlPackages.utop
        ])
        ++ lib.optionals languages.php (
          [
            (pkgs.php84 or pkgs.php)
            pkgs.php84Packages.composer
          ]
          ++ optPkg pkgs "phpstan"
          ++ optPkg pkgs.php84Packages "php-cs-fixer"
          ++ optPkg pkgs.php84Packages "psalm"
        )
        ++ lib.optionals languages.reason [ pkgs.ocamlPackages.reason ]
        ++ guestPythonEnv
        ++ lib.optionals languages.python [ pkgs.uv ]
        ++ lib.optionals languages.ruby (with pkgs; [
          bundler rubocop ruby
        ])
        ++ lib.optionals languages.rust (
          (with pkgs; [ rustc cargo rustfmt clippy ])
          ++ optPkg pkgs "rust-docs"
        )
        ++ lib.optionals languages.sbcl [
          (if (pkgs.sbcl ? withPackages) then (pkgs.sbcl.withPackages (ps: optPkg ps "swank")) else pkgs.sbcl)
          pkgs.roswell
        ]
        ++ lib.optionals languages.scala (with pkgs; [
          coursier mill sbt scala scala-cli scalafmt
        ])
        ++ lib.optionals languages.sml (with pkgs; [
          smlnj polyml lunarml mlton
        ])
        ++ lib.optionals languages.swift (
          (with pkgs; [ swift swiftpm ])
          ++ optPkg pkgs "swiftformat"
          ++ optPkg pkgs "swiftlint"
        )
        ++ lib.optionals (languages.swift || languages.objc) (
          (with pkgs; [ libimobiledevice libplist usbmuxd ])
          ++ optPkg pkgs "rcodesign"
          ++ optPkg pkgs "ideviceinstaller"
          ++ optPkg pkgs "ifuse"
        )
        ++ lib.optionals languages.v   [ pkgs.vlang ]
        ++ lib.optionals languages.zig (
          [ pkgs.zig ]
          ++ optPkg pkgs "zigdoc"
          ++ optPkg pkgs "ziglint"
        )
        ++ lib.optionals (effectiveGitPager == "difftastic") (optPkg pkgs "difftastic")
        ++ lib.optionals (effectiveGitPager == "diff-so-fancy") (optPkg pkgs "diff-so-fancy");

      clojureFamilyLspEnabled =
        (languages.clojure       && lsp.servers.clojure)
        || (languages.clojurescript && lsp.servers.clojurescript)
        || (languages.carp          && lsp.servers.carp)
        || (languages.clojuredart   && lsp.servers.clojuredart)
        || (languages.jank          && lsp.servers.jank)
        || (languages.jolt          && lsp.servers.jolt)
        || (languages.letgo         && lsp.servers.letgo);

      jsFamilyLspEnabled =
        (languages.javascript       && lsp.servers.javascript)
        || (languages.clojurescript && lsp.servers.clojurescript)
        || (languages.fsharp        && lsp.servers.fsharp);

      cFamilyNeedsCcls =
        (languages.c && lsp.servers.c && lspProviders.c == "ccls")
        || (languages.cpp && lsp.servers.cpp && lspProviders.cpp == "ccls")
        || (languages.objc && lsp.servers.objc && lspProviders.c == "ccls")
        || (languages.carp && lsp.servers.carp && lspProviders.c == "ccls")
        || (languages.jank && lsp.servers.jank && lspProviders.cpp == "ccls");

      # Wrap `buildPythonPackage` LSP servers as standalone Python applications so
      # their `$out/bin/*` entrypoints carry full `PYTHONPATH` closure at runtime.
      toPyApp = name:
        let
          pyPkgs = pkgs.python3Packages or {};
        in
        if hasPkg pyPkgs name then
          if pyPkgs ? toPythonApplication then
            [ (pyPkgs.toPythonApplication pyPkgs.${name}) ]
          else
            [ pyPkgs.${name} ]
        else
          [];

      perlLanguageServerPkg =
        let
          perlWithLs =
            if (hasPkg pkgs "perl") && (pkgs.perl ? withPackages) then
              pkgs.perl.withPackages (ps: optPkg ps "PerlLanguageServer")
            else
              pkgs.perl;
        in
        pkgs.writeShellScriptBin "perlls" ''
          exec ${perlWithLs}/bin/perl -MPerl::LanguageServer -e Perl::LanguageServer::run -- --nostdio 0 "$@"
        '';

      guestLspPackages =
           lib.optionals (lsp.enable && languages.ada        && lsp.servers.ada)        (optPkg pkgs "ada-language-server")
        ++ lib.optionals (lsp.enable && languages.asm        && lsp.servers.asm)        (optPkg pkgs "asm-lsp")
        ++ lib.optionals (lsp.enable && cFamilyNeedsCcls)                               (optPkg pkgs "ccls")
        ++ lib.optionals (lsp.enable && languages.chicken    && lsp.servers.chicken)    (optPkg pkgs "scheme-langserver" ++ optPkg pkgs "chicken-lsp-server")
        ++ lib.optionals (lsp.enable && clojureFamilyLspEnabled) (
             if lspProviders.clojure == "clojure-lsp" then
               [ pkgs.clojure-lsp ]
             else
               optPkg pkgs "clj-pulse"
           )
        ++ lib.optionals (lsp.enable && languages.csharp     && lsp.servers.csharp) (
             if lspProviders.csharp == "omnisharp" then
               optPkg pkgs "omnisharp-roslyn"
             else if lspProviders.csharp == "roslyn" then
               optPkg pkgs "roslyn-ls"
             else
               optPkg pkgs "csharp-ls"
           )
        ++ lib.optionals (lsp.enable && (languages.javascript || languages.html) && lsp.servers.css) [ pkgs.vscode-langservers-extracted ]
        ++ lib.optionals (lsp.enable && languages.d          && lsp.servers.d)          (optPkg pkgs "serve-d" ++ optPkg pkgs "dcd")
        ++ lib.optionals (lsp.enable && languages.elixir     && lsp.servers.elixir) (
             if lspProviders.elixir == "expert" then
               optPkg (pkgs.beamPackages or {}) "expert"
             else
               [ pkgs.elixir-ls ]
           )
        ++ lib.optionals (lsp.enable && languages.elm        && lsp.servers.elm)        [ pkgs.elmPackages.elm-language-server ]
        ++ lib.optionals (lsp.enable && languages.erlang     && lsp.servers.erlang)     [ pkgs.erlang-language-platform ]
        ++ lib.optionals (lsp.enable && languages.fennel     && lsp.servers.fennel)     [ pkgs.fennel-ls ]
        ++ lib.optionals (lsp.enable && languages.fsharp     && lsp.servers.fsharp)     (optPkg pkgs "fsautocomplete")
        ++ lib.optionals (lsp.enable && languages.go         && lsp.servers.go)         [ pkgs.gopls ]
        ++ lib.optionals (lsp.enable && languages.guile      && lsp.servers.guile)      (optPkg pkgs "guile-lsp-server")
        ++ lib.optionals (lsp.enable && languages.haskell    && lsp.servers.haskell)    [ pkgs.haskell-language-server ]
        ++ lib.optionals (lsp.enable && languages.haxe       && lsp.servers.haxe)       (optPkg pkgs "haxe-language-server")
        ++ lib.optionals (lsp.enable && languages.html       && lsp.servers.html) (
             (if lspProviders.html == "superhtml" then
                optPkg pkgs "superhtml"
              else
                [ pkgs.vscode-langservers-extracted ])
             ++ optPkg pkgs "tailwindcss-language-server"
             ++ optPkg pkgs "emmet-language-server"
           )
        ++ lib.optionals (lsp.enable && languages.hyprland   && lsp.servers.hyprland)   (optPkg pkgs "hyprls")
        ++ lib.optionals (lsp.enable && languages.janet      && lsp.servers.janet)      (optPkg pkgs "janet-lsp")
        ++ lib.optionals (lsp.enable && ((languages.java && lsp.servers.java) || (languages.mandrel && lsp.servers.mandrel))) [ pkgs.jdt-language-server ]
        ++ lib.optionals (lsp.enable && jsFamilyLspEnabled) (
             (if lspProviders.javascript == "vtsls" then
                optPkg pkgs "vtsls"
              else if lspProviders.javascript == "tsgo" then
                # `typescript-go` symlinks `$out/bin/tsc -> tsgo`; mark lowPrio so it
                # never collides with `pkgs.typescript`'s `$out/bin/tsc` in `buildEnv`.
                lib.optional (hasPkg pkgs "typescript-go") (lib.lowPrio pkgs.typescript-go)
              else
                [ pkgs.typescript-language-server ])
             ++ [ pkgs.vscode-langservers-extracted ]
           )
        ++ lib.optionals (lsp.enable && languages.lua        && lsp.servers.lua) (
             if lspProviders.lua == "emmylua-ls" then
               optPkg pkgs "emmylua-ls"
             else
               [ pkgs.lua-language-server ]
           )
        ++ lib.optionals (lsp.enable && languages.nim        && lsp.servers.nim) (
             if lspProviders.nim == "nimlsp" then
               optPkg pkgs "nimlsp"
             else
               optPkg pkgs "nimlangserver"
           )
        ++ lib.optionals (lsp.enable && ((languages.ocaml && lsp.servers.ocaml) || (languages.reason && lsp.servers.reason))) [ pkgs.ocamlPackages.ocaml-lsp ]
        ++ lib.optionals (lsp.enable && languages.perl       && lsp.servers.perl) (
             if lspProviders.perl == "perlnavigator" then
               optPkg pkgs "perlnavigator"
             else if lspProviders.perl == "perl-languageserver" then
               lib.optional ((hasPkg pkgs "perlPackages") && (hasPkg pkgs.perlPackages "PerlLanguageServer")) perlLanguageServerPkg
             else
               [ pkgs.perlPackages.PLS ]
           )
        ++ lib.optionals (lsp.enable && languages.php        && lsp.servers.php) (
             if lspProviders.php == "intelephense" then
               optPkg pkgs "intelephense"
             else
               optPkg pkgs "phpactor"
           )
        ++ lib.optionals (lsp.enable && languages.python     && lsp.servers.python) (
             (if lspProviders.python == "basedpyright" then
                optPkg pkgs "basedpyright"
              else if lspProviders.python == "ty" then
                optPkg pkgs "ty"
              else if lspProviders.python == "pyrefly" then
                optPkg pkgs "pyrefly"
              else if lspProviders.python == "zuban" then
                optPkg pkgs "zuban"
              else if lspProviders.python == "pylsp" then
                toPyApp "python-lsp-server"
              else if lspProviders.python == "jedi" then
                toPyApp "jedi-language-server"
              else
                [ pkgs.pyright ])
             ++ [ pkgs.ruff ]
           )
        ++ lib.optionals (lsp.enable && languages.ruby       && lsp.servers.ruby) (
             if lspProviders.ruby == "solargraph" then
               optPkg pkgs "solargraph"
             else
               [ pkgs.ruby-lsp ]
           )
        ++ lib.optionals (lsp.enable && languages.rust       && lsp.servers.rust)       [ pkgs.rust-analyzer ]
        ++ lib.optionals (lsp.enable && languages.sbcl       && lsp.servers.sbcl)       (optPkg pkgs "cl-lsp")
        ++ lib.optionals (lsp.enable && languages.scala      && lsp.servers.scala)      (optPkg pkgs "metals")
        ++ lib.optionals (lsp.enable && languages.sml        && lsp.servers.sml)        [ pkgs.millet ]
        ++ lib.optionals (lsp.enable && ((languages.swift && lsp.servers.swift) || (languages.objc && lsp.servers.objc))) (optPkg pkgs "sourcekit-lsp")
        ++ lib.optionals (lsp.enable && languages.v          && lsp.servers.v)          (optPkg pkgs "v-analyzer")
        ++ lib.optionals (lsp.enable && languages.zig        && lsp.servers.zig)        [ pkgs.zls ];

      guestDomainPackages =
        lib.optionals (domains.qa or false) (with pkgs; [
          bats
          hurl
          hyperfine
          jq
          k6
          playwright-driver
          playwright-test
          trivy
          vegeta
        ])
        ++ lib.optionals (domains.ux or false) (
          (with pkgs; [
            gimp
            imagemagick
            inkscape
            krita
            libavif
            libwebp
            lighthouse
            playwright-driver
            playwright-test
          ])
          ++ optPkg pkgs "freerdp"
        )
        ++ lib.optionals (domains.dba or false) (with pkgs; [
          atlas
          clickhouse
          dbmate
          duckdb
          harlequin
          lazysql
          litecli
          mariadb
          mycli
          pgcli
          postgresql_17
          sqitchPg
          sqitchSqlite
          sqlfluff
          sqlite-interactive
          usql
          valkey
        ])
        ++ lib.optionals (domains.gamedev or false) (
          (with pkgs; [
            SDL2
            blender
            glslang
            godot_4
            libresprite
            love
            raylib
            sdl3
            shaderc
            spirv-tools
            tiled
          ])
          ++ optPkg pkgs "vulkan-tools"
        )
        ++ lib.optionals (domains.netadmin or false) (
          (with pkgs; [
            bandwhich
            dnsutils
            doggo
            frr
            ipcalc
            iperf3
            mtr
            net-snmp
            netcat-gnu
            nftables
            nmap
            socat
            tcpdump
            termshark
            trippy
            tshark
            wireguard-tools
            wireshark
          ])
          ++ optPkg pkgs "pwru"
        )
        ++ lib.optionals (domains.pentest or false) (
          (with pkgs; [
            aircrack-ng
            bettercap
            binwalk
            bloodhound-ce
            bloodhound-py
            burpsuite
            caido-cli
            caido-desktop
            cyberchef
            feroxbuster
            ffuf
            flashrom
            fq
            frida-tools
            gdb
            gef
            ghidra
            gobuster
            hackrf
            hashcat
            httpx
            iaito
            imhex
            john
            kismet
            masscan
            metasploit
            mitmproxy
            netexec
            nmap
            nuclei
            radare2
            responder
            rizin
            rtl-sdr
            rustscan
            sqlmap
            subfinder
            thc-hydra
            urh
            yara
            zap
          ])
          ++ optPkg pkgs "pwru"
        )
        ++ lib.optionals (domains.streaming or false) [
          (if (hasPkg pkgs "wrapOBS") && (lib.isFunction pkgs.wrapOBS) then
            (pkgs.wrapOBS {
              plugins = with pkgs.obs-studio-plugins; [
                wlrobs
                obs-vkcapture
                obs-pipewire-audio-capture
                obs-websocket
              ];
            })
           else
            pkgs.obs-studio)
          pkgs.ffmpeg-full
          pkgs.mpv
          pkgs.streamlink
          pkgs.v4l-utils
          pkgs.yt-dlp
        ]
        ++ lib.optionals (domains.video or false) [
          pkgs.audacity
          pkgs.ffmpeg-full
          pkgs.frei0r
          pkgs.handbrake
          pkgs.kdePackages.kdenlive
          pkgs.mediainfo
          pkgs.mkvtoolnix
          pkgs.shotcut
          pkgs.sox
        ]
        ++ lib.optionals (domains.webdev or false) [
          pkgs.gradle
          pkgs.hugo
          pkgs.kikko-webdev-templates
          pkgs.live-server
          pkgs.luarocks
          pkgs.maven
          pkgs.openresty
          (if (hasPkg pkgs "perl") && (pkgs.perl ? withPackages) then
            lib.hiPrio (pkgs.perl.withPackages (ps: optPkg ps "Mojolicious"))
           else
            pkgs.perlPackages.Mojolicious)
        ]
        ++ lib.optionals (domains.webmaster or false) (with pkgs; [
          caddy
          certbot
          gatus
          goaccess
          hey
          lychee
          mailpit
          msmtp
          nginx
          prometheus
          prometheus-alertmanager
          prometheus-blackbox-exporter
          siege
          step-cli
          swaks
          uptime-kuma
        ])
        ++ lib.optionals (domains.ai or false) (with pkgs; [
          llama-cpp
          ollama
        ])
        ++ lib.optionals (domains.robotics or false) (with pkgs; [
          bullet
          can-utils
          eigen
          mujoco
          opencv
          pcl
          urdfdom
          zenoh
        ])
        ++ lib.optionals (domains.embedded or false) (with pkgs; [
          avrdude
          dfu-util
          dtc
          esptool
          flashrom
          minicom
          openocd
          picocom
          picotool
          platformio-core
          probe-rs-tools
          pulseview
          sigrok-cli
          stm32flash
          tio
          ubootTools
        ])
        ++ lib.optionals (domains.office or false) (
          (with pkgs; [
            hunspell
            libreoffice-fresh
            pandoc
            pdfarranger
            poppler-utils
            qpdf
            xournalpp
          ])
          ++ lib.optional ((hasPkg pkgs "hunspellDicts") && (hasPkg pkgs.hunspellDicts "en_US")) pkgs.hunspellDicts.en_US
          ++ mkI18nHunspellDicts pkgs
        )
        ++ lib.optionals (remoteDomains.tailscale or false) [ pkgs.tailscale ]
        ++ lib.optionals (remoteDomains.syncthing or false) (
          [ pkgs.syncthing ]
          ++ optPkg pkgs "syncthingtray-minimal"
        )
        ++ lib.optionals (remoteDomains.localsend or false) [ pkgs.localsend ]
        ++ lib.optionals (remoteDomains.filen     or false) [ pkgs.filen-cli pkgs.filen-desktop ];

      guestCrossToolchainPackages =
        lib.optionals cross.enable (
             lib.optionals enableCrossQemuUser [ qemuUserStaticPkg ]
          ++ lib.optionals enableCrossZigbuild [ pkgs.cargo-zigbuild ]
          ++ lib.optionals cross.targets.aarch64 [
            (mkCrossToolchain {
              name = "aarch64-unknown-linux-gnu";
              ccPkg = pkgs.pkgsCross.aarch64-multiplatform.stdenv.cc;
              voidPrefixes = [ "aarch64-linux-gnu" ];
            })
            (mkCrossToolchain {
              name = "aarch64-unknown-linux-musl";
              ccPkg = pkgs.pkgsCross.aarch64-multiplatform-musl.stdenv.cc;
              voidPrefixes = [ "aarch64-linux-musl" ];
            })
          ]
          ++ lib.optionals cross.targets.riscv64 [
            (mkCrossToolchain {
              name = "riscv64-unknown-linux-gnu";
              ccPkg = pkgs.pkgsCross.riscv64.stdenv.cc;
              voidPrefixes = [ "riscv64-linux-gnu" ];
            })
            (mkCrossToolchain {
              name = "riscv64-none-elf";
              ccPkg = pkgs.pkgsCross.riscv64-embedded.stdenv.cc;
              voidPrefixes = [ "riscv64-none-elf" ];
            })
          ]
          ++ lib.optionals cross.targets.arm [
            (mkCrossToolchain {
              name = "armv7l-unknown-linux-gnueabihf";
              ccPkg = pkgs.pkgsCross.armv7l-hf-multiplatform.stdenv.cc;
              voidPrefixes = [ "armv7l-linux-gnueabihf" "arm-linux-gnueabihf" ];
            })
            (mkCrossToolchain {
              name = "arm-none-eabi";
              ccPkg = pkgs.pkgsCross.arm-embedded.stdenv.cc;
              voidPrefixes = [ "arm-none-eabi" ];
            })
          ]
          ++ lib.optionals cross.targets.x86_64Musl [
            (mkCrossToolchain {
              name = "x86_64-unknown-linux-musl";
              ccPkg = pkgs.pkgsCross.musl64.stdenv.cc;
              voidPrefixes = [ "x86_64-linux-musl" ];
            })
            pkgs.musl.dev
          ]
          ++ lib.optionals cross.targets.i686 [
            (mkCrossToolchain {
              name = "i686-unknown-linux-gnu";
              ccPkg = pkgs.pkgsCross.gnu32.stdenv.cc;
              voidPrefixes = [ "i686-linux-gnu" ];
            })
            (mkCrossToolchain {
              name = "i686-unknown-linux-musl";
              ccPkg = pkgs.pkgsCross.musl32.stdenv.cc;
              voidPrefixes = [ "i686-linux-musl" ];
            })
          ]
          ++ lib.optionals cross.targets.ppc64le [
            (mkCrossToolchain {
              name = "powerpc64le-unknown-linux-gnu";
              ccPkg = pkgs.pkgsCross.powernv.stdenv.cc;
              voidPrefixes = [ "powerpc64le-linux-gnu" ];
            })
          ]
          ++ lib.optionals cross.targets.s390x [
            (mkCrossToolchain {
              name = "s390x-unknown-linux-gnu";
              ccPkg = pkgs.pkgsCross.s390x.stdenv.cc;
              voidPrefixes = [ "s390x-linux-gnu" ];
            })
          ]
          ++ lib.optionals cross.targets.mipsel [
            (mkCrossToolchain {
              name = "mipsel-unknown-linux-gnu";
              ccPkg = pkgs.pkgsCross.mipsel-linux-gnu.stdenv.cc;
              voidPrefixes = [ "mipsel-linux-gnu" ];
            })
          ]
          ++ lib.optionals enableCrossMingw (
            [
              (mkCrossToolchain {
                name = "x86_64-w64-mingw32";
                ccPkg = pkgs.pkgsCross.mingwW64.stdenv.cc;
                voidPrefixes = [ "x86_64-w64-mingw32" ];
                extraTargetPkgs =
                  [
                    pkgs.pkgsCross.mingwW64.windows.pthreads
                    pkgs.pkgsCross.mingwW64.stdenv.cc.cc
                  ]
                  ++ optPkg pkgs.pkgsCross.mingwW64.windows "mcfgthreads";
              })
              (mkCrossToolchain {
                name = "i686-w64-mingw32";
                ccPkg = pkgs.pkgsCross.mingw32.stdenv.cc;
                voidPrefixes = [ "i686-w64-mingw32" ];
                extraTargetPkgs =
                  [
                    pkgs.pkgsCross.mingw32.windows.pthreads
                    pkgs.pkgsCross.mingw32.stdenv.cc.cc
                  ]
                  ++ optPkg pkgs.pkgsCross.mingw32.windows "mcfgthreads";
              })
            ]
            ++ lib.optionals enableCrossMsvcSdk (
              [
                pkgs.clang
                pkgs.lld
                pkgs.llvm
              ]
              ++ optPkg pkgs "xwin"
              ++ lib.optionals languages.rust (optPkg pkgs "cargo-xwin")
            )
            ++ lib.optionals enableCrossWinPackaging (
              [
                pkgs.icoutils
                pkgs.msitools
                pkgs.nsis
                pkgs.osslsigncode
              ]
              ++ optPkg pkgs "pev"
            )
          )
          ++ lib.optionals cross.targets.avr [
            (mkCrossToolchain {
              name = "avr";
              ccPkg = pkgs.pkgsCross.avr.stdenv.cc;
              voidPrefixes = [ "avr" ];
            })
          ]
          ++ lib.optionals cross.targets.wasi (
            [ pkgs.binaryen pkgs.wabt pkgs.wasmtime ]
            ++ optPkg pkgs "wasmer"
          )
        );
    in
    {
      inherit
        enableCrossQemuUser
        enableCrossElfBinfmt
        enableCrossMingw
        guestDevPackages
        guestLspPackages
        guestDomainPackages
        guestCrossToolchainPackages;
    };
in
{
  inherit
    hasPkg
    optPkg
    mkCrossToolchain
    qemuUserStaticPkg
    mkGuestToolchainPackages;
}
