# bricks/vm-gui-wayland.nix
/**
  Standalone Kikko utility brick: Host-side Wayland GUI bridge and peripheral
  sidecars for isolated KVM Guest VMs.

  Wires `waypipe --no-gpu` (per-VM isolated `kikko-wp-*` locked system UID by
  default, behind `kikko-vsock-gate --listen-unix` + `--upstream-uid` kernel
  `SO_PEERCRED` verification) through `kikko-wayland-relay` (`--secctx`
  `wp_security_context_v1`, `--no-gpu`, `--peer-uid`, wire `xdg_toplevel`
  title/`app_id` anti-spoofing, and `--no-clipboard` by default), plus optional
  user-session PipeWire-Pulse audio, CTAPHID FIDO2 brokering, and a serialized
  SSRF-hardened `http(s)://` URL gate.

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
    enable                   = true;        # Host-side authenticated Wayland/audio/FIDO2/URL bridges
    users                    = [];          # Desktop users granted waypipe/fido2-prompt bridge groups
    isolateWaypipeUid        = true;        # Run each VM's Host waypipe client under its own locked system UID
    waypipeUserPrefix        = "kikko-wp-"; # POSIX account prefix for isolated per-VM waypipe clients
    isolateFido2Uid          = true;        # Run FIDO2 broker under locked kikko-fido2 UID (desktop users have zero fido group)
    fido2Uid                 = 20990;       # Static UID/GID for privilege-separated kikko-fido2 system account
    defaultWaylandPort       = 5200;        # Default Host port for waypipe --vsock
    defaultClipboardMode     = "explicit";  # "explicit" (--no-clipboard) | "shared"
    defaultAudioPort         = 6200;        # Default Host port for user-session PipeWire-Pulse
    defaultFido2Port         = 7200;        # Default Host port for CTAPHID/FIDO2 broker
    defaultFido2ConfirmTouch = true;        # Prompt via fuzzel on Host before forwarding FIDO2 ceremonies
    defaultUrlPort           = 9900;        # Default Host port for serialized URL gate
  };
  # --- /config.h ---

  cfg    = config.kikko.bricks.vmGuiWayland;
  mkOpt  = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };
  mkSub  = type: default: description: lib.mkOption { inherit type default description; };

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
      cid           = lib.mkOption { type = lib.types.int; description = "Expected Guest `AF_VSOCK` CID (`>= 3`)."; };
      vsockUds      = mkSub (lib.types.nullOr lib.types.str) null "Per-VM `vhost-device-vsock` bridge UDS (`<vsockUds>_<port>` + `SO_PEERCRED`).";
      peerUid       = mkSub (lib.types.nullOr lib.types.int) null "Expected Host VM UID (`>= 10000`) enforced via `SO_PEERCRED`.";
      peerGroup     = mkSub (lib.types.nullOr lib.types.str) null "Host group owning `dirOf vsockUds` for isolated FIDO2 broker access (e.g. `kikko-vm-20010`).";
      waypipeUid    = mkSub lib.types.int (40000 + config.cid) "Dedicated UID/GID (`>= 20000`, outside `30000..31000` nixbld, `< 60000`) isolating Host `waypipe`.";
      waylandPort   = mkSub lib.types.int defaults.defaultWaylandPort "Host port for `waypipe --vsock`.";
      clipPort      = mkSub lib.types.int (8000 + config.cid) "Guest control/clipboard port.";
      clipboardMode = mkSub (lib.types.enum [ "explicit" "shared" ]) defaults.defaultClipboardMode "`explicit` strips Host clipboard; `shared` still enforces `--secctx --no-gpu`.";
      titlePrefix   = mkSub lib.types.str "[${name}] " "Wire-enforced window title prefix.";
      borderColor   = mkSub (lib.types.nullOr lib.types.str) null "Optional Hyprland 0.55+ `border_color` value (e.g. `rgba(cc241dee) rgba(6b1b17aa)`).";
      audio = {
        enable = mkSub lib.types.bool false "Forward user PipeWire-Pulse socket (grants mic/monitor; opt-in).";
        port   = mkSub lib.types.int defaults.defaultAudioPort "Host port for PipeWire-Pulse audio.";
      };
      fido2 = {
        enable       = mkSub lib.types.bool false "Run authenticated `kikko-fido2-broker` for hardware keys.";
        port         = mkSub lib.types.int defaults.defaultFido2Port "Host port for FIDO2 brokering.";
        confirmTouch = mkSub lib.types.bool defaults.defaultFido2ConfirmTouch "Prompt via `fuzzel` before FIDO2 ceremonies.";
        allowedRpIds = mkSub (lib.types.listOf lib.types.str) [] "Optional Host-sealed RP-ID allowlist enforced in `kikko-fido2-broker`.";
        sakFile      = mkSub (lib.types.nullOr lib.types.str) null "Optional Host SAK timestamp file required before FIDO2 ceremonies.";
      };
      urlBroker = {
        enable      = mkSub lib.types.bool false "Accept `http(s)://` URL requests with SSRF-guarded approval.";
        port        = mkSub lib.types.int defaults.defaultUrlPort "Host port for mediated URL requests.";
        openCommand = mkSub lib.types.str "" "Optional Host command passed approved URL as `$1`.";
      };
    };
  });

  relayBin       = "${cfg.packages.waylandRelay}/bin/kikko-wayland-relay";
  gateBin        = "${cfg.packages.vsockGate}/bin/kikko-vsock-gate";
  fido2Bin       = "${cfg.packages.fido2Broker}/bin/kikko-fido2-broker";
  fido2Vms       = lib.filterAttrs (_: vm: vm.fido2.enable) cfg.vms;
  anyFido2       = fido2Vms != {};
  isoFido2       = cfg.isolateFido2Uid && anyFido2;
  fido2User      = "kikko-fido2";
  fido2LockDir   = "/run/kikko-fido2";
  fido2PromptDir = "/run/kikko-fido2-prompt";
  fido2PromptSock = "${fido2PromptDir}/prompt.sock";
  vmList         = lib.mapAttrsToList (name: vm: vm // { inherit name; }) cfg.vms;
  uniqUsers  = lib.unique cfg.users;
  cids       = map (v: v.cid) vmList;
  wpUids     = map (v: v.waypipeUid) vmList;
  peerUids   = builtins.filter (u: u != null) (map (v: v.peerUid) vmList);
  wpUserOf   = vm: "${cfg.waypipeUserPrefix}${toString vm.waypipeUid}";
  wpGroups   = map wpUserOf vmList;
  allPorts   = (map (v: v.waylandPort) vmList)
    ++ (map (v: v.audio.port) (builtins.filter (v: v.audio.enable) vmList))
    ++ (map (v: v.fido2.port) (builtins.filter (v: v.fido2.enable) vmList))
    ++ (map (v: v.urlBroker.port) (builtins.filter (v: v.urlBroker.enable) vmList));
  fido2PolicyEnv = vm:
    lib.optionalAttrs (vm.vsockUds != null) { KIKKO_ALLOW_UNIX_PEER = "1"; KIKKO_EXPECTED_UID = toString vm.peerUid; }
    // lib.optionalAttrs (vm.fido2.allowedRpIds != []) { KIKKO_FIDO2_ALLOWED_RPIDS = lib.concatStringsSep "," vm.fido2.allowedRpIds; }
    // lib.optionalAttrs (vm.fido2.sakFile != null) { KIKKO_FIDO2_SAK_FILE = vm.fido2.sakFile; };
  useDoas    = config.security.doas.enable;
  useSudoRs  = (!useDoas) && (config.security.sudo-rs.enable or false);
  useSudo    = (!useDoas) && (!useSudoRs) && config.security.sudo.enable;
  privBin    = if useDoas then "/run/wrappers/bin/doas" else "/run/wrappers/bin/sudo";

  wpPreflightBin = pkgs.writeShellScript "kikko-waypipe-preflight" ''
    set -euo pipefail
    RELAY="$1"
    SOCK="$2"
    if [ ! -S "$RELAY" ]; then
      echo "kikko-waypipe-preflight: missing relay socket $RELAY" >&2
      exit 1
    fi
    exec ${pkgs.coreutils}/bin/rm -f "$SOCK"
  '';

  wpWaitSockBin = pkgs.writeShellScript "kikko-waypipe-wait" ''
    set -euo pipefail
    trap 'exit 143' TERM
    trap 'exit 130' INT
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
      [ -z "$WL_SOCK" ] && WL_DISP=""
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
    [ -n "$WL_DISP" ] && export WAYLAND_DISPLAY="$WL_DISP"
  '';

  mkWaylandSupervisor = name: vm:
    let
      isExplicit = vm.clipboardMode == "explicit";
      iso        = cfg.isolateWaypipeUid;
    in
    pkgs.writeShellScript "kikko-vm-wayland-${name}" ''
      set -euo pipefail
      ${detectWaylandEnv}
      if [ -z "$WL_SOCK" ] || [ ! -S "$WL_SOCK" ]; then
        echo "kikko-vm-wayland-${name}: no Wayland socket under $XDG_DIR" >&2
        exit 1
      fi

      PIDS=()
      CLEANUP=()
      STOPPING=0
      on_stop() {
        STOPPING=1
        ${lib.optionalString iso ''
          ${privBin} ${pkgs.systemd}/bin/systemctl stop kikko-waypipe-${name}.service >/dev/null 2>&1 || true
        ''}
        local p
        for p in "''${PIDS[@]}"; do
          kill "$p" 2>/dev/null || true
        done
      }
      cleanup() {
        local p s
        set +e
        ${lib.optionalString iso ''
          ${privBin} ${pkgs.systemd}/bin/systemctl stop kikko-waypipe-${name}.service >/dev/null 2>&1 || true
        ''}
        for p in "''${PIDS[@]}"; do
          kill "$p" 2>/dev/null || true
        done
        for p in "''${PIDS[@]}"; do
          wait "$p" 2>/dev/null || true
        done
        for s in "''${CLEANUP[@]}"; do
          ${pkgs.coreutils}/bin/rm -f "$s" 2>/dev/null || true
        done
      }
      trap on_stop INT TERM
      trap cleanup EXIT

      RELAY_ARGS=(
        --allowlist
        --no-gpu
        --no-fullscreen
        --secctx ${lib.escapeShellArg "kikko:kikko.${name}:${name}"}
        --title-prefix ${lib.escapeShellArg vm.titlePrefix}
        --app-id-prefix ${lib.escapeShellArg "kikko-vm.${name}."}
      )
      ${if iso then ''
        RELAY_SOCK="/run/kikko-wp-${name}/relay.sock"
        RELAY_ARGS+=(--mode 0660 --peer-uid ${toString vm.waypipeUid})
      '' else ''
        RELAY_NAME=".kikko-relay-${name}.sock"
        RELAY_SOCK="$XDG_DIR/$RELAY_NAME"
        RELAY_ARGS+=(--mode 0600)
      ''}
      ${lib.optionalString isExplicit ''RELAY_ARGS+=(--no-clipboard)''}

      ${pkgs.coreutils}/bin/rm -f "$RELAY_SOCK"
      CLEANUP+=("$RELAY_SOCK")
      ${relayBin} "''${RELAY_ARGS[@]}" "$RELAY_SOCK" "$WL_SOCK" &
      RELAY_PID="$!"
      PIDS+=("$RELAY_PID")
      for ((i = 0; i < 60; i++)); do
        [ -S "$RELAY_SOCK" ] && break
        [ "$STOPPING" -eq 1 ] && exit 0
        kill -0 "$RELAY_PID" 2>/dev/null || break
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      if [ ! -S "$RELAY_SOCK" ]; then
        echo "kikko-vm-wayland-${name}: relay failed to bind $RELAY_SOCK" >&2
        exit 1
      fi

      ${if iso then ''
        WP_SOCK="/run/kikko-wp-${name}/waypipe.sock"
        GATE_UP_ARGS=(--upstream-uid ${toString vm.waypipeUid})
        # Always restart the isolated kikko-waypipe-* system unit once relay.sock is bound
        # so both initial startup and systemd auto-restart reliably bring waypipe.sock online.
        if ! ${privBin} ${pkgs.systemd}/bin/systemctl restart kikko-waypipe-${name}.service >/dev/null 2>&1; then
          echo "kikko-vm-wayland-${name}: failed to start kikko-waypipe-${name}.service" >&2
          exit 1
        fi
      '' else ''
        WP_SOCK="$XDG_DIR/.kikko-waypipe-${name}.sock"
        GATE_UP_ARGS=()
        ${pkgs.coreutils}/bin/rm -f "$WP_SOCK"
        CLEANUP+=("$WP_SOCK")
        WAYLAND_DISPLAY="$RELAY_NAME" ${pkgs.waypipe}/bin/waypipe --no-gpu --threads 4 -s "$WP_SOCK" client &
        WP_PID="$!"
        PIDS+=("$WP_PID")
        for ((i = 0; i < 100; i++)); do
          [ -S "$WP_SOCK" ] && break
          [ "$STOPPING" -eq 1 ] && exit 0
          kill -0 "$WP_PID" 2>/dev/null || break
          ${pkgs.coreutils}/bin/sleep 0.05
        done
        if [ ! -S "$WP_SOCK" ]; then
          echo "kikko-vm-wayland-${name}: waypipe failed to bind $WP_SOCK" >&2
          exit 1
        fi
      ''}

      ${lib.escapeShellArgs (mkGateListenArgs vm vm.waylandPort 8 0)} "''${GATE_UP_ARGS[@]}" --unix "$WP_SOCK" &
      PIDS+=("$!")
      DEAD_PID=""
      rc=0
      wait -n -p DEAD_PID "''${PIDS[@]}" || rc=$?
      if [ "$STOPPING" -eq 1 ]; then
        exit 0
      fi
      echo "kikko-vm-wayland-${name}: child ''${DEAD_PID:-unknown} exited ($rc)" >&2
      exit 1
    '';

  fido2ExecBin = pkgs.writeShellScript "kikko-vm-fido2-exec" ''
    set -euo pipefail
    ${detectWaylandEnv}
    exec ${fido2Bin} "$@"
  '';

  fido2PromptBin = pkgs.writeShellScript "kikko-vm-fido2-prompt" ''
    set -euo pipefail
    ${detectWaylandEnv}
    if [ -z "$WL_SOCK" ] || [ ! -S "$WL_SOCK" ]; then
      echo "kikko-vm-fido2-prompt: no Wayland socket under $XDG_DIR" >&2
      exit 1
    fi
    exec ${fido2Bin} --prompt-server ${lib.escapeShellArg fido2PromptSock} --peer-uid ${toString cfg.fido2Uid}
  '';

  mkUrlHandler = name: vm:
    pkgs.writeShellScript "kikko-vm-url-handler-${name}" ''
      set -euo pipefail
      LC_ALL=C
      ${detectWaylandEnv}
      deny() {
        printf 'DENIED\n'
        exit 0
      }

      RAW=""
      IFS= read -r -t 5 -n 2560 RAW || true
      # Reject mid-URL truncation (2560-byte cap hit)
      [ "''${#RAW}" -lt 2560 ] || deny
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
        *) deny ;;
      esac

      # Delegate strict RFC 3986 + SSRF validation & full host+path/query preview to static Rust.
      VAL_OUT="$(printf '%s\n' "$URL" | ${gateBin} --validate-url 2>/dev/null)" || deny
      URL=""
      PREVIEW=""
      {
        IFS= read -r URL || deny
        IFS= read -r PREVIEW || deny
      } <<< "$VAL_OUT"
      [ -n "$URL" ] && [ -n "$PREVIEW" ] || deny

      # Serialize BOTH cooldown check/write and fuzzel prompt under the same non-blocking lock.
      COOLDOWN_FILE="$XDG_DIR/.kikko-url-gate-${name}.deny"
      exec 9>"$XDG_DIR/.kikko-url-gate-${name}.lock"
      if ! ${pkgs.util-linux}/bin/flock -n 9; then
        exec 9>&-
        deny
      fi
      NOW_SEC="''${EPOCHSECONDS:-0}"
      if [ -r "$COOLDOWN_FILE" ]; then
        LAST_DENY=""
        IFS= read -r LAST_DENY < "$COOLDOWN_FILE" || true
        if [[ "$LAST_DENY" =~ ^[0-9]+$ ]]; then
          DELTA=$((10#$NOW_SEC - 10#$LAST_DENY))
          if [ "$DELTA" -ge 0 ] && [ "$DELTA" -lt 2 ]; then
            exec 9>&-
            deny
          fi
        fi
      fi

      ${if vm.urlBroker.openCommand != "" then ''
        CHOICE="$(printf 'Deny\nCopy URL\nOpen URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 96 --lines 3 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      '' else ''
        CHOICE="$(printf 'Deny\nCopy URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 96 --lines 2 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      ''}
      case "$CHOICE" in
        "Copy URL"|"Open URL")
          exec 9>&-
          ;;
        *)
          printf '%s\n' "''${EPOCHSECONDS:-0}" > "$COOLDOWN_FILE" 2>/dev/null || true
          exec 9>&-
          deny
          ;;
      esac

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
              deny
            fi
            # Launch in a transient user unit so restarting kikko-vm-url-gate-* never kills the browser.
            if ! ${pkgs.systemd}/bin/systemd-run --user --quiet --collect -- "''${OPEN_CMD[@]}" "$URL" </dev/null >/dev/null 2>&1; then
              "''${OPEN_CMD[@]}" "$URL" </dev/null >/dev/null 2>&1 &
            fi
            ${pkgs.libnotify}/bin/notify-send "Kikko URL Gate [${name}]" "Opened: ''${PREVIEW}" >/dev/null 2>&1 || true
            printf 'OK\n'
          '' else ''
            deny
          ''}
          ;;
      esac
    '';

  guiBridgesTsv = lib.concatStringsSep "\n" (map (v:
    "${v.name}\t${toString v.cid}\t${toString v.clipPort}\t${if v.vsockUds != null then v.vsockUds else "-"}\t${if v.peerUid != null then toString v.peerUid else "-"}"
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
      ""|*[!A-Za-z0-9._-]*) echo "kikko-gui-clip: invalid VM name '$NAME'" >&2; exit 1 ;;
    esac

    TSV="/etc/kikko/gui-bridges.tsv"
    [ -r "$TSV" ] || { echo "kikko-gui-clip: cannot read $TSV" >&2; exit 1; }
    CID=""; PORT=""; UDS="-"; PEER_UID="-"
    while IFS=$'\t' read -r col_name col_cid col_port col_uds col_uid _; do
      if [ "$col_name" = "$NAME" ]; then
        CID="$col_cid"; PORT="$col_port"; UDS="''${col_uds:--}"; PEER_UID="''${col_uid:--}"
        break
      fi
    done < "$TSV"
    [ -n "$CID" ] && [ -n "$PORT" ] || { echo "kikko-gui-clip: unknown VM '$NAME'" >&2; exit 1; }

    XDG_DIR="''${XDG_RUNTIME_DIR:-/run/user/$UID}"
    TMP_DATA="$(${pkgs.coreutils}/bin/mktemp "$XDG_DIR/.kikko-clip.XXXXXX")"
    trap '${pkgs.coreutils}/bin/rm -f "$TMP_DATA"' EXIT

    gate_connect() {
      local max_b="$1"
      if [ "$UDS" != "-" ] && [ -n "$UDS" ]; then
        local uid_args=()
        [ "$PEER_UID" != "-" ] && [ -n "$PEER_UID" ] && uid_args=(--upstream-uid "$PEER_UID")
        ${gateBin} --ch-connect "$UDS" "$PORT" "''${uid_args[@]}" --timeout-ms 10000 --max-bytes "$max_b"
      else
        ${gateBin} --connect "$CID" "$PORT" --timeout-ms 10000 --max-bytes "$max_b"
      fi
    }

    case "$MODE" in
      push)
        # Inspect PIPESTATUS so SIGPIPE (141) on >4 MiB clipboards reports size limit instead of empty.
        set +e
        ${pkgs.wl-clipboard}/bin/wl-paste --no-newline 2>/dev/null | ${pkgs.coreutils}/bin/head -c 4194305 > "$TMP_DATA"
        ps=("''${PIPESTATUS[@]}")
        set -e
        wl_rc="''${ps[0]:-1}"
        head_rc="''${ps[1]:-1}"
        SZ="$(${pkgs.coreutils}/bin/wc -c < "$TMP_DATA")"
        if [ "$head_rc" -ne 0 ]; then
          echo "kikko-gui-clip: failed reading Host clipboard" >&2
          exit 1
        fi
        if [ "$SZ" -gt 4194304 ]; then
          echo "kikko-gui-clip: Host clipboard exceeds 4 MiB safety limit" >&2
          exit 1
        fi
        if { [ "$wl_rc" -ne 0 ] && [ "$wl_rc" -ne 141 ]; } || [ "$SZ" -eq 0 ]; then
          echo "kikko-gui-clip: Host clipboard is empty or unavailable (refusing to wipe [$NAME])" >&2
          exit 1
        fi
        # Length-prefixed PUSH_LEN avoids SHUT_WR half-close dependence on vhost-device-vsock v0.3.0.
        RESP=""; gate_rc=0
        RESP="$({ printf 'PUSH_LEN %s text/plain;charset=utf-8\n' "$SZ"; ${pkgs.coreutils}/bin/cat "$TMP_DATA"; } | gate_connect 64 | LC_ALL=C ${pkgs.coreutils}/bin/tr -cd ' -~')" || gate_rc=$?
        if [ "$gate_rc" -ne 0 ] || [ "$RESP" != "OK" ]; then
          echo "kikko-gui-clip: push to $NAME failed (exit=$gate_rc resp='$RESP')" >&2
          exit 1
        fi
        ${pkgs.libnotify}/bin/notify-send "Kikko Clipboard" "Pushed Host clipboard -> [$NAME]" >/dev/null 2>&1 || true
        ;;
      pull)
        # Fail closed on non-zero gate exit (incl. exit 3 >4 MiB truncation) and scrub in linear O(N) Rust.
        set +e
        printf 'PULL\n' | gate_connect 4194304 | ${gateBin} --scrub-clip > "$TMP_DATA"
        ps=("''${PIPESTATUS[@]}")
        set -e
        gate_rc="''${ps[1]:-1}"
        scrub_rc="''${ps[2]:-1}"
        if [ "$gate_rc" -ne 0 ] || [ "$scrub_rc" -ne 0 ]; then
          echo "kikko-gui-clip: pull from $NAME failed, truncated, or timed out (gate=$gate_rc scrub=$scrub_rc)" >&2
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
    case "$ACTION" in start|stop|restart|status) ;; *) echo "kikko-gui-bridge: invalid action '$ACTION'" >&2; exit 1 ;; esac
    case "$NAME" in ""|*[!A-Za-z0-9._-]*) echo "kikko-gui-bridge: invalid VM name '$NAME'" >&2; exit 1 ;; esac

    SC="${pkgs.systemd}/bin/systemctl"
    [ -n "''${WAYLAND_DISPLAY:-}" ] && "$SC" --user import-environment WAYLAND_DISPLAY XDG_RUNTIME_DIR 2>/dev/null || true
    WL_UNIT="kikko-vm-wayland-''${NAME}.service"
    UNITS=("$WL_UNIT")
    for opt in audio fido2 url-gate; do
      u="kikko-vm-''${opt}-''${NAME}.service"
      "$SC" --user cat "$u" >/dev/null 2>&1 && UNITS+=("$u")
    done
    ISO_WP="${if cfg.isolateWaypipeUid then "1" else "0"}"
    ISO_FIDO2="${if isoFido2 then "1" else "0"}"
    WP_UNIT=""
    [ "$ISO_WP" = "1" ] && WP_UNIT="kikko-waypipe-''${NAME}.service"
    RELAY_SOCK="/run/kikko-wp-''${NAME}/relay.sock"
    SYS_FIDO2=""
    PROMPT_UNIT=""
    if [ "$ISO_FIDO2" = "1" ] && "$SC" cat "kikko-fido2-''${NAME}.service" >/dev/null 2>&1; then
      SYS_FIDO2="kikko-fido2-''${NAME}.service"
      PROMPT_UNIT="kikko-fido2-prompt.service"
    fi

    wait_relay() {
      [ -n "$WP_UNIT" ] || return 0
      local i
      for ((i = 0; i < 60; i++)); do
        [ -S "$RELAY_SOCK" ] && return 0
        if ! "$SC" --user is-active --quiet "$WL_UNIT"; then
          echo "kikko-gui-bridge: $WL_UNIT exited before binding $RELAY_SOCK" >&2
          return 1
        fi
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      echo "kikko-gui-bridge: timed out waiting for $RELAY_SOCK" >&2
      return 1
    }

    case "$ACTION" in
      start)
        [ -n "$PROMPT_UNIT" ] && "$SC" --user start "$PROMPT_UNIT"
        "$SC" --user start "''${UNITS[@]}"
        wait_relay
        [ -n "$WP_UNIT" ] && ${privBin} "$SC" start "$WP_UNIT"
        [ -n "$SYS_FIDO2" ] && ${privBin} "$SC" start "$SYS_FIDO2"
        exit 0
        ;;
      stop)
        wp_rc=0; f_rc=0; u_rc=0
        # Keep shared singleton kikko-fido2-prompt.service running for other active FIDO2 VMs.
        [ -n "$SYS_FIDO2" ] && { ${privBin} "$SC" stop "$SYS_FIDO2" || f_rc=$?; }
        [ -n "$WP_UNIT" ] && { ${privBin} "$SC" stop "$WP_UNIT" || wp_rc=$?; }
        "$SC" --user stop "''${UNITS[@]}" || u_rc=$?
        [ "$f_rc" -ne 0 ] && exit "$f_rc"
        [ "$wp_rc" -ne 0 ] && exit "$wp_rc"
        exit "$u_rc"
        ;;
      restart)
        [ -n "$SYS_FIDO2" ] && { ${privBin} "$SC" stop "$SYS_FIDO2" 2>/dev/null || true; }
        [ -n "$WP_UNIT" ] && { ${privBin} "$SC" stop "$WP_UNIT" 2>/dev/null || true; }
        [ -n "$PROMPT_UNIT" ] && "$SC" --user start "$PROMPT_UNIT"
        "$SC" --user restart "''${UNITS[@]}"
        wait_relay
        [ -n "$WP_UNIT" ] && ${privBin} "$SC" start "$WP_UNIT"
        [ -n "$SYS_FIDO2" ] && ${privBin} "$SC" start "$SYS_FIDO2"
        exit 0
        ;;
      status)
        u_rc=0; wp_rc=0; f_rc=0; p_rc=0
        "$SC" --no-pager --user status "''${UNITS[@]}" || u_rc=$?
        [ -n "$PROMPT_UNIT" ] && { "$SC" --no-pager --user status "$PROMPT_UNIT" || p_rc=$?; }
        [ -n "$WP_UNIT" ] && { "$SC" --no-pager status "$WP_UNIT" || wp_rc=$?; }
        [ -n "$SYS_FIDO2" ] && { "$SC" --no-pager status "$SYS_FIDO2" || f_rc=$?; }
        [ "$f_rc" -ne 0 ] && exit "$f_rc"
        [ "$p_rc" -ne 0 ] && exit "$p_rc"
        [ "$wp_rc" -ne 0 ] && exit "$wp_rc"
        exit "$u_rc"
        ;;
    esac
  '';

  privSysUnits =
    lib.optionals cfg.isolateWaypipeUid (map (n: "kikko-waypipe-${n}.service") (builtins.attrNames cfg.vms))
    ++ lib.optionals isoFido2 (map (n: "kikko-fido2-${n}.service") (builtins.attrNames fido2Vms));

  sudoWaypipeRules = lib.mkAfter [
    {
      users    = uniqUsers;
      runAs    = "root";
      commands = lib.concatMap (unit:
        map (act: {
          command = "${pkgs.systemd}/bin/systemctl ${act} ${unit}";
          options = [ "NOPASSWD" ];
        }) [ "start" "stop" "restart" ]
      ) privSysUnits;
    }
  ];

  sysSandbox = {
    Type                    = "simple";
    UMask                   = "0007";
    CapabilityBoundingSet   = "";
    NoNewPrivileges         = true;
    LimitCORE               = 0;
    PrivateTmp              = true;
    PrivateNetwork          = true;
    DevicePolicy            = "closed";
    ProtectSystem           = "strict";
    ProtectHome             = "tmpfs";
    ProtectHostname         = true;
    ProtectClock            = true;
    ProtectKernelTunables   = true;
    ProtectKernelModules    = true;
    ProtectKernelLogs       = true;
    ProtectControlGroups    = true;
    ProtectProc             = "invisible";
    InaccessiblePaths       = [ "-/run/dbus" "-/run/systemd" ];
    LockPersonality         = true;
    RestrictNamespaces      = true;
    RestrictRealtime        = true;
    RestrictSUIDSGID        = true;
    SystemCallArchitectures = "native";
    SystemCallFilter        = [ "~io_uring_setup" "~io_uring_enter" "~io_uring_register" "~@mount" "~@clock" "~@cpu-emulation" "~@debug" "~@module" "~@obsolete" "~@raw-io" "~@reboot" "~@swap" ];
  };

  bordersConfText =
    "# Kikko VM window trust chrome (Hyprland 0.53+/0.55+ syntax; cannot be spoofed by Guests)\n"
    + "windowrule = border_color rgba(d79921ee) rgba(7c5c19aa), match:class ^(kikko-vm\\..*)$\n"
    + lib.concatStrings (map (v:
      lib.optionalString (v.borderColor != null)
        "windowrule = border_color ${v.borderColor}, match:class ^(kikko-vm\\.${lib.escape [ "." "+" "*" "?" "^" "$" "(" ")" "[" "]" "{" "}" "|" "\\" ] v.name}\\..*)$\n"
    ) vmList);
in
{
  options.kikko.bricks.vmGuiWayland = {
    enable            = mkOpt lib.types.bool                   "enable"            "Enable Host-side authenticated Wayland/audio/FIDO2/URL bridges.";
    users             = mkOpt (lib.types.listOf lib.types.str) "users"             "Desktop users granted per-VM `waypipe`/`fido2-prompt` bridge groups (never `fido` when `isolateFido2Uid = true`).";
    isolateWaypipeUid = mkOpt lib.types.bool                   "isolateWaypipeUid" "Run each VM's Host `waypipe client` under its own locked system UID (zero `$HOME`/`fido`/`sudo`).";
    waypipeUserPrefix = mkOpt lib.types.str                    "waypipeUserPrefix" "POSIX account prefix for isolated per-VM `waypipe` system accounts.";
    isolateFido2Uid   = mkOpt lib.types.bool                   "isolateFido2Uid"   "Privilege-separate `kikko-fido2-broker` into locked `kikko-fido2` system UID (removes `fido` from desktop users).";
    fido2Uid          = mkOpt lib.types.int                    "fido2Uid"          "Static UID/GID (`20000..59999`, outside `30000..31000` nixbld) for `kikko-fido2`.";
    packages = {
      waylandRelay = mkSub lib.types.package (pkgs.kikko-wayland-relay or localIpc.kikko-wayland-relay) "Static-PIE `kikko-wayland-relay` binary package.";
      vsockGate    = mkSub lib.types.package (pkgs.kikko-vsock-gate    or localIpc.kikko-vsock-gate)    "Static-PIE `kikko-vsock-gate` binary package.";
      fido2Broker  = mkSub lib.types.package (pkgs.kikko-fido2-broker  or localIpc.kikko-fido2-broker)  "Static-PIE `kikko-fido2-broker` binary package.";
    };
    vms = mkSub (lib.types.attrsOf vmSubmodule) {} "Per-VM Host Wayland/audio/FIDO2/URL bridge configurations.";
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
          builtins.all (u: u >= 20000 && (u < 30000 || u > 31000) && u < 60000) wpUids
          && builtins.length (lib.unique wpUids) == builtins.length wpUids
          && builtins.all (u: !(builtins.elem u peerUids)) wpUids
        );
        message   = "kikko.bricks.vmGuiWayland.vms: waypipeUid must be in 20000..59999 (excluding 30000..31000 nixbld), unique, and disjoint from peerUid.";
      }
      {
        assertion = !(privSysUnits != [] && uniqUsers != []) || (useDoas || useSudo || useSudoRs);
        message   = "kikko.bricks.vmGuiWayland: isolateWaypipeUid/isolateFido2Uid with users requires security.doas, security.sudo, or security.sudo-rs.";
      }
      {
        assertion = !isoFido2 || (
          cfg.fido2Uid >= 20000 && (cfg.fido2Uid < 30000 || cfg.fido2Uid > 31000) && cfg.fido2Uid < 60000
          && !(builtins.elem cfg.fido2Uid wpUids)
          && !(builtins.elem cfg.fido2Uid peerUids)
        );
        message   = "kikko.bricks.vmGuiWayland: fido2Uid must be in 20000..59999 (excluding 30000..31000 nixbld) and disjoint from waypipeUid/peerUid.";
      }
      {
        assertion = !isoFido2 || builtins.all (v: !v.fido2.enable || v.vsockUds == null || v.peerGroup != null) vmList;
        message   = "kikko.bricks.vmGuiWayland.vms: isolateFido2Uid + vsockUds + fido2.enable requires peerGroup (e.g. kikko-vm-<peerUid>).";
      }
      {
        assertion = builtins.all (v:
          v.borderColor == null
          || builtins.match "(rgba\\([0-9a-fA-F]{8}\\)|rgb\\([0-9a-fA-F]{6}\\))( (rgba\\([0-9a-fA-F]{8}\\)|rgb\\([0-9a-fA-F]{6}\\)))?" v.borderColor != null
        ) vmList;
        message   = "kikko.bricks.vmGuiWayland.vms: borderColor must be null or 1-2 Hyprland rgb(RRGGBB)/rgba(RRGGBBAA) tokens.";
      }
    ];

    users.groups = lib.mkMerge [
      (lib.mkIf anyFido2 { fido = {}; })
      (lib.mkIf isoFido2 { ${fido2User}.gid = cfg.fido2Uid; })
      (lib.mkIf cfg.isolateWaypipeUid (
        lib.mapAttrs' (_: vm: lib.nameValuePair (wpUserOf vm) { gid = vm.waypipeUid; }) cfg.vms
      ))
    ];

    users.users = lib.mkMerge [
      (lib.mkIf isoFido2 {
        ${fido2User} = {
          isSystemUser = true;
          uid          = cfg.fido2Uid;
          group        = fido2User;
          extraGroups  = [ "fido" ];
          description  = "Privilege-separated CTAPHID/FIDO2 security-key broker";
        };
      })
      (lib.mkIf cfg.isolateWaypipeUid (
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
      (lib.mkIf ((anyFido2 || (cfg.isolateWaypipeUid && wpGroups != [])) && uniqUsers != []) (
        lib.genAttrs uniqUsers (_: {
          extraGroups =
            lib.optional (anyFido2 && !cfg.isolateFido2Uid) "fido"
            ++ lib.optional isoFido2 fido2User
            ++ lib.optionals cfg.isolateWaypipeUid wpGroups;
        })
      ))
    ];

    systemd.tmpfiles.rules =
      lib.optionals cfg.isolateWaypipeUid (
        lib.mapAttrsToList (name: vm:
          let u = wpUserOf vm; in
          # Root-owned sticky+setgid 3770: neither kikko-wp-* nor desktop user can unlink/squat the other's socket.
          "d /run/kikko-wp-${name} 3770 root ${u} -"
        ) cfg.vms
      )
      ++ lib.optionals isoFido2 [
        "d ${fido2LockDir} 0700 ${fido2User} ${fido2User} -"
        # Root-owned sticky+setgid 3770: desktop user binds prompt.sock; kikko-fido2 connects with SO_PEERCRED verification.
        "d ${fido2PromptDir} 3770 root ${fido2User} -"
      ];

    systemd.services = lib.mkMerge [
      (lib.optionalAttrs cfg.isolateWaypipeUid (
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
              AssertPathExists      = relaySock;
              StartLimitIntervalSec = 10;
              StartLimitBurst       = 5;
            };
            serviceConfig = sysSandbox // {
              User                    = u;
              Group                   = u;
              RuntimeDirectory        = "kikko-wp-run-${name}";
              RuntimeDirectoryMode    = "0700";
              Environment             = [ "XDG_RUNTIME_DIR=/run/kikko-wp-run-${name}" "WAYLAND_DISPLAY=${relaySock}" ];
              ExecStartPre            = lib.escapeShellArgs [ "${wpPreflightBin}" relaySock wpSock ];
              # Title prefix is enforced at the trusted Host boundary by kikko-wayland-relay (avoid double prefix).
              ExecStart               = lib.escapeShellArgs [ "${pkgs.waypipe}/bin/waypipe" "--no-gpu" "--threads" "4" "-s" wpSock "client" ];
              ExecStartPost           = lib.escapeShellArgs [ "${wpWaitSockBin}" wpSock ];
              ExecStopPost            = "-${pkgs.coreutils}/bin/rm -f ${wpSock}";
              Restart                 = "always";
              RestartSec              = 2;
              RestrictAddressFamilies = [ "AF_UNIX" ];
              ReadWritePaths          = [ wpDir ];
              MemoryMax               = "1G";
              TasksMax                = 128;
              OOMScoreAdjust          = 500;
            };
          }
        ) cfg.vms
      ))
      (lib.optionalAttrs isoFido2 (
        lib.mapAttrs' (name: vm:
          lib.nameValuePair "kikko-fido2-${name}" {
            description = "Privilege-separated CTAPHID/FIDO2 Broker (${name}, UID ${toString cfg.fido2Uid})";
            environment = {
              KIKKO_VM_LABEL = name;
              KIKKO_EXPECTED_CID = toString vm.cid;
              KIKKO_FIDO2_CONFIRM = if vm.fido2.confirmTouch then "1" else "0";
              KIKKO_FIDO2_LOCK_PATH = "${fido2LockDir}/hid.lock";
              KIKKO_FIDO2_COOLDOWN_DIR = fido2LockDir;
              KIKKO_FIDO2_PROMPT_SOCK = fido2PromptSock;
              KIKKO_FIDO2_PROMPT_USERS = lib.concatStringsSep "," uniqUsers;
            } // fido2PolicyEnv vm;
            serviceConfig = sysSandbox // {
              User = fido2User;
              Group = fido2User;
              SupplementaryGroups = [ "fido" ] ++ lib.optional (vm.peerGroup != null) vm.peerGroup;
              ExecStart = "${lib.escapeShellArgs (mkGateListenArgs vm vm.fido2.port 2 500)} --exec ${fido2Bin}";
              Restart = "on-failure";
              RestartSec = 2;
              DeviceAllow = [ "char-hidraw rw" ];
              RestrictAddressFamilies = if vm.vsockUds != null then [ "AF_UNIX" ] else [ "AF_UNIX" "AF_VSOCK" ];
              ReadWritePaths = [ fido2LockDir ] ++ lib.optional (vm.vsockUds != null) (builtins.dirOf vm.vsockUds);
              MemoryMax = "64M";
              TasksMax = 32;
            };
          }
        ) fido2Vms
      ))
    ];

    security.sudo.extraRules    = lib.mkIf (privSysUnits != [] && useSudo   && uniqUsers != []) sudoWaypipeRules;
    security.sudo-rs.extraRules = lib.mkIf (privSysUnits != [] && useSudoRs && uniqUsers != []) sudoWaypipeRules;
    security.doas.extraRules    = lib.mkIf (privSysUnits != [] && useDoas   && uniqUsers != []) (
      lib.mkAfter (lib.concatMap (u:
        lib.concatMap (unit:
          map (act: {
            users  = [ u ];
            runAs  = "root";
            noPass = true;
            cmd    = "${pkgs.systemd}/bin/systemctl";
            args   = [ act unit ];
          }) [ "start" "stop" "restart" ]
        ) privSysUnits
      ) uniqUsers)
    );

    services.udev.extraRules = lib.mkIf anyFido2 ''
      ACTION=="add|change", SUBSYSTEM=="hidraw", KERNEL=="hidraw*", PROGRAM="${fido2Bin} --match-hidraw-rd /sys%p/device/report_descriptor", GROUP="fido", MODE="0660"
    '';

    systemd.user.services = lib.mkMerge [
      (lib.optionalAttrs isoFido2 {
        "kikko-fido2-prompt" = {
          description = "Kikko User-Session FIDO2 Confirmation Prompt Server (zero fido group)";
          partOf      = [ "graphical-session.target" ];
          environment = {
            KIKKO_FUZZEL_BIN = "${pkgs.fuzzel}/bin/fuzzel";
            KIKKO_NOTIFY_BIN = "${pkgs.libnotify}/bin/notify-send";
          };
          serviceConfig = userHardening // {
            Type         = "simple";
            UMask        = "0007";
            LimitCORE    = 0;
            ExecStartPre = "-${pkgs.coreutils}/bin/rm -f ${fido2PromptSock}";
            ExecStart    = "${fido2PromptBin}";
            ExecStopPost = "-${pkgs.coreutils}/bin/rm -f ${fido2PromptSock}";
            Restart      = "on-failure";
            RestartSec   = 2;
          };
        };
      })
      (lib.concatMapAttrs (name: vm:
      {
        "kikko-vm-wayland-${name}" = {
          description = "Kikko Wayland/Waypipe Bridge (${name}, CID ${toString vm.cid})";
          partOf      = [ "graphical-session.target" ];
          unitConfig  = {
            StartLimitIntervalSec = 30;
            StartLimitBurst       = 5;
          };
          # When `isolateWaypipeUid = true`, the supervisor invokes narrow NOPASSWD `sudo`/`doas`
          # to start/stop `kikko-waypipe-${name}.service`; both Rust boundary daemons
          # (`kikko-wayland-relay` & `kikko-vsock-gate`) enforce kernel `PR_SET_NO_NEW_PRIVS = 1`
          # + `PR_SET_DUMPABLE = 0` + `RLIMIT_CORE = 0` in-process via `sys::harden_process()`.
          serviceConfig = (if cfg.isolateWaypipeUid then builtins.removeAttrs userHardening [ "NoNewPrivileges" ] else userHardening) // {
            Type         = "simple";
            ExecStartPre = lib.optionalString cfg.isolateWaypipeUid "-${pkgs.coreutils}/bin/rm -f /run/kikko-wp-${name}/relay.sock";
            ExecStart    = "${mkWaylandSupervisor name vm}";
            KillMode     = "control-group";
            Restart      = "on-failure";
            RestartSec   = 2;
          };
        };
      }
      // lib.optionalAttrs vm.audio.enable {
        "kikko-vm-audio-${name}" = {
          description = "Kikko User-Session PipeWire-Pulse Bridge (${name})";
          partOf      = [ "graphical-session.target" ];
          serviceConfig = userHardening // {
            Type       = "simple";
            ExecStart  = "${lib.escapeShellArgs (mkGateListenArgs vm vm.audio.port 16 50)} --unix %t/pulse/native";
            Restart    = "on-failure";
            RestartSec = 2;
          };
        };
      }
      // lib.optionalAttrs (vm.fido2.enable && !cfg.isolateFido2Uid) {
        "kikko-vm-fido2-${name}" = {
          description = "Kikko Mediated CTAPHID/FIDO2 Broker (${name})";
          partOf      = [ "graphical-session.target" ];
          environment = {
            KIKKO_VM_LABEL      = name;
            KIKKO_EXPECTED_CID = toString vm.cid;
            KIKKO_FIDO2_CONFIRM = if vm.fido2.confirmTouch then "1" else "0";
            KIKKO_FUZZEL_BIN = "${pkgs.fuzzel}/bin/fuzzel";
            KIKKO_NOTIFY_BIN = "${pkgs.libnotify}/bin/notify-send";
          } // fido2PolicyEnv vm;
          serviceConfig = userHardening // {
            Type       = "simple";
            LimitCORE  = 0;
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
      ) cfg.vms)
    ];

    environment.etc = lib.mkMerge [
      (lib.mkIf (vmList != []) {
        "kikko/gui-bridges.tsv" = {
          mode = "0644";
          text = guiBridgesTsv;
        };
        "kikko/hypr-vm-borders.conf".text = bordersConfText;
      })
    ];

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
