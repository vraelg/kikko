# bricks/polkit-ban.nix
/**
  Standalone Kikko utility brick: disable Polkit and ban `-polkit-` from the
  NixOS runtime system closure at build time.

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.nixosModules.polkit-ban` or copy this single file straight
  into your own NixOS repository.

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
  cfg = config.kikko.bricks.polkitBan;
in
{
  options.kikko.bricks.polkitBan = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Disable security.polkit and forbid `-polkit-` store paths in the runtime system closure.";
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
