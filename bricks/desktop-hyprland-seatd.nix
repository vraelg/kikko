# bricks/desktop-hyprland-seatd.nix
/**
  Standalone Kikko utility brick: Polkit-free Wayland desktop plumbing
  (`seatd` + `Hyprland` without UWSM + optional minimalist Polkit-free display
  manager `"none" | "tuigreet" | "ly" | "agreety"` + `PipeWire` with `rtkit`
  off by default + `xdg-desktop-portal` + `hyprlock` PAM + `fnott` user
  notification daemon + coherent typography + `kikko-hyprland` TTY session
  wrapper managing `graphical-session.target` and auto-loading VM border chrome).

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [
    kikko.nixosModules.polkit-ban
    kikko.nixosModules.desktop-hyprland-seatd
  ];
  kikko.bricks.desktopHyprlandSeatd.users = [ "admin" ];
  ```
*/
{ config, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable         = true;   # Enable Polkit-free seatd + Hyprland + PipeWire desktop baseline
    users          = [];     # Desktop users granted seat/video/audio/render groups (never input)
    displayManager = "none"; # "none" (TTY + kikko-hyprland) | "tuigreet" (Rust TUI) | "ly" (Zig TUI) | "agreety" (minimal text)
    enableXwayland = false;  # Keep bare-metal Host pure Wayland unless rootless XWayland is needed
    enablePipewire   = true;   # Enable PipeWire + WirePlumber user audio plumbing
    enableRtkit      = false;  # Enable RealtimeKit (requires Polkit; false keeps desktop Polkit-free)
    enableScreenLock = true;   # Install hypridle/hyprlock and configure hyprlock PAM (disable for passwordless sys-gui Guests)
    fontPackages     = [ "ibm-plex" "jetbrains-mono" "noto-fonts-color-emoji" ]; # Nixpkgs font attrs shared with Guests
  };
  # --- /config.h ---

  cfg   = config.kikko.bricks.desktopHyprlandSeatd;
  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };

  # Use `config.programs.hyprland.package` (not bare `pkgs.hyprland`) so disabling
  # XWayland never leaks an XWayland-enabled second Hyprland derivation into the closure.
  hyprlandPkg = config.programs.hyprland.package;

  # Wayland desktop session entry so minimalist display managers (`ly`) launch `kikko-hyprland` cleanly.
  kikkoHyprlandSessionPkg = (pkgs.writeTextDir "share/wayland-sessions/kikko-hyprland.desktop" ''
    [Desktop Entry]
    Name=Kikko Hyprland
    Comment=Kikko Polkit-free Hyprland session (seatd + graphical-session.target)
    Exec=${kikkoHyprlandCli}/bin/kikko-hyprland
    Type=Application
  '').overrideAttrs (_: {
    passthru.providedSessions = [ "kikko-hyprland" ];
  });

  # Clean TTY/greeter session wrapper: runs Hyprland in the foreground (preventing POSIX
  # background `SIG_IGN` inheritance across the desktop session), watches for its
  # NEW Wayland socket & Hyprland signature in a short-lived helper (reaped cleanly
  # without zombies), auto-sources `/etc/kikko/hypr-vm-borders.conf` on the live
  # compositor so VM trust chrome always renders, and tears down user units on exit.
  kikkoHyprlandCli = pkgs.writeShellScriptBin "kikko-hyprland" ''
    set -euo pipefail
    shopt -s nullglob
    export LIBSEAT_BACKEND="seatd"
    export XDG_SESSION_TYPE="wayland"
    export XDG_CURRENT_DESKTOP="Hyprland"
    export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$UID}"

    WPID=""
    cleanup() {
      if [ -n "$WPID" ]; then
        kill "$WPID" 2>/dev/null || true
        wait "$WPID" 2>/dev/null || true
      fi
      ${pkgs.systemd}/bin/systemctl --user stop graphical-session.target 2>/dev/null || true
      ${pkgs.systemd}/bin/systemctl --user unset-environment WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE 2>/dev/null || true
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    # Snapshot pre-existing sockets/instances so we ONLY latch onto this session's fresh sockets.
    declare -A PRE_SOCKS=()
    for cand in "$XDG_RUNTIME_DIR"/wayland-[0-9]*; do
      [ -S "$cand" ] && PRE_SOCKS["$cand"]=1
    done
    declare -A PRE_HYPR=()
    for hdir in "$XDG_RUNTIME_DIR"/hypr/*; do
      [ -d "$hdir" ] && PRE_HYPR["$hdir"]=1
    done

    watch_wayland() {
      local parent_pid="$1" i cand base hdir found="" sig=""
      for ((i = 0; i < 150; i++)); do
        kill -0 "$parent_pid" 2>/dev/null || return 0
        if [ -z "$found" ]; then
          for cand in "$XDG_RUNTIME_DIR"/wayland-[0-9]*; do
            base="''${cand##*/}"
            if [[ "$base" =~ ^wayland-[0-9]+$ ]] && [ -S "$cand" ] && [ -z "''${PRE_SOCKS[$cand]+x}" ]; then
              found="$base"
              break
            fi
          done
        fi
        if [ -z "$sig" ]; then
          for hdir in "$XDG_RUNTIME_DIR"/hypr/*; do
            if [ -d "$hdir" ] && [ -z "''${PRE_HYPR[$hdir]+x}" ] && [ -S "$hdir/.socket.sock" ]; then
              sig="''${hdir##*/}"
              break
            fi
          done
        fi
        [ -n "$found" ] && [ -n "$sig" ] && break
        ${pkgs.coreutils}/bin/sleep 0.1
      done
      if [ -n "$found" ]; then
        export WAYLAND_DISPLAY="$found"
        ENV_VARS=(WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE XDG_RUNTIME_DIR)
        if [ -n "$sig" ]; then
          export HYPRLAND_INSTANCE_SIGNATURE="$sig"
          ENV_VARS+=(HYPRLAND_INSTANCE_SIGNATURE)
          # Auto-source Kikko VM trust borders into the live compositor even if the user's
          # custom ~/.config/hypr/hyprland.conf omitted `source = /etc/kikko/hypr-vm-borders.conf`.
          if [ -r /etc/kikko/hypr-vm-borders.conf ]; then
            ${hyprlandPkg}/bin/hyprctl keyword source /etc/kikko/hypr-vm-borders.conf >/dev/null 2>&1 || true
          fi
        fi
        ${pkgs.dbus}/bin/dbus-update-activation-environment --systemd "''${ENV_VARS[@]}" 2>/dev/null || true
        ${pkgs.systemd}/bin/systemctl --user start graphical-session.target 2>/dev/null || true
      fi
    }

    # Run watcher in a detached subshell so it never leaves a zombie in this wrapper.
    ( watch_wayland "$$" ) </dev/null >/dev/null 2>&1 &
    WPID="$!"
    HYPR_BIN="${hyprlandPkg}/bin/Hyprland"
    [ -x /run/wrappers/bin/Hyprland ] && HYPR_BIN="/run/wrappers/bin/Hyprland"
    rc=0
    "$HYPR_BIN" "$@" || rc=$?
    wait "$WPID" 2>/dev/null || true
    WPID=""
    exit "$rc"
  '';
