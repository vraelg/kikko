# pkgs/ipc-helpers.nix
# =============================================================================
# Static-PIE musl Rust Boundary Daemons, Guest IPC & Host Operator CLIs
# =============================================================================
/**
  Constructs Kikko's static-PIE `musl` Host/Guest IPC & system CLI derivation
  (`kikko-ipc-helpers`), `zellij-send-keys` multicall wrapper, and vendored
  `kikko-webdev-templates` bundle.

  # Type

  ```nix
  { repoRoot :: Path } -> AttrSet -> AttrSet -> AttrSet
  ```

  # Inputs

  `ctx`
  : Repository root context (`{ repoRoot }`).

  `final`
  : Fixed-point `pkgs` overlay result.

  `prev`
  : Previous `pkgs` layer.
*/
{ repoRoot, ... }:
final: prev:
{
  # Static-PIE `musl` Host/Guest boundary IPC, Wayland `SCM_RIGHTS`, CTAPHID & Operator CLIs:
  #   - All 9 binaries built from `rust/` as zero-external-crate static-PIE `musl` Rust
  #     (`kikko-wayland-relay`, `kikko-serial-hub`, `kikko-vsock-gate`,
  #     `kikko-fido2-guest`, `kikko-mcast-join`, `kikko-fido2-broker`,
  #     `kikko-guest-ipc`, `kikko-sys-cli`, `kikko-vm-cli`) — zero crates.io vendoring,
  #     zero C source files, zero embedded `libjanet.a`.
  # Zero `PT_INTERP` dynamic linker, zero `DT_NEEDED` shared libraries, zero `dlopen()`,
  # and zero runtime `/nix/store` references (`allowedReferences = []`).
  kikko-ipc-helpers =
    let
      staticPkgs  = final.pkgsStatic;
      rustTarget  = staticPkgs.stdenv.hostPlatform.rust.rustcTarget;
      staticCc    = staticPkgs.stdenv.cc;
      rustcStatic = staticPkgs.buildPackages.rustc.out;
      cargoStatic = staticPkgs.buildPackages.cargo.out;
      rustSrc     = prev.lib.cleanSourceWith {
        src = repoRoot + "/rust";
        filter = path: type: !(type == "directory" && baseNameOf path == "target");
      };
    in
    staticPkgs.stdenv.mkDerivation {
      pname = "kikko-ipc-helpers";
      version = "0.3.0";
      dontUnpack = true;
      strictDeps = true;
      doCheck = true;
      allowedReferences = [];
      nativeBuildInputs = [
        rustcStatic
        cargoStatic
        final.buildPackages.binutils
        final.buildPackages.removeReferencesTo
      ];
      buildPhase = ''
        runHook preBuild
        mkdir -p build build/cargo-home build/rust-target

        # Strip Nixpkgs pkgsStatic's default `-static` from NIX_LDFLAGS / NIX_CFLAGS_LINK
        # so GCC links musl `rcrt1.o` (true `-static-pie` ET_DYN) rather than `crt1.o`.
        clean_ldflags=""
        for tok in ''${NIX_LDFLAGS:-}; do
          [ "$tok" = "-static" ] && continue
          clean_ldflags="''${clean_ldflags} ''${tok}"
        done
        export NIX_LDFLAGS="$clean_ldflags"
        clean_cflags_link=""
        for tok in ''${NIX_CFLAGS_LINK:-}; do
          [ "$tok" = "-static" ] && continue
          clean_cflags_link="''${clean_cflags_link} ''${tok}"
        done
        export NIX_CFLAGS_LINK="$clean_cflags_link"

        # Build all 9 zero-crate static-PIE musl Rust boundary daemons, Guest IPC & Host CLIs
        RUST_TARGET="${rustTarget}"
        STATIC_CC="${staticCc}/bin/${staticCc.targetPrefix}cc"
        cat > build/static-pie-cc <<EOF
        #!${final.buildPackages.bash}/bin/bash
        set -euo pipefail
        args=()
        for a in "\$@"; do
          case "\$a" in
            -Wl,-Bdynamic|-lgcc_s|-pie) ;;
            *) args+=("\$a") ;;
          esac
        done
        exec "$STATIC_CC" -static-pie "\''${args[@]}" -Wl,-Bstatic -lgcc -lc
        EOF
        chmod +x build/static-pie-cc

        CARGO_TARGET_UPPER="$(printf '%s' "$RUST_TARGET" | tr 'a-z-' 'A-Z_')"
        export "CARGO_TARGET_''${CARGO_TARGET_UPPER}_LINKER=$PWD/build/static-pie-cc"
        export CARGO_HOME="$PWD/build/cargo-home"
        export CARGO_TARGET_DIR="$PWD/build/rust-target"
        export RUSTFLAGS="-D warnings -C target-feature=-crt-static -C relocation-model=pie -C link-arg=-Wl,-z,relro,-z,now --remap-path-prefix=${rustSrc}=src"

        cargo build \
          --offline \
          --locked \
          --manifest-path "${rustSrc}/Cargo.toml" \
          --workspace \
          --release \
          --target "$RUST_TARGET"

        for name in kikko-wayland-relay kikko-serial-hub kikko-vsock-gate kikko-fido2-guest kikko-mcast-join kikko-fido2-broker kikko-guest-ipc kikko-sys-cli kikko-vm-cli; do
          cp "build/rust-target/''${RUST_TARGET}/release/''${name}" "build/''${name}"
          "$STRIP" --strip-all -R .comment "build/''${name}"
        done
        runHook postBuild
      '';
      checkPhase = ''
        runHook preCheck
        for name in kikko-wayland-relay kikko-serial-hub kikko-vsock-gate kikko-fido2-guest kikko-mcast-join kikko-fido2-broker kikko-sys-cli kikko-vm-cli kikko-guest-ipc; do
          bin="build/''${name}"
          if readelf -l "$bin" | grep -q 'INTERP'; then
            echo "FAIL: ''${name} contains PT_INTERP dynamic loader" >&2
            exit 1
          fi
          if readelf -d "$bin" 2>/dev/null | grep -q 'NEEDED'; then
            echo "FAIL: ''${name} contains DT_NEEDED shared library dependency" >&2
            exit 1
          fi
          if ! readelf -h "$bin" | grep -Eq 'Type:[[:space:]]+DYN'; then
            echo "FAIL: ''${name} is not PIE (expected ET_DYN ELF header)" >&2
            exit 1
          fi
          ${prev.lib.optionalString (staticPkgs.stdenv.buildPlatform.canExecute staticPkgs.stdenv.hostPlatform) ''
            if [ "$name" = "kikko-fido2-broker" ]; then
              "./''${bin}" --self-test --require-sys
            elif [ "$name" = "kikko-sys-cli" ] || [ "$name" = "kikko-vm-cli" ] || [ "$name" = "kikko-guest-ipc" ]; then
              "./''${bin}" --self-test-all
            else
              "./''${bin}" --self-test
            fi
          ''}
        done
        runHook postCheck
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p "$out/bin"
        for name in kikko-wayland-relay kikko-serial-hub kikko-vsock-gate kikko-fido2-guest kikko-mcast-join kikko-fido2-broker kikko-sys-cli kikko-vm-cli kikko-guest-ipc; do
          install -Dm0755 "build/''${name}" "$out/bin/''${name}"
          remove-references-to \
            -t "${rustSrc}" \
            -t "${staticPkgs.musl}" \
            -t "${staticPkgs.stdenv.cc.cc}" \
            -t "${staticCc}" \
            "$out/bin/''${name}"
        done
        runHook postInstall
      '';
      postFixup = ''
        rm -rf "$out/nix-support"
      '';
      meta = {
        description = "Static-PIE musl Rust boundary daemons, Guest IPC, and Host operator CLIs for Kikko";
        platforms = [ "x86_64-linux" "aarch64-linux" ];
      };
    };

  zellij-send-keys = final.stdenvNoCC.mkDerivation {
    pname = "zellij-send-keys";
    version = "0.4.0";
    dontUnpack = true;
    doInstallCheck = true;
    installPhase = ''
      runHook preInstall
      mkdir -p \
        "$out/bin" \
        "$out/share/bash-completion/completions" \
        "$out/share/fish/vendor_completions.d"

      ln -s "${final.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/zellij-send-keys"

      cat > "$out/share/bash-completion/completions/zellij-send-keys" <<'EOF'
      _zellij_send_keys() {
        local cur prev
        cur="''${COMP_WORDS[COMP_CWORD]}"
        prev="''${COMP_WORDS[COMP_CWORD-1]}"
        if [ "$COMP_CWORD" -eq 1 ]; then
          COMPREPLY=( $(compgen -W "send list target pick help" -- "$cur") )
          return 0
        fi
        case "$prev" in
          -s|--session)
            local sessions
            sessions="$(zellij list-sessions --no-formatting 2>/dev/null | awk '{print $1}')"
            COMPREPLY=( $(compgen -W "$sessions" -- "$cur") )
            return 0
            ;;
          --type)
            COMPREPLY=( $(compgen -W "terminal plugin" -- "$cur") )
            return 0
            ;;
        esac
        case "''${COMP_WORDS[1]}" in
          send)
            COMPREPLY=( $(compgen -W "-t --pane -s --session --enter --no-enter --type --stdin" -- "$cur") )
            ;;
          list)
            COMPREPLY=( $(compgen -W "-s --session --json --plain --compact --all" -- "$cur") )
            ;;
          target)
            COMPREPLY=( $(compgen -W "-s --session --clear" -- "$cur") )
            ;;
          pick|ui)
            COMPREPLY=( $(compgen -W "-s --session --floating" -- "$cur") )
            ;;
        esac
      }
      complete -F _zellij_send_keys zellij-send-keys
      EOF

      cat > "$out/share/fish/vendor_completions.d/zellij-send-keys.fish" <<'EOF'
      complete -c zellij-send-keys -f
      complete -c zellij-send-keys -n "__fish_use_subcommand" -a send   -d "Send text or stdin to a Zellij pane"
      complete -c zellij-send-keys -n "__fish_use_subcommand" -a list   -d "List active Zellij panes (--json/--plain/--compact)"
      complete -c zellij-send-keys -n "__fish_use_subcommand" -a target -d "Get or set sticky target pane for session"
      complete -c zellij-send-keys -n "__fish_use_subcommand" -a pick   -d "Open monochrome fzf target-pane selector"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from send" -s t -l pane -r -d "Target pane ID or name"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from send list target pick" -s s -l session -r -d "Target Zellij session name"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from pick" -l floating -d "Open selector in a floating Zellij pane"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from send" -l enter -d "Send Enter after text"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from send" -s n -l no-enter -d "Do not send Enter after text"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from send" -l stdin -d "Read payload text from stdin"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from send" -l type -r -a "terminal plugin" -d "Target pane type"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from list" -l json -d "Emit JSON array"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from list" -l plain -d "Emit tabular list"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from list" -l compact -d "Emit statusline summary"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from list" -s a -l all -d "Include plugin panes"
      complete -c zellij-send-keys -n "__fish_seen_subcommand_from target" -s c -l clear -d "Clear sticky target pane"
      EOF
      runHook postInstall
    '';
    installCheckPhase = ''
      runHook preInstallCheck
      "$out/bin/zellij-send-keys" --self-test
      runHook postInstallCheck
    '';
    meta = {
      description = "Native Zellij 0.44+ cross-pane dispatch CLI and floating fzf target selector";
      mainProgram = "zellij-send-keys";
    };
  };

  kikko-webdev-templates = final.runCommand "kikko-webdev-templates" {} ''
    mkdir -p "$out/share/kikko/templates"
    cp -r --no-preserve=mode ${repoRoot + "/resources/templates/webdev"} "$out/share/kikko/templates/webdev"
  '';
}
