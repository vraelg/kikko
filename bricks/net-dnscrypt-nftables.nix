# bricks/net-dnscrypt-nftables.nix
/**
  Standalone Kikko utility brick: hardened Host networking with local encrypted
  DNS (`dnscrypt-proxy` on `127.0.0.1:53`, fail-closed direct port-53 egress
  block), NTS-authenticated client-only `chrony` NTP (`port 0`, `cmdport 0`),
  minimal default-deny `nftables` firewall with loopback anti-spoofing (pure
  Nix — zero external template engine), optional IPv6 disable, and
  `systemd.network.links` Ethernet MAC randomization preserving NIC names.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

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
  # --- config.h ---
  defaults = {
    enable            = true;  # Enable dnscrypt-proxy (127.0.0.1:53), NTS chrony, and default-deny nftables
    disableIpv6       = true;  # Disable IPv6 networking stack and block IPv6 DNS responses in dnscrypt-proxy
    dnscryptUid       = 391;   # Static system UID/GID pinned for dnscrypt-proxy fail-closed DNS egress filter
    blockDirectDns    = true;  # Reject non-loopback outbound TCP/UDP port 53 & DoT/DoQ 853 from non-dnscrypt UIDs
    dnscryptForceTcp           = true;  # Force upstream DNSCrypt/DoH queries over TCP
    dnscryptCache              = false; # Enable in-memory DNS response cache inside dnscrypt-proxy
    dnscryptBootstrapResolvers = [ "9.9.9.9:53" "1.1.1.1:53" ]; # Plaintext bootstrap resolvers for initial server-list fetch
    dnscryptServerNames        = [];    # Optional explicit upstream resolver allowlist (empty = all DNSSEC/nolog/nofilter)
    randomizeEtherMac          = true;  # Randomize wired Ethernet MAC addresses while preserving predictable NIC names
    allowedTcpPorts   = [];    # Inbound TCP ports explicitly permitted on Host input chain
    allowedUdpPorts   = [];    # Inbound UDP ports explicitly permitted on Host input chain
    extraInputRules   = "";    # Optional raw nftables statements appended to chain input
    extraForwardRules = "";    # Optional raw nftables statements appended to chain forward
    extraOutputRules  = "";    # Optional raw nftables statements appended to chain output
  };
  # --- /config.h ---

  cfg   = config.kikko.bricks.netDnscryptNftables;
  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };

  tcpPortRule = lib.optionalString (cfg.allowedTcpPorts != [])
    "tcp dport { ${lib.concatMapStringsSep ", " toString cfg.allowedTcpPorts} } ct state new accept";
  udpPortRule = lib.optionalString (cfg.allowedUdpPorts != [])
    "udp dport { ${lib.concatMapStringsSep ", " toString cfg.allowedUdpPorts} } ct state new accept";
in
{
  options.kikko.bricks.netDnscryptNftables = {
    enable            = mkOpt lib.types.bool                  "enable"            "Enable dnscrypt-proxy (127.0.0.1:53), NTS chrony, and default-deny nftables.";
    disableIpv6       = mkOpt lib.types.bool                  "disableIpv6"       "Disable IPv6 networking stack and block IPv6 DNS responses in dnscrypt-proxy.";
    dnscryptUid       = mkOpt lib.types.int                   "dnscryptUid"       "Static system UID/GID pinned for `dnscrypt-proxy` (`1..999`, `!= 300/301`) so `nftables` can enforce fail-closed direct DNS egress blocking.";
    blockDirectDns    = mkOpt lib.types.bool                  "blockDirectDns"    "Reject non-loopback direct outbound TCP/UDP port 53 from all UIDs except `dnscrypt-proxy` (`dnscryptUid`).";
    dnscryptForceTcp           = mkOpt lib.types.bool                    "dnscryptForceTcp"           "Force upstream DNSCrypt/DoH queries over TCP.";
    dnscryptCache              = mkOpt lib.types.bool                    "dnscryptCache"              "Enable in-memory DNS response cache inside dnscrypt-proxy.";
    dnscryptBootstrapResolvers = mkOpt (lib.types.listOf lib.types.str)  "dnscryptBootstrapResolvers" "Bootstrap resolver `host:port` list for initial `dnscrypt-proxy` server-list fetch.";
    dnscryptServerNames        = mkOpt (lib.types.listOf lib.types.str)  "dnscryptServerNames"        "Optional explicit upstream `server_names` allowlist (empty selects any DNSSEC/nolog/nofilter resolver).";
    randomizeEtherMac          = mkOpt lib.types.bool                    "randomizeEtherMac"          "Randomize wired Ethernet MAC addresses via `systemd.network.links` while preserving predictable NIC names.";
    allowedTcpPorts   = mkOpt (lib.types.listOf lib.types.port) "allowedTcpPorts" "Inbound TCP ports explicitly permitted on the Host `input` chain.";
    allowedUdpPorts   = mkOpt (lib.types.listOf lib.types.port) "allowedUdpPorts" "Inbound UDP ports explicitly permitted on the Host `input` chain.";
    extraInputRules   = mkOpt lib.types.lines                 "extraInputRules"   "Optional raw nftables statements appended to `chain input`.";
    extraForwardRules = mkOpt lib.types.lines                 "extraForwardRules" "Optional raw nftables statements appended to `chain forward`.";
    extraOutputRules  = mkOpt lib.types.lines                 "extraOutputRules"  "Optional raw nftables statements appended to `chain output`.";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.dnscryptUid > 0 && cfg.dnscryptUid < 1000 && cfg.dnscryptUid != 300 && cfg.dnscryptUid != 301;
        message   = "kikko.bricks.netDnscryptNftables.dnscryptUid must be a system UID in 1..999 (excluding 300 proc and 301 qemu-libvirtd).";
      }
    ];

    networking = {
      enableIPv6  = lib.mkDefault (!cfg.disableIpv6);
      nameservers = [ "127.0.0.1" ] ++ lib.optional (!cfg.disableIpv6) "::1";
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
              iifname != "lo" ip saddr 127.0.0.0/8 drop
          ${lib.optionalString (!cfg.disableIpv6) ''
              iifname != "lo" ip6 saddr ::1/128 drop
          ''}
              ct state invalid drop
              ct state established,related accept
              ip protocol icmp icmp type { destination-unreachable, time-exceeded } accept
          ${lib.optionalString (!cfg.disableIpv6) ''
              ip6 nexthdr icmpv6 icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept
              ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept
          ''}
          ${lib.optionalString (tcpPortRule != "") "              ${tcpPortRule}"}
          ${lib.optionalString (udpPortRule != "") "              ${udpPortRule}"}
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
          ${lib.optionalString cfg.disableIpv6 ''
              meta nfproto ipv6 drop
          ''}
          ${lib.optionalString cfg.blockDirectDns ''
              oifname != "lo" meta skuid != ${toString cfg.dnscryptUid} meta l4proto { tcp, udp } th dport { 53, 853 } reject
          ''}
          ${cfg.extraOutputRules}
            }
          '';
        };
      };
    };

    services.resolved.enable  = lib.mkDefault false;
    services.timesyncd.enable = false;
    services.chrony = {
      enable    = true;
      enableNTS = true;
      servers = lib.mkDefault [
        "time.cloudflare.com"
        "nts.netnod.se"
        "ptbtime1.ptb.de"
        "virginia.time.system76.com"
      ];
      makestep = {
        enable    = true;
        threshold = 1.0;
        limit     = 3;
      };
      extraConfig = ''
        port 0
        cmdport 0
      '';
      extraFlags = lib.optional cfg.disableIpv6 "-4";
    };

    users.groups.dnscrypt-proxy = lib.mkIf cfg.blockDirectDns { gid = cfg.dnscryptUid; };
    users.users.dnscrypt-proxy = lib.mkIf cfg.blockDirectDns {
      isSystemUser = true;
      uid          = cfg.dnscryptUid;
      group        = "dnscrypt-proxy";
      description  = "Pinned static UID for dnscrypt-proxy fail-closed DNS egress filtering";
    };

    services.dnscrypt-proxy = {
      enable   = true;
      settings = {
        listen_addresses            = [ "127.0.0.1:53" ] ++ lib.optional (!cfg.disableIpv6) "[::1]:53";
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
        bootstrap_resolvers         = cfg.dnscryptBootstrapResolvers;
        cache                       = cfg.dnscryptCache;
        block_ipv6                  = cfg.disableIpv6;
        skip_incompatible           = true;
      } // lib.optionalAttrs (cfg.dnscryptServerNames != []) {
        server_names = cfg.dnscryptServerNames;
      };
    };

    systemd.services.dnscrypt-proxy.serviceConfig = lib.mkIf cfg.blockDirectDns {
      DynamicUser = lib.mkForce false;
      User        = "dnscrypt-proxy";
      Group       = "dnscrypt-proxy";
    };

    systemd.network.links."10-kikko-ether-mac" = lib.mkIf cfg.randomizeEtherMac {
      matchConfig = {
        Type = "ether";
        Kind = "!*";
      };
      linkConfig = {
        NamePolicy             = "keep kernel database onboard slot path";
        AlternativeNamesPolicy = "database onboard slot path";
        MACAddressPolicy       = "random";
      };
    };
  };
}
