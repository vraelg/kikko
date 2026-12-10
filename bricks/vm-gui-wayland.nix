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
    enable                   = true;        # Enable Host-side authenticated Wayland/audio/FIDO2/URL bridges
    users                    = [];          # Desktop users granted waypipe bridge groups (and fido when FIDO2 enabled)
    isolateWaypipeUid        = true;        # Run each VM's Host waypipe client under its own locked UID (zero $HOME/fido/sudo)
    waypipeUserPrefix        = "kikko-wp-"; # POSIX account prefix for isolated per-VM waypipe clients
    defaultWaylandPort       = 5200;        # Default Host port for waypipe --vsock
    defaultClipboardMode     = "explicit";  # "explicit" (--no-clipboard) | "shared" (still via relay --secctx --no-gpu)
    defaultAudioPort         = 6200;        # Default Host port for user-session PipeWire-Pulse
    defaultFido2Port         = 7200;        # Default Host port for CTAPHID/FIDO2 broker
    defaultFido2ConfirmTouch = true;        # Prompt via fuzzel on Host before forwarding FIDO2 ceremonies
    defaultUrlPort           = 9900;        # Default Host port for serialized URL gate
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
      cid = lib.mkOption { type = lib.types.int; description = "Expected Guest `AF_VSOCK` CID (`>= 3`)."; };
      vsockUds = lib.mkOption { type = lib.types.nullOr lib.types.str; default = null; description = "Per-VM `vhost-device-vsock` bridge UDS (`<vsockUds>_<port>` + `SO_PEERCRED`)."; };
      peerUid = lib.mkOption { type = lib.types.nullOr lib.types.int; default = null; description = "Expected Host VM UID (`>= 10000`) enforced via `SO_PEERCRED`."; };
      waypipeUid = lib.mkOption { type = lib.types.int; default = 30000 + config.cid; description = "Dedicated UID/GID (`>= 20000`) isolating Host `waypipe client`."; };
      waylandPort = lib.mkOption { type = lib.types.int; default = defaults.defaultWaylandPort; description = "Host port for `waypipe --vsock`."; };
      clipPort = lib.mkOption { type = lib.types.int; default = 8000 + config.cid; description = "Guest control/clipboard port."; };
      clipboardMode = lib.mkOption { type = lib.types.enum [ "explicit" "shared" ]; default = defaults.defaultClipboardMode; description = "`explicit` strips clipboard; `shared` still enforces `--secctx --no-gpu`."; };
      titlePrefix = lib.mkOption { type = lib.types.str; default = "[${name}] "; description = "Wire-enforced window title prefix."; };
      audio = {
        enable = lib.mkOption { type = lib.types.bool; default = false; description = "Forward user PipeWire-Pulse socket (grants mic/monitor; opt-in)."; };
        port = lib.mkOption { type = lib.types.int; default = defaults.defaultAudioPort; description = "Host port for PipeWire-Pulse audio."; };
      };
      fido2 = {
        enable = lib.mkOption { type = lib.types.bool; default = false; description = "Run authenticated `kikko-fido2-broker` for hardware keys."; };
        port = lib.mkOption { type = lib.types.int; default = defaults.defaultFido2Port; description = "Host port for FIDO2 brokering."; };
        confirmTouch = lib.mkOption { type = lib.types.bool; default = defaults.defaultFido2ConfirmTouch; description = "Prompt via `fuzzel` before FIDO2 ceremonies."; };
      };
      urlBroker = {
        enable = lib.mkOption { type = lib.types.bool; default = false; description = "Accept `http(s)://` URL requests with SSRF-guarded approval."; };
        port = lib.mkOption { type = lib.types.int; default = defaults.defaultUrlPort; description = "Host port for mediated URL requests."; };
        openCommand = lib.mkOption { type = lib.types.str; default = ""; description = "Optional Host command passed approved URL as `$1`."; };
      };
    };
  });

  relayBin  = "${cfg.packages.waylandRelay}/bin/kikko-wayland-relay";
  gateBin   = "${cfg.packages.vsockGate}/bin/kikko-vsock-gate";
  fido2Bin  = "${cfg.packages.fido2Broker}/bin/kikko-fido2-broker";
  anyFido2  = lib.any (v: v.fido2.enable) (builtins.attrValues cfg.vms);
  vmList    = lib.mapAttrsToList (name: vm: vm // { inherit name; }) cfg.vms;
  cids      = map (v: v.cid) vmList;
  wpUids    = map (v: v.waypipeUid) vmList;
  peerUids  = builtins.filter (u: u != null) (map (v: v.peerUid) vmList);
  wpUserOf  = vm: "${cfg.waypipeUserPrefix}${toString vm.waypipeUid}";
  wpGroups  = map wpUserOf vmList;
  wlPorts   = map (v: v.waylandPort) vmList;
  audPorts  = map (v: v.audio.port) (builtins.filter (v: v.audio.enable) vmList);
  fidoPorts = map (v: v.fido2.port) (builtins.filter (v: v.fido2.enable) vmList);
  urlPorts  = map (v: v.urlBroker.port) (builtins.filter (v: v.urlBroker.enable) vmList);
  allPorts  = wlPorts ++ audPorts ++ fidoPorts ++ urlPorts;
  useDoas   = config.security.doas.enable;
  privBin   = if useDoas then "/run/wrappers/bin/doas" else "/run/wrappers/bin/sudo";

  wpPreflightBin = pkgs.writeShellScript "kikko-waypipe-preflight" ''
    set -euo pipefail
    RELAY="$1"
    SOCK="$2"
    [ -S "$RELAY" ] || { echo "kikko-waypipe-preflight: missing relay socket $RELAY" >&2; exit 1; }
    exec ${pkgs.coreutils}/bin/rm -f "$SOCK"
  '';

  wpWaitSockBin = pkgs.writeShellScript "kikko-waypipe-wait" ''
    set -euo pipefail
    SOCK="$1"
    for ((i = 0; i < 100; i++)); do
      [ -S "$SOCK" ] && exit 0
      if [ "$$" -ne 1 ] && [ -n "''${MAINPID:-}" ] && ! kill -0 "$MAINPID" 2>/dev/null; then
        echo "kikko-waypipe-wait: waypipe exited before binding $SOCK" >&2
        exit 1
      fi
      ${pkgs.coreutils}/bin/sleep 0.05
    done
    echo "kikko-waypipe-wait: timed out waiting for $SOCK" >&2
    exit 1
  '';

  mkGateListenArgs = vm: port: maxChildren: rateLimitMs:
    (if vm.vsockUds != null then [
      gateBin "--listen-unix" "${vm.vsockUds}_${toString port}" (toString vm.peerUid) "--mode" "0660"
    ] else [
      gateBin "--listen" (toString port) (toString vm.cid)
    ]) ++ [ "--max-children" (toString maxChildren) "--rate-limit-ms" (toString rateLimitMs) ];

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
      iso        = cfg.isolateWaypipeUid;
    in
    pkgs.writeShellScript "kikko-vm-wayland-${name}" ''
      set -euo pipefail
      ${detectWaylandEnv}
      [ -n "$WL_SOCK" ] && [ -S "$WL_SOCK" ] || { echo "kikko-vm-wayland-${name}: no Wayland socket under $XDG_DIR" >&2; exit 1; }
      PIDS=(); CLEANUP=(); STOPPING=0
      on_stop() { STOPPING=1; local p; for p in "''${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; }
      cleanup() {
        local p s
        for p in "''${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
        for p in "''${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
        for s in "''${CLEANUP[@]}"; do ${pkgs.coreutils}/bin/rm -f "$s"; done
      }
      trap on_stop INT TERM; trap cleanup EXIT
      RELAY_ARGS=(--no-gpu --secctx ${lib.escapeShellArg "kikko:kikko.${name}:${name}"} --title-prefix ${lib.escapeShellArg vm.titlePrefix} --app-id-prefix ${lib.escapeShellArg "kikko-vm.${name}."})
      ${if iso then ''
        RELAY_SOCK="/run/kikko-wp-${name}/relay.sock"
        RELAY_ARGS+=(--mode 0660 --peer-uid ${toString vm.waypipeUid})
      '' else ''
        RELAY_NAME=".kikko-relay-${name}.sock"; RELAY_SOCK="$XDG_DIR/$RELAY_NAME"
        RELAY_ARGS+=(--mode 0600)
      ''}
      ${lib.optionalString isExplicit ''RELAY_ARGS+=(--no-clipboard)''}
      ${pkgs.coreutils}/bin/rm -f "$RELAY_SOCK"; CLEANUP+=("$RELAY_SOCK")
      ${relayBin} "''${RELAY_ARGS[@]}" "$RELAY_SOCK" "$WL_SOCK" &
      RELAY_PID="$!"; PIDS+=("$RELAY_PID")
      for ((i = 0; i < 60; i++)); do [ -S "$RELAY_SOCK" ] && break; kill -0 "$RELAY_PID" 2>/dev/null || break; ${pkgs.coreutils}/bin/sleep 0.05; done
      [ -S "$RELAY_SOCK" ] || { echo "kikko-vm-wayland-${name}: relay failed to bind $RELAY_SOCK" >&2; exit 1; }
      ${if iso then ''
        WP_SOCK="/run/kikko-wp-${name}/waypipe.sock"
      '' else ''
        WP_SOCK="$XDG_DIR/.kikko-waypipe-${name}.sock"
        ${pkgs.coreutils}/bin/rm -f "$WP_SOCK"; CLEANUP+=("$WP_SOCK")
        WAYLAND_DISPLAY="$RELAY_NAME" ${pkgs.waypipe}/bin/waypipe --no-gpu -s "$WP_SOCK" --title-prefix ${lib.escapeShellArg vm.titlePrefix} client &
        WP_PID="$!"; PIDS+=("$WP_PID")
        for ((i = 0; i < 100; i++)); do [ -S "$WP_SOCK" ] && break; kill -0 "$WP_PID" 2>/dev/null || break; ${pkgs.coreutils}/bin/sleep 0.05; done
        [ -S "$WP_SOCK" ] || { echo "kikko-vm-wayland-${name}: waypipe failed to bind $WP_SOCK" >&2; exit 1; }
      ''}
      ${lib.escapeShellArgs (mkGateListenArgs vm vm.waylandPort 8 0)} --unix "$WP_SOCK" &
      PIDS+=("$!"); DEAD_PID=""; rc=0
      wait -n -p DEAD_PID "''${PIDS[@]}" || rc=$?
      [ "$STOPPING" -eq 1 ] && exit 0
      echo "kikko-vm-wayland-${name}: child ''${DEAD_PID:-unknown} exited ($rc)" >&2
      exit 1
    '';

  fido2ExecBin = pkgs.writeShellScript "kikko-vm-fido2-exec" ''
    set -euo pipefail
    ${detectWaylandEnv}
    exec ${fido2Bin} "$@"
  '';

  mkUrlHandler = name: vm:
    pkgs.writeShellScript "kikko-vm-url-handler-${name}" ''
      set -euo pipefail
      ${detectWaylandEnv}
      deny() { printf 'DENIED\n'; exit 0; }
      RAW=""; IFS= read -r -t 5 -n 2560 RAW || true
      RAW="''${RAW%$'\r'}"; TAB=$'\t'
      case "$RAW" in
        "OPEN_URL''${TAB}"*"''${TAB}"*) REST="''${RAW#"OPEN_URL''${TAB}"}"; URL="''${REST#*"''${TAB}"}" ;;
        http://*|https://*) URL="$RAW" ;;
        *) deny ;;
      esac
      URL_RE='^(https?://[A-Za-z0-9._~:\[\]-]+)([/?#][A-Za-z0-9._~:/?#\[\]@!$&'"'"'()*+,;=%-]*)?$'
      LC_ALL=C
      [ "''${#URL}" -le 2048 ] && [[ "$URL" =~ $URL_RE ]] || deny
      HOST_PART="''${BASH_REMATCH[1]}"
      HOST_LOWER="''${HOST_PART#*://}"; HOST_LOWER="''${HOST_LOWER,,}"
      [[ "$HOST_LOWER" == \[* ]] && deny
      HOST_ONLY="''${HOST_LOWER%%:*}"; HOST_ONLY="''${HOST_ONLY%.}"
      IPV4_RE='^([1-9][0-9]{0,2}|0)\.([1-9][0-9]{0,2}|0)\.([1-9][0-9]{0,2}|0)\.([1-9][0-9]{0,2}|0)$'
      FQDN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
      if [[ "$HOST_ONLY" =~ $IPV4_RE ]]; then
        O1="''${BASH_REMATCH[1]}"; O2="''${BASH_REMATCH[2]}"; O3="''${BASH_REMATCH[3]}"; O4="''${BASH_REMATCH[4]}"
        if [ "$O1" -gt 255 ] || [ "$O2" -gt 255 ] || [ "$O3" -gt 255 ] || [ "$O4" -gt 255 ] \
          || [ "$O1" -eq 0 ] || [ "$O1" -eq 10 ] || [ "$O1" -eq 127 ] || [ "$O1" -ge 224 ] \
          || { [ "$O1" -eq 100 ] && [ "$O2" -ge 64 ] && [ "$O2" -le 127 ]; } \
          || { [ "$O1" -eq 169 ] && [ "$O2" -eq 254 ]; } \
          || { [ "$O1" -eq 172 ] && [ "$O2" -ge 16 ] && [ "$O2" -le 31 ]; } \
          || { [ "$O1" -eq 192 ] && [ "$O2" -eq 168 ]; } \
          || { [ "$O1" -eq 198 ] && { [ "$O2" -eq 18 ] || [ "$O2" -eq 19 ]; }; }; then deny; fi
      elif [[ "$HOST_ONLY" =~ $FQDN_RE ]]; then
        case "$HOST_ONLY" in *.localhost|*.local|*.internal|*.home.arpa|*.lan|*.arpa) deny ;; esac
      else deny; fi
      COOLDOWN_FILE="$XDG_DIR/.kikko-url-gate-${name}.deny"
      NOW_SEC="''${EPOCHSECONDS:-0}"
      if [ -r "$COOLDOWN_FILE" ]; then
        LAST_DENY=""; IFS= read -r LAST_DENY < "$COOLDOWN_FILE" || true
        [[ "$LAST_DENY" =~ ^[0-9]+$ ]] && [ $((NOW_SEC - LAST_DENY)) -lt 2 ] && deny
      fi
      if [ "''${#HOST_PART}" -gt 72 ]; then PREVIEW="...''${HOST_PART: -69}"; else PREVIEW="$HOST_PART"; fi
      exec 9>"$XDG_DIR/.kikko-url-gate-${name}.lock"
      if ! ${pkgs.util-linux}/bin/flock -n 9; then exec 9>&-; deny; fi
      ${if vm.urlBroker.openCommand != "" then ''
        CHOICE="$(printf 'Deny\nCopy URL\nOpen URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 84 --lines 3 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      '' else ''
        CHOICE="$(printf 'Deny\nCopy URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 84 --lines 2 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      ''}
      exec 9>&-
      case "$CHOICE" in
        "Copy URL")
          printf '%s' "$URL" | ${pkgs.wl-clipboard}/bin/wl-copy --type 'text/plain;charset=utf-8' >/dev/null 2>&1
          ${pkgs.libnotify}/bin/notify-send "Kikko URL Gate [${name}]" "Copied: ''${PREVIEW}" >/dev/null 2>&1 || true
          printf 'OK\n' ;;
        "Open URL")
          ${if vm.urlBroker.openCommand != "" then ''
            read -r -a OPEN_CMD <<< ${lib.escapeShellArg vm.urlBroker.openCommand}
            if [ "''${#OPEN_CMD[@]}" -eq 0 ] || ! command -v "''${OPEN_CMD[0]}" >/dev/null 2>&1; then
              echo "kikko-vm-url-handler-${name}: openCommand not executable: ''${OPEN_CMD[0]:-empty}" >&2; deny
            fi
            "''${OPEN_CMD[@]}" "$URL" </dev/null >/dev/null 2>&1 &
            ${pkgs.libnotify}/bin/notify-send "Kikko URL Gate [${name}]" "Opened: ''${PREVIEW}" >/dev/null 2>&1 || true
            printf 'OK\n'
          '' else ''deny''} ;;
        *) printf '%s\n' "''${EPOCHSECONDS:-0}" > "$COOLDOWN_FILE" 2>/dev/null || true; printf 'DENIED\n' ;;
      esac
    '';

  guiBridgesTsv = lib.concatStringsSep "\n" (map (v:
    "${v.name}\t${toString v.cid}\t${toString v.clipPort}\t${if v.vsockUds != null then v.vsockUds else "-"}"
  ) vmList) + lib.optionalString (vmList != []) "\n";

  guiClipCli = pkgs.writeShellScriptBin "kikko-gui-clip" ''
    set -euo pipefail
    umask 077
    [ "$#" -eq 2 ] || { echo "Usage: kikko-gui-clip <push|pull> <vm-name>" >&2; exit 1; }
    MODE="$1"; NAME="$2"
    case "$NAME" in ""|*[!A-Za-z0-9._-]*) echo "kikko-gui-clip: invalid VM name '$NAME'" >&2; exit 1 ;; esac
    TSV="/etc/kikko/gui-bridges.tsv"
    [ -r "$TSV" ] || { echo "kikko-gui-clip: cannot read $TSV" >&2; exit 1; }
    CID=""; PORT=""; UDS="-"
    while IFS=$'\t' read -r col_name col_cid col_port col_uds _; do
      if [ "$col_name" = "$NAME" ]; then CID="$col_cid"; PORT="$col_port"; UDS="''${col_uds:--}"; break; fi
    done < "$TSV"
    [ -n "$CID" ] && [ -n "$PORT" ] || { echo "kikko-gui-clip: unknown VM '$NAME' (not in $TSV)" >&2; exit 1; }
    XDG_DIR="''${XDG_RUNTIME_DIR:-/run/user/$UID}"
    TMP_DATA="$(${pkgs.coreutils}/bin/mktemp "$XDG_DIR/.kikko-clip.XXXXXX")"
    trap '${pkgs.coreutils}/bin/rm -f "$TMP_DATA"' EXIT
    gate_connect() {
      local max_b="$1"
      if [ "$UDS" != "-" ] && [ -n "$UDS" ]; then
        ${gateBin} --ch-connect "$UDS" "$PORT" --timeout-ms 10000 --max-bytes "$max_b"
      else
        ${gateBin} --connect "$CID" "$PORT" --timeout-ms 10000 --max-bytes "$max_b"
      fi
    }
    case "$MODE" in
      push)
        if ! ${pkgs.wl-clipboard}/bin/wl-paste --no-newline 2>/dev/null | ${pkgs.coreutils}/bin/head -c 4194305 > "$TMP_DATA" || [ ! -s "$TMP_DATA" ]; then
          echo "kikko-gui-clip: Host clipboard is empty or unavailable (refusing to wipe [$NAME])" >&2; exit 1
        fi
        SZ="$(${pkgs.coreutils}/bin/wc -c < "$TMP_DATA")"
        [ "$SZ" -le 4194304 ] || { echo "kikko-gui-clip: Host clipboard exceeds 4 MiB safety limit" >&2; exit 1; }
        RESP=""; gate_rc=0
        RESP="$({ printf 'PUSH text/plain;charset=utf-8\n'; ${pkgs.coreutils}/bin/cat "$TMP_DATA"; } | gate_connect 64 | LC_ALL=C ${pkgs.coreutils}/bin/tr -cd ' -~')" || gate_rc=$?
        [ "$gate_rc" -eq 0 ] && [ "$RESP" = "OK" ] || { echo "kikko-gui-clip: push to $NAME failed (exit=$gate_rc resp='$RESP')" >&2; exit 1; }
        ${pkgs.libnotify}/bin/notify-send "Kikko Clipboard" "Pushed Host clipboard -> [$NAME]" >/dev/null 2>&1 || true ;;
      pull)
        gate_rc=0
        printf 'PULL\n' | gate_connect 4194304 | LC_ALL=C ${pkgs.coreutils}/bin/tr -d '\000-\010\013\014\016-\037\177' | LC_ALL=C ${pkgs.gnused}/bin/sed 's/\xc2[\x80-\x9f]//g; s/\xd8\x9c//g; s/\xe2\x80[\x8e-\x8f]//g; s/\xe2\x80[\xaa-\xae]//g; s/\xe2\x81[\xa6-\xa9]//g' > "$TMP_DATA" || gate_rc=$?
        if [ "$gate_rc" -ne 0 ] && [ ! -s "$TMP_DATA" ]; then echo "kikko-gui-clip: pull from $NAME failed (exit=$gate_rc)" >&2; exit 1; fi
        [ -s "$TMP_DATA" ] || { echo "kikko-gui-clip: empty Guest clipboard in $NAME" >&2; exit 1; }
        ${pkgs.wl-clipboard}/bin/wl-copy --type 'text/plain;charset=utf-8' < "$TMP_DATA"
        ${pkgs.libnotify}/bin/notify-send "Kikko Clipboard" "Pulled [$NAME] -> Host clipboard" >/dev/null 2>&1 || true ;;
      *) echo "Usage: kikko-gui-clip <push|pull> <vm-name>" >&2; exit 1 ;;
    esac
  '';

  guiBridgeCli = pkgs.writeShellScriptBin "kikko-gui-bridge" ''
    set -euo pipefail
    [ "$#" -eq 2 ] || { echo "Usage: kikko-gui-bridge <start|stop|restart|status> <vm-name>" >&2; exit 1; }
    ACTION="$1"; NAME="$2"
    case "$ACTION" in start|stop|restart|status) ;; *) echo "kikko-gui-bridge: invalid action '$ACTION'" >&2; exit 1 ;; esac
    case "$NAME" in ""|*[!A-Za-z0-9._-]*) echo "kikko-gui-bridge: invalid VM name '$NAME'" >&2; exit 1 ;; esac
    [ -n "''${WAYLAND_DISPLAY:-}" ] && ${pkgs.systemd}/bin/systemctl --user import-environment WAYLAND_DISPLAY XDG_RUNTIME_DIR 2>/dev/null || true
    UNITS=("kikko-vm-wayland-''${NAME}.service")
    for opt in audio fido2 url-gate; do
      u="kikko-vm-''${opt}-''${NAME}.service"
      ${pkgs.systemd}/bin/systemctl --user cat "$u" >/dev/null 2>&1 && UNITS+=("$u")
    done
    ${if cfg.isolateWaypipeUid then ''
      WP_UNIT="kikko-waypipe-''${NAME}.service"; RELAY_SOCK="/run/kikko-wp-''${NAME}/relay.sock"
      wait_relay() {
        local i
        for ((i = 0; i < 60; i++)); do [ -S "$RELAY_SOCK" ] && return 0; ${pkgs.coreutils}/bin/sleep 0.05; done
        echo "kikko-gui-bridge: timed out waiting for $RELAY_SOCK" >&2; return 1
      }
      case "$ACTION" in
        start)
          ${pkgs.systemd}/bin/systemctl --user start "''${UNITS[@]}"
          wait_relay
          exec ${privBin} ${pkgs.systemd}/bin/systemctl start "$WP_UNIT" ;;
        stop)
          wp_rc=0; u_rc=0
          ${privBin} ${pkgs.systemd}/bin/systemctl stop "$WP_UNIT" || wp_rc=$?
          ${pkgs.systemd}/bin/systemctl --user stop "''${UNITS[@]}" || u_rc=$?
          [ "$wp_rc" -ne 0 ] && exit "$wp_rc"; exit "$u_rc" ;;
        restart)
          ${privBin} ${pkgs.systemd}/bin/systemctl stop "$WP_UNIT" 2>/dev/null || true
          ${pkgs.systemd}/bin/systemctl --user restart "''${UNITS[@]}"
          wait_relay
          exec ${privBin} ${pkgs.systemd}/bin/systemctl start "$WP_UNIT" ;;
        status)
          u_rc=0; wp_rc=0
          ${pkgs.systemd}/bin/systemctl --user status "''${UNITS[@]}" || u_rc=$?
          ${pkgs.systemd}/bin/systemctl status "$WP_UNIT" || wp_rc=$?
          [ "$wp_rc" -ne 0 ] && exit "$wp_rc"; exit "$u_rc" ;;
      esac
    '' else ''
      exec ${pkgs.systemd}/bin/systemctl --user "$ACTION" "''${UNITS[@]}"
    ''}
  '';
