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
let
  allRustBins = [
    "kikko-fido2-broker"
    "kikko-fido2-guest"
    "kikko-guest-ipc"
    "kikko-mcast-join"
    "kikko-serial-hub"
    "kikko-sys-cli"
    "kikko-vm-cli"
    "kikko-vsock-gate"
    "kikko-wayland-relay"
  ];
  allRustBinsStr = prev.lib.concatStringsSep " " allRustBins;

  mkStandaloneStaticBin = name: desc:
    final.stdenvNoCC.mkDerivation {
      pname             = name;
      version           = final.kikko-ipc-helpers.version;
      dontUnpack        = true;
      allowedReferences = [];
      installPhase      = ''
        install -Dm0755 "${final.kikko-ipc-helpers}/bin/${name}" "$out/bin/${name}"
      '';
      meta = {
        description = desc;
        mainProgram = name;
        platforms   = [ "x86_64-linux" "aarch64-linux" ];
      };
    };
  libcTarball = final.buildPackages.fetchurl {
    name   = "crate-libc-0.2.180.tar.gz";
    url    = "https://static.crates.io/crates/libc/0.2.180/download";
    sha256 = "sha256:bcc35a38544a891a5f7c865aca548a982ccb3b8650a5b06d0fd33a10283c56fc";
  };
