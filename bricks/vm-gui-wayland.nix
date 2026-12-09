# bricks/vm-gui-wayland.nix
/**
  Standalone Kikko utility brick: Host-side Wayland-over-`AF_VSOCK` GUI bridge
  and peripheral sidecars for isolated KVM Guest VMs.

  Wires `waypipe --vsock` (via `kikko-vsock-gate` CID-pinned listeners) behind
  `kikko-wayland-relay` (`--secctx` `wp_security_context_v1` always enforced,
  plus `--no-clipboard` by default), alongside optional user-session
  PipeWire-Pulse audio forwarding, CTAPHID FIDO2 hardware-key brokering
  (`kikko-fido2-broker`), and a serialized `http(s)://` URL gate (rejecting
  `@` authority userinfo and right-aligning authority previews) — all as
  hardened unprivileged `systemd --user` units.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.vm-gui-wayland ];
  kikko.bricks.vmGuiWayland = {
    users = [ "admin" ];
    vms.antigravity = {
      cid           = 200;
      waylandPort   = 5200;
      clipboardMode = "explicit";
      fido2.enable  = false;
    };
  };
  ```
*/
{ config, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable                   = true;       # Enable Host-side CID-verified Wayland/audio/FIDO2/URL AF_VSOCK bridges
    users                    = [];         # Desktop users granted fido group when any VM enables FIDO2 brokering
    defaultWaylandPort       = 5200;       # Default Host AF_VSOCK port for waypipe --vsock
    defaultClipboardMode     = "explicit"; # "explicit" (--no-clipboard) | "shared" (still via relay --secctx)
    defaultAudioPort         = 6200;       # Default Host AF_VSOCK port for user-session PipeWire-Pulse
    defaultFido2Port         = 7200;       # Default Host AF_VSOCK port for CTAPHID/FIDO2 broker
    defaultFido2ConfirmTouch = true;       # Prompt via fuzzel on Host before forwarding FIDO2 ceremonies
    defaultUrlPort           = 9900;       # Default Host AF_VSOCK port for serialized URL gate
  };
  # --- /config.h ---

  cfg   = config.kikko.bricks.vmGuiWayland;
  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };

  # Narrow 4-key fixpoint avoids shallow-copying the full ~25k-entry nixpkgs attrset.
  hasLocalIpc = builtins.pathExists ../pkgs/ipc-helpers.nix;
  localIpc =
    if hasLocalIpc then
      let base = { inherit (pkgs) stdenvNoCC pkgsStatic buildPackages runCommand; }; in
      lib.fix (self: base // (import ../pkgs/ipc-helpers.nix { repoRoot = ./..; } self pkgs))
    else
      {};

  vmSubmodule = lib.types.submodule ({ name, config, ... }: {
    options = {
      cid           = lib.mkOption { type = lib.types.int; description = "Expected Guest `AF_VSOCK` CID (`>= 3`), enforced via kernel `sockaddr_vm.svm_cid`."; };
      waylandPort   = lib.mkOption { type = lib.types.int; default = defaults.defaultWaylandPort; description = "Host `AF_VSOCK` port where `kikko-vsock-gate` accepts `waypipe --vsock`."; };
      clipPort      = lib.mkOption { type = lib.types.int; default = 8000 + config.cid; description = "Guest `AF_VSOCK` control/clipboard port (`kikko-guest-ipc --mode=clip-daemon`)."; };
      clipboardMode = lib.mkOption { type = lib.types.enum [ "explicit" "shared" ]; default = defaults.defaultClipboardMode; description = "`explicit` strips Wayland clipboard globals via `--no-clipboard`; `shared` still enforces `kikko-wayland-relay --secctx`."; };
      titlePrefix   = lib.mkOption { type = lib.types.str; default = "[${name}] "; description = "Window title prefix applied by `waypipe --title-prefix`."; };
      audio = {
        enable = lib.mkOption { type = lib.types.bool; default = false; description = "Forward user-session PipeWire-Pulse socket (`%t/pulse/native`) over `AF_VSOCK` (grants mic/monitor access; opt-in)."; };
        port   = lib.mkOption { type = lib.types.int; default = defaults.defaultAudioPort; description = "Host `AF_VSOCK` port for user-session PipeWire-Pulse audio."; };
      };
      fido2 = {
        enable       = lib.mkOption { type = lib.types.bool; default = false; description = "Run CID-pinned `kikko-fido2-broker` over `AF_VSOCK` for hardware security keys."; };
        port         = lib.mkOption { type = lib.types.int; default = defaults.defaultFido2Port; description = "Host `AF_VSOCK` port for CTAPHID/FIDO2 brokering."; };
        confirmTouch = lib.mkOption { type = lib.types.bool; default = defaults.defaultFido2ConfirmTouch; description = "Prompt on Host (`fuzzel`) before forwarding a FIDO2 ceremony."; };
      };
      urlBroker = {
        enable      = lib.mkOption { type = lib.types.bool; default = false; description = "Accept `http(s)://` URL open requests from this Guest CID over `AF_VSOCK` with serialized approval."; };
        port        = lib.mkOption { type = lib.types.int; default = defaults.defaultUrlPort; description = "Host `AF_VSOCK` port for mediated URL requests."; };
        openCommand = lib.mkOption { type = lib.types.str; default = ""; description = "Optional Host command passed approved URL as `$1` (empty copies approved URL via `wl-copy`)."; };
      };
    };
  });

  relayBin  = "${cfg.packages.waylandRelay}/bin/kikko-wayland-relay";
  gateBin   = "${cfg.packages.vsockGate}/bin/kikko-vsock-gate";
  fido2Bin  = "${cfg.packages.fido2Broker}/bin/kikko-fido2-broker";
  anyFido2  = lib.any (v: v.fido2.enable) (builtins.attrValues cfg.vms);
  vmList    = lib.mapAttrsToList (name: vm: vm // { inherit name; }) cfg.vms;
  cids      = map (v: v.cid) vmList;
  wlPorts   = map (v: v.waylandPort) vmList;
  audPorts  = map (v: v.audio.port) (builtins.filter (v: v.audio.enable) vmList);
  fidoPorts = map (v: v.fido2.port) (builtins.filter (v: v.fido2.enable) vmList);
  urlPorts  = map (v: v.urlBroker.port) (builtins.filter (v: v.urlBroker.enable) vmList);
  allPorts  = wlPorts ++ audPorts ++ fidoPorts ++ urlPorts;

  userHardening = {
    UMask                   = "0077";
    NoNewPrivileges         = true;
    LockPersonality         = true;
    SystemCallArchitectures = "native";
  };

  detectWaylandEnv = ''
    shopt -s nullglob
    XDG_DIR="''${XDG_RUNTIME_DIR:-/run/user/$UID}"
    export XDG_RUNTIME_DIR="$XDG_DIR"
    WL_DISP="''${WAYLAND_DISPLAY:-}"
    WL_SOCK=""
    if [ -n "$WL_DISP" ]; then
      case "$WL_DISP" in
        /*) [ -S "$WL_DISP" ] && WL_SOCK="$WL_DISP" ;;
        *)  [ -S "$XDG_DIR/$WL_DISP" ] && WL_SOCK="$XDG_DIR/$WL_DISP" ;;
      esac
      if [ -z "$WL_SOCK" ]; then
        WL_DISP=""
      fi
    fi
    if [ -z "$WL_DISP" ]; then
      for cand in "$XDG_DIR"/wayland-[0-9]*; do
        base="''${cand##*/}"
        if [[ "$base" =~ ^wayland-[0-9]+$ ]] && [ -S "$cand" ]; then
          WL_DISP="$base"
          WL_SOCK="$cand"
          break
        fi
      done
    fi
    if [ -n "$WL_DISP" ]; then
      export WAYLAND_DISPLAY="$WL_DISP"
    fi
  '';

  mkWaylandSupervisor = name: vm:
    let
      isExplicit = vm.clipboardMode == "explicit";
    in
    pkgs.writeShellScript "kikko-vm-wayland-${name}" ''
      set -euo pipefail
      ${detectWaylandEnv}
      if [ -z "$WL_SOCK" ] || [ ! -S "$WL_SOCK" ]; then
        echo "kikko-vm-wayland-${name}: no Wayland compositor socket under $XDG_DIR" >&2
        exit 1
      fi

      PIDS=()
      CLEANUP=()
      STOPPING=0
      on_stop() {
        STOPPING=1
        local p
        for p in "''${PIDS[@]}"; do
          kill "$p" 2>/dev/null || true
        done
      }
      cleanup() {
        local p s
        for p in "''${PIDS[@]}"; do
          kill "$p" 2>/dev/null || true
        done
        for p in "''${PIDS[@]}"; do
          wait "$p" 2>/dev/null || true
        done
        for s in "''${CLEANUP[@]}"; do
          ${pkgs.coreutils}/bin/rm -f "$s"
        done
      }
      trap on_stop INT TERM
      trap cleanup EXIT

      # Always route through kikko-wayland-relay --secctx (fail-closed); only clipboard
      # stripping toggles between explicit (--no-clipboard) and shared modes.
      RELAY_NAME=".kikko-relay-${name}.sock"
      RELAY_SOCK="$XDG_DIR/$RELAY_NAME"
      ${pkgs.coreutils}/bin/rm -f "$RELAY_SOCK"
      CLEANUP+=("$RELAY_SOCK")
      RELAY_ARGS=(--mode 0600 --secctx ${lib.escapeShellArg "kikko:kikko.${name}:${name}"})
      ${lib.optionalString isExplicit ''RELAY_ARGS+=(--no-clipboard)''}
      ${relayBin} "''${RELAY_ARGS[@]}" "$RELAY_SOCK" "$WL_SOCK" &
      RELAY_PID="$!"
      PIDS+=("$RELAY_PID")
      for ((i = 0; i < 60; i++)); do
        [ -S "$RELAY_SOCK" ] && break
        kill -0 "$RELAY_PID" 2>/dev/null || break
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      if [ ! -S "$RELAY_SOCK" ]; then
        echo "kikko-vm-wayland-${name}: kikko-wayland-relay failed to bind $RELAY_SOCK (refusing fail-open)" >&2
        exit 1
      fi

      WP_SOCK="$XDG_DIR/.kikko-waypipe-${name}.sock"
      ${pkgs.coreutils}/bin/rm -f "$WP_SOCK"
      CLEANUP+=("$WP_SOCK")
      # Always pass `--no-gpu` on Host `waypipe client` so an untrusted Guest cannot
      # negotiate DMABUF/Vulkan/GBM buffers against the Host GPU driver.
      WAYLAND_DISPLAY="$RELAY_NAME" ${pkgs.waypipe}/bin/waypipe --no-gpu -s "$WP_SOCK" --title-prefix ${lib.escapeShellArg vm.titlePrefix} client &
      WP_PID="$!"
      PIDS+=("$WP_PID")
      for ((i = 0; i < 100; i++)); do
        [ -S "$WP_SOCK" ] && break
        kill -0 "$WP_PID" 2>/dev/null || break
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      if [ ! -S "$WP_SOCK" ]; then
        echo "kikko-vm-wayland-${name}: waypipe client failed to bind $WP_SOCK" >&2
        exit 1
      fi

      ${gateBin} --listen ${toString vm.waylandPort} ${toString vm.cid} --unix "$WP_SOCK" &
      PIDS+=("$!")
      DEAD_PID=""
      rc=0
      wait -n -p DEAD_PID "''${PIDS[@]}" || rc=$?
      if [ "$STOPPING" -eq 1 ]; then
        exit 0
      fi
      echo "kikko-vm-wayland-${name}: child pid ''${DEAD_PID:-unknown} exited unexpectedly (status $rc)" >&2
      exit 1
    '';

  # Single shared exec wrapper for all FIDO2 broker units (VM identity flows via env).
  fido2ExecBin = pkgs.writeShellScript "kikko-vm-fido2-exec" ''
    set -euo pipefail
    ${detectWaylandEnv}
    exec ${fido2Bin} "$@"
  '';

  mkUrlHandler = name: vm:
    pkgs.writeShellScript "kikko-vm-url-handler-${name}" ''
      set -euo pipefail
      ${detectWaylandEnv}
      # Read & validate untrusted Guest input BEFORE taking flock (prevents Slowloris lock DoS).
      RAW=""
      IFS= read -r -t 5 -n 2560 RAW || true
      RAW="''${RAW%$'\r'}"
      TAB=$'\t'
      case "$RAW" in
        "OPEN_URL''${TAB}"*"''${TAB}"*)
          REST="''${RAW#"OPEN_URL''${TAB}"}"
          URL="''${REST#*"''${TAB}"}"
          ;;
        http://*|https://*)
          URL="$RAW"
          ;;
        *)
          printf 'DENIED\n'
          exit 0
          ;;
      esac
      # Reject `@` userinfo in authority (prevents https://trusted.tld...@evil.tld spoofing).
      URL_RE='^(https?://[A-Za-z0-9._~:\[\]-]+)([/?#][A-Za-z0-9._~:/?#\[\]@!$&'"'"'()*+,;=%-]*)?$'
      LC_ALL=C
      if [ "''${#URL}" -gt 2048 ] || [[ ! "$URL" =~ $URL_RE ]]; then
        printf 'DENIED\n'
        exit 0
      fi
      HOST_PART="''${BASH_REMATCH[1]}"
      # Block SSRF / loopback / RFC1918 / link-local / CGNAT / empty-host origins before prompting.
      HOST_NO_SCHEME="''${HOST_PART#*://}"
      HOST_LOWER="''${HOST_NO_SCHEME,,}"
      if [[ "$HOST_LOWER" == \[* ]]; then
        HOST_ONLY="''${HOST_LOWER%%\]*}]"
      else
        HOST_ONLY="''${HOST_LOWER%%:*}"
      fi
      case "$HOST_ONLY" in
        ""|localhost|*.localhost|127.*|0.*|10.*|192.168.*|169.254.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*|"[::]"|"[::1]"|"[fe80:"*|"[fc"*|"[fd"*|"[::ffff:"*)
          printf 'DENIED\n'
          exit 0
          ;;
      esac
      # Enforce brief post-denial cooldown to block focus-stealing popup storms.
      COOLDOWN_FILE="$XDG_DIR/.kikko-url-gate-${name}.deny"
      NOW_SEC="''${EPOCHSECONDS:-0}"
      if [ -r "$COOLDOWN_FILE" ]; then
        LAST_DENY=""
        IFS= read -r LAST_DENY < "$COOLDOWN_FILE" || true
        if [[ "$LAST_DENY" =~ ^[0-9]+$ ]] && [ $((NOW_SEC - LAST_DENY)) -lt 2 ]; then
          printf 'DENIED\n'
          exit 0
        fi
      fi
      # Right-align long origins so registrable domain + TLD are never truncated off-screen.
      if [ "''${#HOST_PART}" -gt 72 ]; then
        PREVIEW="...''${HOST_PART: -69}"
      else
        PREVIEW="$HOST_PART"
      fi

      LOCK_FILE="$XDG_DIR/.kikko-url-gate-${name}.lock"
      exec 9>"$LOCK_FILE"
      if ! ${pkgs.util-linux}/bin/flock -n 9; then
        exec 9>&-
        printf 'DENIED\n'
        exit 0
      fi
      ${if vm.urlBroker.openCommand != "" then ''
        CHOICE="$(printf 'Deny\nCopy URL\nOpen URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 84 --lines 3 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      '' else ''
        CHOICE="$(printf 'Deny\nCopy URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 84 --lines 2 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      ''}
      # Release flock immediately after Fuzzel closes so background wl-copy/openCommand never wedge the lock.
      exec 9>&-

      case "$CHOICE" in
        "Copy URL")
          printf '%s' "$URL" | ${pkgs.wl-clipboard}/bin/wl-copy --type 'text/plain;charset=utf-8' >/dev/null 2>&1
          ${pkgs.libnotify}/bin/notify-send "Kikko URL Gate [${name}]" "Copied: ''${PREVIEW}" >/dev/null 2>&1 || true
          printf 'OK\n'
          ;;
        "Open URL")
          ${if vm.urlBroker.openCommand != "" then ''
            read -r -a OPEN_CMD <<< ${lib.escapeShellArg vm.urlBroker.openCommand}
            if [ "''${#OPEN_CMD[@]}" -eq 0 ] || ! command -v "''${OPEN_CMD[0]}" >/dev/null 2>&1; then
              echo "kikko-vm-url-handler-${name}: openCommand not executable: ''${OPEN_CMD[0]:-empty}" >&2
              printf 'DENIED\n'
              exit 0
            fi
            "''${OPEN_CMD[@]}" "$URL" </dev/null >/dev/null 2>&1 &
            ${pkgs.libnotify}/bin/notify-send "Kikko URL Gate [${name}]" "Opened: ''${PREVIEW}" >/dev/null 2>&1 || true
            printf 'OK\n'
          '' else ''
            printf 'DENIED\n'
          ''}
          ;;
        *)
          printf '%s\n' "''${EPOCHSECONDS:-0}" > "$COOLDOWN_FILE" 2>/dev/null || true
          printf 'DENIED\n'
          ;;
      esac
    '';

  guiBridgesTsv = lib.concatStringsSep "\n" (map (v:
    "${v.name}\t${toString v.cid}\t${toString v.clipPort}"
  ) vmList) + lib.optionalString (vmList != []) "\n";

  guiClipCli = pkgs.writeShellScriptBin "kikko-gui-clip" ''
    set -euo pipefail
    umask 077
    if [ "$#" -ne 2 ]; then
      echo "Usage: kikko-gui-clip <push|pull> <vm-name>" >&2
      exit 1
    fi
    MODE="$1"
    NAME="$2"
    case "$NAME" in
      ""|*[!A-Za-z0-9._-]*)
        echo "kikko-gui-clip: invalid VM name '$NAME'" >&2
        exit 1
        ;;
    esac
    TSV="/etc/kikko/gui-bridges.tsv"
    if [ ! -r "$TSV" ]; then
      echo "kikko-gui-clip: cannot read $TSV" >&2
      exit 1
    fi
    CID=""
    PORT=""
    while IFS=$'\t' read -r col_name col_cid col_port _; do
      if [ "$col_name" = "$NAME" ]; then
        CID="$col_cid"
        PORT="$col_port"
        break
      fi
    done < "$TSV"
    if [ -z "$CID" ] || [ -z "$PORT" ]; then
      echo "kikko-gui-clip: unknown VM '$NAME' (not in $TSV)" >&2
      exit 1
    fi

    XDG_DIR="''${XDG_RUNTIME_DIR:-/run/user/$UID}"
    TMP_DATA="$(${pkgs.coreutils}/bin/mktemp "$XDG_DIR/.kikko-clip.XXXXXX")"
    trap '${pkgs.coreutils}/bin/rm -f "$TMP_DATA"' EXIT

    case "$MODE" in
      push)
        if ! ${pkgs.wl-clipboard}/bin/wl-paste --no-newline 2>/dev/null | ${pkgs.coreutils}/bin/head -c 4194304 > "$TMP_DATA" || [ ! -s "$TMP_DATA" ]; then
          echo "kikko-gui-clip: Host clipboard is empty or unavailable (refusing to wipe [$NAME])" >&2
          exit 1
        fi
        RESP=""
        gate_rc=0
        RESP="$({ printf 'PUSH text/plain;charset=utf-8\n'; ${pkgs.coreutils}/bin/cat "$TMP_DATA"; } | ${gateBin} --connect "$CID" "$PORT" --timeout-ms 10000 | ${pkgs.coreutils}/bin/head -c 64 | LC_ALL=C ${pkgs.coreutils}/bin/tr -cd ' -~')" || gate_rc=$?
        if [ "$gate_rc" -ne 0 ] || [ "$RESP" != "OK" ]; then
          echo "kikko-gui-clip: push to $NAME (CID $CID:$PORT) failed (exit=$gate_rc resp='$RESP')" >&2
          exit 1
        fi
        ${pkgs.libnotify}/bin/notify-send "Kikko Clipboard" "Pushed Host clipboard -> [$NAME]" >/dev/null 2>&1 || true
        ;;
      pull)
        gate_rc=0
        # Bound wall time (10 s) and size (4 MiB), then strip NUL/C0/ESC/DEL (keeping tab+LF)
        # and UTF-8 bidi overrides (U+202A..U+202E, U+2066..U+2069) before feeding Host wl-copy.
        printf 'PULL\n' | ${gateBin} --connect "$CID" "$PORT" --timeout-ms 10000 | ${pkgs.coreutils}/bin/head -c 4194304 | LC_ALL=C ${pkgs.coreutils}/bin/tr -d '\000-\010\013\014\016-\037\177' | LC_ALL=C ${pkgs.gnused}/bin/sed 's/\xe2\x80[\xaa-\xae]//g; s/\xe2\x81[\xa6-\xa9]//g' > "$TMP_DATA" || gate_rc=$?
        if [ "$gate_rc" -ne 0 ] && [ ! -s "$TMP_DATA" ]; then
          echo "kikko-gui-clip: pull from $NAME (CID $CID:$PORT) failed (exit=$gate_rc)" >&2
          exit 1
        fi
        if [ ! -s "$TMP_DATA" ]; then
          echo "kikko-gui-clip: empty Guest clipboard in $NAME" >&2
          exit 1
        fi
        ${pkgs.wl-clipboard}/bin/wl-copy --type 'text/plain;charset=utf-8' < "$TMP_DATA"
        ${pkgs.libnotify}/bin/notify-send "Kikko Clipboard" "Pulled [$NAME] -> Host clipboard" >/dev/null 2>&1 || true
        ;;
      *)
        echo "Usage: kikko-gui-clip <push|pull> <vm-name>" >&2
        exit 1
        ;;
    esac
  '';

  guiBridgeCli = pkgs.writeShellScriptBin "kikko-gui-bridge" ''
    set -euo pipefail
    if [ "$#" -ne 2 ]; then
      echo "Usage: kikko-gui-bridge <start|stop|restart|status> <vm-name>" >&2
      exit 1
    fi
    ACTION="$1"
    NAME="$2"
    case "$ACTION" in
      start|stop|restart|status) ;;
      *)
        echo "kikko-gui-bridge: invalid action '$ACTION'" >&2
        exit 1
        ;;
    esac
    case "$NAME" in
      ""|*[!A-Za-z0-9._-]*)
        echo "kikko-gui-bridge: invalid VM name '$NAME'" >&2
        exit 1
        ;;
    esac
    if [ -n "''${WAYLAND_DISPLAY:-}" ]; then
      ${pkgs.systemd}/bin/systemctl --user import-environment WAYLAND_DISPLAY XDG_RUNTIME_DIR 2>/dev/null || true
    fi
    UNITS=("kikko-vm-wayland-''${NAME}.service")
    for opt in audio fido2 url-gate; do
      u="kikko-vm-''${opt}-''${NAME}.service"
      if ${pkgs.systemd}/bin/systemctl --user cat "$u" >/dev/null 2>&1; then
        UNITS+=("$u")
      fi
    done
    exec ${pkgs.systemd}/bin/systemctl --user "$ACTION" "''${UNITS[@]}"
  '';
