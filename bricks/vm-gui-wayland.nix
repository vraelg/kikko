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
    XDG_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    export XDG_RUNTIME_DIR="$XDG_DIR"
    WL_DISP="''${WAYLAND_DISPLAY:-}"
    if [ -z "$WL_DISP" ]; then
      for cand in "$XDG_DIR"/wayland-[0-9]*; do
        if [ -S "$cand" ]; then
          WL_DISP="$(${pkgs.coreutils}/bin/basename "$cand")"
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
      relayClipFlag = lib.optionalString (vm.clipboardMode == "explicit") "--no-clipboard ";
    in
    pkgs.writeShellScript "kikko-vm-wayland-${name}" ''
      set -euo pipefail
      ${detectWaylandEnv}
      UPSTREAM="$XDG_DIR/$WL_DISP"
      if [ -z "$WL_DISP" ] || [ ! -S "$UPSTREAM" ]; then
        echo "kikko-vm-wayland-${name}: no Wayland compositor socket under $XDG_DIR" >&2
        exit 1
      fi

      PIDS=()
      CLEANUP=()
      cleanup() {
        local p s
        for p in "''${PIDS[@]}"; do
          kill "$p" 2>/dev/null || true
        done
        for s in "''${CLEANUP[@]}"; do
          rm -f "$s"
        done
      }
      trap cleanup EXIT INT TERM

      # Always route through kikko-wayland-relay --secctx (fail-closed); only clipboard
      # stripping toggles between explicit (--no-clipboard) and shared modes.
      RELAY_NAME=".kikko-relay-${name}.sock"
      RELAY_SOCK="$XDG_DIR/$RELAY_NAME"
      rm -f "$RELAY_SOCK"
      CLEANUP+=("$RELAY_SOCK")
      ${relayBin} --mode 0600 --secctx ${lib.escapeShellArg "kikko:kikko.${name}:${name}"} ${relayClipFlag}"$RELAY_SOCK" "$UPSTREAM" &
      PIDS+=("$!")
      for _ in $(${pkgs.coreutils}/bin/seq 1 60); do
        [ -S "$RELAY_SOCK" ] && break
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      if [ ! -S "$RELAY_SOCK" ]; then
        echo "kikko-vm-wayland-${name}: kikko-wayland-relay failed to bind $RELAY_SOCK (refusing fail-open)" >&2
        exit 1
      fi

      WP_SOCK="$XDG_DIR/.kikko-waypipe-${name}.sock"
      rm -f "$WP_SOCK"
      CLEANUP+=("$WP_SOCK")
      WAYLAND_DISPLAY="$RELAY_NAME" ${pkgs.waypipe}/bin/waypipe -s "$WP_SOCK" --title-prefix ${lib.escapeShellArg vm.titlePrefix} client &
      PIDS+=("$!")
      for _ in $(${pkgs.coreutils}/bin/seq 1 100); do
        [ -S "$WP_SOCK" ] && break
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      if [ ! -S "$WP_SOCK" ]; then
        echo "kikko-vm-wayland-${name}: waypipe client failed to bind $WP_SOCK" >&2
        exit 1
      fi

      ${gateBin} --listen ${toString vm.waylandPort} ${toString vm.cid} --unix "$WP_SOCK" &
      PIDS+=("$!")
      wait -n "''${PIDS[@]}" || true
      exit 1
    '';

  # Single shared exec wrapper for all FIDO2 broker units (VM identity flows via env).
  fido2ExecBin = pkgs.writeShellScript "kikko-vm-fido2-exec" ''
    set -euo pipefail
    ${detectWaylandEnv}
    exec ${fido2Bin}
  '';

  mkUrlHandler = name: vm:
    pkgs.writeShellScript "kikko-vm-url-handler-${name}" ''
      set -euo pipefail
      ${detectWaylandEnv}
      LOCK_FILE="$XDG_DIR/.kikko-url-gate-${name}.lock"
      exec 9>"$LOCK_FILE"
      if ! ${pkgs.util-linux}/bin/flock -n 9; then
        printf 'DENIED\n'
        exit 0
      fi
      TAB="$(printf '\t')"
      RAW="$(${pkgs.coreutils}/bin/head -c 2560 | ${pkgs.coreutils}/bin/tr -d '\r' | ${pkgs.coreutils}/bin/head -n 1)"
      case "$RAW" in
        "OPEN_URL''${TAB}"*)
          URL="''${RAW#"OPEN_URL''${TAB}"}"
          URL="''${URL#*"''${TAB}"}"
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
      if [ "''${#URL}" -gt 2048 ] || ! printf '%s' "$URL" | LC_ALL=C ${pkgs.gnugrep}/bin/grep -Eq '^https?://[A-Za-z0-9._~:\[\]-]+([/?#][A-Za-z0-9._~:/?#\[\]@!$&'"'"'()*+,;=%-]*)?$'; then
        printf 'DENIED\n'
        exit 0
      fi
      HOST_PART="$(printf '%s' "$URL" | ${pkgs.gnused}/bin/sed -E 's|^([a-zA-Z]+://[^/?#]+).*|\1|')"
      # Right-align long origins so registrable domain + TLD are never truncated off-screen.
      if [ "''${#HOST_PART}" -gt 72 ]; then
        PREVIEW="...''${HOST_PART: -69}"
      else
        PREVIEW="$HOST_PART"
      fi
      ${if vm.urlBroker.openCommand != "" then ''
        CHOICE="$(printf 'Deny\nCopy URL\nOpen URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 84 --lines 3 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      '' else ''
        CHOICE="$(printf 'Deny\nCopy URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 84 --lines 2 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      ''}
      case "$CHOICE" in
        "Copy URL")
          printf '%s' "$URL" | ${pkgs.wl-clipboard}/bin/wl-copy --type 'text/plain;charset=utf-8' >/dev/null 2>&1
          ${pkgs.libnotify}/bin/notify-send "Kikko URL Gate [${name}]" "Copied: ''${PREVIEW}" >/dev/null 2>&1 || true
          printf 'OK\n'
          ;;
        "Open URL")
          ${if vm.urlBroker.openCommand != "" then ''
            ${vm.urlBroker.openCommand} "$URL" </dev/null >/dev/null 2>&1 &
            ${pkgs.libnotify}/bin/notify-send "Kikko URL Gate [${name}]" "Opened: ''${PREVIEW}" >/dev/null 2>&1 || true
            printf 'OK\n'
          '' else ''
            printf 'DENIED\n'
          ''}
          ;;
        *)
          printf 'DENIED\n'
          ;;
      esac
    '';

  guiBridgesTsv = lib.concatStringsSep "\n" (map (v:
    "${v.name}\t${toString v.cid}\t${toString v.clipPort}"
  ) vmList) + lib.optionalString (vmList != []) "\n";

  guiClipCli = pkgs.writeShellScriptBin "kikko-gui-clip" ''
    set -euo pipefail
    if [ "$#" -lt 2 ]; then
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
    ROW="$(${pkgs.gawk}/bin/awk -F '\t' -v n="$NAME" '$1 == n { print $2 "\t" $3; exit }' /etc/kikko/gui-bridges.tsv 2>/dev/null || true)"
    if [ -z "$ROW" ]; then
      echo "kikko-gui-clip: unknown VM '$NAME' (not in /etc/kikko/gui-bridges.tsv)" >&2
      exit 1
    fi
    CID="$(printf '%s' "$ROW" | ${pkgs.coreutils}/bin/cut -f1)"
    PORT="$(printf '%s' "$ROW" | ${pkgs.coreutils}/bin/cut -f2)"
    case "$MODE" in
      push)
        RESP="$({ printf 'PUSH text/plain;charset=utf-8\n'; ${pkgs.wl-clipboard}/bin/wl-paste --no-newline 2>/dev/null || true; } | ${gateBin} --connect "$CID" "$PORT" | ${pkgs.coreutils}/bin/head -c 64 | ${pkgs.coreutils}/bin/tr -d '\r\n')"
        if [ "$RESP" != "OK" ]; then
          echo "kikko-gui-clip: push to $NAME (CID $CID:$PORT) failed ($RESP)" >&2
          exit 1
        fi
        ${pkgs.libnotify}/bin/notify-send "Kikko Clipboard" "Pushed Host clipboard -> [$NAME]" >/dev/null 2>&1 || true
        ;;
      pull)
        DATA="$(printf 'PULL\n' | ${gateBin} --connect "$CID" "$PORT" | ${pkgs.coreutils}/bin/head -c 4194304)"
        if [ -z "$DATA" ]; then
          echo "kikko-gui-clip: empty Guest clipboard in $NAME" >&2
          exit 1
        fi
        printf '%s' "$DATA" | ${pkgs.wl-clipboard}/bin/wl-copy --type 'text/plain;charset=utf-8'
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
    if [ "$#" -lt 2 ]; then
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
      if ${pkgs.systemd}/bin/systemctl --user list-unit-files "$u" 2>/dev/null | ${pkgs.gnugrep}/bin/grep -Fq "$u"; then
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
