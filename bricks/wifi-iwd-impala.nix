# bricks/wifi-iwd-impala.nix
/**
  Standalone Kikko utility brick: Polkit-free Omarchy-style Wi-Fi stack using
  `iwd` + `impala` TUI + `dhcpcd` + a least-privilege `kikko-wifi` D-Bus group
  so non-`wheel` desktop users can manage Wi-Fi without `sudo` or Polkit.

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.nixosModules.wifi-iwd-impala` or copy this single file
  straight into your own NixOS repository.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.wifi-iwd-impala ];
  kikko.bricks.wifiIwdImpala.users = [ "admin" ];
  ```
*/
{ config, lib, pkgs, ... }:
let
  cfg = config.kikko.bricks.wifiIwdImpala;
  iwdDbusPolicyPkg = pkgs.writeTextDir "share/dbus-1/system.d/90-kikko-iwd.conf" ''
    <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
      "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
    <busconfig>
      <policy group="${cfg.group}">
        <allow send_destination="net.connman.iwd"/>
      </policy>
    </busconfig>
  '';
in
{
  options.kikko.bricks.wifiIwdImpala = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Enable Polkit-free iwd + impala Wi-Fi stack with hardened dhcpcd.";
    };
    group = lib.mkOption {
      type        = lib.types.str;
      default     = "kikko-wifi";
      description = "Least-privilege POSIX group granted D-Bus access to `net.connman.iwd`.";
    };
    users = lib.mkOption {
      type        = lib.types.listOf lib.types.str;
      default     = [];
      description = "Usernames automatically added to `kikko.bricks.wifiIwdImpala.group`.";
    };
    randomizeMac = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Randomize per-SSID Wi-Fi MAC addresses via `iwd` `AddressRandomization = network`.";
    };
    installImpala = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Install the `impala` terminal Wi-Fi TUI alongside `iwctl` and `iw`.";
    };
    enableDhcpcd = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Run hardened `dhcpcd` (`nohook resolv.conf`, `anonymous`) as the single DHCP client.";
    };
    disableIpv6 = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Pass `ipv4only` / `noipv6` / `noipv6rs` to `dhcpcd`.";
    };
  };

  config = lib.mkIf cfg.enable {
    networking.wireless.enable = false;
    networking.wireless.iwd = {
      enable = true;
      settings = {
        General = {
          EnableNetworkConfiguration = !cfg.enableDhcpcd;
        } // lib.optionalAttrs cfg.randomizeMac {
          AddressRandomization      = "network";
          AddressRandomizationRange = "nic";
        };
        Settings.AutoConnect = true;
      };
    };

    networking.dhcpcd = lib.mkIf cfg.enableDhcpcd {
      enable = true;
      IPv6rs = !cfg.disableIpv6;
      extraConfig = ''
        noarp
        nohook resolv.conf
        nooption host_name
        anonymous
      '' + lib.optionalString cfg.disableIpv6 ''
        ipv4only
        noipv6
        noipv6rs
      '';
    };

    users.groups.${cfg.group} = {};
    users.users = lib.genAttrs cfg.users (_: {
      extraGroups = [ cfg.group ];
    });

    services.dbus.packages = [ iwdDbusPolicyPkg ];

    environment.systemPackages =
      [ pkgs.iw pkgs.iwd ]
      ++ lib.optional cfg.installImpala pkgs.impala
      ++ lib.optional cfg.enableDhcpcd pkgs.dhcpcd;
  };
}
