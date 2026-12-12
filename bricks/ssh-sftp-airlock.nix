# bricks/ssh-sftp-airlock.nix
/**
  Standalone Kikko utility brick: closed-by-default hardened OpenSSH daemon
  (ML-KEM-768 + sntrup761 hybrid PQ/Curve25519 KEX, AEAD ciphers, `UsePAM no`,
  `DisableForwarding yes`, `PermitUserRC no`, tight timeouts/startups) plus an
  optional mutually exclusive chrooted SFTP-only dropbox unit
  (`sshd-sftp.service`) with systemd sandboxing and `-u 0077` upload umask.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.ssh-sftp-airlock ];
  kikko.bricks.sshSftpAirlock = {
    allowedUsers      = [ "admin" ];
    enableSftpDropbox = true;
  };
  ```
*/
{ config, lib, pkgs, ... }:
let
  # --- config.h ---
  defaults = {
    enable             = true;            # Configure hardened on-demand OpenSSH and optional chrooted SFTP dropbox
    port               = 22;              # TCP listening port for sshd and sshd-sftp
    autoStart          = false;           # Keep sshd.service stopped until manually started
    disableIpv6        = null;            # null = follow !config.networking.enableIPv6 (true/false overrides)
    passwordAuth       = false;           # Permit password auth (false = publickey only)
    allowedUsers       = [];              # AllowUsers allowlist for sshd (set explicitly in production)
    enableSftpDropbox  = false;           # Provision mutually exclusive chrooted SFTP-only sshd-sftp.service
    sftpUser           = "sftp";          # Chrooted SFTP-only POSIX account name
    sftpChrootDir      = "/var/lib/sftp"; # Root-owned chroot directory containing /upload
    sftpAuthorizedKeys = [];              # SSH public keys authorized for sftpUser
  };
  # --- /config.h ---

  cfg            = config.kikko.bricks.sshSftpAirlock;
  mkOpt          = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };
  effDisableIpv6 = if cfg.disableIpv6 != null then cfg.disableIpv6 else !config.networking.enableIPv6;
  validPosixUser = u: builtins.match "[a-z_][a-z0-9_-]*" u != null;

  kexAlgorithms = [
    "mlkem768x25519-sha256"
    "sntrup761x25519-sha512@openssh.com"
    "curve25519-sha256"
    "curve25519-sha256@libssh.org"
    "diffie-hellman-group16-sha512"
    "diffie-hellman-group18-sha512"
  ];
  ciphers = [
    "chacha20-poly1305@openssh.com"
    "aes256-gcm@openssh.com"
    "aes128-gcm@openssh.com"
  ];
  macs = [
    "hmac-sha2-512-etm@openssh.com"
    "hmac-sha2-256-etm@openssh.com"
    "umac-128-etm@openssh.com"
  ];
  listenAddrs     = [ "0.0.0.0" ] ++ lib.optional (!effDisableIpv6) "::";
  opensshAddrs    = [ "0.0.0.0" ] ++ lib.optional (!effDisableIpv6) "[::]";

  sshdConfigSftp = pkgs.writeText "sshd_config_sftp" ''
    Port ${toString cfg.port}
    AddressFamily ${if effDisableIpv6 then "inet" else "any"}
    ${lib.concatMapStringsSep "\n" (a: "ListenAddress ${a}") listenAddrs}

    ${lib.concatMapStringsSep "\n" (k: "HostKey ${k.path}") config.services.openssh.hostKeys}

    KexAlgorithms ${lib.concatStringsSep "," kexAlgorithms}
    Ciphers ${lib.concatStringsSep "," ciphers}
    MACs ${lib.concatStringsSep "," macs}

    AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
    LogLevel VERBOSE
    LoginGraceTime 30
    MaxStartups 10:30:60
    ClientAliveInterval 300
    ClientAliveCountMax 2
    PermitRootLogin no
    MaxAuthTries 3
    MaxSessions 2
    PubkeyAuthentication yes
    PasswordAuthentication no
    AuthenticationMethods publickey
    PermitEmptyPasswords no
    KbdInteractiveAuthentication no
    UsePAM no
    DisableForwarding yes
    PermitUserRC no
    PermitTTY no
    AllowUsers ${cfg.sftpUser}
    Subsystem sftp internal-sftp
    ChrootDirectory ${cfg.sftpChrootDir}
    ForceCommand internal-sftp -u 0077 -d /upload -P symlink,hardlink,rmdir,remove,rename,posix-rename
  '';
