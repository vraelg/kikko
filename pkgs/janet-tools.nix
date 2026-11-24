# pkgs/janet-tools.nix
# =============================================================================
# Upstream Janet Developer Tooling (`janet-spork`, `nrepl-janet`, `janet-lsp`)
# =============================================================================
# Note: Kikko's own first-party `.janet` scripts and CLIs intentionally remain
# 100% `spork`-free (`libjanet` core only, ready for KikkoScript); these derivations
# exist strictly to satisfy Guest-side `janet-lsp`, `janet-nrepl`, and `janet-format`.
/**
  Constructs Guest-side Janet language-server and nREPL packages (`janet-spork`,
  `nrepl-janet`, and `janet-lsp`).

  # Type

  ```nix
  { inputs :: AttrSet } -> AttrSet -> AttrSet -> AttrSet
  ```

  # Inputs

  `ctx`
  : Flake inputs record (`{ inputs }`).

  `final`
  : Fixed-point `pkgs` overlay result.

  `prev`
  : Previous `pkgs` layer.
*/
{ inputs }:
final: prev:
let
  inherit (inputs)
    janet-spork-src
    nrepl-janet-src
    janet-cmd-src
    janet-lsp-src;

  hasPrevPkg = attr:
    (prev ? ${attr}) && (builtins.tryEval prev.${attr}).success;
in
{
  janet-spork = final.stdenv.mkDerivation {
    pname = "janet-spork";
    version = "1.2.0";
    src = janet-spork-src;
    nativeBuildInputs = [ final.buildPackages.janet ];
    buildInputs = [ final.janet ];
    buildPhase = ''
      runHook preBuild
      mkdir -p build/spork
      JANET_INC="${final.janet}/include/janet"
      for mod in json rawterm crc utf8 tarray cmath base64; do
        "$CC" -shared -fPIC -O2 -I"$JANET_INC" -Isrc "src/''${mod}.c" -lm -o "build/spork/''${mod}.so"
      done
      "$CC" -shared -fPIC -O2 -D_LARGEFILE64_SOURCE -I"$JANET_INC" -Ideps/miniz src/zip.c deps/miniz/miniz.c -o build/spork/zip.so
      JANET_PATH=. "${final.buildPackages.janet}/bin/janet" -e '(dofile "spork/gfx2d-codegen.janet")' > build/gfx2d.c
      JANET_PATH=. "${final.buildPackages.janet}/bin/janet" -e '(dofile "src/stb.janet")' > build/stb.c
      "$CC" -shared -fPIC -O2 -I"$JANET_INC" -Ideps/stb -Ideps build/gfx2d.c build/stb.c -lm -o build/spork/gfx2d.so
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/lib/janet/spork" "$out/bin" "$out/share/janet-spork"
      cp -r --no-preserve=mode spork/. "$out/lib/janet/spork/"
      cp -r --no-preserve=mode build/spork/*.so "$out/lib/janet/spork/"
      cp --no-preserve=mode bin/janet-format bin/janet-netrepl "$out/share/janet-spork/"
      cat > "$out/bin/janet-format" <<EOF
      #!/bin/sh
      export JANET_PATH="$out/lib/janet\''${JANET_PATH:+:\$JANET_PATH}"
      exec ${final.janet}/bin/janet -w none "$out/share/janet-spork/janet-format" "\$@"
      EOF
      cat > "$out/bin/janet-netrepl" <<EOF
      #!/bin/sh
      export JANET_PATH="$out/lib/janet\''${JANET_PATH:+:\$JANET_PATH}"
      exec ${final.janet}/bin/janet -w none "$out/share/janet-spork/janet-netrepl" "\$@"
      EOF
      chmod 0755 "$out/bin/janet-format" "$out/bin/janet-netrepl"
      runHook postInstall
    '';
    meta = {
      description = "Upstream Janet utility library, formatter, and netrepl for Guest VM tooling";
      mainProgram = "janet-format";
    };
  };

  nrepl-janet = final.stdenvNoCC.mkDerivation {
    pname = "nrepl-janet";
    version = "0.5.1";
    src = nrepl-janet-src;
    dontConfigure = true;
    dontBuild = true;
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/lib/janet/nrepl" "$out/bin" "$out/share/nrepl-janet"
      cp -r --no-preserve=mode src/nrepl/. "$out/lib/janet/nrepl/"
      cat > "$out/share/nrepl-janet/run.janet" <<'EOF'
      (import nrepl)
      (def args (slice (dyn :args) 1))
      (def host (get args 0 "127.0.0.1"))
      (def port (get args 1 "9999"))
      (nrepl/run-server host port)
      EOF
      cat > "$out/bin/janet-nrepl" <<EOF
      #!/bin/sh
      export JANET_PATH="$out/lib/janet:${final.janet-spork}/lib/janet\''${JANET_PATH:+:\$JANET_PATH}"
      exec ${final.janet}/bin/janet -w none "$out/share/nrepl-janet/run.janet" "\$@"
      EOF
      chmod 0755 "$out/bin/janet-nrepl"
      runHook postInstall
    '';
    meta = {
      description = "nREPL server for Janet used by Guest Neovim Conjure and Steel Helix nrepl.hx";
      mainProgram = "janet-nrepl";
    };
  };

  janet-lsp =
    if hasPrevPkg "janet-lsp" then
      prev.janet-lsp
    else
      final.stdenvNoCC.mkDerivation {
        pname = "janet-lsp";
        version = "0.0.13-unstable";
        src = janet-lsp-src;
        dontConfigure = true;
        dontBuild = true;
        installPhase = ''
          runHook preInstall
          mkdir -p "$out/share/janet-lsp/lib/janet/cmd" \
                   "$out/share/janet-lsp/lib/janet/janet-lsp/libs" \
                   "$out/share/janet-lsp/lib/janet/janet-lsp/src" \
                   "$out/bin"
          cp -r --no-preserve=mode ${janet-cmd-src}/src/. "$out/share/janet-lsp/lib/janet/cmd/"
          cp -r --no-preserve=mode libs/. "$out/share/janet-lsp/lib/janet/janet-lsp/libs/"
          cp -r --no-preserve=mode src/. "$out/share/janet-lsp/lib/janet/janet-lsp/src/"
          cat > "$out/share/janet-lsp/lib/janet/judge.janet" <<'EOF'
          (defmacro deftest [& _] nil)
          (defmacro deftest-type [& _] nil)
          (defmacro test [& _] nil)
          (defmacro test-error [& _] nil)
          (defmacro test-stdout [& _] nil)
          (defmacro test-macro [& _] nil)
          EOF
          cat > "$out/share/janet-lsp/lib/janet/janet-lsp/init.janet" <<'EOF'
          (import ./src/main :prefix "" :export true)
          EOF
          cat > "$out/share/janet-lsp/janet-lsp" <<'EOF'
          (import janet-lsp)
          (janet-lsp/main ;(dyn :args))
          EOF
          cat > "$out/bin/janet-lsp" <<EOF
          #!/bin/sh
          export JANET_PATH="$out/share/janet-lsp/lib/janet:${final.janet-spork}/lib/janet\''${JANET_PATH:+:\$JANET_PATH}"
          exec ${final.janet}/bin/janet -w none "$out/share/janet-lsp/janet-lsp" "\$@"
          EOF
          chmod 0755 "$out/bin/janet-lsp"
          runHook postInstall
        '';
        meta = {
          description = "Language Server Protocol server for Janet";
          mainProgram = "janet-lsp";
        };
      };
}