in
{
  options.kikko.bricks.vmGuiWayland = {
    enable = mkOpt lib.types.bool                   "enable" "Enable Host-side CID-verified Wayland (`waypipe --vsock`), clipboard isolation, audio, FIDO2, and URL sidecar units.";
    users  = mkOpt (lib.types.listOf lib.types.str) "users"  "Desktop users granted `fido` group access whenever any VM enables mediated FIDO2 brokering.";
    packages = {
      waylandRelay = lib.mkOption { type = lib.types.package; default = pkgs.kikko-wayland-relay or localIpc.kikko-wayland-relay; description = "Static-PIE `kikko-wayland-relay` binary package."; };
      vsockGate    = lib.mkOption { type = lib.types.package; default = pkgs.kikko-vsock-gate    or localIpc.kikko-vsock-gate;    description = "Static-PIE `kikko-vsock-gate` binary package."; };
      fido2Broker  = lib.mkOption { type = lib.types.package; default = pkgs.kikko-fido2-broker  or localIpc.kikko-fido2-broker;  description = "Static-PIE `kikko-fido2-broker` binary package."; };
    };
    vms = lib.mkOption {
      type        = lib.types.attrsOf vmSubmodule;
      default     = {};
      description = "Per-VM Host Wayland/audio/FIDO2/URL `AF_VSOCK` bridge configurations.";
    };
    guiBridgeBin = lib.mkOption {
      type        = lib.types.str;
      readOnly    = true;
      internal    = true;
      default     = "${guiBridgeCli}/bin/kikko-gui-bridge";
      description = "Absolute Nix store path to the `kikko-gui-bridge` operator CLI.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.all (n: builtins.match "[A-Za-z0-9._-]+" n != null) (builtins.attrNames cfg.vms);
        message   = "kikko.bricks.vmGuiWayland.vms: VM names must match [A-Za-z0-9._-]+.";
      }
      {
        assertion = builtins.length (lib.unique cids) == builtins.length cids;
        message   = "kikko.bricks.vmGuiWayland.vms: duplicate AF_VSOCK CID across VMs.";
      }
      {
        assertion = builtins.length (lib.unique allPorts) == builtins.length allPorts;
        message   = "kikko.bricks.vmGuiWayland.vms: duplicate Host AF_VSOCK port across wayland/audio/fido2/urlBroker listeners.";
      }
      {
        assertion = builtins.all (c: c >= 3) cids;
        message   = "kikko.bricks.vmGuiWayland.vms: Guest AF_VSOCK CID must be >= 3.";
      }
    ];

    users.groups.fido = lib.mkIf anyFido2 {};
    users.users = lib.mkIf anyFido2 (lib.genAttrs (lib.unique cfg.users) (_: {
      extraGroups = [ "fido" ];
    }));

    services.udev.extraRules = lib.mkIf anyFido2 ''
      ACTION=="add|change", SUBSYSTEM=="hidraw", KERNEL=="hidraw*", PROGRAM="${fido2Bin} --match-hidraw-rd /sys%p/device/report_descriptor", GROUP="fido", MODE="0660"
    '';

    systemd.user.services = lib.concatMapAttrs (name: vm:
      {
        "kikko-vm-wayland-${name}" = {
          description = "Kikko Wayland/Waypipe AF_VSOCK Bridge (${name}, CID ${toString vm.cid})";
          partOf      = [ "graphical-session.target" ];
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = userHardening // {
            Type       = "simple";
            ExecStart  = "${mkWaylandSupervisor name vm}";
            KillMode   = "control-group";
            Restart    = "on-failure";
            RestartSec = 2;
          };
        };
      }
      // lib.optionalAttrs vm.audio.enable {
        "kikko-vm-audio-${name}" = {
          description = "Kikko User-Session PipeWire-Pulse AF_VSOCK Bridge (${name})";
          partOf      = [ "graphical-session.target" ];
          serviceConfig = userHardening // {
            Type       = "simple";
            ExecStart  = "${gateBin} --listen ${toString vm.audio.port} ${toString vm.cid} --unix %t/pulse/native";
            Restart    = "on-failure";
            RestartSec = 2;
          };
        };
      }
      // lib.optionalAttrs vm.fido2.enable {
        "kikko-vm-fido2-${name}" = {
          description = "Kikko Mediated CTAPHID/FIDO2 AF_VSOCK Broker (${name})";
          partOf      = [ "graphical-session.target" ];
          environment = {
            KIKKO_VM_LABEL      = name;
            KIKKO_EXPECTED_CID  = toString vm.cid;
            KIKKO_FIDO2_CONFIRM = if vm.fido2.confirmTouch then "1" else "0";
            KIKKO_FUZZEL_BIN    = "${pkgs.fuzzel}/bin/fuzzel";
            KIKKO_NOTIFY_BIN    = "${pkgs.libnotify}/bin/notify-send";
          };
          serviceConfig = userHardening // {
            Type       = "simple";
            ExecStart  = "${gateBin} --listen ${toString vm.fido2.port} ${toString vm.cid} --exec ${fido2ExecBin}";
            Restart    = "on-failure";
            RestartSec = 2;
          };
        };
      }
      // lib.optionalAttrs vm.urlBroker.enable {
        "kikko-vm-url-gate-${name}" = {
          description = "Kikko Serialized URL Gate over AF_VSOCK (${name})";
          partOf      = [ "graphical-session.target" ];
          serviceConfig = userHardening // {
            Type       = "simple";
            ExecStart  = "${gateBin} --listen ${toString vm.urlBroker.port} ${toString vm.cid} --exec ${mkUrlHandler name vm}";
            Restart    = "on-failure";
            RestartSec = 2;
          };
        };
      }
    ) cfg.vms;

    environment.etc."kikko/gui-bridges.tsv" = lib.mkIf (vmList != []) {
      mode = "0644";
      text = guiBridgesTsv;
    };

    environment.systemPackages = [
      pkgs.waypipe
      pkgs.wl-clipboard
      pkgs.libnotify
      cfg.packages.waylandRelay
      cfg.packages.vsockGate
      guiBridgeCli
      guiClipCli
    ] ++ lib.optional anyFido2 cfg.packages.fido2Broker;
  };
}
