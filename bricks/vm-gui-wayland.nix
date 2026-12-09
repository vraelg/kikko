# bricks/vm-gui-wayland.nix
/**
  Standalone Kikko utility brick: Host-side Wayland-over-`AF_VSOCK` GUI bridge
  and mediated peripheral sidecars for isolated KVM Guest VMs.

  Wires `waypipe --vsock` (via `kikko-vsock-gate` CID-pinned listeners) behind
  `kikko-wayland-relay` (`--secctx` `wp_security_context_v1` + `--no-clipboard`
  isolation by default), plus optional per-VM mediated PipeWire-Pulse audio,
  CTAPHID FIDO2 hardware-key brokering (`kikko-fido2-broker`), and a strict
  `http(s)://` URL gate — all as clean unprivileged `systemd --user` units.

  Zero custom DSL, zero `specialArgs`, zero Polkit. Import as
  `kikko.nixosModules.vm-gui-wayland` (auto-resolves Kikko's static-PIE Rust
  binaries via `pkgs/ipc-helpers.nix`, or override `packages.*` to use this
  file completely standalone).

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
  cfg = config.kikko.bricks.vmGuiWayland;

  hasLocalIpc = builtins.pathExists ../pkgs/ipc-helpers.nix;
  localIpc =
    if hasLocalIpc then
      lib.fix (self: pkgs // (import ../pkgs/ipc-helpers.nix { repoRoot = ./..; } self pkgs))
    else
      {};

  vmSubmodule = lib.types.submodule ({ name, config, ... }: {
    options = {
      cid = lib.mkOption {
        type        = lib.types.int;
        description = "Expected Guest `AF_VSOCK` CID (`>= 3`), strictly enforced via kernel `sockaddr_vm.svm_cid`.";
      };
      waylandPort = lib.mkOption {
        type        = lib.types.int;
        default     = 5200;
        description = "Host `AF_VSOCK` port where `kikko-vsock-gate` accepts `waypipe --vsock` from this Guest CID.";
      };
      clipPort = lib.mkOption {
        type        = lib.types.int;
        default     = 8000 + config.cid;
        description = "Guest `AF_VSOCK` control/clipboard port (`kikko-guest-ipc --mode=clip-daemon`) used by `kikko-gui-clip` and `LAUNCH`.";
      };
      clipboardMode = lib.mkOption {
        type        = lib.types.enum [ "explicit" "shared" ];
        default     = "explicit";
        description = "`explicit` strips all Wayland clipboard/selection globals via `kikko-wayland-relay --no-clipboard`; `shared` permits live clipboard sharing.";
      };
      titlePrefix = lib.mkOption {
        type        = lib.types.str;
        default     = "[${name}] ";
        description = "Window title prefix applied by `waypipe --title-prefix` on Host Wayland surfaces.";
      };
      audio = {
        enable = lib.mkOption {
          type        = lib.types.bool;
          default     = false;
          description = "Expose Host PipeWire-Pulse socket to this Guest CID over `AF_VSOCK`.";
        };
        port = lib.mkOption {
          type        = lib.types.int;
          default     = 6200;
          description = "Host `AF_VSOCK` port for mediated PipeWire-Pulse audio.";
        };
      };
      fido2 = {
        enable = lib.mkOption {
          type        = lib.types.bool;
          default     = false;
          description = "Run CID-pinned `kikko-fido2-broker` over `AF_VSOCK` for hardware security keys.";
        };
        port = lib.mkOption {
          type        = lib.types.int;
          default     = 7200;
          description = "Host `AF_VSOCK` port for CTAPHID/FIDO2 brokering.";
        };
        confirmTouch = lib.mkOption {
          type        = lib.types.bool;
          default     = true;
          description = "Prompt on the Host (`fuzzel`) before forwarding a FIDO2 MakeCredential/GetAssertion ceremony.";
        };
      };
      urlBroker = {
        enable = lib.mkOption {
          type        = lib.types.bool;
          default     = false;
          description = "Accept `http(s)://` URL open requests from this Guest CID over `AF_VSOCK` with interactive approval.";
        };
        port = lib.mkOption {
          type        = lib.types.int;
          default     = 9900;
          description = "Host `AF_VSOCK` port for mediated URL requests (`kikko-open` / `xdg-open` inside Guest).";
        };
        openCommand = lib.mkOption {
          type        = lib.types.str;
          default     = "";
          description = "Optional Host command passed the approved URL as `$1` (empty copies approved URL to Host clipboard via `wl-copy`).";
        };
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

      WP_DISP="$WL_DISP"
      WP_EXTRA=()
      ${if vm.clipboardMode == "explicit" then ''
        RELAY_NAME=".kikko-relay-${name}.sock"
        RELAY_SOCK="$XDG_DIR/$RELAY_NAME"
        rm -f "$RELAY_SOCK"
        CLEANUP+=("$RELAY_SOCK")
        ${relayBin} --mode 0600 --secctx ${lib.escapeShellArg "kikko:kikko.${name}:${name}"} --no-clipboard "$RELAY_SOCK" "$UPSTREAM" &
        PIDS+=("$!")
        for _ in $(${pkgs.coreutils}/bin/seq 1 60); do
          [ -S "$RELAY_SOCK" ] && break
          ${pkgs.coreutils}/bin/sleep 0.05
        done
        if [ ! -S "$RELAY_SOCK" ]; then
          echo "kikko-vm-wayland-${name}: kikko-wayland-relay failed to bind $RELAY_SOCK (refusing fail-open)" >&2
          exit 1
        fi
        WP_DISP="$RELAY_NAME"
      '' else ''
        WP_EXTRA=(--secctx ${lib.escapeShellArg "kikko.${name}"})
      ''}

      WP_SOCK="$XDG_DIR/.kikko-waypipe-${name}.sock"
      rm -f "$WP_SOCK"
      CLEANUP+=("$WP_SOCK")
      WAYLAND_DISPLAY="$WP_DISP" ${pkgs.waypipe}/bin/waypipe -s "$WP_SOCK" --title-prefix ${lib.escapeShellArg vm.titlePrefix} "''${WP_EXTRA[@]}" client &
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

  mkFido2Exec = name:
    pkgs.writeShellScript "kikko-vm-fido2-exec-${name}" ''
      set -euo pipefail
      ${detectWaylandEnv}
      exec ${fido2Bin}
    '';

  mkUrlHandler = name: vm:
    pkgs.writeShellScript "kikko-vm-url-handler-${name}" ''
      set -euo pipefail
      ${detectWaylandEnv}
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
      if [ "''${#URL}" -gt 2048 ] || ! printf '%s' "$URL" | LC_ALL=C ${pkgs.gnugrep}/bin/grep -Eq '^https?://[A-Za-z0-9._~:/?#\[\]@!$&'"'"'()*+,;=%-]+$'; then
        printf 'DENIED\n'
        exit 0
      fi
      HOST_PART="$(printf '%s' "$URL" | ${pkgs.gnused}/bin/sed -E 's|^([a-zA-Z]+://[^/?#]+).*|\1|')"
      PREVIEW="$(printf '%.72s' "$HOST_PART")"
      ${if vm.urlBroker.openCommand != "" then ''
        CHOICE="$(printf 'Deny\nCopy URL\nOpen URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 84 --lines 3 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      '' else ''
        CHOICE="$(printf 'Deny\nCopy URL\n' | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width 84 --lines 2 -p "[${name}] ''${PREVIEW} > " 2>/dev/null || true)"
      ''}
      case "$CHOICE" in
        "Copy URL")
          printf '%s' "$URL" | ${pkgs.wl-clipboard}/bin/wl-copy >/dev/null 2>&1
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
        RESP="$({ printf 'PUSH text/plain;charset=utf-8\n'; ${pkgs.wl-clipboard}/bin/wl-paste --no-newline 2>/dev/null || true; } | ${gateBin} --connect "$CID" "$PORT")"
        if [ "$RESP" != "OK" ]; then
          echo "kikko-gui-clip: push to $NAME (CID $CID:$PORT) failed ($RESP)" >&2
          exit 1
        fi
        ${pkgs.libnotify}/bin/notify-send "Kikko Clipboard" "Pushed Host clipboard -> [$NAME]" >/dev/null 2>&1 || true
        ;;
      pull)
        DATA="$(printf 'PULL\n' | ${gateBin} --connect "$CID" "$PORT")"
        if [ -z "$DATA" ]; then
          echo "kikko-gui-clip: empty Guest clipboard in $NAME" >&2
          exit 1
        fi
        printf '%s' "$DATA" | ${pkgs.wl-clipboard}/bin/wl-copy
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
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Enable Host-side CID-verified Wayland (`waypipe --vsock`), clipboard isolation, audio, FIDO2, and URL sidecar units.";
    };
    users = lib.mkOption {
      type        = lib.types.listOf lib.types.str;
      default     = [];
      description = "Desktop users granted `fido` group access whenever any VM enables mediated FIDO2 brokering.";
    };
    packages = {
      waylandRelay = lib.mkOption {
        type        = lib.types.package;
        default     = pkgs.kikko-wayland-relay or localIpc.kikko-wayland-relay;
        description = "Static-PIE `kikko-wayland-relay` binary package.";
      };
      vsockGate = lib.mkOption {
        type        = lib.types.package;
        default     = pkgs.kikko-vsock-gate or localIpc.kikko-vsock-gate;
        description = "Static-PIE `kikko-vsock-gate` binary package.";
      };
      fido2Broker = lib.mkOption {
        type        = lib.types.package;
        default     = pkgs.kikko-fido2-broker or localIpc.kikko-fido2-broker;
        description = "Static-PIE `kikko-fido2-broker` binary package.";
      };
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
          serviceConfig = {
            Type            = "simple";
            ExecStart       = "${mkWaylandSupervisor name vm}";
            KillMode        = "control-group";
            Restart         = "on-failure";
            RestartSec      = 2;
            NoNewPrivileges = true;
          };
        };
      }
      // lib.optionalAttrs vm.audio.enable {
        "kikko-vm-audio-${name}" = {
          description = "Kikko Mediated PipeWire-Pulse AF_VSOCK Bridge (${name})";
          partOf      = [ "graphical-session.target" ];
          serviceConfig = {
            Type            = "simple";
            ExecStart       = "${gateBin} --listen ${toString vm.audio.port} ${toString vm.cid} --unix %t/pulse/native";
            Restart         = "on-failure";
            RestartSec      = 2;
            NoNewPrivileges = true;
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
          serviceConfig = {
            Type            = "simple";
            ExecStart       = "${gateBin} --listen ${toString vm.fido2.port} ${toString vm.cid} --exec ${mkFido2Exec name}";
            Restart         = "on-failure";
            RestartSec      = 2;
            NoNewPrivileges = true;
          };
        };
      }
      // lib.optionalAttrs vm.urlBroker.enable {
        "kikko-vm-url-gate-${name}" = {
          description = "Kikko Mediated URL Gate over AF_VSOCK (${name})";
          partOf      = [ "graphical-session.target" ];
          serviceConfig = {
            Type            = "simple";
            ExecStart       = "${gateBin} --listen ${toString vm.urlBroker.port} ${toString vm.cid} --exec ${mkUrlHandler name vm}";
            Restart         = "on-failure";
            RestartSec      = 2;
            NoNewPrivileges = true;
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
