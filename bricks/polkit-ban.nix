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
    security.polkit.enable              = lib.mkForce false;
    system.forbiddenDependenciesRegexes = [ "-polkit-" ];

    assertions = [
      {
        assertion = !config.security.polkit.enable;
        message   = "kikko.bricks.polkitBan: security.polkit.enable must remain false.";
      }
    ];
  };
}