in
{
  options.kikko.bricks.desktopHyprlandSeatd = {
    enable         = mkOpt lib.types.bool                   "enable"         "Enable Polkit-free seatd + Hyprland + PipeWire desktop baseline (launch from TTY with `kikko-hyprland`).";
    users          = mkOpt (lib.types.listOf lib.types.str) "users"          "Desktop users granted `seat`, `video`, `audio`, and `render` groups (never `input`).";
    displayManager = mkOpt (lib.types.enum [ "none" "tuigreet" "ly" "agreety" ]) "displayManager" "Optional Polkit-free, X11-free login manager (`none` = pure TTY + `kikko-hyprland`; `tuigreet` = Rust TUI over `greetd`; `ly` = Zig TUI display manager; `agreety` = minimal plain-text `greetd` greeter).";
    enableXwayland = mkOpt lib.types.bool                   "enableXwayland" "Enable rootless XWayland bridge inside Hyprland (`false` keeps bare-metal Host pure Wayland).";
    enablePipewire = mkOpt lib.types.bool                   "enablePipewire" "Enable PipeWire + WirePlumber user audio plumbing (Polkit-free when `enableRtkit = false`).";
    enableRtkit      = mkOpt lib.types.bool                   "enableRtkit"      "Enable RealtimeKit (`security.rtkit.enable`); requires Polkit (`false` keeps desktop Polkit-free).";
    enableScreenLock = mkOpt lib.types.bool                   "enableScreenLock" "Install `hypridle`/`hyprlock` and configure `hyprlock` PAM (`false` for locked-password ephemeral `sys-gui` Guests).";
    fonts = lib.mkOption {
      type        = lib.types.listOf lib.types.package;
      default     = map (n: pkgs.${n}) defaults.fontPackages;
      description = "Baseline Host typography shared with isolated Guest App VMs.";
    };
    extraPackages = lib.mkOption {
      type        = lib.types.listOf lib.types.package;
      default     = [];
      description = "Optional extra desktop packages installed alongside the lean Wayland toolkit.";
    };
  };

  config = lib.mkIf cfg.enable {
    hardware.graphics.enable = true;
    services.seatd.enable    = true;
    security.rtkit.enable    = lib.mkDefault cfg.enableRtkit;

    # Required so `hyprlock` can authenticate and unlock the session.
    security.pam.services.hyprlock = lib.mkIf cfg.enableScreenLock {};

    # Optional minimalist Polkit-free, X11-free TUI/TTY display managers (default "none" = pure TTY).
    services.greetd = lib.mkIf (cfg.displayManager == "tuigreet" || cfg.displayManager == "agreety") {
      enable         = true;
      useTextGreeter = true;
      settings.default_session = {
        user    = "greeter";
        command =
          if cfg.displayManager == "tuigreet" then
            "${pkgs.tuigreet}/bin/tuigreet --time --remember-session --cmd ${kikkoHyprlandCli}/bin/kikko-hyprland"
          else
            "${pkgs.greetd}/bin/agreety --cmd ${kikkoHyprlandCli}/bin/kikko-hyprland";
      };
    };

    services.displayManager = lib.mkIf (cfg.displayManager == "ly") {
      sessionPackages = [ kikkoHyprlandSessionPkg ];
      ly = {
        enable     = true;
        x11Support = false;
        settings = {
          load = false;
          save = false;
        };
      };
    };

    programs.hyprland = {
      enable          = true;
      withUWSM        = false;
      xwayland.enable = cfg.enableXwayland;
    };

    services.pipewire = lib.mkIf cfg.enablePipewire {
      enable             = true;
      audio.enable       = true;
      pulse.enable       = true;
      alsa.enable        = true;
      wireplumber.enable = true;
    };

    # `programs.hyprland` automatically installs `programs.hyprland.portalPackage`;
    # add only the GTK portal for FileChooser dialogs.
    xdg.portal = {
      enable       = true;
      extraPortals = [ pkgs.xdg-desktop-portal-gtk ];
      config.common = {
        default                                 = [ "hyprland" ];
        "org.freedesktop.impl.portal.FileChooser" = [ "gtk" ];
      };
    };

    fonts = {
      packages = cfg.fonts;
      fontconfig.defaultFonts = {
        sansSerif = [ "IBM Plex Sans" "Noto Color Emoji" ];
        serif     = [ "IBM Plex Serif" "Noto Color Emoji" ];
        monospace = [ "JetBrains Mono" "IBM Plex Mono" "Noto Color Emoji" ];
        emoji     = [ "Noto Color Emoji" ];
      };
    };

    systemd.user.services.fnott = {
      description = "Lightweight Wayland Notification Daemon (fnott)";
      wantedBy    = [ "graphical-session.target" ];
      partOf      = [ "graphical-session.target" ];
      after       = [ "graphical-session.target" ];
      serviceConfig = {
        Type            = "simple";
        ExecStart       = "${pkgs.fnott}/bin/fnott";
        Restart         = "on-failure";
        RestartSec      = 2;
        NoNewPrivileges = true;
      };
    };

    environment.sessionVariables = {
      LIBSEAT_BACKEND                     = "seatd";
      NIXOS_OZONE_WL                      = "1";
      GDK_BACKEND                         = "wayland,x11";
      QT_QPA_PLATFORM                     = "wayland;xcb";
      QT_WAYLAND_DISABLE_WINDOWDECORATION = "1";
      SDL_VIDEODRIVER                     = "wayland";
      XCURSOR_SIZE                        = "24";
      XDG_SESSION_TYPE                    = "wayland";
      XDG_CURRENT_DESKTOP                 = "Hyprland";
    };

    # Trusted Host-side visual border rule (Hyprland 0.53+/0.55+ syntax) keyed on
    # `kikko-wayland-relay`'s unforgeable `kikko-vm.<name>.*` app_id prefix;
    # include via `source = /etc/kikko/hypr-vm-borders.conf`.
    environment.etc."kikko/hypr-vm-borders.conf".text = lib.mkDefault ''
      # Kikko VM window trust chrome (Hyprland 0.53+/0.55+ syntax; cannot be spoofed by Guests)
      windowrule = border_color rgba(d79921ee) rgba(7c5c19aa), match:class ^(kikko-vm\..*)$
    '';

    users.users = lib.genAttrs (lib.unique cfg.users) (_: {
      extraGroups = [ "seat" "video" "audio" "render" ];
    });

    environment.systemPackages = (with pkgs; [
      adwaita-icon-theme
      brightnessctl
      fnott
      foot
      fuzzel
      grim
      imv
      libnotify
      pamixer
      slurp
      swaybg
      waybar
      wl-clipboard
    ]) ++ lib.optionals cfg.enableScreenLock (with pkgs; [ hypridle hyprlock ])
       ++ [ kikkoHyprlandCli ] ++ cfg.extraPackages;
  };
}
