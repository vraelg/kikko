# pkgs/clojure-dialects.nix
# =============================================================================
# Three Native / Cross-Host Clojure Dialects (`carp`, `clojuredart`, `let-go`)
# =============================================================================
/**
  Constructs Kikko's three native and cross-host Clojure dialect compilers
  (`carp`, `clojuredart`, and `let-go`).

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
final: _prev:
let
  inherit (inputs)
    carp-src
    clojuredart-src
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
