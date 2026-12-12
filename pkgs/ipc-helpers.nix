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
in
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
        export "CARGO_TARGET_''${CARGO_TARGET_UPPER}_LINKER=$PWD/build/static-pie-cc"
        export CARGO_HOME="$PWD/build/cargo-home"
        export CARGO_TARGET_DIR="$PWD/build/rust-target"
        export CARGO_INCREMENTAL=0
        export RUSTFLAGS="-D warnings -C target-feature=-crt-static -C relocation-model=pie -C link-arg=-Wl,-z,relro,-z,now,-z,noexecstack -C link-arg=-Wl,--build-id=none --remap-path-prefix=${rustSrc}=src --remap-path-prefix=$PWD=/build --remap-path-prefix=${staticPkgs.musl}=/musl --remap-path-prefix=${rustcStatic}=/rustc"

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

        # Compile-time C11 `_Static_assert` ABI verification against actual Linux & musl headers,
        # ensuring hand-mirrored constants and struct layouts in `kikko-sys` & `kikko-fido2-guest`
        # never drift silently across kernel/libc upgrades.
        cat > build/abi-check.c <<'ABIEOF'
        #define _GNU_SOURCE
        #include <errno.h>
        #include <fcntl.h>
        #include <net/if.h>
        #include <netinet/in.h>
        #include <poll.h>
        #include <signal.h>
        #include <stddef.h>
        #include <sys/file.h>
        #include <sys/inotify.h>
        #include <sys/ioctl.h>
        #include <sys/mount.h>
        #include <sys/prctl.h>
        #include <sys/resource.h>
        #include <sys/socket.h>
        #include <sys/statfs.h>
        #include <sys/statvfs.h>
        #include <sys/syscall.h>
        #include <sys/sysinfo.h>
        #include <sys/un.h>
        #include <termios.h>
        #include <time.h>
        #include <linux/fs.h>
        #include <linux/netfilter/nf_tables.h>
        #include <linux/netlink.h>
        #include <linux/stat.h>
        #include <linux/uhid.h>
        #include <linux/vm_sockets.h>

        _Static_assert(O_CREAT == 0x40, "O_CREAT mismatch");
        _Static_assert(O_EXCL == 0x80, "O_EXCL mismatch");
        _Static_assert(O_NOCTTY == 0x100, "O_NOCTTY mismatch");
        _Static_assert(O_TRUNC == 0x200, "O_TRUNC mismatch");
        _Static_assert(O_NONBLOCK == 0x800, "O_NONBLOCK mismatch");
        _Static_assert(O_CLOEXEC == 0x80000, "O_CLOEXEC mismatch");
        _Static_assert(O_PATH == 0x200000, "O_PATH mismatch");
        #ifdef __x86_64__
        _Static_assert(O_NOFOLLOW == 0x20000, "x86_64 O_NOFOLLOW mismatch");
        _Static_assert(O_DIRECTORY == 0x10000, "x86_64 O_DIRECTORY mismatch");
        _Static_assert(SYS_getdents64 == 217, "x86_64 SYS_getdents64 mismatch");
        _Static_assert(SYS_statx == 332, "x86_64 SYS_statx mismatch");
        #elif defined(__aarch64__)
        _Static_assert(O_NOFOLLOW == 0x8000, "aarch64 O_NOFOLLOW mismatch");
        _Static_assert(O_DIRECTORY == 0x4000, "aarch64 O_DIRECTORY mismatch");
        _Static_assert(SYS_getdents64 == 61, "aarch64 SYS_getdents64 mismatch");
        _Static_assert(SYS_statx == 291, "aarch64 SYS_statx mismatch");
        #else
        #error "Unsupported target architecture for kikko-ipc-helpers ABI check"
        #endif
        _Static_assert(AF_UNIX == 1, "AF_UNIX mismatch");
        _Static_assert(AF_INET == 2, "AF_INET mismatch");
        _Static_assert(AF_NETLINK == 16, "AF_NETLINK mismatch");
        _Static_assert(AF_VSOCK == 40, "AF_VSOCK mismatch");
        _Static_assert(SOCK_SEQPACKET == 5, "SOCK_SEQPACKET mismatch");
        _Static_assert(EACCES == 13 && ELOOP == 40 && EPROTOTYPE == 91, "errno mismatch");
        _Static_assert(PR_SET_DUMPABLE == 4 && PR_SET_NO_NEW_PRIVS == 38, "PR_SET_* mismatch");
        _Static_assert(SO_PEERCRED == 17, "SO_PEERCRED mismatch");
        _Static_assert(SCM_RIGHTS == 1, "SCM_RIGHTS mismatch");
        _Static_assert(LOCK_EX == 2 && LOCK_NB == 4 && LOCK_UN == 8, "flock constants mismatch");
        _Static_assert(CLOCK_MONOTONIC == 1 && CLOCK_BOOTTIME == 7, "CLOCK_* mismatch");
        _Static_assert(SIGWINCH == 28, "SIGWINCH mismatch");
        _Static_assert(MS_RDONLY == 1 && MS_NOSUID == 2 && MS_NODEV == 4 && MS_NOEXEC == 8 && MS_NOATIME == 1024 && MS_RELATIME == (1UL << 21), "MS_* mismatch");
        _Static_assert(ST_RDONLY == 1 && ST_NOSUID == 2 && ST_NODEV == 4 && ST_NOEXEC == 8 && ST_NOATIME == 1024 && ST_RELATIME == 4096, "ST_* mismatch");
        _Static_assert(sizeof(struct pollfd) == 8 && sizeof(struct rlimit) == 16, "pollfd/rlimit size mismatch");
        _Static_assert(sizeof(struct ifreq) == 40 && sizeof(struct ip_mreq) == 8, "ifreq/ip_mreq size mismatch");
        _Static_assert((unsigned int)SIOCGIFFLAGS == 0x8913U, "SIOCGIFFLAGS mismatch");
        _Static_assert(sizeof(struct sockaddr_vm) == 16, "sockaddr_vm size mismatch");
        _Static_assert(sizeof(struct sockaddr_un) == 110, "sockaddr_un size mismatch");
        _Static_assert(sizeof(struct sockaddr_nl) == 12, "sockaddr_nl size mismatch");
        _Static_assert(sizeof(struct msghdr) == 56, "msghdr size mismatch");
        _Static_assert(offsetof(struct msghdr, msg_iov) == 16 && offsetof(struct msghdr, msg_control) == 32 && offsetof(struct msghdr, msg_flags) == 48, "msghdr layout mismatch");
        _Static_assert(sizeof(struct cmsghdr) == 16, "cmsghdr size mismatch");
        _Static_assert(offsetof(struct cmsghdr, cmsg_level) == 8 && offsetof(struct cmsghdr, cmsg_type) == 12, "cmsghdr layout mismatch");
        _Static_assert(sizeof(struct ucred) == 12, "ucred size mismatch");
        _Static_assert(sizeof(struct sigaction) >= 144, "sigaction size mismatch");
        _Static_assert(sizeof(struct statfs) == 120, "statfs size mismatch");
        _Static_assert(sizeof(struct statvfs) == 112, "statvfs size mismatch");
        _Static_assert(sizeof(struct termios) == 60, "termios size mismatch");
        _Static_assert(sizeof(struct sysinfo) >= 112, "sysinfo size mismatch");
        _Static_assert(sizeof(struct inotify_event) == 16, "inotify_event size mismatch");
        _Static_assert(sizeof(struct statx) == 256, "statx size mismatch");
        _Static_assert(offsetof(struct statx, stx_mode) == 28 && offsetof(struct statx, stx_uid) == 20 && offsetof(struct statx, stx_gid) == 24 && offsetof(struct statx, stx_ino) == 32 && offsetof(struct statx, stx_size) == 40, "statx layout mismatch");
        _Static_assert(sizeof(struct uhid_event) == 4380, "uhid_event size mismatch");
        _Static_assert(offsetof(struct uhid_event, u.create2.rd_size) == 260 && offsetof(struct uhid_event, u.create2.bus) == 262 && offsetof(struct uhid_event, u.create2.rd_data) == 280, "uhid create2 layout mismatch");
        _Static_assert(offsetof(struct uhid_event, u.input2.size) == 4 && offsetof(struct uhid_event, u.input2.data) == 6, "uhid input2 layout mismatch");
        _Static_assert(offsetof(struct uhid_event, u.output.data) == 4 && offsetof(struct uhid_event, u.output.size) == 4100 && offsetof(struct uhid_event, u.output.rtype) == 4102, "uhid output layout mismatch");
        _Static_assert(UHID_CLOSE == 5 && UHID_OUTPUT == 6 && UHID_CREATE2 == 11 && UHID_INPUT2 == 12, "UHID_* mismatch");
        _Static_assert((unsigned int)BLKSSZGET == 0x1268U, "BLKSSZGET mismatch");
        _Static_assert((unsigned int)BLKPBSZGET == 0x127bU, "BLKPBSZGET mismatch");
        _Static_assert((unsigned int)BLKALIGNOFF == 0x127aU, "BLKALIGNOFF mismatch");
        _Static_assert((unsigned int)BLKIOOPT == 0x1279U, "BLKIOOPT mismatch");
        _Static_assert((unsigned int)FICLONE == 0x40049409U, "FICLONE mismatch");
        _Static_assert((unsigned int)TIOCGWINSZ == 0x5413U, "TIOCGWINSZ mismatch");
        _Static_assert((unsigned int)TIOCSWINSZ == 0x5414U, "TIOCSWINSZ mismatch");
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
