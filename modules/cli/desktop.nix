# modules/cli/desktop.nix
# =============================================================================
# Kikko Hyprland Desktop, Theme Switcher, OSD, Capture & Waybar Telemetry CLIs
# =============================================================================
/**
  Synthesizes Kikko's Host Wayland desktop CLI suite (`kikko-theme`, `kikko-hypr`,
  `kikko-menu`, `waybar-vm-status`, `waybar-desktop-status`, `kikko-osd`,
  `kikko-capture`, `kikko-nightlight`, `kikko-caffeine`, and `kikko-keybindings`),
  emitting `SIGRTMIN+9` pushes to Waybar whenever desktop indicator state changes.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, repoRoot
, adminUser
, devUser
, privCmd
, defaultHostTheme
, hostEnableGuiForwarding
, mkRenderedDotfilesDir ? null
, storagePlan ? {}
, vmIds
, totalVmCount
, normalizedVms
, normalizedAppVms
}:

let
  signalWaybarDesktop = "${pkgs.procps}/bin/pkill -x -RTMIN+9 waybar 2>/dev/null || true";

  /**
    Curated built-in `colors.toml` theme bundle (`preto`, `tokyo-night`, `catppuccin`,
    `gruvbox`, `kanagawa`, `nord`, `everforest`, `rose-pine`, `osaka-jade`, ...) consumed
    by `kikko-theme` alongside `~/.config/{kikko,omarchy}/themes` overlays.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoThemesBundle = pkgs.runCommand "kikko-themes" {} ''
    cp -r ${repoRoot + "/resources/themes"} "$out"
  '';

  /**
    Cross-application Host color theme & background switcher (`kikko-theme`),
    synthesizing `~/.local/state/kikko/current/theme/*` across Hyprland, Hyprlock,
    Waybar, Foot (with live PTY OSC sequences), Fuzzel, Fnott, Wob, Tmux, and Vim.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoThemeCli = pkgs.writeShellScriptBin "kikko-theme" ''
    set -euo pipefail
    export KIKKO_THEMES_DIR="${kikkoThemesBundle}"
    export KIKKO_DEFAULT_THEME=${lib.escapeShellArg defaultHostTheme}
    export KIKKO_FUZZEL_BIN="${pkgs.fuzzel}/bin/fuzzel"
    export KIKKO_NOTIFY_BIN="${pkgs.libnotify}/bin/notify-send"
    export PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.procps pkgs.tmux pkgs.hyprland pkgs.systemd ]}:$PATH"
    exec ${pkgs.janet}/bin/janet "${repoRoot + "/resources/bin/kikko-theme.janet"}" "$@"
  '';

  /**
    Hyprland 0.55+ compositor workspace layout (`dwindle` <-> `scrolling`),
    window pop-out (`Super+O`), tiled fullscreen, transparency, zero-gaps,
    aspect-ratio, and top-bar toggle controller (`kikko-hypr`).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoHyprCli = pkgs.writeShellScriptBin "kikko-hypr" ''
    set -euo pipefail
    HYPRCTL="${pkgs.hyprland}/bin/hyprctl"
    JQ="${pkgs.jq}/bin/jq"
    NOTIFY="${pkgs.libnotify}/bin/notify-send"
    STATE_DIR="''${XDG_STATE_HOME:-$HOME/.local/state}/kikko"
    LAYOUT_DIR="''${STATE_DIR}/workspace-layouts"
    LAYOUT_LUA="''${LAYOUT_DIR}/workspaces.lua"
    TOGGLES_LUA="''${STATE_DIR}/hypr-toggles.lua"
    mkdir -p "$LAYOUT_DIR"

    hypr_try_lua() {
      local expr="$1"
      shift
      "$HYPRCTL" eval "$expr" >/dev/null 2>&1 || "$HYPRCTL" dispatch "$@" >/dev/null 2>&1 || true
    }

    sync_toggles_lua() {
      local tmp="''${TOGGLES_LUA}.tmp.$$"
      : > "$tmp"
      if [ -f "''${STATE_DIR}/gaps.off" ]; then
        printf 'hl.config({ general = { gaps_in = 0, gaps_out = 0, border_size = 0 } })\n' >> "$tmp"
      fi
      if [ -f "''${STATE_DIR}/square-aspect.on" ]; then
        printf 'hl.config({ layout = { single_window_aspect_ratio = "1 1" } })\n' >> "$tmp"
      fi
      if [ -s "$tmp" ]; then
        mv -f "$tmp" "$TOGGLES_LUA"
      else
        rm -f "$tmp" "$TOGGLES_LUA"
      fi
    }

    case "''${1:-layout-status}" in
      layout-status)
        "$HYPRCTL" activeworkspace -j 2>/dev/null | "$JQ" -r '.tiledLayout // "dwindle"' 2>/dev/null || echo "dwindle"
        ;;
      layout-toggle)
        WS_JSON="$("$HYPRCTL" activeworkspace -j)"
        WS_ID="$(printf '%s' "$WS_JSON" | "$JQ" -r '.id')"
        CUR_LAYOUT="$(printf '%s' "$WS_JSON" | "$JQ" -r '.tiledLayout // "dwindle"')"
        case "$WS_ID" in
          -[0-9]*|[0-9]*) ;;
          *) exit 1 ;;
        esac
        if [ "$CUR_LAYOUT" = "dwindle" ]; then
          NEW_LAYOUT="scrolling"
        else
          NEW_LAYOUT="dwindle"
        fi
        printf '%s\n' "$NEW_LAYOUT" > "''${LAYOUT_DIR}/''${WS_ID}.mode"
        : > "$LAYOUT_LUA"
        for mf in "''${LAYOUT_DIR}"/*.mode; do
          [ -f "$mf" ] || continue
          wid="$(${pkgs.coreutils}/bin/basename "$mf" .mode)"
          wlay="$(cat "$mf")"
          printf 'hl.workspace_rule({ workspace = "%s", layout = "%s" })\n' "$wid" "$wlay" >> "$LAYOUT_LUA"
        done
        "$HYPRCTL" eval "hl.workspace_rule({ workspace = \"$WS_ID\", layout = \"$NEW_LAYOUT\" })" >/dev/null 2>&1 || \
          "$HYPRCTL" keyword workspace "$WS_ID, layout:$NEW_LAYOUT" >/dev/null 2>&1 || true
        ${signalWaybarDesktop}
        "$NOTIFY" -h string:x-canonical-private-synchronous:kikko-hypr -t 1500 \
          "Workspace $WS_ID Layout" "Switched to $NEW_LAYOUT" 2>/dev/null || true
        ;;
      window-pop)
        W="''${2:-1300}"
        H="''${3:-900}"
        case "$W" in ""|*[!0-9]*) echo "kikko-hypr: invalid width '$W'" >&2; exit 2 ;; esac
        case "$H" in ""|*[!0-9]*) echo "kikko-hypr: invalid height '$H'" >&2; exit 2 ;; esac
        ACTIVE="$("$HYPRCTL" activewindow -j)"
        ADDR="$(printf '%s' "$ACTIVE" | "$JQ" -r '.address // empty')"
        PINNED="$(printf '%s' "$ACTIVE" | "$JQ" -r '.pinned // false')"
        [ -n "$ADDR" ] || exit 0
        if ! [[ "$ADDR" =~ ^0x[0-9a-fA-F]+$ ]]; then
          echo "kikko-hypr: invalid window address '$ADDR'" >&2
          exit 1
        fi
        WIN="address:''${ADDR}"
        if [ "$PINNED" = "true" ]; then
          hypr_try_lua "hl.dsp.window.pin({ window = \"$WIN\" })" pin "$WIN"
          hypr_try_lua "hl.dsp.window.float({ window = \"$WIN\", action = \"toggle\" })" togglefloating "$WIN"
        else
          hypr_try_lua "hl.dsp.window.float({ window = \"$WIN\", action = \"toggle\" })" togglefloating "$WIN"
          hypr_try_lua "hl.dsp.window.resize({ window = \"$WIN\", x = $W, y = $H })" resizeactive "exact $W $H"
          hypr_try_lua "hl.dsp.window.center({ window = \"$WIN\" })" centerwindow 1
          hypr_try_lua "hl.dsp.window.pin({ window = \"$WIN\" })" pin "$WIN"
          hypr_try_lua "hl.dsp.window.alter_zorder({ window = \"$WIN\", mode = \"top\" })" alterzorder "top,$WIN"
        fi
        ;;
      tiled-fullscreen)
        ACTIVE="$("$HYPRCTL" activewindow -j)"
        FSC="$(printf '%s' "$ACTIVE" | "$JQ" -r '.fullscreenClient // 0')"
        if [ "$FSC" = "2" ]; then
          hypr_try_lua 'hl.dsp.window.fullscreen_state({ internal = 0, client = 0 })' fullscreenstate "0 0"
        else
          hypr_try_lua 'hl.dsp.window.fullscreen_state({ internal = 0, client = 2 })' fullscreenstate "0 2"
        fi
        ;;
      transparency-toggle)
        ADDR="$("$HYPRCTL" activewindow -j | "$JQ" -r '.address // empty')"
        [ -n "$ADDR" ] || exit 0
        if ! [[ "$ADDR" =~ ^0x[0-9a-fA-F]+$ ]]; then
          echo "kikko-hypr: invalid window address '$ADDR'" >&2
          exit 1
        fi
        hypr_try_lua "hl.dsp.window.set_prop({ window = \"address:''${ADDR}\", prop = \"opaque\", value = \"toggle\" })" setprop "address:''${ADDR} opaque toggle"
        ;;
      gaps-status)
        if [ -f "''${STATE_DIR}/gaps.off" ]; then echo "off"; else echo "on"; fi
        ;;
      gaps-toggle)
        if [ -f "''${STATE_DIR}/gaps.off" ]; then
          rm -f "''${STATE_DIR}/gaps.off"
          sync_toggles_lua
          "$HYPRCTL" --batch "keyword general:gaps_in 5 ; keyword general:gaps_out 10 ; keyword general:border_size 2" >/dev/null 2>&1 || true
          "$NOTIFY" -h string:x-canonical-private-synchronous:kikko-hypr -t 1400 "Window Gaps" "Restored default gaps & borders" 2>/dev/null || true
        else
          touch "''${STATE_DIR}/gaps.off"
          sync_toggles_lua
          "$HYPRCTL" --batch "keyword general:gaps_in 0 ; keyword general:gaps_out 0 ; keyword general:border_size 0" >/dev/null 2>&1 || true
          "$NOTIFY" -h string:x-canonical-private-synchronous:kikko-hypr -t 1400 "Window Gaps" "Zero gaps & borderless active" 2>/dev/null || true
        fi
        ;;
      aspect-toggle)
        if [ -f "''${STATE_DIR}/square-aspect.on" ]; then
          rm -f "''${STATE_DIR}/square-aspect.on"
          sync_toggles_lua
          "$HYPRCTL" keyword layout:single_window_aspect_ratio "0 0" >/dev/null 2>&1 || true
          "$NOTIFY" -h string:x-canonical-private-synchronous:kikko-hypr -t 1400 "1-Window Aspect" "Full workspace width" 2>/dev/null || true
        else
          touch "''${STATE_DIR}/square-aspect.on"
          sync_toggles_lua
          "$HYPRCTL" keyword layout:single_window_aspect_ratio "1 1" >/dev/null 2>&1 || true
          "$NOTIFY" -h string:x-canonical-private-synchronous:kikko-hypr -t 1400 "1-Window Aspect" "Centered 1:1 ratio active" 2>/dev/null || true
        fi
        ;;
      bar-toggle)
        if ${pkgs.procps}/bin/pgrep -x waybar >/dev/null 2>&1; then
          systemctl --user stop waybar.service
        else
          systemctl --user start waybar.service
        fi
        ;;
      close-all)
        WS_ID="$("$HYPRCTL" activeworkspace -j | "$JQ" -r '.id')"
        "$HYPRCTL" clients -j | "$JQ" -r --argjson ws "$WS_ID" '.[] | select(.workspace.id == $ws and .mapped == true and .pinned == false) | .address' | while IFS= read -r addr; do
          [ -n "$addr" ] && "$HYPRCTL" dispatch closewindow "address:''${addr}" >/dev/null 2>&1 || true
        done
        ;;
      *)
        echo "Usage: kikko-hypr {layout-toggle|layout-status|window-pop|tiled-fullscreen|transparency-toggle|gaps-toggle|gaps-status|aspect-toggle|bar-toggle|close-all}" >&2
        exit 2
        ;;
    esac
  '';

  /**
    Omarchy-style hierarchical Fuzzel menu (`kikko-menu`) supporting `toggle`/`summon`/`close`
    and direct routes (`apps`, `vms`, `learn`, `trigger`, `capture`, `share`, `toggle`,
    `style`, `theme`, `background`, `setup`, `system`, `clipboard`).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoMenuCli = pkgs.writeShellScriptBin "kikko-menu" ''
    set -euo pipefail
    export KIKKO_FUZZEL_BIN="${pkgs.fuzzel}/bin/fuzzel"
    export KIKKO_FOOT_BIN="${pkgs.foot}/bin/foot"
    export KIKKO_NOTIFY_BIN="${pkgs.libnotify}/bin/notify-send"
    export KIKKO_PRIV_CMD=${lib.escapeShellArg privCmd}
    export KIKKO_DEV_USER=${lib.escapeShellArg devUser}
    export KIKKO_ADMIN_USER=${lib.escapeShellArg adminUser}
    export KIKKO_GUI_FWD=${if hostEnableGuiForwarding then "1" else "0"}
    export KIKKO_SUPPORTS_ROOT_SNAPSHOTS=${if ((storagePlan.capabilities or {}).supportsRootSnapshots or false) then "1" else "0"}
    export KIKKO_VM_MENU_LINES=${lib.escapeShellArg (lib.concatMapStringsSep "\n" (v: "${v.id} [${v.name}] — ${v.description}") normalizedVms)}
    export KIKKO_APP_ALIASES=${lib.escapeShellArg (lib.concatStringsSep " " (map (v: v.shortAlias) normalizedAppVms))}
    export PATH="${lib.makeBinPath [
      pkgs.coreutils
      pkgs.procps
      pkgs.cliphist
      pkgs.wl-clipboard
      pkgs.hyprlock
      pkgs.hyprland
      pkgs.systemd
      kikkoThemeCli
      kikkoHyprCli
    ]}:/run/current-system/sw/bin:$PATH"
    exec ${pkgs.janet}/bin/janet "${repoRoot + "/resources/bin/kikko-menu.janet"}" "$@"
  '';

  /**
    Waybar JSON module script (`waybar-vm-status`, refreshed immediately on `SIGRTMIN+8`
    from `ai-vm@.service` with a 30s fallback interval) reporting live running and
    restart-pending indicators: a calm single-VM badge (`SANDBOX ■` / `SANDBOX □`)
    when `totalVmCount == 1`, or the multi-VM fleet bar (`VMs [...]`) when `> 1`.

    # Type

    ```nix
    Derivation
    ```
  */
  waybarVmStatusCli =
    let
      singleVmId    = if totalVmCount == 1 then builtins.head vmIds else "";
      singleVmLabel = lib.toUpper singleVmId;
    in
    pkgs.writeShellScriptBin "waybar-vm-status" (
      if totalVmCount == 1 then ''
        if systemctl is-active --quiet ${lib.escapeShellArg "ai-vm@${singleVmId}.service"}; then
          if [ -r ${lib.escapeShellArg "/run/ai-vm-${singleVmId}/booted.json"} ] && ! ${pkgs.diffutils}/bin/cmp -s ${lib.escapeShellArg "/etc/kikko/vms/${singleVmId}.json"} ${lib.escapeShellArg "/run/ai-vm-${singleVmId}/booted.json"}; then
            printf '{"text": "%s ◈*", "tooltip": "%s: running (restart pending — run ai-vm-ctl restart-updated)"}\n' ${lib.escapeShellArg singleVmLabel} ${lib.escapeShellArg singleVmId}
          else
            printf '{"text": "%s ■", "tooltip": "%s: running (click or run vmshell %s)"}\n' ${lib.escapeShellArg singleVmLabel} ${lib.escapeShellArg singleVmId} ${lib.escapeShellArg singleVmId}
          fi
        else
          printf '{"text": "%s □", "tooltip": "%s: stopped (click or run vmshell %s to start)"}\n' ${lib.escapeShellArg singleVmLabel} ${lib.escapeShellArg singleVmId} ${lib.escapeShellArg singleVmId}
        fi
      '' else ''
        ACTIVE=0
        PENDING=0
        DOTS=""
        for id in ${lib.escapeShellArgs vmIds}; do
          if systemctl is-active --quiet "ai-vm@''${id}.service"; then
            ACTIVE=$((ACTIVE + 1))
            if [ -r "/run/ai-vm-''${id}/booted.json" ] && ! ${pkgs.diffutils}/bin/cmp -s "/etc/kikko/vms/''${id}.json" "/run/ai-vm-''${id}/booted.json"; then
              PENDING=$((PENDING + 1))
              DOTS="''${DOTS}◈"
            else
              DOTS="''${DOTS}■"
            fi
          else
            DOTS="''${DOTS}□"
          fi
        done
        if [ "$PENDING" -gt 0 ]; then
          printf '{"text": "VMs [%s] %02d/%02d (%d*)", "tooltip": "Active Sandbox VMs: %d / %d (%d restart pending — run ai-vm-ctl restart-updated)"}\n' "$DOTS" "$ACTIVE" ${toString totalVmCount} "$PENDING" "$ACTIVE" ${toString totalVmCount} "$PENDING"
        else
          printf '{"text": "VMs [%s] %02d/%02d", "tooltip": "Active Sandbox VMs: %d / %d"}\n' "$DOTS" "$ACTIVE" ${toString totalVmCount} "$ACTIVE" ${toString totalVmCount}
        fi
      ''
    );

  /**
    Waybar JSON module script (`waybar-desktop-status`, refreshed immediately on
    `SIGRTMIN+9` with a 30s fallback interval) reporting active Host screencast
    recording (`REC`), `hyprsunset` night-light (`NIGHT`), `hypridle` Caffeine
    inhibitor (`CAFF`), and `scrolling` workspace layout (`SCROLL`) flags.

    # Type

    ```nix
    Derivation
    ```
  */
  waybarDesktopStatusCli = pkgs.writeShellScriptBin "waybar-desktop-status" ''
    FLAGS=()
    TIPS=()
    REC_PID_FILE="''${XDG_RUNTIME_DIR:-}/kikko-wf-recorder.pid"
    if [ -n "''${XDG_RUNTIME_DIR:-}" ] && [ -f "$REC_PID_FILE" ]; then
      REC_PID="$(cat "$REC_PID_FILE" 2>/dev/null || true)"
      if [[ "$REC_PID" =~ ^[0-9]+$ ]] && [ -r "/proc/''${REC_PID}/comm" ] && [ "$(cat "/proc/''${REC_PID}/comm" 2>/dev/null || true)" = "wf-recorder" ]; then
        FLAGS+=("REC")
        TIPS+=("Screen recording active")
      fi
    fi
    if systemctl --user is-active --quiet hyprsunset.service 2>/dev/null; then
      FLAGS+=("NIGHT")
      TIPS+=("Night-light 4300K active")
    fi
    if ! systemctl --user is-active --quiet hypridle.service 2>/dev/null; then
      FLAGS+=("CAFF")
      TIPS+=("Caffeine ON (idle lock inhibited)")
    fi
    CUR_LAY="$(${pkgs.hyprland}/bin/hyprctl activeworkspace -j 2>/dev/null | ${pkgs.jq}/bin/jq -r '.tiledLayout // "dwindle"' 2>/dev/null || echo dwindle)"
    if [ "$CUR_LAY" = "scrolling" ]; then
      FLAGS+=("SCROLL")
      TIPS+=("Workspace layout: horizontal scroll")
    fi
    if [ "''${#FLAGS[@]}" -eq 0 ]; then
      printf '{"text": "", "tooltip": "Desktop nominal", "class": "empty"}\n'
    else
      TEXT="''${FLAGS[*]}"
      TIP=""
      for t in "''${TIPS[@]}"; do
        if [ -n "$TIP" ]; then
          TIP="''${TIP} | ''${t}"
        else
          TIP="$t"
        fi
      done
      printf '{"text": "%s", "tooltip": "%s", "class": "active"}\n' "$TEXT" "$TIP"
    fi
  '';

  /**
    Monochrome Wayland audio, microphone, and backlight OSD controller (`kikko-osd`)
    driving PipeWire (`pamixer`), `brightnessctl`, and `wob.socket` (`$XDG_RUNTIME_DIR/wob.sock`).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoOsdCli = pkgs.writeShellScriptBin "kikko-osd" ''
    set -euo pipefail
    WOB_SOCK="''${XDG_RUNTIME_DIR:-}/wob.sock"
    push_wob() {
      local val="$1"
      if [ -n "''${XDG_RUNTIME_DIR:-}" ] && [ -p "$WOB_SOCK" ]; then
        printf '%s\n' "$val" > "$WOB_SOCK" 2>/dev/null || true
      fi
    }
    notify_osd() {
      ${pkgs.libnotify}/bin/notify-send \
        -h string:x-canonical-private-synchronous:kikko-osd \
        -t 1400 "$1" "$2" 2>/dev/null || true
    }

    case "''${1:-}" in
      volume-up)
        ${pkgs.pamixer}/bin/pamixer -u || true
        ${pkgs.pamixer}/bin/pamixer -i "''${2:-5}" || true
        VOL=$(${pkgs.pamixer}/bin/pamixer --get-volume 2>/dev/null || echo 0)
        push_wob "$VOL"
        ;;
      volume-down)
        ${pkgs.pamixer}/bin/pamixer -d "''${2:-5}" || true
        VOL=$(${pkgs.pamixer}/bin/pamixer --get-volume 2>/dev/null || echo 0)
        push_wob "$VOL"
        ;;
      volume-mute)
        ${pkgs.pamixer}/bin/pamixer -t || true
        if [ "$(${pkgs.pamixer}/bin/pamixer --get-mute 2>/dev/null || echo false)" = "true" ]; then
          push_wob 0
          notify_osd "Audio Muted" "Output sink muted"
        else
          VOL=$(${pkgs.pamixer}/bin/pamixer --get-volume 2>/dev/null || echo 0)
          push_wob "$VOL"
          notify_osd "Audio Unmuted" "Volume ''${VOL}%"
        fi
        ;;
      mic-mute)
        ${pkgs.pamixer}/bin/pamixer --default-source -t || true
        if [ "$(${pkgs.pamixer}/bin/pamixer --default-source --get-mute 2>/dev/null || echo false)" = "true" ]; then
          notify_osd "Microphone Muted" "Default audio input muted"
        else
          notify_osd "Microphone Live" "Default audio input active"
        fi
        ;;
      brightness-up)
        ${pkgs.brightnessctl}/bin/brightnessctl -q set "+''${2:-5}%" || true
        BRI=$(${pkgs.brightnessctl}/bin/brightnessctl -m 2>/dev/null | cut -d, -f4 | tr -d '%' || echo 50)
        push_wob "$BRI"
        ;;
      brightness-down)
        ${pkgs.brightnessctl}/bin/brightnessctl -q set "''${2:-5}%-" || true
        BRI=$(${pkgs.brightnessctl}/bin/brightnessctl -m 2>/dev/null | cut -d, -f4 | tr -d '%' || echo 50)
        push_wob "$BRI"
        ;;
      *)
        echo "Usage: kikko-osd {volume-up|volume-down|volume-mute|mic-mute|brightness-up|brightness-down} [step]" >&2
        exit 1
        ;;
    esac
  '';

  /**
    Host Wayland screenshot, `satty` annotation, `wf-recorder` screencast toggle,
    and `hyprpicker` color-picker utility (`kikko-capture`).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoCaptureCli = pkgs.writeShellScriptBin "kikko-capture" ''
    set -euo pipefail
    SHOT_DIR="''${XDG_PICTURES_DIR:-$HOME/Pictures}/Screenshots"
    CAST_DIR="''${XDG_VIDEOS_DIR:-$HOME/Videos}/Screencasts"
    if [ -z "''${XDG_RUNTIME_DIR:-}" ] || [ ! -d "$XDG_RUNTIME_DIR" ]; then
      echo "kikko-capture: XDG_RUNTIME_DIR is unset or unavailable." >&2
      exit 1
    fi
    REC_PID_FILE="''${XDG_RUNTIME_DIR}/kikko-wf-recorder.pid"
    REC_OUT_FILE="''${XDG_RUNTIME_DIR}/kikko-wf-recorder.path"
    mkdir -p "$SHOT_DIR" "$CAST_DIR"
    TS="$(${pkgs.coreutils}/bin/date +%Y%m%d-%H%M%S)"

    case "''${1:-region}" in
      region)
        GEOM="$(${pkgs.slurp}/bin/slurp -b 080808aa -cffffff -w 1)" || exit 0
        [ -n "$GEOM" ] || exit 0
        OUT="$SHOT_DIR/screenshot-''${TS}.png"
        ${pkgs.grim}/bin/grim -g "$GEOM" "$OUT"
        ${pkgs.wl-clipboard}/bin/wl-copy < "$OUT"
        ${pkgs.libnotify}/bin/notify-send "Screenshot Captured" "Copied & saved to ''${OUT#$HOME/}" 2>/dev/null || true
        ;;
      annotate)
        GEOM="$(${pkgs.slurp}/bin/slurp -b 080808aa -cffffff -w 1)" || exit 0
        [ -n "$GEOM" ] || exit 0
        ${pkgs.grim}/bin/grim -g "$GEOM" - | ${pkgs.satty}/bin/satty --filename - --output-filename "$SHOT_DIR/screenshot-''${TS}.png"
        ;;
      window)
        WIN_JSON="$(${pkgs.hyprland}/bin/hyprctl activewindow -j 2>/dev/null || echo '{}')"
        MON_JSON="$(${pkgs.hyprland}/bin/hyprctl monitors -j 2>/dev/null || echo '[]')"
        ADDR="$(printf '%s' "$WIN_JSON" | ${pkgs.jq}/bin/jq -r '.address // empty')"
        if [ -z "$ADDR" ]; then
          ${pkgs.libnotify}/bin/notify-send "Window Capture" "No active window on this workspace" 2>/dev/null || true
          exit 0
        fi
        # Intersect active window box with its monitor bounds so negative/off-screen coordinates never break `grim -g`
        GEOM="$(printf '%s' "$WIN_JSON" | ${pkgs.jq}/bin/jq -r --argjson mons "$MON_JSON" '
          . as $w
          | ($mons | map(select(.id == $w.monitor)) | .[0]) as $m
          | ($w.at[0]) as $x1 | ($w.at[1]) as $y1
          | ($w.at[0] + $w.size[0]) as $x2 | ($w.at[1] + $w.size[1]) as $y2
          | if $m then
              ($m.x) as $mx1 | ($m.y) as $my1
              | ($m.x + (($m.width / ($m.scale // 1)) | floor)) as $mx2
              | ($m.y + (($m.height / ($m.scale // 1)) | floor)) as $my2
              | (if $x1 < $mx1 then $mx1 else $x1 end) as $cx1
              | (if $y1 < $my1 then $my1 else $y1 end) as $cy1
              | (if $x2 > $mx2 then $mx2 else $x2 end) as $cx2
              | (if $y2 > $my2 then $my2 else $y2 end) as $cy2
              | "\($cx1),\($cy1) \([$cx2 - $cx1, 1] | max)x\([$cy2 - $cy1, 1] | max)"
            else
              "\($x1),\($y1) \([$w.size[0], 1] | max)x\([$w.size[1], 1] | max)"
            end
        ')"
        OUT="$SHOT_DIR/window-''${TS}.png"
        ${pkgs.grim}/bin/grim -g "$GEOM" -- "$OUT"
        ${pkgs.wl-clipboard}/bin/wl-copy < "$OUT"
        ${pkgs.libnotify}/bin/notify-send "Window Captured" "Copied & saved to ''${OUT#$HOME/}" 2>/dev/null || true
        ;;
      screen)
        OUT="$SHOT_DIR/screen-''${TS}.png"
        ${pkgs.grim}/bin/grim "$OUT"
        ${pkgs.wl-clipboard}/bin/wl-copy < "$OUT"
        ${pkgs.libnotify}/bin/notify-send "Fullscreen Captured" "Copied & saved to ''${OUT#$HOME/}" 2>/dev/null || true
        ;;
      record)
        REC_PID=""
        if [ -f "$REC_PID_FILE" ]; then
          REC_PID="$(cat "$REC_PID_FILE" 2>/dev/null || true)"
        fi
        if [[ "$REC_PID" =~ ^[0-9]+$ ]] && [ -r "/proc/''${REC_PID}/comm" ] && [ "$(cat "/proc/''${REC_PID}/comm" 2>/dev/null || true)" = "wf-recorder" ]; then
          SAVED="$(cat "$REC_OUT_FILE" 2>/dev/null || echo "$CAST_DIR")"
          kill -INT "$REC_PID" 2>/dev/null || true
          # Wait up to 5s for `wf-recorder` to finalize and flush the MP4 `moov` atom before notifying
          for _ in $(${pkgs.coreutils}/bin/seq 1 50); do
            [ -d "/proc/''${REC_PID}" ] || break
            ${pkgs.coreutils}/bin/sleep 0.1
          done
          rm -f "$REC_PID_FILE" "$REC_OUT_FILE"
          ${signalWaybarDesktop}
          ${pkgs.libnotify}/bin/notify-send "Recording Saved" "''${SAVED#$HOME/}" 2>/dev/null || true
        else
          rm -f "$REC_PID_FILE" "$REC_OUT_FILE"
          GEOM="$(${pkgs.slurp}/bin/slurp -b 080808aa -cffffff -w 1)" || exit 0
          [ -n "$GEOM" ] || exit 0
          OUT="$CAST_DIR/screencast-''${TS}.mp4"
          printf '%s\n' "$OUT" > "$REC_OUT_FILE"
          ${pkgs.wf-recorder}/bin/wf-recorder -g "$GEOM" -f "$OUT" >/dev/null 2>&1 &
          printf '%s\n' "$!" > "$REC_PID_FILE"
          ${signalWaybarDesktop}
          ${pkgs.libnotify}/bin/notify-send "Recording Started" "Press Super+Shift+R to stop" 2>/dev/null || true
        fi
        ;;
      color)
        HEX="$(${pkgs.hyprpicker}/bin/hyprpicker -a 2>/dev/null || true)"
        if [ -n "$HEX" ]; then
          ${pkgs.libnotify}/bin/notify-send "Color Picked" "$HEX copied to clipboard" 2>/dev/null || true
        fi
        ;;
      *)
        echo "Usage: kikko-capture {region|annotate|window|screen|record|color}" >&2
        exit 1
        ;;
    esac
  '';

  /**
    User-systemd controller (`kikko-nightlight`) toggling `hyprsunset.service`
    for warm 4300K blue-light filtering on the Host Wayland session.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoNightlightCli = pkgs.writeShellScriptBin "kikko-nightlight" ''
    set -euo pipefail
    case "''${1:-toggle}" in
      on)
        systemctl --user start hyprsunset.service
        ${signalWaybarDesktop}
        ${pkgs.libnotify}/bin/notify-send "Night-Light ON" "4300K warm filter enabled" 2>/dev/null || true
        ;;
      off)
        systemctl --user stop hyprsunset.service
        ${signalWaybarDesktop}
        ${pkgs.libnotify}/bin/notify-send "Night-Light OFF" "Neutral 6500K gamma restored" 2>/dev/null || true
        ;;
      toggle)
        if systemctl --user is-active --quiet hyprsunset.service; then
          systemctl --user stop hyprsunset.service
          ${signalWaybarDesktop}
          ${pkgs.libnotify}/bin/notify-send "Night-Light OFF" "Neutral 6500K gamma restored" 2>/dev/null || true
        else
          systemctl --user start hyprsunset.service
          ${signalWaybarDesktop}
          ${pkgs.libnotify}/bin/notify-send "Night-Light ON" "4300K warm filter enabled" 2>/dev/null || true
        fi
        ;;
      status)
        if systemctl --user is-active --quiet hyprsunset.service; then echo "on"; else echo "off"; fi
        ;;
      *)
        echo "Usage: kikko-nightlight {toggle|on|off|status}" >&2
        exit 1
        ;;
    esac
  '';

  /**
    User-systemd controller (`kikko-caffeine`) toggling `hypridle.service` to
    inhibit or restore automatic `hyprlock` / DPMS screen blanking cleanly.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoCaffeineCli = pkgs.writeShellScriptBin "kikko-caffeine" ''
    set -euo pipefail
    case "''${1:-toggle}" in
      on)
        systemctl --user stop hypridle.service
        ${signalWaybarDesktop}
        ${pkgs.libnotify}/bin/notify-send "Caffeine ON" "Idle lock & DPMS blanking inhibited" 2>/dev/null || true
        ;;
      off)
        systemctl --user start hypridle.service
        ${signalWaybarDesktop}
        ${pkgs.libnotify}/bin/notify-send "Caffeine OFF" "Idle lock & DPMS blanking restored" 2>/dev/null || true
        ;;
      toggle)
        if systemctl --user is-active --quiet hypridle.service; then
          systemctl --user stop hypridle.service
          ${signalWaybarDesktop}
          ${pkgs.libnotify}/bin/notify-send "Caffeine ON" "Idle lock & DPMS blanking inhibited" 2>/dev/null || true
        else
          systemctl --user start hypridle.service
          ${signalWaybarDesktop}
          ${pkgs.libnotify}/bin/notify-send "Caffeine OFF" "Idle lock & DPMS blanking restored" 2>/dev/null || true
        fi
        ;;
      status)
        if systemctl --user is-active --quiet hypridle.service; then echo "off"; else echo "on"; fi
        ;;
      *)
        echo "Usage: kikko-caffeine {toggle|on|off|status}" >&2
        exit 1
        ;;
    esac
  '';

  /**
    Build-time compiled Hyprland keybindings TSV (`kikko-keybindings.tsv`)
    evaluated once inside the Nix build sandbox with `nativeBuildInputs = [ pkgs.lua5_5 ]`
    against the rendered Host `hyprland.lua` so `pkgs.lua5_5` never enters the Host
    runtime closure.

    # Type

    ```nix
    Derivation
    ```
  */
  hostKeybindingsSource =
    if mkRenderedDotfilesDir != null then
      "${mkRenderedDotfilesDir { isHost = true; profileTag = "host"; }}/hypr/hyprland.lua"
    else
      "${repoRoot + "/resources/dotfiles/hypr/hyprland.lua.tmpl"}";

  /**
    Static pre-evaluated TSV table of `_G.KIKKO_BINDS` entries (`display<TAB>cmd`)
    produced at Nix build time by Lua 5.5 (`nativeBuildInputs` only).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoKeybindingsTsv = pkgs.runCommand "kikko-keybindings.tsv" {
    nativeBuildInputs = [ pkgs.lua5_5 ];
  } ''
    lua - "${hostKeybindingsSource}" "${pkgs.hyprland}/bin/hyprctl" > "$out" <<'LUA'
local hyprctl = arg[2] or "hyprctl"
local function q(s)
  local sq = string.char(39)
  return sq .. tostring(s):gsub(sq, sq .. "\\" .. sq .. sq) .. sq
end
local function hdsp(name, val)
  if val and val ~= "" then
    return string.format("%s dispatch %s %s", q(hyprctl), name, q(val))
  end
  return string.format("%s dispatch %s", q(hyprctl), name)
end
local noop = function() return { set_enabled = function() end, unbind = function() end } end
local function dsp_stub(cmd) return { _cmd = cmd } end
_G.hl = {
  monitor = noop, env = noop, on = noop, exec_cmd = noop, config = noop,
  curve = noop, animation = noop, window_rule = noop, workspace_rule = noop,
  layer_rule = noop, unbind = noop, bind = noop, timer = noop, dispatch = noop,
  get_config = function() return nil end,
  get_active_window = function() return nil end,
  get_active_workspace = function() return nil end,
  get_windows = function() return {} end,
  dsp = {
    exec_cmd = function(c) return dsp_stub(c) end,
    focus = function(t)
      t = t or {}
      if t.direction then return dsp_stub(hdsp("movefocus", t.direction)) end
      if t.workspace then return dsp_stub(hdsp("workspace", t.workspace)) end
      if t.monitor then return dsp_stub(hdsp("focusmonitor", t.monitor)) end
      return dsp_stub("")
    end,
    layout = function(m) return dsp_stub(hdsp("layoutmsg", m)) end,
    send_key_state = function() return dsp_stub("") end,
    window = {
      close = function() return dsp_stub(hdsp("killactive")) end,
      pseudo = function() return dsp_stub(hdsp("pseudo")) end,
      float = function() return dsp_stub(hdsp("togglefloating")) end,
      fullscreen = function(t)
        local mode = (t and t.mode == "maximized") and "1" or "0"
        return dsp_stub(hdsp("fullscreen", mode))
      end,
      resize = function(t)
        t = t or {}
        if t.x or t.y then
          return dsp_stub(hdsp("resizeactive", string.format("%d %d", t.x or 0, t.y or 0)))
        end
        return dsp_stub("")
      end,
      move = function(t)
        t = t or {}
        if t.direction then return dsp_stub(hdsp("movewindow", t.direction)) end
        if t.workspace then
          local d = (t.follow == false) and "movetoworkspacesilent" or "movetoworkspace"
          return dsp_stub(hdsp(d, t.workspace))
        end
        if t.into_group then return dsp_stub(hdsp("moveintogroup", t.into_group)) end
        if t.out_of_group then return dsp_stub(hdsp("moveoutofgroup")) end
        return dsp_stub("")
      end,
      swap = function(t)
        t = t or {}
        return dsp_stub(t.direction and hdsp("swapwindow", t.direction) or "")
      end,
      cycle_next = function(t)
        return dsp_stub(hdsp("cyclenext", (t and t.next == false) and "prev" or ""))
      end,
      bring_to_top = function() return dsp_stub(hdsp("bringactivetotop")) end,
      drag = function() return dsp_stub("") end,
    },
    workspace = {
      move = function(t)
        return dsp_stub((t and t.monitor) and hdsp("movecurrentworkspacetomonitor", t.monitor) or "")
      end,
      toggle_special = function(s) return dsp_stub(hdsp("togglespecialworkspace", s)) end,
    },
    group = {
      toggle = function() return dsp_stub(hdsp("togglegroup")) end,
      next = function() return dsp_stub(hdsp("changegroupactive", "f")) end,
      prev = function() return dsp_stub(hdsp("changegroupactive", "b")) end,
      active = function(t) return dsp_stub(hdsp("changegroupactive", tostring((t and t.index) or 1))) end,
    },
  },
}
local key_names = {
  ["code:10"] = "1", ["code:11"] = "2", ["code:12"] = "3", ["code:13"] = "4", ["code:14"] = "5",
  ["code:15"] = "6", ["code:16"] = "7", ["code:17"] = "8", ["code:18"] = "9", ["code:19"] = "0",
  ["code:20"] = "-", ["code:21"] = "=", ["mouse:272"] = "LMB", ["mouse:273"] = "RMB",
}
local function pretty_keys(s)
  return (tostring(s):gsub("code:%d+", function(m) return key_names[m] or m end)
                     :gsub("mouse:%d+", function(m) return key_names[m] or m end))
end
dofile(arg[1])
for _, b in ipairs(_G.KIKKO_BINDS or {}) do
  local pk = pretty_keys(b.keys)
  local cmd = b.cmd or (type(b.action) == "table" and b.action._cmd) or ""
  print(string.format("%-30s │ %s\t%s", pk, b.description or "", cmd))
end
LUA
  '';

  /**
    Interactive Fuzzel Hyprland keybinding cheatsheet & dispatcher (`kikko-keybindings`,
    bound to `Super + /`) backed by the Nix build-time pre-generated TSV table
    (`kikkoKeybindingsTsv`) with zero Host runtime Lua dependency (`--print` outputs
    plain rows; default opens Fuzzel and dispatches the selected binding).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoKeybindingsCli = pkgs.writeShellScriptBin "kikko-keybindings" ''
    set -euo pipefail
    TSV="${kikkoKeybindingsTsv}"
    [ -r "$TSV" ] || exit 1

    if [ "''${1:-}" = "--print" ] || [ "''${1:-}" = "-p" ]; then
      exec ${pkgs.coreutils}/bin/cut -f1 "$TSV"
    fi

    SELECTED="$(
      ${pkgs.coreutils}/bin/cut -f1 "$TSV" \
        | ${pkgs.fuzzel}/bin/fuzzel --dmenu --width=76 --lines=18 --prompt="  Keybindings ❯ "
    )" || exit 0

    [ -n "$SELECTED" ] || exit 0
    CMD="$(SEL="$SELECTED" ${pkgs.gawk}/bin/awk -F'\t' '$1 == ENVIRON["SEL"] { print $2; exit }' "$TSV")"
    if [ -n "$CMD" ]; then
      exec sh -c "$CMD"
    fi
  '';
  /**
    Polkit-free Hyprland session launcher (`kikko-hyprland`) that cleanly stops
    `kikko-hyprland-session.target` (and all bound Wayland daemons & VM sidecars)
    when Hyprland exits, preventing crash-restart loops and stale targets on re-login.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoHyprlandWrapper = pkgs.writeShellScriptBin "kikko-hyprland" ''
    set -u
    cleanup_session() {
      ${pkgs.systemd}/bin/systemctl --user stop kikko-hyprland-session.target 2>/dev/null || true
      ${pkgs.systemd}/bin/systemctl --user unset-environment WAYLAND_DISPLAY DISPLAY HYPRLAND_INSTANCE_SIGNATURE 2>/dev/null || true
    }
    trap cleanup_session EXIT INT TERM
    ${pkgs.hyprland}/bin/Hyprland "$@"
  '';
in
{
  inherit
    kikkoThemesBundle
    kikkoThemeCli
    kikkoHyprCli
    kikkoHyprlandWrapper
    kikkoMenuCli
    waybarVmStatusCli
    waybarDesktopStatusCli
    kikkoOsdCli
    kikkoCaptureCli
    kikkoNightlightCli
    kikkoCaffeineCli
    kikkoKeybindingsCli;
}
