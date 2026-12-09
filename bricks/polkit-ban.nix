# bricks/polkit-ban.nix
/**
  Standalone Kikko utility brick: disable Polkit, forbid `-polkit-[0-9]` store
  paths from the NixOS runtime closure at build time, and fail fast at eval time
  if a Polkit-dependent subsystem (`rtkit`, `udisks2`) is enabled.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.polkit-ban ];
  ```
*/
{ config, lib, ... }:
let
  # --- config.h ---
  defaults = {
    enable = true; # Disable security.polkit and ban `-polkit-[0-9]` from runtime closure
  };
  # --- /config.h ---

  cfg = config.kikko.bricks.polkitBan;
in
{
  options.kikko.bricks.polkitBan = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = defaults.enable;
      description = "Disable security.polkit and forbid `-polkit-[0-9]` store paths in the runtime system closure.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Beat upstream modules like `programs.hyprland` that unconditionally set `security.polkit.enable = true`
    # even when running under `seatd` (`LIBSEAT_BACKEND=seatd`).
    security.polkit.enable              = lib.mkForce false;
    system.forbiddenDependenciesRegexes = [ "-polkit-[0-9]" ];

    assertions = [
      {
        assertion = !config.security.rtkit.enable;
        message   = "kikko.bricks.polkitBan: security.rtkit.enable requires Polkit; disable rtkit or remove polkit-ban.";
      }
      {
        assertion = !config.services.udisks2.enable;
        message   = "kikko.bricks.polkitBan: services.udisks2.enable requires Polkit; disable udisks2 or remove polkit-ban.";
      }
    ];
  };
}
