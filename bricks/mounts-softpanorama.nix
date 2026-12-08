# bricks/mounts-softpanorama.nix
/**
  Standalone Kikko utility brick: Softpanorama protective mount regimen
  (`/proc` with `hidepid=2,gid=proc`, `/dev/shm` with `noexec,nosuid,nodev`,
  optional `tmpfs` `/tmp` with `noexec`), plus build-time assertions forbidding
  specified accounts from joining the `input` (keylogging) or `proc` (`hidepid`
  bypass) groups.

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.nixosModules.mounts-softpanorama` or copy this single file
  straight into your own NixOS repository.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ kikko.nixosModules.mounts-softpanorama ];
  kikko.bricks.mountsSoftpanorama = {
    banInputGroupUsers = [ "admin" "dev" ];
    banProcGroupUsers  = [ "dev" ];
  };
  ```
*/
{ config, lib, ... }:
let
  cfg = config.kikko.bricks.mountsSoftpanorama;
in
{
  options.kikko.bricks.mountsSoftpanorama = {
    enable = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Apply protective mount options (/proc hidepid=2, /dev/shm noexec) and group-ban assertions.";
    };
    procGid = lib.mkOption {
      type        = lib.types.int;
      default     = 300;
      description = "Numeric GID reserved for the `proc` group allowed to inspect all `/proc` PIDs.";
    };
    tmpOnTmpfs = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Mount `/tmp` on `tmpfs` with `nosuid,nodev` (plus `noexec` when `tmpNoexec = true`).";
    };
    tmpNoexec = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Add `noexec` to `/tmp` when `tmpOnTmpfs = true`.";
    };
    tmpSize = lib.mkOption {
      type        = lib.types.str;
      default     = "25%";
      description = "Maximum `tmpfs` size for `/tmp` when `tmpOnTmpfs = true`.";
    };
    banInputGroupUsers = lib.mkOption {
      type        = lib.types.listOf lib.types.str;
      default     = [];
      description = "Usernames forbidden from belonging to the `input` group (blocks `/dev/input/event*` keylogging).";
    };
    banProcGroupUsers = lib.mkOption {
      type        = lib.types.listOf lib.types.str;
      default     = [];
      description = "Usernames forbidden from belonging to the `proc` group (preserves `/proc` `hidepid=2` isolation).";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.proc.gid = cfg.procGid;

    boot.specialFileSystems."/proc" = {
      device  = "proc";
      options = [
        "nosuid"
        "nodev"
        "noexec"
        "relatime"
        "hidepid=2"
        "gid=${toString cfg.procGid}"
      ];
    };

    boot.specialFileSystems."/dev/shm" = {
      options = [ "nosuid" "nodev" "noexec" ];
    };

    fileSystems."/tmp" = lib.mkIf cfg.tmpOnTmpfs {
      device  = "tmpfs";
      fsType  = "tmpfs";
      options =
        [ "mode=1777" "strictatime" "nosuid" "nodev" "size=${cfg.tmpSize}" ]
        ++ lib.optional cfg.tmpNoexec "noexec";
    };

    systemd.services.systemd-logind.serviceConfig.SupplementaryGroups = [ "proc" ];

    assertions =
      (map (uname: {
        assertion =
          let
            u       = config.users.users.${uname} or {};
            members = (config.users.groups.input or {}).members or [];
          in
          !(builtins.elem "input" (u.extraGroups or []))
          && (u.group or "") != "input"
          && !(builtins.elem uname members);
        message = "kikko.bricks.mountsSoftpanorama: user '${uname}' must not belong to the 'input' group (blocks /dev/input/event* keylogging).";
      }) cfg.banInputGroupUsers)
      ++ (map (uname: {
        assertion =
          let
            u       = config.users.users.${uname} or {};
            members = (config.users.groups.proc or {}).members or [];
          in
          !(builtins.elem "proc" (u.extraGroups or []))
          && (u.group or "") != "proc"
          && !(builtins.elem uname members);
        message = "kikko.bricks.mountsSoftpanorama: user '${uname}' must not belong to the 'proc' group (preserves /proc hidepid=2).";
      }) cfg.banProcGroupUsers);
  };
}
