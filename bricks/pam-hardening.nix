# bricks/pam-hardening.nix
/**
  Standalone Kikko utility brick: declarative Linux-PAM, `/etc/login.defs`,
  `sudo`, and coredump-limit hardening (`pam_faillock` without duplicate `su`
  entries, `pam_faildelay`, `allowNullPassword = false`, `pam_wheel`-only `su`,
  `pam_securetty` root-console deny, uniform `umask 0027`, salted
  `yescrypt`/`sha512`, `core = 0`, zero-timeout `sudo` `use_pty`, and opt-in
  `pam_pwquality` (`use_authtok` + `enforce_for_root`) / scoped `pam_u2f`).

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
    u2fEnable           = false;          # Opt-in hardware FIDO2/U2F scoped to interactive login/su/sudo/doas/hyprlock
    u2fAuthFile         = "/etc/u2f_keys"; # Root-owned pam_u2f mapping file (never user-writable ~/.config/Yubico/u2f_keys)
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

  mkHardenedAuthSvc = svc: { extraAuth ? {}, extraOpts ? {}, enableFaillock ? cfg.faillockEnable }:
    lib.recursiveUpdate {
      allowNullPassword = lib.mkForce false;
      logFailures       = lib.mkForce false;
      enableUMask       = true;
      failDelay = {
        enable = cfg.failDelayMicros > 0;
        delay  = cfg.failDelayMicros;
      };
      rules.auth    = (lib.optionalAttrs enableFaillock (mkFaillockAuth svc)) // extraAuth;
      rules.account = lib.optionalAttrs enableFaillock (mkFaillockAcct svc);
    } extraOpts;
  hardenedPasswordRules = {
    # Pass `enforce_for_root` inline because Nixpkgs' `libpwquality` reads `$out/etc/security`.
    # Order 10050 avoids colliding with NixOS `systemd_home` password rule at 10100.
    pwquality = lib.mkIf cfg.pwqualityEnable {
      enable     = true;
      order      = 10050;
      control    = "requisite";
      modulePath = "${pkgs.libpwquality}/lib/security/pam_pwquality.so";
      args       = [
        "retry=3"
        "minlen=${toString cfg.pwqualityMinlen}"
        "minclass=${toString cfg.pwqualityMinclass}"
        "enforce_for_root"
      ];
    };
    unix.settings = {
      nullok      = lib.mkForce false;
      use_authtok = lib.mkIf cfg.pwqualityEnable true;
      yescrypt    = lib.mkForce (cfg.passwordHash == "yescrypt");
      sha512      = lib.mkForce (cfg.passwordHash == "sha512");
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
    passwordHash        = mkOpt (lib.types.enum [ "yescrypt" "sha512" ]) "passwordHash" "Password hashing algorithm in `/etc/login.defs` and `passwd`/`login` PAM stacks.";
    pwqualityEnable     = mkOpt lib.types.bool "pwqualityEnable"     "Opt-in `pam_pwquality` rules (`use_authtok`, `enforce_for_root`) on `passwd` and `login`.";
    pwqualityMinlen     = mkOpt lib.types.int  "pwqualityMinlen"     "Minimum password length for `pam_pwquality`.";
    pwqualityMinclass   = mkOpt lib.types.int  "pwqualityMinclass"   "Minimum character classes (0..4) for `pam_pwquality`.";
    u2fEnable           = mkOpt lib.types.bool "u2fEnable"           "Opt-in hardware FIDO2/U2F scoped strictly to interactive auth (`login`, `su`, `sudo`, `doas`, `hyprlock`).";
    u2fAuthFile         = mkOpt lib.types.str  "u2fAuthFile"         "Root-owned `pam_u2f` `authfile` path (default `/etc/u2f_keys`; prevents compromised user processes from appending attacker keys).";
  };

  config = lib.mkIf cfg.enable {
    security.loginDefs.settings = {
      ENCRYPT_METHOD = lib.toUpper cfg.passwordHash;
      UMASK          = cfg.umask;
      LOGIN_RETRIES  = 3;
      LOGIN_TIMEOUT  = 60;
    };

    security.sudo.extraConfig = ''
      Defaults timestamp_timeout=0
      Defaults passwd_tries=3
      Defaults use_pty
    '';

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
      loginLimits = [
        { domain = "*"; type = "hard"; item = "core"; value = "0"; }
        { domain = "*"; type = "soft"; item = "core"; value = "0"; }
      ];

      # Scope `pam_u2f` via per-service `u2f.enable` (never global `u2f.enable = true`,
      # which injects mandatory FIDO2 touch into non-interactive services like `passwd`),
      # and pin `authfile` to root-owned `/etc/u2f_keys` rather than user-writable `$HOME`.
      u2f = lib.mkIf cfg.u2fEnable {
        control           = "required";
        settings.authfile = cfg.u2fAuthFile;
      };

      services = {
        login = mkHardenedAuthSvc "login" {
          extraOpts = {
            u2f.enable     = cfg.u2fEnable;
            rules.password = hardenedPasswordRules;
          };
          extraAuth = lib.optionalAttrs cfg.denyRootConsole {
            securetty = {
              enable     = true;
              order      = (preAuthOrder "login") - 10;
              control    = "requisite";
              modulePath = "${pamPkg}/lib/security/pam_securetty.so";
              args       = [ "noconsole" ];
            };
          };
        };

        su = mkHardenedAuthSvc "su" {
          extraOpts = {
            requireWheel = cfg.wheelOnlySu;
            u2f.enable   = cfg.u2fEnable;
          };
        };

        sudo = mkHardenedAuthSvc "sudo" {
          extraOpts.u2f.enable = cfg.u2fEnable;
        };

        doas = lib.mkIf config.security.doas.enable (mkHardenedAuthSvc "doas" {
          extraOpts.u2f.enable = cfg.u2fEnable;
        });

        # Unprivileged screen locker cannot write root-owned `/run/faillock/<user>`;
        # retain `allowNullPassword = false`, `failDelay`, and opt-in `u2f`.
        hyprlock = lib.mkIf config.programs.hyprland.enable (mkHardenedAuthSvc "hyprlock" {
          enableFaillock       = false;
          extraOpts.u2f.enable = cfg.u2fEnable;
        });

        greetd = lib.mkIf ((config.services.greetd or {}).enable or false) (mkHardenedAuthSvc "greetd" {
          extraOpts.u2f.enable = cfg.u2fEnable;
          extraAuth = lib.optionalAttrs cfg.denyRootConsole {
            securetty = {
              enable     = true;
              order      = (preAuthOrder "greetd") - 10;
              control    = "requisite";
              modulePath = "${pamPkg}/lib/security/pam_securetty.so";
              args       = [ "noconsole" ];
            };
          };
        });

        ly = lib.mkIf (((config.services.displayManager or {}).ly or {}).enable or false) (mkHardenedAuthSvc "ly" {
          extraOpts.u2f.enable = cfg.u2fEnable;
          extraAuth = lib.optionalAttrs cfg.denyRootConsole {
            securetty = {
              enable     = true;
              order      = (preAuthOrder "ly") - 10;
              control    = "requisite";
              modulePath = "${pamPkg}/lib/security/pam_securetty.so";
              args       = [ "noconsole" ];
            };
          };
        });

        passwd.rules.password = hardenedPasswordRules;
      };
    };

    environment.systemPackages =
      lib.optional cfg.pwqualityEnable pkgs.libpwquality
      ++ lib.optional cfg.u2fEnable pkgs.pam_u2f;
  };
}
