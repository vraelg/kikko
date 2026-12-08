# bricks/desktop-hyprland-seatd.nix
/**
  Standalone Kikko utility brick: Polkit-free monochrome Wayland desktop
  plumbing (`seatd` + `Hyprland` without UWSM or display manager + `PipeWire`
  with `rtkit` off by default + `xdg-desktop-portal-hyprland` + lean terminal,
  launcher, bar, and lockscreen utilities).

  Zero custom DSL, zero `specialArgs`, zero Hjem requirement, zero coupling to
  any other Kikko file. Import as `kikko.nixosModules.desktop-hyprland-seatd`
  or copy this single file straight into your own NixOS repository.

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
  cfg = config.kikko.bricks.desktopHyprlandSeatd;
in
{
  options.kikko.bricks.desktopHyprlandSeatd = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Enable Polkit-free seatd + Hyprland + PipeWire desktop baseline (launch from TTY with `Hyprland`).";
    };
    users = lib.mkOption {
      type        = lib.types.listOf lib.types.str;
      default     = [];
      description = "Desktop users granted `seat`, `video`, `audio`, and `render` groups (never `input`).";
    };
    enableXwayland = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Enable rootless XWayland bridge inside Hyprland.";
    };
    enablePipewire = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Enable PipeWire + WirePlumber user audio plumbing (Polkit-free when `enableRtkit = false`).";
    };
    enableRtkit = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Enable RealtimeKit (`security.rtkit.enable`); requires Polkit (`false` keeps desktop Polkit-free).";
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

    xdg.portal = {
      enable = true;
      extraPortals = [
        pkgs.xdg-desktop-portal-hyprland
        pkgs.xdg-desktop-portal-gtk
      ];
      config.common = {
        default                                 = [ "hyprland" ];
        "org.freedesktop.impl.portal.FileChooser" = [ "gtk" ];
      };
    };

    environment.sessionVariables = {
      LIBSEAT_BACKEND     = "seatd";
      NIXOS_OZONE_WL      = "1";
      XDG_SESSION_TYPE    = "wayland";
      XDG_CURRENT_DESKTOP = "Hyprland";
    };

    users.users = lib.genAttrs cfg.users (_: {
      extraGroups = [ "seat" "video" "audio" "render" ];
    });

    environment.systemPackages = (with pkgs; [
      brightnessctl
      fnott
      foot
      fuzzel
      grim
      hypridle
      hyprlock
      imv
      pamixer
      seatd
      slurp
      swaybg
      waybar
      wl-clipboard
    ]) ++ cfg.extraPackages;
  };
}
