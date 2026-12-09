# bricks/pam-hardening.nix
/**
  Standalone Kikko utility brick: declarative Linux-PAM and `/etc/login.defs`
  hardening (`pam_faillock`, `pam_faildelay`, `pam_wheel`-only `su`,
  `pam_securetty` root-console deny, `umask 0027`, salted `yescrypt`/`sha512`,
  and opt-in `pam_pwquality` / `pam_u2f`).

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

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
  # --- config.h ---
  defaults = {
    enable              = true;       # Apply PAM brute-force lockout, securetty, wheel-only su, umask
    denyRootConsole     = true;       # Disallow direct root logins on VTs via `/etc/securetty`
    wheelOnlySu         = true;       # Restrict `su` strictly to members of `wheel`
    faillockEnable      = true;       # Enable `pam_faillock` temporary account lockout
    faillockDeny        = 5;          # Consecutive failed auth attempts before lockout
    faillockIntervalSec = 900;        # Sliding window (seconds) for counting failed logins
    faillockUnlockSec   = 900;        # Lockout duration in seconds
    failDelayMicros     = 2000000;    # Microsecond delay after failed login (`0` disables)
    umask               = "0027";     # Default login session umask in `/etc/login.defs`
    passwordHash        = "yescrypt"; # Password hashing algorithm (`yescrypt` | `sha512`)
    pwqualityEnable     = false;      # Opt-in `pam_pwquality` complexity checks on `passwd`
    pwqualityMinlen     = 14;         # Minimum password length when `pwqualityEnable = true`
    pwqualityMinclass   = 3;          # Minimum character classes (0..4) when `pwqualityEnable = true`
    u2fEnable           = false;      # Opt-in hardware FIDO2/U2F PAM login/sudo (`security.pam.u2f`)
  };
  # --- /config.h ---

  cfg     = config.kikko.bricks.pamHardening;
  mkOpt   = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };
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
    enable              = mkOpt lib.types.bool "enable"              "Apply PAM lockout, securetty, wheel-only su, and umask hardening.";
    denyRootConsole     = mkOpt lib.types.bool "denyRootConsole"     "Disallow direct root VT logins via empty `/etc/securetty`.";
    wheelOnlySu         = mkOpt lib.types.bool "wheelOnlySu"         "Restrict `su` strictly to members of `wheel`.";
    faillockEnable      = mkOpt lib.types.bool "faillockEnable"      "Enable `pam_faillock` lockout after failed logins.";
    faillockDeny        = mkOpt lib.types.int  "faillockDeny"        "Consecutive failed auth attempts before lockout.";
    faillockIntervalSec = mkOpt lib.types.int  "faillockIntervalSec" "Sliding window (seconds) for failed logins.";
    faillockUnlockSec   = mkOpt lib.types.int  "faillockUnlockSec"   "Lockout duration in seconds.";
    failDelayMicros     = mkOpt lib.types.int  "failDelayMicros"     "Microsecond delay after failed login (`0` disables).";
    umask               = mkOpt lib.types.str  "umask"               "Default login session umask in `/etc/login.defs`.";
    passwordHash        = mkOpt (lib.types.enum [ "yescrypt" "sha512" ]) "passwordHash" "Password hashing algorithm in `/etc/login.defs`.";
    pwqualityEnable     = mkOpt lib.types.bool "pwqualityEnable"     "Opt-in `pam_pwquality` rules on `passwd`.";
    pwqualityMinlen     = mkOpt lib.types.int  "pwqualityMinlen"     "Minimum password length for `pam_pwquality`.";
    pwqualityMinclass   = mkOpt lib.types.int  "pwqualityMinclass"   "Minimum character classes (0..4) for `pam_pwquality`.";
    u2fEnable           = mkOpt lib.types.bool "u2fEnable"           "Opt-in hardware FIDO2/U2F PAM login/sudo.";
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
      u2f = lib.mkIf cfg.u2fEnable { enable = true; control = "required"; };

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
