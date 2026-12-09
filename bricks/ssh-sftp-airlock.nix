# bricks/ssh-sftp-airlock.nix
/**
  Standalone Kikko utility brick: closed-by-default hardened OpenSSH daemon
  (modern PQ/Curve25519 KEX, AEAD ciphers, `UsePAM no`, `DisableForwarding yes`,
  `PermitUserRC no`) plus an optional mutually exclusive chrooted SFTP-only
  dropbox unit (`sshd-sftp.service`).

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.nixosModules.ssh-sftp-airlock` or copy this single file
  straight into your own NixOS repository.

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
  cfg = config.kikko.bricks.sshSftpAirlock;

  kexAlgorithms = [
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
  listenAddrs = [ "0.0.0.0" ] ++ lib.optional (!cfg.disableIpv6) "::";

  sshdConfigSftp = pkgs.writeText "sshd_config_sftp" ''
    Port ${toString cfg.port}
    AddressFamily ${if cfg.disableIpv6 then "inet" else "any"}
    ${lib.concatMapStringsSep "\n" (a: "ListenAddress ${a}") listenAddrs}

    HostKey /etc/ssh/ssh_host_ed25519_key
    HostKey /etc/ssh/ssh_host_rsa_key

    KexAlgorithms ${lib.concatStringsSep "," kexAlgorithms}
    Ciphers ${lib.concatStringsSep "," ciphers}
    MACs ${lib.concatStringsSep "," macs}

    AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
    PermitRootLogin no
    MaxAuthTries 3
    MaxSessions 2
    PubkeyAuthentication yes
    PasswordAuthentication ${if cfg.passwordAuth then "yes" else "no"}
    PermitEmptyPasswords no
    KbdInteractiveAuthentication no
    UsePAM no
    DisableForwarding yes
    PermitUserRC no
    PermitTTY no
    AllowUsers ${cfg.sftpUser}
    Subsystem sftp internal-sftp
    ChrootDirectory ${cfg.sftpChrootDir}
    ForceCommand internal-sftp -d /upload -P symlink,hardlink,rmdir,remove,rename,posix-rename
  '';
in
{
  options.kikko.bricks.sshSftpAirlock = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Configure hardened on-demand OpenSSH and optional chrooted SFTP-only dropbox.";
    };
    port = lib.mkOption {
      type        = lib.types.port;
      default     = 22;
      description = "TCP listening port for sshd and sshd-sftp.";
    };
    autoStart = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Start `sshd.service` automatically at boot (`false` keeps it closed until `systemctl start sshd`).";
    };
    disableIpv6 = lib.mkOption {
      type        = lib.types.bool;
      default     = !config.networking.enableIPv6;
      description = "Bind OpenSSH strictly to IPv4 (`AddressFamily inet`); defaults from `!config.networking.enableIPv6`.";
    };
    passwordAuth = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Permit password authentication (default `false`: public-key only).";
    };
    allowedUsers = lib.mkOption {
      type        = lib.types.listOf lib.types.str;
      default     = [];
      description = "Optional `AllowUsers` allowlist for `sshd` (empty leaves NixOS default minus `sftpUser`).";
    };
    enableSftpDropbox = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Provision mutually exclusive chrooted SFTP-only user and `sshd-sftp.service`.";
    };
    sftpUser = lib.mkOption {
      type        = lib.types.str;
      default     = "sftp";
      description = "Chrooted SFTP-only account name when `enableSftpDropbox = true`.";
    };
    sftpChrootDir = lib.mkOption {
      type        = lib.types.str;
      default     = "/var/lib/sftp";
      description = "Root-owned chroot directory containing `/upload` when `enableSftpDropbox = true`.";
    };
    sftpAuthorizedKeys = lib.mkOption {
      type        = lib.types.listOf lib.types.str;
      default     = [];
      description = "SSH public keys authorized for the chrooted SFTP dropbox user.";
    };
  };

  config = lib.mkIf cfg.enable {
    warnings = lib.optional (cfg.enableSftpDropbox && cfg.sftpAuthorizedKeys == [] && !cfg.passwordAuth)
      "kikko.bricks.sshSftpAirlock: enableSftpDropbox = true with empty sftpAuthorizedKeys and passwordAuth = false; sshd-sftp will reject all logins until keys are added.";

    services.openssh = {
      enable          = true;
      startWhenNeeded = false;
      openFirewall    = false;
      ports           = [ cfg.port ];
      listenAddresses = map (addr: { inherit addr; inherit (cfg) port; }) listenAddrs;
      hostKeys = [
        { path = "/etc/ssh/ssh_host_ed25519_key"; type = "ed25519"; }
        { path = "/etc/ssh/ssh_host_rsa_key"; type = "rsa"; bits = 4096; }
      ];
      settings = {
        KexAlgorithms                = kexAlgorithms;
        Ciphers                      = ciphers;
        Macs                         = macs;
        PermitRootLogin              = "no";
        PasswordAuthentication       = cfg.passwordAuth;
        KbdInteractiveAuthentication = false;
        UsePAM                       = false;
        DisableForwarding            = true;
        PermitUserRC                 = false;
        MaxAuthTries                 = 3;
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
        ExecStartPre           = "${pkgs.openssh}/bin/sshd -t -f ${sshdConfigSftp}";
        ExecStart              = "${pkgs.openssh}/bin/sshd -D -f ${sshdConfigSftp}";
        Restart                = "on-failure";
        RestartPreventExitStatus = 255;
      };
    };
  };
}