in
{
  # Content-addressed 1-crate offline Cargo vendor directory (`libc 0.2.180` — zero transitive
  # crates, zero proc-macros). Eliminates hand-mirrored ABI struct padding & arch-divergent
  # constants in `kikko-sys` while preserving 100% offline static-PIE `musl` builds.
  kikko-cargo-vendor = final.buildPackages.runCommand "kikko-cargo-vendor" {} ''
    mkdir -p "$out"
    tar -xzf "${libcTarball}" -C "$out"
    printf '{"files":{},"package":"bcc35a38544a891a5f7c865aca548a982ccb3b8650a5b06d0fd33a10283c56fc"}\n' \
      > "$out/libc-0.2.180/.cargo-checksum.json"
  '';

  # Static-PIE `musl` Host/Guest boundary IPC, Wayland `SCM_RIGHTS`, CTAPHID & Operator CLIs:
  #   - All 9 binaries built from `rust/` as static-PIE `musl` Rust using a single pinned
  #     content-addressed `libc 0.2.180` crate (`kikko-cargo-vendor`; zero transitive crates,
  #     zero C source files, zero embedded `libjanet.a`).
  # Zero `PT_INTERP` dynamic linker, zero `DT_NEEDED` shared libraries, zero `dlopen()`,
  # and zero runtime `/nix/store` references (`allowedReferences = []`).
  kikko-ipc-helpers =
    let
      staticPkgs  = final.pkgsStatic;
      rustTarget  = staticPkgs.stdenv.hostPlatform.rust.rustcTarget;
      hostTarget  = final.buildPackages.stdenv.hostPlatform.rust.rustcTarget;
      hostCc      = final.buildPackages.stdenv.cc;
      staticCc    = staticPkgs.stdenv.cc;
      rustcStatic = staticPkgs.buildPackages.rustc.out;
      cargoStatic = staticPkgs.buildPackages.cargo.out;
      rustSrc     = prev.lib.cleanSourceWith {
        src = repoRoot + "/rust";
        filter = path: type: !(type == "directory" && (baseNameOf path == "target" || baseNameOf path == "fuzz"));
      };
    in
    staticPkgs.stdenv.mkDerivation {
      pname = "kikko-ipc-helpers";
      version = "0.3.0";
      dontUnpack = true;
      strictDeps = true;
      doCheck = true;
      doInstallCheck = true;
      allowedReferences = [];
      nativeBuildInputs = [
        rustcStatic
        cargoStatic
        final.buildPackages.binutils
        final.buildPackages.removeReferencesTo
        final.buildPackages.python3
        final.buildPackages.wayland-scanner.out
        final.buildPackages.wayland-protocols
        final.buildPackages.wlr-protocols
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
        CARGO_HOST_UPPER="$(printf '%s' "${hostTarget}" | tr 'a-z-' 'A-Z_')"
        export "CARGO_TARGET_''${CARGO_TARGET_UPPER}_LINKER=$PWD/build/static-pie-cc"
        export "CARGO_TARGET_''${CARGO_HOST_UPPER}_LINKER=${hostCc}/bin/cc"
        export CARGO_HOME="$PWD/build/cargo-home"
        export CARGO_TARGET_DIR="$PWD/build/rust-target"
        export CARGO_INCREMENTAL=0
        cat > "$CARGO_HOME/config.toml" <<CFGEOF
        [source.crates-io]
        replace-with = "vendored-sources"
        [source.vendored-sources]
        directory = "${final.kikko-cargo-vendor}"
        CFGEOF
        export RUSTFLAGS="-D warnings -C target-feature=-crt-static -C relocation-model=pie -C link-arg=-Wl,-z,relro,-z,now,-z,noexecstack -C link-arg=-Wl,--build-id=none --remap-path-prefix=${rustSrc}=src --remap-path-prefix=${final.kikko-cargo-vendor}=/vendor --remap-path-prefix=$PWD=/build --remap-path-prefix=${staticPkgs.musl}=/musl --remap-path-prefix=${rustcStatic}=/rustc"

        cargo build \
          --offline \
          --locked \
          --jobs "$NIX_BUILD_CORES" \
          --manifest-path "${rustSrc}/Cargo.toml" \
          --workspace \
          --release \
          --target "$RUST_TARGET"

        for name in ${allRustBinsStr}; do
          cp "build/rust-target/''${RUST_TARGET}/release/''${name}" "build/''${name}"
          "$STRIP" --strip-all -R .comment -R .note.gnu.build-id "build/''${name}"
        done
        runHook postBuild
      '';
      checkPhase = ''
        runHook preCheck
        # Deterministic XML-to-Rust drift gate: verify `kikko-wl-proto/src/generated.rs`
        # matches locked upstream Wayland XMLs byte-for-byte (proving zero unexpected FDs
        # or server new_id events across the audited non-clipboard allowlist closure).
        python3 "${repoRoot + "/scripts/gen-wl-proto.py"}" \
          --wayland-xml "${final.buildPackages.wayland-scanner.out}/share/wayland/wayland.xml" \
          --protocols-dir "${final.buildPackages.wayland-protocols}/share/wayland-protocols" \
          --wlr-dir "${final.buildPackages.wlr-protocols}/share/wlr-protocols" \
          --out "${rustSrc}/crates/kikko-wl-proto/src/generated.rs" \
          --check

        # Slim compile-time C11 `_Static_assert` verification ONLY for raw Linux kernel UAPI
        # structs/constants absent from musl `libc` (`statx`, `uhid_event`, `BLKALIGNOFF`,
        # `FICLONE`, `NFT_MSG_*`). Standard POSIX/libc ABI structs & constants come from `libc`.
        cat > build/abi-check.c <<'ABIEOF'
        #define _GNU_SOURCE
        #include <stddef.h>
        #include <sys/statvfs.h>
        #include <linux/fs.h>
        #include <linux/netfilter/nf_tables.h>
        #include <linux/stat.h>
        #include <linux/uhid.h>

        _Static_assert(sizeof(struct statx) == 256, "statx size mismatch");
        _Static_assert(offsetof(struct statx, stx_mode) == 28 && offsetof(struct statx, stx_uid) == 20 && offsetof(struct statx, stx_gid) == 24 && offsetof(struct statx, stx_ino) == 32 && offsetof(struct statx, stx_size) == 40, "statx layout mismatch");
        _Static_assert(STATX_BASIC_STATS == 0x07ffU, "STATX_BASIC_STATS mismatch");
        _Static_assert(ST_RELATIME == 4096, "ST_RELATIME mismatch");
        _Static_assert(sizeof(struct uhid_event) == 4380, "uhid_event size mismatch");
        _Static_assert(offsetof(struct uhid_event, u.create2.rd_size) == 260 && offsetof(struct uhid_event, u.create2.bus) == 262 && offsetof(struct uhid_event, u.create2.rd_data) == 280, "uhid create2 layout mismatch");
        _Static_assert(offsetof(struct uhid_event, u.input2.size) == 4 && offsetof(struct uhid_event, u.input2.data) == 6, "uhid input2 layout mismatch");
        _Static_assert(offsetof(struct uhid_event, u.output.data) == 4 && offsetof(struct uhid_event, u.output.size) == 4100 && offsetof(struct uhid_event, u.output.rtype) == 4102, "uhid output layout mismatch");
        _Static_assert(UHID_CLOSE == 5 && UHID_OUTPUT == 6 && UHID_CREATE2 == 11 && UHID_INPUT2 == 12, "UHID_* mismatch");
        _Static_assert((unsigned int)BLKALIGNOFF == 0x127aU, "BLKALIGNOFF mismatch");
        _Static_assert((unsigned int)FICLONE == 0x40049409U, "FICLONE mismatch");
        _Static_assert(NFT_MSG_NEWSETELEM == 12 && NFT_MSG_GETSETELEM == 13 && NFT_MSG_DELSETELEM == 14, "NFT_MSG_* mismatch");
        int kikko_abi_check_ok(void) { return 0; }
        ABIEOF
        "${staticCc}/bin/${staticCc.targetPrefix}cc" -std=c11 -Wall -Wextra -Werror -c build/abi-check.c -o build/abi-check.o

        for name in ${allRustBinsStr}; do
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
        mkdir -p "$out/bin" "$out/share/kikko"
        for name in ${allRustBinsStr}; do
          install -Dm0755 "build/''${name}" "$out/bin/''${name}"
          remove-references-to \
            -t "${rustSrc}" \
            -t "${final.kikko-cargo-vendor}" \
            -t "${staticPkgs.musl}" \
            -t "${staticPkgs.stdenv.cc.cc}" \
            -t "${staticCc}" \
            "$out/bin/''${name}"
        done
        (cd "$out" && LC_ALL=C sha256sum ${prev.lib.concatMapStringsSep " " (n: "bin/${n}") allRustBins} > share/kikko/SHA256SUMS)
        runHook postInstall
      '';
      installCheckPhase = ''
        runHook preInstallCheck
        # Post-scrub ELF hardening, zero-store-reference, checksum, and live self-test gate
        # running AFTER `remove-references-to` mutates `$out/bin/*`.
        (cd "$out" && sha256sum -c share/kikko/SHA256SUMS)
        for name in ${allRustBinsStr}; do
          bin="$out/bin/''${name}"
          if readelf -l "$bin" | grep -q 'INTERP'; then
            echo "FAIL: installed ''${name} contains PT_INTERP" >&2
            exit 1
          fi
          if readelf -d "$bin" 2>/dev/null | grep -q 'NEEDED'; then
            echo "FAIL: installed ''${name} contains DT_NEEDED" >&2
            exit 1
          fi
          if ! readelf -h "$bin" | grep -Eq 'Type:[[:space:]]+DYN'; then
            echo "FAIL: installed ''${name} is not PIE (ET_DYN)" >&2
            exit 1
          fi
          if ! readelf -l "$bin" | grep -q 'GNU_RELRO'; then
            echo "FAIL: installed ''${name} missing GNU_RELRO" >&2
            exit 1
          fi
          if ! readelf -d "$bin" 2>/dev/null | grep -Eq 'BIND_NOW|NOW'; then
            echo "FAIL: installed ''${name} missing BIND_NOW (full RELRO)" >&2
            exit 1
          fi
          if ! readelf -W -l "$bin" | grep -q 'GNU_STACK'; then
            echo "FAIL: installed ''${name} missing PT_GNU_STACK (defaults to executable stack)" >&2
            exit 1
          fi
          if readelf -W -l "$bin" | grep 'GNU_STACK' | grep -Eq 'RWE|[[:space:]]WE[[:space:]]|[[:space:]]E[[:space:]]'; then
            echo "FAIL: installed ''${name} has executable GNU_STACK" >&2
            exit 1
          fi
          if grep -aEq '/nix/store/[0-9a-df-np-sv-z]{32}-' "$bin"; then
            echo "FAIL: installed ''${name} retains /nix/store/<hash>- store reference" >&2
            exit 1
          fi
          ${prev.lib.optionalString (staticPkgs.stdenv.buildPlatform.canExecute staticPkgs.stdenv.hostPlatform) ''
            if [ "$name" = "kikko-fido2-broker" ]; then
              "$bin" --self-test --require-sys
            elif [ "$name" = "kikko-sys-cli" ] || [ "$name" = "kikko-vm-cli" ] || [ "$name" = "kikko-guest-ipc" ]; then
              "$bin" --self-test-all
            else
              "$bin" --self-test
            fi
          ''}
        done
        runHook postInstallCheck
      '';
      postFixup = ''
        rm -rf "$out/nix-support"
      '';
      meta = {
        description = "Static-PIE musl Rust boundary daemons, Guest IPC, and Host operator CLIs for Kikko";
        platforms = [ "x86_64-linux" "aarch64-linux" ];
      };
    };

  kikko-fido2-broker  = mkStandaloneStaticBin "kikko-fido2-broker"  "Static-PIE musl Host CTAPHID/CBOR FIDO2 hardware-key broker over AF_VSOCK";
  kikko-fido2-guest   = mkStandaloneStaticBin "kikko-fido2-guest"   "Static-PIE musl Guest uhid virtual FIDO2/CTAPHID client over AF_VSOCK";
  kikko-wayland-relay = mkStandaloneStaticBin "kikko-wayland-relay" "Static-PIE musl Host Wayland wp_security_context_v1 / SCM_RIGHTS relay for waypipe";
  kikko-vsock-gate    = mkStandaloneStaticBin "kikko-vsock-gate"    "Static-PIE musl Host AF_VSOCK URL/clipboard broker and explicit transfer gate";
  kikko-guest-ipc     = mkStandaloneStaticBin "kikko-guest-ipc"     "Static-PIE musl Guest AF_VSOCK IPC helper (URL opener, clipboard bridge, TTY resize)";
  kikko-serial-hub    = mkStandaloneStaticBin "kikko-serial-hub"    "Static-PIE musl multi-client Unix-socket serial console hub for VM ttyS0";
  kikko-mcast-join    = mkStandaloneStaticBin "kikko-mcast-join"    "Static-PIE musl multicast group join helper for isolated LAN discovery";

  zellij-send-keys = final.stdenvNoCC.mkDerivation {
    pname             = "zellij-send-keys";
    version           = "0.4.0";
    dontUnpack        = true;
    allowedReferences = [];
    doInstallCheck    = final.stdenvNoCC.buildPlatform.canExecute final.stdenvNoCC.hostPlatform;
    installPhase = ''
      runHook preInstall
      mkdir -p \
        "$out/bin" \
        "$out/share/bash-completion/completions" \
        "$out/share/fish/vendor_completions.d"

      install -Dm0755 "${final.kikko-ipc-helpers}/bin/kikko-sys-cli" "$out/bin/zellij-send-keys"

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
      platforms = [ "x86_64-linux" "aarch64-linux" ];
    };
  };

  kikko-webdev-templates = final.runCommand "kikko-webdev-templates" {} ''
    mkdir -p "$out/share/kikko/templates"
    cp -r ${repoRoot + "/resources/templates/webdev"} "$out/share/kikko/templates/webdev"
    chmod -R u+w "$out/share/kikko/templates/webdev"
    if [ -d "$out/share/kikko/templates/webdev/rails/bin" ]; then
      chmod 0755 "$out/share/kikko/templates/webdev/rails/bin/"*
    fi
  '';
}
