# pkgs/ipc-helpers.nix
# =============================================================================
# Static-PIE musl C/Janet IPC Binaries, Zellij CLI, ReScript & Webdev Templates
# =============================================================================
/**
  Constructs Kikko's static-PIE `musl` Host/Guest IPC & system CLI derivation
  (`kikko-ipc-helpers`), `zellij-send-keys` multicall wrapper, `rescript` compiler,
  and vendored `kikko-webdev-templates` bundle.

  # Type

  ```nix
  { inputs :: AttrSet, repoRoot :: Path } -> AttrSet -> AttrSet -> AttrSet
  ```

  # Inputs

  `ctx`
  : Flake inputs and repository root (`{ inputs, repoRoot }`).

  `final`
  : Fixed-point `pkgs` overlay result.

  `prev`
  : Previous `pkgs` layer.
*/
{ inputs, repoRoot }:
final: prev:
let
  inherit (inputs) rescript-dist;
in
{
  # Static-PIE `musl` Host/Guest boundary IPC, Wayland `SCM_RIGHTS`, CTAPHID & System CLI:
  #   - Pure static-PIE `musl` C data-plane relays (`kikko-wayland-relay`,
  #     `kikko-serial-hub`, `kikko-vsock-gate`, `kikko-fido2-guest`, `kikko-mcast-join`)
  #   - Static-PIE `musl` embedded `libjanet.a` + C control-plane & multicall CLI
  #     (`kikko-fido2-broker`, `kikko-sys-cli`)
  # Zero `PT_INTERP` dynamic linker, zero `DT_NEEDED` shared libraries, zero `dlopen()`,
  # and zero runtime `/nix/store` references.
  kikko-ipc-helpers =
    let
      muslPkgs       = final.pkgsMusl;
      cSrc           = repoRoot + "/resources/c";
      janetBrokerSrc = repoRoot + "/resources/bin/kikko-fido2-broker.janet";
      jsonLibSrc     = repoRoot + "/scripts/lib/json.janet";
      janetCtlSrc    = repoRoot + "/resources/bin/kikko-ctl.janet";
      janetDoctorSrc = repoRoot + "/resources/bin/kikko-doctor.janet";
      janetZellijSrc = repoRoot + "/resources/bin/zellij-send-keys.janet";
      janetVmLaunchSrc = repoRoot + "/resources/bin/kikko-vm-launch.janet";
      janetVmToolsSrc  = repoRoot + "/resources/bin/kikko-vm-tools.janet";
      janetVsockCliSrc = repoRoot + "/resources/bin/kikko-vsock-cli.janet";
      janetGuestIpcSrc = repoRoot + "/resources/bin/kikko-guest-ipc.janet";
      janetStaticMusl = muslPkgs.janet.overrideAttrs (old: {
        pname = "janet-static-musl";
        mesonFlags = (builtins.filter
          (f: !(prev.lib.hasPrefix "-Ddefault_library=" f
             || prev.lib.hasPrefix "-Dshared=" f
             || prev.lib.hasPrefix "-Ddynamic_modules=" f
             || prev.lib.hasPrefix "-Dffi=" f
             || prev.lib.hasPrefix "-Ddocstrings=" f))
          (old.mesonFlags or [])) ++ [
          "-Ddefault_library=static"
          "-Dshared=false"
          "-Ddynamic_modules=false"
          "-Dffi=false"
          "-Ddocstrings=false"
        ];
        env = (old.env or {}) // {
          NIX_CFLAGS_COMPILE =
            ((old.env.NIX_CFLAGS_COMPILE or "") + " -fPIE -ffunction-sections -fdata-sections");
        };
        doCheck = false;
      });
    in
    muslPkgs.stdenv.mkDerivation {
      pname = "kikko-ipc-helpers";
      version = "0.1.0";
      dontUnpack = true;
      strictDeps = true;
      doCheck = true;
      allowedReferences = [];
      nativeBuildInputs = [
        final.buildPackages.janet
        final.buildPackages.binutils
        final.buildPackages.removeReferencesTo
      ];
      buildInputs = [
        janetStaticMusl
        muslPkgs.linuxHeaders
      ];
      buildPhase = ''
        runHook preBuild
        mkdir -p build

        janet -e '
          (defn emit-c-array [buf sym path]
            (def src (slurp path))
            (buffer/push-string buf "static const unsigned char " sym "[] = {")
            (for i 0 (length src)
              (when (= (% i 16) 0) (buffer/push-string buf "\n  "))
              (buffer/push-string buf (string/format "0x%02x, " (get src i))))
            (buffer/push-string buf "0x00\n};\n\n"))

          (def broker-out @"")
          (emit-c-array broker-out "kikko_fido2_broker_janet_src" "${janetBrokerSrc}")
          (spit "build/kikko-fido2-broker-src.h" broker-out)

          (def cli-out @"")
          (emit-c-array cli-out "kikko_json_janet_src" "${jsonLibSrc}")
          (emit-c-array cli-out "kikko_ctl_janet_src" "${janetCtlSrc}")
          (emit-c-array cli-out "kikko_doctor_janet_src" "${janetDoctorSrc}")
          (emit-c-array cli-out "kikko_zellij_send_keys_janet_src" "${janetZellijSrc}")
          (spit "build/kikko-sys-cli-src.h" cli-out)

          (def vm-out @"")
          (emit-c-array vm-out "kikko_vm_launch_janet_src" "${janetVmLaunchSrc}")
          (emit-c-array vm-out "kikko_vm_tools_janet_src" "${janetVmToolsSrc}")
          (emit-c-array vm-out "kikko_vsock_cli_janet_src" "${janetVsockCliSrc}")
          (spit "build/kikko-vm-cli-src.h" vm-out)

          (def guest-out @"")
          (emit-c-array guest-out "kikko_guest_ipc_janet_src" "${janetGuestIpcSrc}")
          (spit "build/kikko-guest-ipc-src.h" guest-out)
        '

        CFLAGS_COMMON="-std=c11 -O2 -DNDEBUG -I${cSrc} -ffile-prefix-map=${cSrc}=src -Wall -Wextra -Werror -ffunction-sections -fdata-sections"
        LDFLAGS_COMMON="-Wl,--gc-sections"
        PIE_FLAGS="-fno-PIE -no-pie -static"
        cat > build/pie_probe.c <<'EOF'
        static int probe_fn(void) { return 42; }
        int (*volatile g_probe_fp)(void) = probe_fn;
        int main(void) { return g_probe_fp() == 42 ? 0 : 1; }
        EOF
        if "$CC" $CFLAGS_COMMON -fPIE -static-pie build/pie_probe.c -o build/pie_probe 2>/dev/null \
           && ./build/pie_probe; then
          PIE_FLAGS="-fPIE -static-pie"
        fi
        rm -f build/pie_probe.c build/pie_probe

        for name in kikko-wayland-relay kikko-serial-hub kikko-vsock-gate kikko-fido2-guest kikko-mcast-join; do
          "$CC" $CFLAGS_COMMON -pedantic $PIE_FLAGS \
            "${cSrc}/''${name}.c" \
            $LDFLAGS_COMMON -o "build/''${name}"
        done

        "$CC" $CFLAGS_COMMON $PIE_FLAGS \
          -Ibuild -I"${janetStaticMusl}/include" -I"${janetStaticMusl}/include/janet" \
          "${cSrc}/kikko-fido2-broker-main.c" \
          "${janetStaticMusl}/lib/libjanet.a" \
          $LDFLAGS_COMMON -lm -lpthread \
          -o build/kikko-fido2-broker

        "$CC" $CFLAGS_COMMON $PIE_FLAGS \
          -Ibuild -I"${janetStaticMusl}/include" -I"${janetStaticMusl}/include/janet" \
          "${cSrc}/kikko-sys-cli-main.c" \
          "${janetStaticMusl}/lib/libjanet.a" \
          $LDFLAGS_COMMON -lm -lpthread \
          -o build/kikko-sys-cli

        "$CC" $CFLAGS_COMMON $PIE_FLAGS \
          -Ibuild -I"${janetStaticMusl}/include" -I"${janetStaticMusl}/include/janet" \
          "${cSrc}/kikko-vm-cli-main.c" \
          "${janetStaticMusl}/lib/libjanet.a" \
          $LDFLAGS_COMMON -lm -lpthread \
          -o build/kikko-vm-cli

        "$CC" $CFLAGS_COMMON $PIE_FLAGS -DKIKKO_GUEST_IPC_ONLY \
          -Ibuild -I"${janetStaticMusl}/include" -I"${janetStaticMusl}/include/janet" \
          "${cSrc}/kikko-vm-cli-main.c" \
          "${janetStaticMusl}/lib/libjanet.a" \
          $LDFLAGS_COMMON -lm -lpthread \
          -o build/kikko-guest-ipc

        for bin in build/kikko-*; do
          [ -x "$bin" ] || continue
          "$STRIP" --strip-all -R .comment "$bin"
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
          if [ "$name" = "kikko-fido2-broker" ]; then
            "./''${bin}" --self-test --require-sys
          elif [ "$name" = "kikko-sys-cli" ] || [ "$name" = "kikko-vm-cli" ] || [ "$name" = "kikko-guest-ipc" ]; then
            "./''${bin}" --self-test-all
          else
            "./''${bin}" --self-test
          fi
        done
        runHook postCheck
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p "$out/bin"
        for name in kikko-wayland-relay kikko-serial-hub kikko-vsock-gate kikko-fido2-guest kikko-mcast-join kikko-fido2-broker kikko-sys-cli kikko-vm-cli kikko-guest-ipc; do
          install -Dm0755 "build/''${name}" "$out/bin/''${name}"
          remove-references-to \
            -t "${cSrc}" \
            -t "${janetStaticMusl}" \
            -t "${muslPkgs.musl}" \
            -t "${muslPkgs.stdenv.cc.cc}" \
            "$out/bin/''${name}"
        done
        runHook postInstall
      '';
      meta = {
        description = "Static-PIE musl AF_VSOCK, Wayland SCM_RIGHTS, CTAPHID/FIDO2, and System CLI binaries for Kikko";
        platforms = prev.lib.platforms.linux;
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

  rescript = final.stdenv.mkDerivation {
    pname = "rescript";
    version = "11.1.4";
    src = rescript-dist;
    dontConfigure = true;
    dontBuild = true;
    nativeBuildInputs = [
      final.autoPatchelfHook
      final.makeBinaryWrapper
    ];
    buildInputs = [
      final.stdenv.cc.cc.lib
      final.zlib
    ];
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/lib/node_modules/rescript" "$out/bin"
      cp -r --no-preserve=mode . "$out/lib/node_modules/rescript/"
      chmod -R +w "$out/lib/node_modules/rescript"
      rm -rf \
        "$out/lib/node_modules/rescript/darwin" \
        "$out/lib/node_modules/rescript/darwinarm64" \
        "$out/lib/node_modules/rescript/linuxarm64" \
        "$out/lib/node_modules/rescript/win32"
      if [ -d "$out/lib/node_modules/rescript/linux" ]; then
        find "$out/lib/node_modules/rescript/linux" -type f -name '*.exe' -exec chmod 0755 {} +
      fi
      chmod 0755 "$out/lib/node_modules/rescript/rescript" "$out/lib/node_modules/rescript/bsc"
      makeWrapper "${final.nodejs_22}/bin/node" "$out/bin/rescript" \
        --add-flags "$out/lib/node_modules/rescript/rescript"
      makeWrapper "${final.nodejs_22}/bin/node" "$out/bin/bsc" \
        --add-flags "$out/lib/node_modules/rescript/bsc"
      runHook postInstall
    '';
    meta = {
      description = "Fastly typed functional language compiling to readable JavaScript (ReScript compiler)";
      mainProgram = "rescript";
    };
  };

  kikko-webdev-templates = final.runCommand "kikko-webdev-templates" {} ''
    mkdir -p "$out/share/kikko/templates"
    cp -r --no-preserve=mode ${repoRoot + "/resources/templates/webdev"} "$out/share/kikko/templates/webdev"
  '';
}
