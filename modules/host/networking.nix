# modules/host/networking.nix
# =============================================================================
# Kikko Hardened Host Networking, DNSCrypt-Proxy, Chrony & Two-Unit SSH Airlock
# =============================================================================
/**
  Constructs Kikko's hardened Host networking stack: selectable Wi-Fi/link backend
  (`wpa_supplicant` + `dhcpcd` default, Polkit-free Omarchy-style `iwd` + `impala`
  + `dhcpcd`, or opt-in Polkit-backed `networkmanager` with `dns = "none"`),
  `nftables` firewall (`table inet filter`) + Netlink `kikko-sys-cli --mode=nft-sync`
  hook, `chrony` Anycast NTP, `dnscrypt-proxy` (with a declarative
  `/etc/dnscrypt-proxy/kikko-base.toml` reference file for `kikko-wg-server-up`),
  and the mutually exclusive two-unit `sshd.service` (native `services.openssh`) /
  `sshd-sftp.service` (`pkgs.writeText`) airlock.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, kikkoVars
, pamCfg
, renderedEtcDir
, hostName
, sshAutoStart
}:

let
  sshPort             = kikkoVars.sshPort or 22;
  sshPasswordAuth     = kikkoVars.sshPasswordAuth or false;
  disableIpv6         = kikkoVars.disableIpv6 or true;
  airgapHost          = kikkoVars.airgap or false;
  randomizeMac        = kikkoVars.randomizeMac or true;
  hostCfg             = kikkoVars.host or {};
  networkBackend      = hostCfg.networkBackend or "wpa_supplicant";
  useNetworkManager   = (networkBackend == "networkmanager") && !airgapHost;
  dnscryptCache       = hostCfg.dnscryptCache or false;
  dnscryptForceTcp    = hostCfg.dnscryptForceTcp or true;
  effectiveEnableWifi = (kikkoVars.enableWifi or true) && !airgapHost;
  adminUser           = kikkoVars.adminUser or "admin";
  sftpUser            = kikkoVars.sftpUser or "sftp";
  sftpChrootDir       = kikkoVars.sftpChrootDir or "/var/lib/sftp";
  isPhase1            = ((kikkoVars.bootstrap or {}).phase or "full") == "phase1";

  /**
    Build-time filtered `/etc/ssh/moduli` derivation retaining strictly DH primes
    with bit length `> 4095` (>= 4096 bits; Voidvault `/etc/ssh/moduli` parity),
    installed via `services.openssh.moduliFile` as defense-in-depth alongside
    `KexAlgorithms` restricting key exchange to modern PQ/ECDH/group16/group18.

    # Type

    ```nix
    Derivation
    ```
  */
  filteredSshModuli = pkgs.runCommand "kikko-ssh-moduli" {} ''
    ${pkgs.gawk}/bin/awk '$5 > 4095' "${pkgs.openssh}/etc/ssh/moduli" > "$out"
    test -s "$out"
  '';

  /**
    Netlink `kikko-sys-cli` (raw `AF_NETLINK` `NETLINK_NETFILTER` Rust TLV codec)
    command synchronizing declarative `sshd.service` / `sshd-sftp.service` lifecycle
    events and `nftables.service` reloads with the dynamic `inet filter` airlock sets
    (zero external C libs and zero `nft` shell wrappers).

    # Type

    ```nix
    String
    ```
  */
  kikkoNftSyncCmd =
    if isPhase1 then
      "${pkgs.coreutils}/bin/true"
    else
      "${pkgs.kikko-ipc-helpers}/bin/kikko-sys-cli --multicall=kikko-ctl --mode=nft-sync";

  /**
    Native Nix-generated `/etc/ssh/sshd_config_sftp` derivation for the mutually
    exclusive strict chrooted SFTP-only dropbox daemon (`sshd-sftp.service`),
    rejecting `adminUser`, TTYs, port forwarding, and PAM sessions.

    # Type

    ```nix
    Derivation
    ```
  */
  sshdConfigSftpFile = pkgs.writeText "sshd_config_sftp" ''
    # Strict Chrooted SFTP-Only Dropbox Airlock (`sshd-sftp.service`)
    Port ${toString sshPort}
    AddressFamily ${if disableIpv6 then "inet" else "any"}
    ListenAddress 0.0.0.0
    ${lib.optionalString (!disableIpv6) "ListenAddress ::"}

    HostKey /etc/ssh/ssh_host_ed25519_key
    HostKey /etc/ssh/ssh_host_rsa_key

    KexAlgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512
    Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com
    MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com

    LoginGraceTime 2m
    PermitRootLogin no
    MaxAuthTries 3
    MaxSessions 2
    MaxStartups 10:30:100
    PubkeyAuthentication yes
    PasswordAuthentication ${if sshPasswordAuth then "yes" else "no"}
    PermitEmptyPasswords no
    KbdInteractiveAuthentication no
    UsePAM no

    AuthorizedKeysFile %h/.ssh/authorized_keys /etc/ssh/authorized_keys.d/%u

    Compression no
    VersionAddendum none
    AllowAgentForwarding no
    AllowTcpForwarding no
    GatewayPorts no
    X11Forwarding no
    PermitTunnel no
    PermitTTY no
    PermitUserRC no
    PrintMotd no

    ClientAliveInterval 300
    ClientAliveCountMax 2
    TCPKeepAlive no

    AllowUsers ${sftpUser}
    Subsystem sftp internal-sftp
    ChrootDirectory ${sftpChrootDir}
    ForceCommand internal-sftp -d /upload -P symlink,hardlink,rmdir,remove,rename,posix-rename

    Match User ${sftpUser}
      ChrootDirectory ${sftpChrootDir}
      ForceCommand internal-sftp -d /upload -P symlink,hardlink,rmdir,remove,rename,posix-rename
      PermitUserRC no
      AllowTcpForwarding no
      AllowAgentForwarding no
      X11Forwarding no
      PermitTunnel no
      PermitTTY no
  '';

  /**
    Declarative `dnscrypt-proxy` settings shared between `services.dnscrypt-proxy.settings`
    and `/etc/dnscrypt-proxy/kikko-base.toml` (consumed directly by `kikko-wg-server-up`
    without scraping `systemctl cat dnscrypt-proxy.service`).

    # Type

    ```nix
    AttrSet
    ```
  */
  dnscryptProxySettings = {
    listen_addresses = [ "127.0.0.1:53" ];
    ipv4_servers = true;
    ipv6_servers = !disableIpv6;
    dnscrypt_servers = true;
    doh_servers = true;
    require_dnssec = true;
    require_nolog = true;
    require_nofilter = true;
    force_tcp = dnscryptForceTcp;
    dnscrypt_ephemeral_keys = true;
    tls_disable_session_tickets = true;
    ignore_system_dns = true;
    bootstrap_resolvers = [ "9.9.9.9:53" "1.1.1.1:53" ];
    netprobe_address = "9.9.9.9:53";
    netprobe_timeout = 420;
    cache = dnscryptCache;
    block_ipv6 = disableIpv6;
    skip_incompatible = true;
    sources.public-resolvers = {
      urls = [
        "https://raw.githubusercontent.com/DNSCrypt/dnscrypt-resolvers/master/v3/public-resolvers.md"
        "https://download.dnscrypt.info/resolvers-list/v3/public-resolvers.md"
      ];
      cache_file = "/var/lib/dnscrypt-proxy/public-resolvers.md";
      minisign_key = "RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3";
    };
  };

  /**
    Immutable TOML store derivation for `dnscryptProxySettings` exposed at
    `/etc/dnscrypt-proxy/kikko-base.toml` so `kikko-wg-server-up` derives temporary
    WireGuard listener overrides cleanly without unit-file regex scraping.

    # Type

    ```nix
    Derivation
    ```
  */
  dnscryptBaseToml = (pkgs.formats.toml {}).generate "kikko-dnscrypt-base.toml" dnscryptProxySettings;

  /**
    Polkit-free D-Bus policy package granting the least-privilege `kikko-wifi` group
    (`adminUser` + desktop `devUser`, keeping `devUser` out of `wheel`) control over
    `net.connman.iwd` so `impala` and `iwctl` work without `sudo` or Polkit when
    `host.networkBackend = "iwd"`.

    # Type

    ```nix
    Derivation
    ```
  */
  iwdDbusPolicyPkg = pkgs.writeTextDir "share/dbus-1/system.d/90-kikko-iwd.conf" ''
    <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
      "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
    <busconfig>
      <policy group="kikko-wifi">
        <allow send_destination="net.connman.iwd"/>
      </policy>
    </busconfig>
  '';

  networking = {
    inherit hostName;
    enableIPv6 = !disableIpv6;
    usePredictableInterfaceNames = !kikkoVars.enableClassicIfnames;
    networkmanager =
      if useNetworkManager then
        {
          enable = true;
          dns    = "none"; # Keep Kikko's local `dnscrypt-proxy` (`127.0.0.1:53`) authoritative
          wifi = {
            scanRandMacAddress = randomizeMac;
            macAddress         = if randomizeMac then "random" else "preserve";
          };
          ethernet = {
            macAddress = if randomizeMac then "random" else "preserve";
          };
        }
      else
        {
          enable = false;
        };

    nameservers = [ "127.0.0.1" ];
    resolvconf = {
      useLocalResolver = true;
      dnsExtensionMechanism = true;
      extraConfig = ''
        name_servers_append=
        private_interfaces='*'
      '';
    };

    dhcpcd = {
      enable = (!airgapHost) && !useNetworkManager;
      IPv6rs = !disableIpv6;
      extraConfig = ''
        noarp
        nohook resolv.conf
        nooption host_name
        anonymous
      '' + lib.optionalString disableIpv6 ''
        ipv4only
        noipv6
        noipv6rs
      '';
    };

    firewall.enable = false;
    nftables = {
      enable = true;
      checkRuleset = !kikkoVars.enableNftIncludes;
      rulesetFile = "${renderedEtcDir}/nftables.conf";
    };
  }
  // lib.optionalAttrs useNetworkManager {
    modemmanager.enable = lib.mkOverride 900 false;
  }
  // lib.optionalAttrs (networkBackend == "wpa_supplicant") {
    wireless = {
      enable = effectiveEnableWifi;
    } // lib.optionalAttrs effectiveEnableWifi {
      userControlled = true;
      allowAuxiliaryImperativeNetworks = true;
      extraConfig =
        "update_config=1\n"
        + lib.optionalString randomizeMac ''
          mac_addr=1
          preassoc_mac_addr=1
          gas_rand_mac_address=1
        '';
    };
  }
  // lib.optionalAttrs (networkBackend == "iwd") {
    wireless = {
      enable = false;
      iwd = {
        enable = effectiveEnableWifi;
      } // lib.optionalAttrs effectiveEnableWifi {
        settings = {
          General = {
            # Keep Kikko's hardened `dhcpcd` (`nohook resolv.conf`, `anonymous`, `ipv4only`)
            # as the single DHCP client across Ethernet + Wi-Fi so two DHCP clients never race.
            EnableNetworkConfiguration = false;
          } // lib.optionalAttrs randomizeMac {
            AddressRandomization      = "network";
            AddressRandomizationRange = "nic";
          };
          Settings = {
            AutoConnect = true;
          };
        };
      };
    };
  }
  // lib.optionalAttrs (networkBackend == "networkmanager" && airgapHost) {
    wireless.enable = false;
  };

  etcEntries = {
    "nftables.conf".source                  = "${renderedEtcDir}/nftables.conf";
    "nftables/wireguard".source             = "${renderedEtcDir}/nftables/wireguard";
    "dnscrypt-proxy/kikko-base.toml".source = dnscryptBaseToml;
    "ssh/sshd_config_sftp".source           = sshdConfigSftpFile;
  } // lib.optionalAttrs randomizeMac {
    # `systemd-udevd` (`net_setup_link` builtin) applies `.link` files without requiring `systemd-networkd`.
    "systemd/network/10-kikko-ether-mac.link".text = ''
      [Match]
      Type=ether

      [Link]
      MACAddressPolicy=random
    '';
  };

  chronyConfig = {
    enable = !airgapHost;
    enableNTS = true;
    servers = [
      "time.cloudflare.com"
      "nts.netnod.se"
      "ptbtime1.ptb.de"
      "virginia.time.system76.com"
    ];
    initstepslew.enabled = false;
    extraConfig = "makestep 1.0 3";
    extraFlags = lib.optional disableIpv6 "-4";
  };

  dnscryptProxyConfig = {
    enable = !airgapHost;
    settings = dnscryptProxySettings;
  };

  opensshConfig = {
    enable = true;
    startWhenNeeded = false;
    openFirewall = false;
    moduliFile = filteredSshModuli;
    ports = [ sshPort ];
    listenAddresses =
      [ { addr = "0.0.0.0"; port = sshPort; } ]
      ++ lib.optional (!disableIpv6) { addr = "::"; port = sshPort; };
    sftpServerExecutable = "internal-sftp";
    hostKeys = [
      { path = "/etc/ssh/ssh_host_ed25519_key"; type = "ed25519"; }
      { path = "/etc/ssh/ssh_host_rsa_key"; type = "rsa"; bits = 4096; }
    ];
    settings = {
      KexAlgorithms = [
        "sntrup761x25519-sha512@openssh.com"
        "curve25519-sha256"
        "curve25519-sha256@libssh.org"
        "diffie-hellman-group16-sha512"
        "diffie-hellman-group18-sha512"
      ];
      Ciphers = [
        "chacha20-poly1305@openssh.com"
        "aes256-gcm@openssh.com"
        "aes128-gcm@openssh.com"
      ];
      Macs = [
        "hmac-sha2-512-etm@openssh.com"
        "hmac-sha2-256-etm@openssh.com"
        "umac-128-etm@openssh.com"
      ];
      LoginGraceTime = "2m";
      PermitRootLogin = "no";
      MaxAuthTries = 3;
      MaxSessions = 2;
      MaxStartups = "10:30:100";
      PubkeyAuthentication = true;
      PasswordAuthentication = sshPasswordAuth;
      PermitEmptyPasswords = false;
      KbdInteractiveAuthentication = false;
      UsePAM = pamCfg.sshUsePam;
      Compression = false;
      VersionAddendum = "none";
      AllowAgentForwarding = false;
      AllowTcpForwarding = false;
      GatewayPorts = "no";
      X11Forwarding = false;
      PermitTunnel = "no";
      PermitTTY = true;
      PrintMotd = false;
      ClientAliveInterval = 300;
      ClientAliveCountMax = 2;
      TCPKeepAlive = false;
      AllowUsers = [ adminUser sftpUser ];
    };
    extraConfig =
      lib.optionalString (!pamCfg.sshUsePam) ''
        # When PAM is disabled (`pam.sshUsePam = false`), `pam_env.so` does not load `/etc/pam/environment`;
        # inject NixOS wrapper and system paths explicitly so non-interactive SSH commands find binaries cleanly.
        SetEnv PATH=/run/wrappers/bin:/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin
      ''
      + ''
        # Enforce chroot jail and write-only dropbox SFTP command for ${sftpUser}
        Match User ${sftpUser}
          ChrootDirectory ${sftpChrootDir}
          ForceCommand internal-sftp -d /upload -P symlink,hardlink,rmdir,remove,rename,posix-rename
          PermitUserRC no
          AllowTcpForwarding no
          AllowAgentForwarding no
          X11Forwarding no
          PermitTunnel no
          PermitTTY no
      '';
  };

  systemdServices = {
    sshd = {
      after = [ "nftables.service" ];
      conflicts = [ "sshd-sftp.service" ];
      wantedBy = lib.mkForce (lib.optional sshAutoStart "multi-user.target");
      serviceConfig = {
        ExecStartPre  = lib.mkAfter [ "${pkgs.openssh}/bin/sshd -t -f /etc/ssh/sshd_config" ];
        ExecStartPost = "-+${kikkoNftSyncCmd} open";
        ExecStopPost  = "-+${kikkoNftSyncCmd} close";
      };
    };

    sshd-sftp = {
      description = "OpenSSH Daemon (Kikko Strict Chrooted SFTP-Only Dropbox Airlock)";
      wants = [ "sshd-keygen.service" ];
      after = [ "network.target" "nftables.service" "sshd-keygen.service" ];
      conflicts = [ "sshd.service" ];
      wantedBy = [];
      restartTriggers = [ sshdConfigSftpFile ];
      serviceConfig = {
        ExecStartPre  = "${pkgs.openssh}/bin/sshd -t -f /etc/ssh/sshd_config_sftp";
        ExecStart     = "${pkgs.openssh}/bin/sshd -D -f /etc/ssh/sshd_config_sftp";
        ExecReload    = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
        ExecStartPost = "-+${kikkoNftSyncCmd} open";
        ExecStopPost  = "-+${kikkoNftSyncCmd} close";
        KillMode      = "process";
        Restart       = "always";
        RestartPreventExitStatus = 255;
        Type          = "simple";
      };
    };

    nftables = {
      preStart = lib.mkIf kikkoVars.enableNftIncludes ''
        for inc_dir in \
          /etc/nftables/includes/constants \
          /etc/nftables/includes/table \
          /etc/nftables/includes/table/inet/filter/input \
          /etc/nftables/includes/table/inet/filter/forward \
          /etc/nftables/includes/table/inet/filter/output; do
          ${pkgs.coreutils}/bin/install -d -m 0750 -o root -g root "$inc_dir"
        done
      '';
      serviceConfig = {
        ExecStart  = lib.mkAfter [ "-+${kikkoNftSyncCmd} sync" ];
        ExecReload = lib.mkAfter [ "-+${kikkoNftSyncCmd} sync" ];
      };
    };
  } // lib.optionalAttrs (!airgapHost) {
    dnscrypt-proxy = {
      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User        = "dnscrypt-proxy";
        Group       = "dnscrypt-proxy";
      };
    };
  };
in
{
  inherit
    kikkoNftSyncCmd
    sshdConfigSftpFile
    dnscryptProxySettings
    dnscryptBaseToml
    iwdDbusPolicyPkg
    networking
    etcEntries
    chronyConfig
    dnscryptProxyConfig
    opensshConfig
    systemdServices;
}
