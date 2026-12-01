# pkgs/clojure-dialects.nix
# =============================================================================
# Five Native / Cross-Host Clojure Dialects (`carp`, `clojuredart`, `jank`, `jolt`, `let-go`)
# =============================================================================
/**
  Constructs Kikko's five native and cross-host Clojure dialect compilers
  (`carp`, `clojuredart`, `jank`, `jolt`, and `let-go`).

  # Type

  ```nix
  { inputs :: AttrSet, allowPrebuiltBinaries ? Bool } -> AttrSet -> AttrSet -> AttrSet
  ```

  # Inputs

  `ctx`
  : Flake inputs record and optional prebuilt-binary policy (`{ inputs, allowPrebuiltBinaries ? true }`).

  `final`
  : Fixed-point `pkgs` overlay result.

  `prev`
  : Previous `pkgs` layer.
*/
{ inputs, allowPrebuiltBinaries ? true }:
final: _prev:
let
  inherit (inputs)
    carp-src
    clojuredart-src
    jolt-src
    let-go-src
    let-go-dist;

  hasPkg = set: attr:
    builtins.isAttrs set && (set ? ${attr}) && (builtins.tryEval set.${attr}).success;
in
{
  carp =
    let
      rawCarp = final.haskellPackages.callPackage (
        { mkDerivation
        , ansi-terminal
        , array
        , base
        , blaze-html
        , blaze-markup
        , cmark
        , containers
        , directory
        , edit-distance
        , filepath
        , hashable
        , haskeline
        , lib
        , mtl
        , open-browser
        , optparse-applicative
        , parsec
        , process
        , split
        , text
        }:
        mkDerivation {
          pname = "CarpHask";
          version = "0.6.0.0";
          src = carp-src;
          isLibrary = true;
          isExecutable = true;
          doCheck = false;
          doHaddock = false;
          libraryHaskellDepends = [
            ansi-terminal
            array
            base
            blaze-html
            blaze-markup
            cmark
            containers
            directory
            edit-distance
            filepath
            hashable
            haskeline
            mtl
            open-browser
            parsec
            process
            split
            text
          ];
          executableHaskellDepends = [
            base
            containers
            directory
            filepath
            haskeline
            optparse-applicative
            parsec
            process
          ];
          postPatch = ''
            substituteInPlace CarpHask.cabal --replace-quiet "-Werror" ""
            patchShebangs .
          '';
          description = "Statically typed Clojure-inspired Lisp without GC that compiles to standalone C";
          license = lib.licenses.asl20;
          mainProgram = "carp";
        }
      ) {};
    in
    final.haskell.lib.compose.overrideCabal (old: {
      buildTools = (old.buildTools or []) ++ [ final.makeBinaryWrapper final.clang ];
      postInstall = (old.postInstall or "") + ''
        mkdir -p "$out/share/carp"
        cp -r --no-preserve=mode ${carp-src}/. "$out/share/carp/"
        for bin in carp carp-header-parse; do
          if [ -x "$out/bin/$bin" ]; then
            wrapProgram "$out/bin/$bin" \
              --set-default CARP_DIR "$out/share/carp" \
              --prefix PATH : "${final.lib.makeBinPath [ final.clang final.pkg-config ]}"
          fi
        done
      '';
    }) (final.haskell.lib.compose.doJailbreak rawCarp);

  # Note: ClojureDart (`cljd`) resolves `org.clojure/clojure` via `tools.deps` (`~/.m2`)
  # on first project init unless an offline Maven repo is mounted in `~/.m2/repository`.
  clojuredart = final.stdenvNoCC.mkDerivation {
    pname = "clojuredart";
    version = "0.9-unstable";
    src = clojuredart-src;
    dontBuild = true;
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/share/clojuredart" "$out/bin"
      cp -r --no-preserve=mode . "$out/share/clojuredart/"
      cat > "$out/bin/cljd" <<EOF
      #!/bin/sh
      export PATH="${final.lib.makeBinPath [ final.clojure final.jdk25 final.dart final.flutter final.git final.gnugrep ]}\''${PATH:+:\$PATH}"
      if [ -f deps.edn ] && grep -q ':cljd' deps.edn 2>/dev/null; then
        exec ${final.clojure}/bin/clojure -M:cljd "\$@"
      fi
      exec ${final.clojure}/bin/clojure \
        -Sdeps '{:deps {tensegritics/clojuredart {:local/root "'"$out/share/clojuredart"'"}}}' \
        -M -m cljd.build "\$@"
      EOF
      chmod 0755 "$out/bin/cljd"
      runHook postInstall
    '';
    meta = {
      description = "Tensegritics ClojureDart compiler and cljd CLI targeting Dart and Flutter";
      mainProgram = "cljd";
    };
  };

  jank =
    let
      jankRev = "a013d8dfe6b6ab18618ac20d73a5e99f50af2433";
      flakeLock = builtins.fromJSON (builtins.readFile ../flake.lock);
      lockedJankRev = (((flakeLock.nodes or {}).jank-src or {}).locked or {}).rev or null;
      llvmPkgs =
        if hasPkg final "llvmPackages_23" then final.llvmPackages_23
        else if hasPkg final "llvmPackages_22" then final.llvmPackages_22
        else final.llvmPackages;
      jankFullSrc = final.fetchFromGitHub {
        owner = "jank-lang";
        repo = "jank";
        rev = jankRev;
        fetchSubmodules = true;
        hash = "sha256-0DpQYmLFqgKXZL7nIZ4qvcx0ddhFY9JYruqqFs/xeXo=";
      };
      libdwarfLiteSrc = final.fetchFromGitHub {
        owner = "jeremy-rifkin";
        repo = "libdwarf-lite";
        rev = "5dfb2cd2aacf2bf473e5bfea79e41289f88b3a5f";
        hash = "sha256-K0vmGJhQgNV3mEShPoIMNnInTkttkj1LD7jByj+/RwA=";
      };
      zstdFetchSrc = final.fetchFromGitHub {
        owner = "facebook";
        repo = "zstd";
        rev = "v1.5.7";
        hash = "sha256-tNFWIT9ydfozB8dWcmTMuZLCQmQudTFJIkSr0aG7S44=";
      };
    in
    assert (lockedJankRev != null) -> (lockedJankRev == jankRev);
    llvmPkgs.stdenv.mkDerivation {
      pname = "jank";
      version = "0.1-unstable-2026-11";
      src = jankFullSrc;
      passthru = {
        extraFodSrcs = [ jankFullSrc libdwarfLiteSrc zstdFetchSrc ];
      };
      strictDeps = true;
      nativeBuildInputs = [
        llvmPkgs.clang
        final.cmake
        final.git
        final.ninja
        final.makeBinaryWrapper
      ];
      buildInputs = [
        llvmPkgs.libclang.dev
        llvmPkgs.libllvm.dev
        final.bzip2
        final.zstd
        final.libedit
        final.libxml2
        final.boost
      ];
      hardeningDisable = [ "fortify" ];
      doCheck = false;
      postPatch = ''
        if [ -f ./compiler+runtime/bin/ar-merge ]; then
          patchShebangs ./compiler+runtime/bin/ar-merge
        fi
      '';
      cmakeBuildDir = "./compiler+runtime/build";
      cmakeDir = "..";
      cmakeFlags = [
        "-DCMAKE_SKIP_RPATH=ON"
        "-DFETCHCONTENT_SOURCE_DIR_LIBDWARF=${libdwarfLiteSrc}"
        "-DFETCHCONTENT_SOURCE_DIR_ZSTD=${zstdFetchSrc}"
        (final.lib.cmakeBool "jank_unity_build" true)
        (final.lib.cmakeBool "jank_test" false)
        (final.lib.cmakeBool "jank_force_phase_2" true)
      ];
      env.LC_ALL = "C.UTF-8";
      postFixup = ''
        if [ -x "$out/bin/jank" ]; then
          JANK_FLAGS=""
          for f in \
            "${final.binutils}/nix-support/libc-ldflags" \
            "${llvmPkgs.clang}/nix-support/cc-cflags" \
            "${llvmPkgs.clang}/nix-support/libc-cflags" \
            "${llvmPkgs.clang}/nix-support/libc-crt1-cflags" \
            "${llvmPkgs.clang}/nix-support/libcxx-cxxflags" \
            "${llvmPkgs.clang}/nix-support/libcxx-ldflags" \
            "${llvmPkgs.clang}/nix-support/cc-ldflags"; do
            if [ -r "$f" ]; then
              JANK_FLAGS="$JANK_FLAGS $(tr '\n' ' ' < "$f")"
            fi
          done
          wrapProgram "$out/bin/jank" \
            --argv0 "$out/bin/.jank-wrapped" \
            --prefix JANK_EXTRA_FLAGS ":" "$JANK_FLAGS $NIX_CFLAGS_COMPILE $NIX_LDFLAGS"
        fi
      '';
      meta = {
        description = "Native Clojure dialect hosted on LLVM with seamless C++ interop";
        homepage = "https://jank-lang.org";
        mainProgram = "jank";
      };
    };

  jolt =
    let
      joltRev = "54ded1dfd98a30a4c7677891e209eac14ab7d4bd";
      chezPatchDir = "${jolt-src}/host/chez/chez-patches";
      chezPatchFiles =
        if builtins.pathExists chezPatchDir then
          builtins.sort builtins.lessThan (
            builtins.filter (f: final.lib.hasSuffix ".patch" f) (
              builtins.attrNames (builtins.readDir chezPatchDir)
            )
          )
        else
          [];
      patchedChez = final.chez.overrideAttrs (old: {
        patches = (old.patches or []) ++ map (f: "${chezPatchDir}/${f}") chezPatchFiles;
      });
      joltFullSrc = final.fetchFromGitHub {
        owner = "jolt-lang";
        repo = "jolt";
        rev = joltRev;
        fetchSubmodules = true;
        hash = "sha256-a/R6dOi17K7AUyGrGDEHOJ2UNdnEWPvj28cfXnzlAoY=";
      };
    in
    assert (jolt-src ? rev) -> (jolt-src.rev == joltRev);
    final.stdenv.mkDerivation {
      pname = "jolt";
      version = "0.1-unstable-54ded1df";
      src = joltFullSrc;
      passthru = {
        lockedSrc    = jolt-src;
        extraFodSrcs = [ joltFullSrc ];
      };
      strictDeps = true;
      dontConfigure = true;
      nativeBuildInputs = [
        patchedChez
        final.makeBinaryWrapper
        final.pkg-config
        final.xxd
      ];
      buildInputs = [
        final.lz4
        final.zlib
        final.ncurses
        final.openssl
        final.libuuid
      ];
      env.JOLT_VERSION = "54ded1df";
      buildPhase = ''
        runHook preBuild
        scheme --script host/chez/build-jolt.ss release target/release/jolt
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        install -Dm0755 target/release/jolt "$out/bin/jolt"
        runHook postInstall
      '';
      postFixup = ''
        wrapProgram "$out/bin/jolt" \
          --prefix PATH : "${final.lib.makeBinPath [ final.git final.gcc ]}" \
          --set-default JOLT_OPENSSL_LIBDIR "${final.lib.makeLibraryPath [ final.openssl ]}" \
          --set-default SSL_CERT_FILE "${final.cacert}/etc/ssl/certs/ca-bundle.crt"
      '';
      meta = {
        description = "Self-hosted Clojure dialect on Chez Scheme and Gambit Scheme with C FFI";
        homepage = "https://jolt-lang.net";
        mainProgram = "jolt";
      };
    };

  let-go =
    let
      goPkg = if hasPkg final "go_1_27" then final.go_1_27 else final.go;
      buildGo127 = final.buildGoModule.override { go = goPkg; };
    in
    if allowPrebuiltBinaries then
      final.stdenv.mkDerivation {
        pname = "let-go";
        version = "1.13.0";
        src = let-go-dist;
        sourceRoot = ".";
        dontConfigure = true;
        dontBuild = true;
        nativeBuildInputs = [ final.makeBinaryWrapper ];
        installPhase = ''
          runHook preInstall
          mkdir -p "$out/bin"
          install -Dm0755 "$(find . -maxdepth 2 -type f -name lg | head -n 1)" "$out/bin/.lg-unwrapped"
          # Release binaries pin their own versioned Go module; do NOT override LETGO_SRC
          # with a mismatched post-v1.13.0 `let-go-src` checkout.
          makeWrapper "$out/bin/.lg-unwrapped" "$out/bin/lg" \
            --prefix PATH : "${final.lib.makeBinPath [ goPkg ]}"
          runHook postInstall
        '';
        passthru.isPrebuiltBinary = true;
        meta = {
          description = "Bytecode-compiled Clojure dialect written in Go with goroutines, channels, and nREPL";
          homepage = "https://github.com/nooga/let-go";
          mainProgram = "lg";
          platforms = [ "x86_64-linux" ];
        };
      }
    else
      buildGo127 {
        pname = "let-go";
        version = "1.13.0-unstable-e37ed20";
        src = let-go-src;
        vendorHash = "sha256-nif2xb36bFTnXp5Kz+JI6GWATQkSV/yCZZipmsyJoPI=";
        subPackages = [ "." ];
        allowGoReference = true;
        env.CGO_ENABLED = 0;
        ldflags = [ "-s" "-w" "-X" "main.version=1.13.0-unstable-e37ed20" ];
        doCheck = false;
        nativeBuildInputs = [ final.makeBinaryWrapper ];
        postInstall = ''
          mkdir -p "$out/share/let-go"
          cp -r --no-preserve=mode ${let-go-src}/. "$out/share/let-go/"
          if [ -x "$out/bin/let-go" ]; then
            mv "$out/bin/let-go" "$out/bin/.lg-unwrapped"
          elif [ -x "$out/bin/lg" ]; then
            mv "$out/bin/lg" "$out/bin/.lg-unwrapped"
          fi
          makeWrapper "$out/bin/.lg-unwrapped" "$out/bin/lg" \
            --set-default LETGO_SRC "$out/share/let-go" \
            --prefix PATH : "${final.lib.makeBinPath [ goPkg ]}"
        '';
        passthru.isPrebuiltBinary = false;
        meta = {
          description = "Bytecode-compiled Clojure dialect written in Go with goroutines, channels, and nREPL";
          homepage = "https://github.com/nooga/let-go";
          mainProgram = "lg";
          platforms = final.lib.platforms.linux;
        };
      };
}
