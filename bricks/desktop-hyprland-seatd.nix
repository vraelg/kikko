# bricks/desktop-hyprland-seatd.nix
/**
  Standalone Kikko utility brick: Polkit-free Wayland desktop plumbing
  (`seatd` + `Hyprland` without UWSM or display manager + `PipeWire` with
  `rtkit` off by default + `xdg-desktop-portal` + `hyprlock` PAM + `fnott`
  user notification daemon + coherent typography + `kikko-hyprland` TTY
  session wrapper managing `graphical-session.target`).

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
    enable         = true;  # Enable Polkit-free seatd + Hyprland + PipeWire desktop baseline
    users          = [];    # Desktop users granted seat/video/audio/render groups (never input)
    enableXwayland = false; # Keep bare-metal Host pure Wayland unless rootless XWayland is needed
    enablePipewire = true;  # Enable PipeWire + WirePlumber user audio plumbing
    enableRtkit    = false; # Enable RealtimeKit (requires Polkit; false keeps desktop Polkit-free)
    fontPackages   = [ "ibm-plex" "jetbrains-mono" "noto-fonts-color-emoji" ]; # Nixpkgs font attrs shared with Guests
  };
  # --- /config.h ---

  cfg   = config.kikko.bricks.desktopHyprlandSeatd;
  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };

  # Use `config.programs.hyprland.package` (not bare `pkgs.hyprland`) so disabling
  # XWayland never leaks an XWayland-enabled second Hyprland derivation into the closure.
  hyprlandPkg = config.programs.hyprland.package;

  # Clean TTY session wrapper so bare `withUWSM = false` sessions still propagate
  # WAYLAND_DISPLAY to xdg-desktop-portal and cleanly start/stop graphical-session.target
  # (tearing down fnott and vm-gui-wayland sidecars on compositor exit).
  kikkoHyprlandCli = pkgs.writeShellScriptBin "kikko-hyprland" ''
    set -euo pipefail
    export LIBSEAT_BACKEND="seatd"
    export XDG_SESSION_TYPE="wayland"
    export XDG_CURRENT_DESKTOP="Hyprland"
    trap '${pkgs.systemd}/bin/systemctl --user stop graphical-session.target 2>/dev/null || true' EXIT INT TERM
    ${hyprlandPkg}/bin/Hyprland "$@" &
    HPID="$!"
    XDG_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    for _ in $(${pkgs.coreutils}/bin/seq 1 100); do
      if ! kill -0 "$HPID" 2>/dev/null; then
        break
      fi
      for cand in "$XDG_DIR"/wayland-[0-9]*; do
        if [ -S "$cand" ]; then
          export WAYLAND_DISPLAY="$(${pkgs.coreutils}/bin/basename "$cand")"
          ${pkgs.dbus}/bin/dbus-update-activation-environment --systemd WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE XDG_RUNTIME_DIR 2>/dev/null || true
          ${pkgs.systemd}/bin/systemctl --user start graphical-session.target 2>/dev/null || true
          break 2
        fi
      done
      ${pkgs.coreutils}/bin/sleep 0.1
    done
    wait "$HPID"
  '';
in
{
  options.kikko.bricks.desktopHyprlandSeatd = {
    enable         = mkOpt lib.types.bool                   "enable"         "Enable Polkit-free seatd + Hyprland + PipeWire desktop baseline (launch from TTY with `kikko-hyprland`).";
    users          = mkOpt (lib.types.listOf lib.types.str) "users"          "Desktop users granted `seat`, `video`, `audio`, and `render` groups (never `input`).";
    enableXwayland = mkOpt lib.types.bool                   "enableXwayland" "Enable rootless XWayland bridge inside Hyprland (`false` keeps bare-metal Host pure Wayland).";
    enablePipewire = mkOpt lib.types.bool                   "enablePipewire" "Enable PipeWire + WirePlumber user audio plumbing (Polkit-free when `enableRtkit = false`).";
    enableRtkit    = mkOpt lib.types.bool                   "enableRtkit"    "Enable RealtimeKit (`security.rtkit.enable`); requires Polkit (`false` keeps desktop Polkit-free).";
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
    security.pam.services.hyprlock = {};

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
      hypridle
      hyprlock
      imv
      libnotify
      pamixer
      slurp
      swaybg
      waybar
      wl-clipboard
    ]) ++ [ kikkoHyprlandCli ] ++ cfg.extraPackages;
  };
}
