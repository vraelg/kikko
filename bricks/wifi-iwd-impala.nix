# bricks/wifi-iwd-impala.nix
/**
  Standalone Kikko utility brick: Polkit-free Wi-Fi stack using `iwd` (full
  per-SSID MAC randomization) + `impala` TUI + hardened `dhcpcd` (skips RFC 5227
  IPv4 ARP conflict probing, no hostname leak, no rogue NTP hooks) + a least-privilege
  `kikko-wifi` D-Bus group so non-`wheel` desktop users can manage Wi-Fi without
  `sudo` or Polkit.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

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
  # --- config.h ---
  defaults = {
    enable        = true;         # Enable Polkit-free iwd + impala Wi-Fi stack with hardened dhcpcd
    group         = "kikko-wifi"; # Least-privilege POSIX group granted D-Bus access to net.connman.iwd
    users         = [];           # Usernames automatically added to group
    randomizeMac  = true;         # Randomize full per-SSID Wi-Fi MAC addresses (AddressRandomizationRange = full)
    installImpala = true;         # Install impala terminal Wi-Fi TUI alongside iwctl and iw
    enableDhcpcd  = true;         # Run hardened dhcpcd (wait = background, setHostname = false, anonymous)
    ignoreDhcpDns = null;         # null = follow config.networking.resolvconf.useLocalResolver (true/false overrides)
    disableIpv6   = null;         # null = follow !config.networking.enableIPv6 (true/false overrides)
  };
  # --- /config.h ---

  cfg              = config.kikko.bricks.wifiIwdImpala;
  mkOpt            = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };
  effIgnoreDhcpDns = if cfg.ignoreDhcpDns != null then cfg.ignoreDhcpDns else config.networking.resolvconf.useLocalResolver;
  effDisableIpv6   = if cfg.disableIpv6   != null then cfg.disableIpv6   else !config.networking.enableIPv6;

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
    enable        = mkOpt lib.types.bool                     "enable"        "Enable Polkit-free iwd + impala Wi-Fi stack with hardened dhcpcd.";
    group         = mkOpt lib.types.str                      "group"         "Least-privilege POSIX group granted D-Bus access to `net.connman.iwd`.";
    users         = mkOpt (lib.types.listOf lib.types.str)   "users"         "Usernames automatically added to `kikko.bricks.wifiIwdImpala.group`.";
    randomizeMac  = mkOpt lib.types.bool                     "randomizeMac"  "Randomize full per-SSID Wi-Fi MAC addresses via `iwd` (`AddressRandomization = network`, `AddressRandomizationRange = full`).";
    installImpala = mkOpt lib.types.bool                     "installImpala" "Install the `impala` terminal Wi-Fi TUI alongside `iwctl` and `iw`.";
    enableDhcpcd  = mkOpt lib.types.bool                     "enableDhcpcd"  "Run hardened `dhcpcd` (`wait = background`, `setHostname = false`, `anonymous`, no NTP hook) as the single DHCP client.";
    ignoreDhcpDns = mkOpt (lib.types.nullOr lib.types.bool)  "ignoreDhcpDns" "Pass `nohook resolv.conf` to `dhcpcd`; `null` auto-enables when a local resolver (`dnscrypt-proxy`) is configured.";
    disableIpv6   = mkOpt (lib.types.nullOr lib.types.bool)  "disableIpv6"   "Disable IPv6 in `iwd` and `dhcpcd`; `null` follows `!config.networking.enableIPv6`.";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.match "[a-z_][a-z0-9_-]*" cfg.group != null;
        message   = "kikko.bricks.wifiIwdImpala.group must be a valid POSIX group name ([a-z_][a-z0-9_-]*).";
      }
      {
        assertion = !(builtins.elem cfg.group [ "root" "wheel" "users" ]);
        message   = "kikko.bricks.wifiIwdImpala.group must be a dedicated least-privilege group (not root, wheel, or users).";
      }
      {
        assertion = !config.networking.networkmanager.enable;
        message   = "kikko.bricks.wifiIwdImpala conflicts with networking.networkmanager.enable = true.";
      }
    ];

    networking.wireless.enable = false;
    networking.wireless.iwd = {
      enable = true;
      settings = {
        General = {
          EnableNetworkConfiguration = !cfg.enableDhcpcd;
        } // lib.optionalAttrs cfg.randomizeMac {
          AddressRandomization      = "network";
          AddressRandomizationRange = "full";
        };
        Network = {
          EnableIPv6 = !effDisableIpv6;
        } // lib.optionalAttrs (!cfg.enableDhcpcd) {
          NameResolvingService = if effIgnoreDhcpDns then "none" else "resolvconf";
        };
        Settings.AutoConnect = true;
      };
    };

    networking.dhcpcd =
      if cfg.enableDhcpcd then {
        enable      = true;
        wait        = lib.mkDefault "background";
        setHostname = false;
        IPv6rs      = !effDisableIpv6;
        extraConfig = ''
          noarp
          nooption host_name
          nooption ntp_servers
          nohook ntp.conf
          anonymous
        '' + lib.optionalString effIgnoreDhcpDns ''
          nohook resolv.conf
        '' + lib.optionalString effDisableIpv6 ''
          ipv4only
          noipv6
          noipv6rs
        '';
      } else {
        # Keep wired Ethernet DHCP working while preventing dhcpcd from racing iwd on Wi-Fi interfaces.
        denyInterfaces = [ "wl*" ];
      };

    users.groups.${cfg.group} = {};
    users.users = lib.genAttrs (lib.unique cfg.users) (_: {
      extraGroups = [ cfg.group ];
    });

    services.dbus.packages = [ iwdDbusPolicyPkg ];

    environment.systemPackages =
      [ pkgs.iw pkgs.iwd ]
      ++ lib.optional cfg.installImpala pkgs.impala
      ++ lib.optional cfg.enableDhcpcd pkgs.dhcpcd;
  };
}
