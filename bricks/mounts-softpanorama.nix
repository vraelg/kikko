# bricks/mounts-softpanorama.nix
/**
  Standalone Kikko utility brick: Softpanorama protective mount regimen
  (`/proc` with `hidepid=2,gid=proc`, `/dev/shm` with `noexec,nosuid,nodev`,
  optional `tmpfs` `/tmp` and `/var/tmp` with `noexec`), plus fail-closed
  build-time assertions forbidding normal users from joining the `input`
  (keylogging) group unless explicitly allowlisted, and optional `proc`
  (`hidepid` bypass) group bans.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.mounts-softpanorama ];
  kikko.bricks.mountsSoftpanorama = {
    banProcGroupUsers = [ "dev" ];
  };
  ```
*/
{ config, lib, ... }:
let
  # --- config.h ---
  defaults = {
    enable               = true;  # Apply protective mounts and fail-closed group assertions
    procGid              = 21;    # Numeric GID reserved for `proc` (matches NixOS ids.gids.proc; avoids 300 cassandra)
    tmpOnTmpfs           = true;  # Mount `/tmp` on `tmpfs`
    tmpNoexec            = true;  # Add `noexec` to `/tmp` tmpfs
    tmpSize              = "25%"; # Maximum `tmpfs` size for `/tmp`
    varTmpNoexecTmpfs    = false; # Opt-in `noexec,nosuid,nodev` tmpfs for `/var/tmp` (off by default to honor FHS persistence)
    varTmpSize           = "10%"; # Maximum `tmpfs` size for `/var/tmp` when `varTmpNoexecTmpfs = true`
    allowInputGroupUsers = [];    # Fail-closed allowlist: normal users NOT listed here are forbidden from `input`
    banInputGroupUsers   = [];    # Additional explicit usernames forbidden from `input` group
    allowProcGroupUsers  = [];    # Fail-closed allowlist: normal users NOT listed here are forbidden from `proc`
    banProcGroupUsers    = [];    # Additional explicit usernames forbidden from `proc` group (preserves hidepid=2)
  };
  # --- /config.h ---

  cfg   = config.kikko.bricks.mountsSoftpanorama;
  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };

  inGroup = group: uname:
    let
      u       = config.users.users.${uname} or {};
      members = (config.users.groups.${group} or {}).members or [];
    in
    builtins.elem group (u.extraGroups or [])
    || (u.group or "") == group
    || builtins.elem uname members;

  normalUsers = builtins.filter
    (uname: (config.users.users.${uname}.isNormalUser or false) == true)
    (builtins.attrNames config.users.users);

  inputCheckedUsers = lib.unique (
    (builtins.filter (u: !(builtins.elem u cfg.allowInputGroupUsers)) normalUsers)
    ++ cfg.banInputGroupUsers
  );
  procCheckedUsers = lib.unique (
    (builtins.filter (u: !(builtins.elem u cfg.allowProcGroupUsers)) normalUsers)
    ++ cfg.banProcGroupUsers
  );

  mkGroupBanAssertions = group: reason: users:
    map (uname: {
      assertion = !(inGroup group uname);
      message   = "kikko.bricks.mountsSoftpanorama: user '${uname}' must not belong to the '${group}' group (${reason}).";
    }) users;
in
{
  options.kikko.bricks.mountsSoftpanorama = {
    enable               = mkOpt lib.types.bool                  "enable"               "Apply protective mount options (/proc hidepid=2, /dev/shm noexec) and fail-closed group assertions.";
    procGid              = mkOpt lib.types.int                   "procGid"              "Numeric GID reserved for the `proc` group allowed to inspect all `/proc` PIDs.";
    tmpOnTmpfs           = mkOpt lib.types.bool                  "tmpOnTmpfs"           "Mount `/tmp` on `tmpfs` with `nosuid,nodev`.";
    tmpNoexec            = mkOpt lib.types.bool                  "tmpNoexec"            "Add `noexec` to `/tmp` when `tmpOnTmpfs = true`.";
    tmpSize              = mkOpt lib.types.str                   "tmpSize"              "Maximum `tmpfs` size for `/tmp`.";
    varTmpNoexecTmpfs    = mkOpt lib.types.bool                  "varTmpNoexecTmpfs"    "Mount `/var/tmp` on `tmpfs` with `noexec,nosuid,nodev` (disable if persistent `/var/tmp` is needed).";
    varTmpSize           = mkOpt lib.types.str                   "varTmpSize"           "Maximum `tmpfs` size for `/var/tmp` when `varTmpNoexecTmpfs = true`.";
    allowInputGroupUsers = mkOpt (lib.types.listOf lib.types.str) "allowInputGroupUsers" "Fail-closed allowlist of normal users explicitly permitted in the `input` group (default `[]` forbids all normal users).";
    banInputGroupUsers   = mkOpt (lib.types.listOf lib.types.str) "banInputGroupUsers"   "Additional explicit usernames forbidden from joining the `input` group.";
    allowProcGroupUsers  = mkOpt (lib.types.listOf lib.types.str) "allowProcGroupUsers"  "Fail-closed allowlist of normal users explicitly permitted in the `proc` group (default `[]` forbids all normal users).";
    banProcGroupUsers    = mkOpt (lib.types.listOf lib.types.str) "banProcGroupUsers"    "Additional explicit usernames forbidden from joining the `proc` group.";
  };

  config = lib.mkIf cfg.enable {
    users.groups.proc.gid = cfg.procGid;

    boot.specialFileSystems."/proc" = {
      device  = "proc";
      options = [ "nosuid" "nodev" "noexec" "relatime" "hidepid=2" "gid=${toString cfg.procGid}" ];
    };

    boot.specialFileSystems."/dev/shm".options = [ "nosuid" "nodev" "noexec" ];

    fileSystems."/tmp" = lib.mkIf cfg.tmpOnTmpfs {
      device  = "tmpfs";
      fsType  = "tmpfs";
      options =
        [ "mode=1777" "strictatime" "nosuid" "nodev" "size=${cfg.tmpSize}" ]
        ++ lib.optional cfg.tmpNoexec "noexec";
    };

    fileSystems."/var/tmp" = lib.mkIf cfg.varTmpNoexecTmpfs {
      device  = "tmpfs";
      fsType  = "tmpfs";
      options = [ "mode=1777" "strictatime" "nosuid" "nodev" "noexec" "size=${cfg.varTmpSize}" ];
    };

    # Grant `proc` visibility to logind AND D-Bus daemons so `hidepid=2` never breaks
    # peer credential inspection in NixOS 26.05's default `dbus-broker` (`messagebus`).
    systemd.services.systemd-logind.serviceConfig.SupplementaryGroups = [ "proc" ];
    systemd.services.dbus-broker.serviceConfig.SupplementaryGroups    = [ "proc" ];
    systemd.services.dbus.serviceConfig.SupplementaryGroups           = [ "proc" ];

    assertions =
      [
        {
          assertion = cfg.procGid != 300;
          message   = "kikko.bricks.mountsSoftpanorama.procGid = 300 collides with NixOS ids.gids.cassandra; use 21 (ids.gids.proc).";
        }
      ]
      ++ mkGroupBanAssertions "input" "blocks /dev/input/event* keylogging" inputCheckedUsers
      ++ mkGroupBanAssertions "proc" "preserves /proc hidepid=2" procCheckedUsers;
  };
}