in
{
  options.kikko.bricks.vmGuiWayland = {
    enable            = mkOpt lib.types.bool                   "enable"            "Enable Host-side authenticated Wayland/audio/FIDO2/URL bridges.";
    users             = mkOpt (lib.types.listOf lib.types.str) "users"             "Desktop users granted per-VM `waypipe` bridge groups (and `fido` when FIDO2 enabled).";
    isolateWaypipeUid = mkOpt lib.types.bool                   "isolateWaypipeUid" "Run each VM's Host `waypipe client` under its own locked system UID (zero `$HOME`/`fido`/`sudo`).";
    waypipeUserPrefix = mkOpt lib.types.str                    "waypipeUserPrefix" "POSIX account prefix for isolated per-VM `waypipe` system accounts.";
    packages = {
      waylandRelay = lib.mkOption { type = lib.types.package; default = pkgs.kikko-wayland-relay or localIpc.kikko-wayland-relay; description = "Static-PIE `kikko-wayland-relay` binary package."; };
      vsockGate    = lib.mkOption { type = lib.types.package; default = pkgs.kikko-vsock-gate    or localIpc.kikko-vsock-gate;    description = "Static-PIE `kikko-vsock-gate` binary package."; };
      fido2Broker  = lib.mkOption { type = lib.types.package; default = pkgs.kikko-fido2-broker  or localIpc.kikko-fido2-broker;  description = "Static-PIE `kikko-fido2-broker` binary package."; };
    };
    vms = lib.mkOption {
      type        = lib.types.attrsOf vmSubmodule;
      default     = {};
      description = "Per-VM Host Wayland/audio/FIDO2/URL bridge configurations.";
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
        message   = "kikko.bricks.vmGuiWayland.vms: duplicate Host port across wayland/audio/fido2/urlBroker listeners.";
      }
      {
        assertion = builtins.all (c: c >= 3) cids;
        message   = "kikko.bricks.vmGuiWayland.vms: Guest AF_VSOCK CID must be >= 3.";
      }
      {
        assertion = builtins.all (v: v.vsockUds == null || (v.peerUid != null && v.peerUid >= 10000)) vmList;
        message   = "kikko.bricks.vmGuiWayland.vms: setting vsockUds requires peerUid >= 10000 for kernel SO_PEERCRED verification.";
      }
      {
        assertion = !cfg.isolateWaypipeUid || (
          builtins.all (u: u >= 20000) wpUids
          && builtins.length (lib.unique wpUids) == builtins.length wpUids
          && builtins.all (u: !(builtins.elem u peerUids)) wpUids
        );
        message   = "kikko.bricks.vmGuiWayland.vms: waypipeUid must be >= 20000, unique, and disjoint from peerUid.";
      }
    ];

    users.groups =
      lib.optionalAttrs anyFido2 { fido = {}; }
      // lib.optionalAttrs cfg.isolateWaypipeUid (
        lib.mapAttrs' (_: vm: lib.nameValuePair (wpUserOf vm) { gid = vm.waypipeUid; }) cfg.vms
      );

    users.users =
      (lib.optionalAttrs cfg.isolateWaypipeUid (
        lib.mapAttrs' (name: vm:
          let u = wpUserOf vm; in
          lib.nameValuePair u {
            isSystemUser = true;
            uid          = vm.waypipeUid;
            group        = u;
            extraGroups  = [];
            description  = "Isolated Host waypipe client for VM ${name}";
          }
        ) cfg.vms
      ))
      // (lib.optionalAttrs ((anyFido2 || (cfg.isolateWaypipeUid && wpGroups != [])) && cfg.users != []) (
        lib.genAttrs (lib.unique cfg.users) (_: {
          extraGroups = lib.optional anyFido2 "fido" ++ lib.optionals cfg.isolateWaypipeUid wpGroups;
        })
      ));

    systemd.tmpfiles.rules = lib.optionals cfg.isolateWaypipeUid (
      lib.mapAttrsToList (name: vm:
        let u = wpUserOf vm; in
        "d /run/kikko-wp-${name} 3770 ${u} ${u} -"
      ) cfg.vms
    );

    systemd.services = lib.optionalAttrs cfg.isolateWaypipeUid (
      lib.mapAttrs' (name: vm:
        let
          u         = wpUserOf vm;
          wpDir     = "/run/kikko-wp-${name}";
          relaySock = "${wpDir}/relay.sock";
          wpSock    = "${wpDir}/waypipe.sock";
        in
        lib.nameValuePair "kikko-waypipe-${name}" {
          description = "Isolated Host waypipe client (${name}, UID ${toString vm.waypipeUid})";
          unitConfig  = {
            ConditionPathExists   = relaySock;
            StartLimitIntervalSec = 10;
            StartLimitBurst       = 3;
          };
          serviceConfig = {
            Type = "simple"; User = u; Group = u; UMask = "0007";
            Environment = [ "XDG_RUNTIME_DIR=${wpDir}" "WAYLAND_DISPLAY=relay.sock" ];
            ExecStartPre = lib.escapeShellArgs [ "${wpPreflightBin}" relaySock wpSock ];
            ExecStart = lib.escapeShellArgs [ "${pkgs.waypipe}/bin/waypipe" "--no-gpu" "-s" wpSock "--title-prefix" vm.titlePrefix "client" ];
            ExecStartPost = lib.escapeShellArgs [ "${wpWaitSockBin}" wpSock ];
            Restart = "on-failure"; RestartSec = 2;
            CapabilityBoundingSet = ""; NoNewPrivileges = true;
            PrivateTmp = true; PrivatePIDs = true; PrivateNetwork = true;
            DevicePolicy = "closed"; ProtectSystem = "strict"; ProtectHome = "tmpfs";
            ProtectHostname = true; ProtectClock = true; ProtectKernelTunables = true;
            ProtectKernelModules = true; ProtectKernelLogs = true; ProtectControlGroups = true;
            ProtectProc = "invisible"; LockPersonality = true; RestrictNamespaces = true;
            RestrictRealtime = true; RestrictSUIDSGID = true; RestrictAddressFamilies = [ "AF_UNIX" ];
            SystemCallArchitectures = "native";
            SystemCallFilter = [ "~io_uring_setup" "~io_uring_enter" "~io_uring_register" "~@mount" "~@clock" "~@cpu-emulation" "~@debug" "~@module" "~@obsolete" "~@raw-io" "~@reboot" "~@swap" ];
            ReadWritePaths = [ wpDir ]; MemoryMax = "512M"; TasksMax = 64; OOMScoreAdjust = 500;
          };
        }
      ) cfg.vms
    );

    security.sudo.extraRules = lib.mkIf (cfg.isolateWaypipeUid && !useDoas && cfg.users != [] && cfg.vms != {}) [
      {
        users    = cfg.users;
        runAs    = "root";
        commands = lib.concatMap (name:
          map (act: {
            command = "${pkgs.systemd}/bin/systemctl ${act} kikko-waypipe-${name}.service";
            options = [ "NOPASSWD" ];
          }) [ "start" "stop" "restart" ]
        ) (builtins.attrNames cfg.vms);
      }
    ];

    security.doas.extraRules = lib.mkIf (cfg.isolateWaypipeUid && useDoas && cfg.users != [] && cfg.vms != {}) (
      lib.concatMap (u:
        lib.concatMap (name:
          map (act: {
            users  = [ u ];
            runAs  = "root";
            noPass = true;
            cmd    = "${pkgs.systemd}/bin/systemctl";
            args   = [ act "kikko-waypipe-${name}.service" ];
          }) [ "start" "stop" "restart" ]
        ) (builtins.attrNames cfg.vms)
      ) cfg.users
    );

    services.udev.extraRules = lib.mkIf anyFido2 ''
      ACTION=="add|change", SUBSYSTEM=="hidraw", KERNEL=="hidraw*", PROGRAM="${fido2Bin} --match-hidraw-rd /sys%p/device/report_descriptor", GROUP="fido", MODE="0660"
    '';

    systemd.user.services = lib.concatMapAttrs (name: vm:
      {
        "kikko-vm-wayland-${name}" = {
          description = "Kikko Wayland/Waypipe Bridge (${name}, CID ${toString vm.cid})";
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
          description = "Kikko User-Session PipeWire-Pulse Bridge (${name})";
          partOf      = [ "graphical-session.target" ];
          serviceConfig = userHardening // {
            Type       = "simple";
            ExecStart  = "${lib.escapeShellArgs (mkGateListenArgs vm vm.audio.port 4 250)} --unix %t/pulse/native";
            Restart    = "on-failure";
            RestartSec = 2;
          };
        };
      }
      // lib.optionalAttrs vm.fido2.enable {
        "kikko-vm-fido2-${name}" = {
          description = "Kikko Mediated CTAPHID/FIDO2 Broker (${name})";
          partOf      = [ "graphical-session.target" ];
          environment = {
            KIKKO_VM_LABEL      = name;
            KIKKO_EXPECTED_CID  = toString vm.cid;
            KIKKO_FIDO2_CONFIRM = if vm.fido2.confirmTouch then "1" else "0";
            KIKKO_FUZZEL_BIN    = "${pkgs.fuzzel}/bin/fuzzel";
            KIKKO_NOTIFY_BIN    = "${pkgs.libnotify}/bin/notify-send";
          } // lib.optionalAttrs (vm.vsockUds != null) {
            KIKKO_ALLOW_UNIX_PEER = "1";
            KIKKO_EXPECTED_UID    = toString vm.peerUid;
          };
          serviceConfig = userHardening // {
            Type       = "simple";
            ExecStart  = "${lib.escapeShellArgs (mkGateListenArgs vm vm.fido2.port 2 500)} --exec ${fido2ExecBin}";
            Restart    = "on-failure";
            RestartSec = 2;
          };
        };
      }
      // lib.optionalAttrs vm.urlBroker.enable {
        "kikko-vm-url-gate-${name}" = {
          description = "Kikko Serialized URL Gate (${name})";
          partOf      = [ "graphical-session.target" ];
          serviceConfig = userHardening // {
            Type       = "simple";
            ExecStart  = "${lib.escapeShellArgs (mkGateListenArgs vm vm.urlBroker.port 2 500)} --exec ${mkUrlHandler name vm}";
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
