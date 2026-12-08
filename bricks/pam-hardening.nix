# bricks/pam-hardening.nix
/**
  Standalone Kikko utility brick: declarative Linux-PAM and `/etc/login.defs`
  hardening (`pam_faillock`, `pam_faildelay`, `pam_wheel`-only `su`,
  `pam_securetty` root-console deny, `umask 0027`, salted `yescrypt`/`sha512`,
  and opt-in `pam_pwquality` / `pam_u2f`).

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.nixosModules.pam-hardening` or copy this single file straight
  into your own NixOS repository.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.pam-hardening ];
  kikko.bricks.pamHardening.pwqualityEnable = true;
  ```
*/
{ config, lib, pkgs, ... }:
let
  cfg     = config.kikko.bricks.pamHardening;
  pamPkg  = config.security.pam.package or pkgs.pam;
  pamSvcs = ((config.security or {}).pam or {}).services or {};

  preAuthOrder = svc: (((pamSvcs.${svc} or {}).rules or {}).auth or {}).faillock.order or 10400;
  unixAuthOrd  = svc: (((pamSvcs.${svc} or {}).rules or {}).auth or {}).unix.order or 12900;
  unixAcctOrd  = svc: (((pamSvcs.${svc} or {}).rules or {}).account or {}).unix.order or 10900;

  mkFaillockAuth = svc: lib.optionalAttrs cfg.faillockEnable {
    faillock-preauth = {
      enable     = true;
      order      = (preAuthOrder svc) + 10;
      control    = "required";
      modulePath = "${pamPkg}/lib/security/pam_faillock.so";
      args       = [ "preauth" "silent" "conf=/etc/security/faillock.conf" ];
    };
    faillock-authfail = {
      enable     = true;
      order      = (unixAuthOrd svc) + 50;
      control    = "[default=die]";
      modulePath = "${pamPkg}/lib/security/pam_faillock.so";
      args       = [ "authfail" "conf=/etc/security/faillock.conf" ];
    };
  };

  mkFaillockAcct = svc: lib.optionalAttrs cfg.faillockEnable {
    faillock = {
      enable     = true;
      order      = (unixAcctOrd svc) - 300;
      control    = "required";
      modulePath = "${pamPkg}/lib/security/pam_faillock.so";
      args       = [ "conf=/etc/security/faillock.conf" ];
    };
  };
in
{
  options.kikko.bricks.pamHardening = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Apply declarative PAM brute-force lockout, securetty, wheel-only su, and umask hardening.";
    };
    denyRootConsole = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Disallow direct root logins on VTs via empty `/etc/securetty` and `pam_securetty`.";
    };
    wheelOnlySu = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Restrict `su` strictly to members of the `wheel` group (`pam_wheel.so use_uid`).";
    };
    faillockEnable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Enable `pam_faillock` temporary account lockout after repeated failed logins.";
    };
    faillockDeny = lib.mkOption {
      type        = lib.types.int;
      default     = 5;
      description = "Number of consecutive failed authentication attempts before lockout.";
    };
    faillockIntervalSec = lib.mkOption {
      type        = lib.types.int;
      default     = 900;
      description = "Sliding window (seconds) for counting consecutive failed logins.";
    };
    faillockUnlockSec = lib.mkOption {
      type        = lib.types.int;
      default     = 900;
      description = "Lockout duration in seconds.";
    };
    failDelayMicros = lib.mkOption {
      type        = lib.types.int;
      default     = 2000000;
      description = "Microsecond delay after failed login (`pam_faildelay`, `0` disables).";
    };
    umask = lib.mkOption {
      type        = lib.types.str;
      default     = "0027";
      description = "Default login session umask enforced via `/etc/login.defs`.";
    };
    passwordHash = lib.mkOption {
      type        = lib.types.enum [ "yescrypt" "sha512" ];
      default     = "yescrypt";
      description = "Password hashing algorithm in `/etc/login.defs`.";
    };
    pwqualityEnable = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Opt-in `pam_pwquality` password complexity rules on `passwd`.";
    };
    pwqualityMinlen = lib.mkOption {
      type        = lib.types.int;
      default     = 14;
      description = "Minimum password length when `pwqualityEnable = true`.";
    };
    pwqualityMinclass = lib.mkOption {
      type        = lib.types.int;
      default     = 3;
      description = "Minimum character classes (0..4) when `pwqualityEnable = true`.";
    };
    u2fEnable = lib.mkOption {
      type        = lib.types.bool;
      default     = false;
      description = "Opt-in hardware FIDO2/U2F PAM login/sudo authentication (`security.pam.u2f`).";
    };
  };

  config = lib.mkIf cfg.enable {
    security.loginDefs.settings = {
      ENCRYPT_METHOD = lib.toUpper cfg.passwordHash;
      UMASK          = cfg.umask;
      LOGIN_RETRIES  = 3;
      LOGIN_TIMEOUT  = 60;
    };

    environment.etc =
      lib.optionalAttrs cfg.denyRootConsole {
        "securetty".text = "# Direct root console logins disabled by kikko.bricks.pamHardening\n";
      }
      // lib.optionalAttrs cfg.faillockEnable {
        "security/faillock.conf".text = ''
          deny = ${toString cfg.faillockDeny}
          fail_interval = ${toString cfg.faillockIntervalSec}
          unlock_time = ${toString cfg.faillockUnlockSec}
          even_deny_root
          root_unlock_time = ${toString cfg.faillockUnlockSec}
        '';
      }
      // lib.optionalAttrs cfg.pwqualityEnable {
        "security/pwquality.conf".text = ''
          minlen = ${toString cfg.pwqualityMinlen}
          minclass = ${toString cfg.pwqualityMinclass}
          enforce_for_root
        '';
      };

    security.pam = {
      u2f = lib.mkIf cfg.u2fEnable {
        enable  = true;
        control = "required";
      };

      services = {
        login = {
          failDelay.enable = cfg.failDelayMicros > 0;
          failDelay.delay  = cfg.failDelayMicros;
          rules.auth =
            (mkFaillockAuth "login")
            // lib.optionalAttrs cfg.denyRootConsole {
              securetty = {
                enable     = true;
                order      = (preAuthOrder "login") - 10;
                control    = "requisite";
                modulePath = "${pamPkg}/lib/security/pam_securetty.so";
                args       = [ "noconsole" ];
              };
            };
          rules.account = mkFaillockAcct "login";
        };

        su = {
          requireWheel  = cfg.wheelOnlySu;
          rules.auth    = mkFaillockAuth "su";
          rules.account = mkFaillockAcct "su";
        };

        sudo = {
          rules.auth    = mkFaillockAuth "sudo";
          rules.account = mkFaillockAcct "sudo";
        };

        passwd = lib.mkIf cfg.pwqualityEnable {
          rules.password.pwquality = {
            enable     = true;
            order      = 10100;
            control    = "requisite";
            modulePath = "${pkgs.libpwquality}/lib/security/pam_pwquality.so";
            args       = [ "retry=3" "minlen=${toString cfg.pwqualityMinlen}" "minclass=${toString cfg.pwqualityMinclass}" ];
          };
        };
      };
    };

    environment.systemPackages =
      lib.optional cfg.pwqualityEnable pkgs.libpwquality
      ++ lib.optional cfg.u2fEnable pkgs.pam_u2f;
  };
}