in
{
  options.kikko.bricks.sshSftpAirlock = {
    enable             = mkOpt lib.types.bool                     "enable"             "Configure hardened on-demand OpenSSH and optional chrooted SFTP-only dropbox.";
    port               = mkOpt lib.types.port                     "port"               "TCP listening port for sshd and sshd-sftp.";
    autoStart          = mkOpt lib.types.bool                     "autoStart"          "Start `sshd.service` automatically at boot (`false` keeps it closed until `systemctl start sshd`).";
    disableIpv6        = mkOpt (lib.types.nullOr lib.types.bool)  "disableIpv6"        "Bind OpenSSH strictly to IPv4 (`AddressFamily inet`); `null` follows `!config.networking.enableIPv6`.";
    passwordAuth       = mkOpt lib.types.bool                     "passwordAuth"       "Permit password authentication (default `false`: public-key only).";
    allowedUsers       = mkOpt (lib.types.listOf lib.types.str)   "allowedUsers"       "Explicit `AllowUsers` allowlist for `sshd` (empty leaves NixOS default minus `sftpUser` and emits a warning).";
    enableSftpDropbox  = mkOpt lib.types.bool                     "enableSftpDropbox"  "Provision mutually exclusive chrooted SFTP-only user and `sshd-sftp.service`.";
    sftpUser           = mkOpt lib.types.str                      "sftpUser"           "Chrooted SFTP-only account name when `enableSftpDropbox = true`.";
    sftpChrootDir      = mkOpt lib.types.str                      "sftpChrootDir"      "Root-owned chroot directory containing `/upload` when `enableSftpDropbox = true`.";
    sftpAuthorizedKeys = mkOpt (lib.types.listOf lib.types.str)   "sftpAuthorizedKeys" "SSH public keys authorized for the chrooted SFTP dropbox user.";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = validPosixUser cfg.sftpUser;
        message   = "kikko.bricks.sshSftpAirlock.sftpUser must be a valid POSIX username ([a-z_][a-z0-9_-]*).";
      }
      {
        assertion = builtins.all validPosixUser cfg.allowedUsers;
        message   = "kikko.bricks.sshSftpAirlock.allowedUsers must contain only valid POSIX usernames ([a-z_][a-z0-9_-]*).";
      }
    ];

    warnings =
      lib.optional (cfg.allowedUsers == [])
        "kikko.bricks.sshSftpAirlock: allowedUsers is empty; set allowedUsers = [ \"admin\" ] to restrict sshd logins explicitly."
      ++ lib.optional (cfg.enableSftpDropbox && cfg.sftpAuthorizedKeys == [])
        "kikko.bricks.sshSftpAirlock: enableSftpDropbox = true with empty sftpAuthorizedKeys; sshd-sftp enforces publickey-only auth and will reject all logins until keys are added.";

    services.openssh = {
      enable          = true;
      startWhenNeeded = false;
      openFirewall    = false;
      ports           = [ cfg.port ];
      listenAddresses = map (addr: { inherit addr; inherit (cfg) port; }) opensshAddrs;
      hostKeys = lib.mkDefault [
        { path = "/etc/ssh/ssh_host_ed25519_key"; type = "ed25519"; }
        { path = "/etc/ssh/ssh_host_rsa_key"; type = "rsa"; bits = 4096; }
      ];
      settings = {
        AddressFamily                = if effDisableIpv6 then "inet" else "any";
        KexAlgorithms                = kexAlgorithms;
        Ciphers                      = ciphers;
        Macs                         = macs;
        LogLevel                     = "VERBOSE";
        LoginGraceTime               = 30;
        MaxStartups                  = "10:30:60";
        ClientAliveInterval          = 300;
        ClientAliveCountMax          = 2;
        PermitRootLogin              = "no";
        PasswordAuthentication       = cfg.passwordAuth;
        KbdInteractiveAuthentication = false;
        # Keep PAM active (with password & kbd-interactive disabled unless opted in) so
        # passwordless NixOS accounts (`!` in `/etc/shadow`) can authenticate via pubkey
        # and still traverse `pam-hardening` (`pam_faillock`/`pam_limits`/`pam_umask`).
        UsePAM                       = true;
        DisableForwarding            = true;
        PermitUserRC                 = false;
        MaxAuthTries                 = 3;
      } // lib.optionalAttrs (!cfg.passwordAuth) {
        AuthenticationMethods = "publickey";
      } // lib.optionalAttrs (cfg.allowedUsers != []) {
        AllowUsers = cfg.allowedUsers;
      } // lib.optionalAttrs cfg.enableSftpDropbox {
        DenyUsers = [ cfg.sftpUser ];
      };
    };

    systemd.services.sshd = {
      wantedBy  = lib.mkIf (!cfg.autoStart) (lib.mkForce []);
      conflicts = lib.optional cfg.enableSftpDropbox "sshd-sftp.service";
    };

    users.groups = lib.optionalAttrs cfg.enableSftpDropbox {
      ${cfg.sftpUser} = {};
    };
    users.users = lib.optionalAttrs cfg.enableSftpDropbox {
      ${cfg.sftpUser} = {
        isSystemUser                = true;
        group                       = cfg.sftpUser;
        home                        = "/upload";
        createHome                  = false;
        # `*` disables password auth without tripping Linux OpenSSH's `!` locked-account rejection under UsePAM=no.
        hashedPassword              = "*";
        shell                       = "${pkgs.shadow}/bin/nologin";
        openssh.authorizedKeys.keys = cfg.sftpAuthorizedKeys;
      };
    };

    systemd.tmpfiles.rules = lib.optionals cfg.enableSftpDropbox [
      "d ${cfg.sftpChrootDir} 0755 root root -"
      "d ${cfg.sftpChrootDir}/upload 0750 ${cfg.sftpUser} ${cfg.sftpUser} -"
    ];

    systemd.services.sshd-sftp = lib.mkIf cfg.enableSftpDropbox {
      description     = "Chrooted SFTP-Only Dropbox Daemon";
      wants           = [ "sshd-keygen.service" ];
      after           = [ "network.target" "sshd-keygen.service" ];
      conflicts       = [ "sshd.service" ];
      restartTriggers = [ sshdConfigSftp ];
      serviceConfig = {
        ExecStartPre             = "${pkgs.openssh}/bin/sshd -t -f ${sshdConfigSftp}";
        ExecStart                = "${pkgs.openssh}/bin/sshd -D -f ${sshdConfigSftp}";
        Restart                  = "on-failure";
        RestartPreventExitStatus = 255;
        UMask                    = "0077";
        NoNewPrivileges          = true;
        PrivateTmp               = true;
        PrivateDevices           = true;
        ProtectSystem            = "strict";
        ProtectHome              = true;
        ProtectKernelTunables    = true;
        ProtectKernelModules     = true;
        ProtectControlGroups     = true;
        ProtectProc              = "invisible";
        LockPersonality          = true;
        RestrictSUIDSGID         = true;
        RestrictNamespaces       = true;
        RestrictAddressFamilies  = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        SystemCallArchitectures  = "native";
        SystemCallFilter         = [ "~@mount" "~@clock" "~@cpu-emulation" "~@debug" "~@module" "~@obsolete" "~@raw-io" "~@reboot" "~@swap" ];
        ReadWritePaths           = [ "${cfg.sftpChrootDir}/upload" ];
        CapabilityBoundingSet    = [
          "CAP_SYS_CHROOT"
          "CAP_SETUID"
          "CAP_SETGID"
          "CAP_NET_BIND_SERVICE"
          "CAP_DAC_READ_SEARCH"
        ];
      };
    };
  };
}
