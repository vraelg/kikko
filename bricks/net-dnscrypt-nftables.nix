# bricks/net-dnscrypt-nftables.nix
/**
  Standalone Kikko utility brick: hardened Host networking with local encrypted
  DNS (`dnscrypt-proxy` on `127.0.0.1:53`), NTS-authenticated `chrony` NTP,
  minimal default-deny `nftables` firewall (pure Nix — zero external template
  engine), optional IPv6 disable, and udev Ethernet MAC randomization.

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.nixosModules.net-dnscrypt-nftables` or copy this single file
  straight into your own NixOS repository.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.net-dnscrypt-nftables ];
  kikko.bricks.netDnscryptNftables.allowedTcpPorts = [ 22 ];
  ```
*/
{ config, lib, ... }:
let
  cfg = config.kikko.bricks.netDnscryptNftables;
  tcpPortRules = lib.concatMapStringsSep "\n" (p:
    "        tcp dport ${toString p} ct state new accept"
  ) cfg.allowedTcpPorts;
  udpPortRules = lib.concatMapStringsSep "\n" (p:
    "        udp dport ${toString p} ct state new accept"
  ) cfg.allowedUdpPorts;
in
{
  options.kikko.bricks.netDnscryptNftables = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Enable dnscrypt-proxy (127.0.0.1:53), NTS chrony, and default-deny nftables.";
    };
    disableIpv6 = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Disable IPv6 networking stack and block IPv6 DNS responses in dnscrypt-proxy.";
    };
    dnscryptForceTcp = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Force upstream DNSCrypt/DoH queries over TCP.";
    };
    dnscryptCache = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Enable in-memory DNS response cache inside dnscrypt-proxy.";
    };
    randomizeEtherMac = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Randomize wired Ethernet MAC addresses via systemd-udevd `.link` policy.";
    };
    allowedTcpPorts = lib.mkOption {
      type        = lib.types.listOf lib.types.port;
      default     = [];
      description = "Inbound TCP ports explicitly permitted on the Host `input` chain.";
    };
    allowedUdpPorts = lib.mkOption {
      type        = lib.types.listOf lib.types.port;
      default     = [];
      description = "Inbound UDP ports explicitly permitted on the Host `input` chain.";
    };
    extraInputRules = lib.mkOption {
      type        = lib.types.lines;
      default     = "";
      description = "Optional raw nftables statements appended to `chain input`.";
    };
    extraForwardRules = lib.mkOption {
      type        = lib.types.lines;
      default     = "";
      description = "Optional raw nftables statements appended to `chain forward`.";
    };
    extraOutputRules = lib.mkOption {
      type        = lib.types.lines;
      default     = "";
      description = "Optional raw nftables statements appended to `chain output`.";
    };
  };

  config = lib.mkIf cfg.enable {
    networking = {
      enableIPv6  = !cfg.disableIpv6;
      nameservers = [ "127.0.0.1" ];
      resolvconf = {
        useLocalResolver      = true;
        dnsExtensionMechanism = true;
        extraConfig = ''
          name_servers_append=
          private_interfaces='*'
        '';
      };

      firewall.enable = false;
      nftables = {
        enable       = true;
        checkRuleset = lib.mkDefault true;
        tables.kikko_filter = {
          family  = "inet";
          content = ''
            chain input {
              type filter hook input priority filter; policy drop;
              iifname "lo" accept
              ct state invalid drop
              ct state established,related accept
              ip protocol icmp icmp type { echo-reply, destination-unreachable, time-exceeded } accept
          ${lib.optionalString (!cfg.disableIpv6) ''
              ip6 nexthdr icmpv6 icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept
          ''}
          ${tcpPortRules}
          ${udpPortRules}
          ${cfg.extraInputRules}
            }

            chain forward {
              type filter hook forward priority filter; policy drop;
              ct state invalid drop
          ${cfg.extraForwardRules}
            }

            chain output {
              type filter hook output priority filter; policy accept;
              ct state invalid drop
          ${cfg.extraOutputRules}
            }
          '';
        };
      };
    };

    services.timesyncd.enable = false;
    services.chrony = {
      enable    = true;
      enableNTS = true;
      servers = [
        "time.cloudflare.com"
        "nts.netnod.se"
        "ptbtime1.ptb.de"
        "virginia.time.system76.com"
      ];
      initstepslew.enabled = false;
      extraConfig          = "makestep 1.0 3";
      extraFlags           = lib.optional cfg.disableIpv6 "-4";
    };

    services.dnscrypt-proxy = {
      enable   = true;
      settings = {
        listen_addresses            = [ "127.0.0.1:53" ];
        ipv4_servers                = true;
        ipv6_servers                = !cfg.disableIpv6;
        dnscrypt_servers            = true;
        doh_servers                 = true;
        require_dnssec              = true;
        require_nolog               = true;
        require_nofilter            = true;
        force_tcp                   = cfg.dnscryptForceTcp;
        dnscrypt_ephemeral_keys     = true;
        tls_disable_session_tickets = true;
        ignore_system_dns           = true;
        bootstrap_resolvers         = [ "9.9.9.9:53" "1.1.1.1:53" ];
        cache                       = cfg.dnscryptCache;
        block_ipv6                  = cfg.disableIpv6;
        skip_incompatible           = true;
      };
    };

    environment.etc = lib.optionalAttrs cfg.randomizeEtherMac {
      "systemd/network/10-kikko-ether-mac.link".text = ''
        [Match]
        Type=ether

        [Link]
        MACAddressPolicy=random
      '';
    };
  };
}
