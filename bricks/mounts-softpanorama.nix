# bricks/mounts-softpanorama.nix
/**
  Standalone Kikko utility brick: Softpanorama protective mount regimen
  (`/proc` with `hidepid=2,gid=proc`, `/dev/shm` with `noexec,nosuid,nodev`,
  optional `tmpfs` `/tmp` with `noexec`), plus build-time assertions forbidding
  specified accounts from joining the `input` (keylogging) or `proc` (`hidepid`
  bypass) groups.

  Edit `# --- config.h ---` directly when vendored into `./bricks/`.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.mounts-softpanorama ];
  kikko.bricks.mountsSoftpanorama = {
    banInputGroupUsers = [ "admin" ];
    banProcGroupUsers  = [ "dev" ];
  };
  ```
*/
{ config, lib, ... }:
let
  # --- config.h ---
  defaults = {
    enable             = true;  # Apply protective mounts and group-ban assertions
    procGid            = 300;   # Numeric GID reserved for `proc` (/proc hidepid=2 bypass)
    tmpOnTmpfs         = true;  # Mount `/tmp` on `tmpfs`
    tmpNoexec          = true;  # Add `noexec` to `/tmp` tmpfs
    tmpSize            = "25%"; # Maximum `tmpfs` size for `/tmp`
    banInputGroupUsers = [];    # Users forbidden from `input` group (blocks keylogging)
    banProcGroupUsers  = [];    # Users forbidden from `proc` group (preserves hidepid=2)
  };
  # --- /config.h ---

  cfg   = config.kikko.bricks.mountsSoftpanorama;
  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };

  mkGroupBanAssertions = group: reason: users:
    map (uname: {
      assertion =
        let
          u       = config.users.users.${uname} or {};
          members = (config.users.groups.${group} or {}).members or [];
        in
        !(builtins.elem group (u.extraGroups or []))
        && (u.group or "") != group
        && !(builtins.elem uname members);
      message = "kikko.bricks.mountsSoftpanorama: user '${uname}' must not belong to the '${group}' group (${reason}).";
    }) users;
in
{
  options.kikko.bricks.mountsSoftpanorama = {
    enable             = mkOpt lib.types.bool                  "enable"             "Apply protective mount options (/proc hidepid=2, /dev/shm noexec) and group-ban assertions.";
    procGid            = mkOpt lib.types.int                   "procGid"            "Numeric GID reserved for the `proc` group allowed to inspect all `/proc` PIDs.";
    tmpOnTmpfs         = mkOpt lib.types.bool                  "tmpOnTmpfs"         "Mount `/tmp` on `tmpfs` with `nosuid,nodev`.";
    tmpNoexec          = mkOpt lib.types.bool                  "tmpNoexec"          "Add `noexec` to `/tmp` when `tmpOnTmpfs = true`.";
    tmpSize            = mkOpt lib.types.str                   "tmpSize"            "Maximum `tmpfs` size for `/tmp`.";
    banInputGroupUsers = mkOpt (lib.types.listOf lib.types.str) "banInputGroupUsers" "Usernames forbidden from joining the `input` group.";
    banProcGroupUsers  = mkOpt (lib.types.listOf lib.types.str) "banProcGroupUsers"  "Usernames forbidden from joining the `proc` group.";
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

    systemd.services.systemd-logind.serviceConfig.SupplementaryGroups = [ "proc" ];

    assertions =
      mkGroupBanAssertions "input" "blocks /dev/input/event* keylogging" cfg.banInputGroupUsers
      ++ mkGroupBanAssertions "proc" "preserves /proc hidepid=2" cfg.banProcGroupUsers;
  };
}
