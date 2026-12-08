# bricks/disko/xfs-thin-lvm.nix
/**
  Standalone Kikko Disko brick: 4K-aligned LUKS2 (Argon2id) + LVM2 thin-pool +
  XFS logical volumes (`root`, `home`, `nix`, `var_log`) with `dmeventd`
  auto-extension enabled.

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.diskoModules.xfs-thin-lvm` alongside `disko.nixosModules.disko`,
  or copy this single file straight into your own NixOS repository.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [
    disko.nixosModules.disko
    kikko.diskoModules.xfs-thin-lvm
  ];
  kikko.disko.disk = "/dev/nvme0n1";
  ```
*/
{ config, lib, ... }:
let
  cfg = config.kikko.disko;
in
{
  options.kikko.disko = {
    disk = lib.mkOption {
      type        = lib.types.str;
      default     = "/dev/nvme0n1";
      description = "Target block device WIPED and partitioned by Disko (verify with `lsblk`).";
    };
    espSize = lib.mkOption {
      type        = lib.types.str;
      default     = "512M";
      description = "EFI System Partition size mounted at `/boot`.";
    };
    mapperName = lib.mkOption {
      type        = lib.types.str;
      default     = "crypted-root";
      description = "dm-crypt mapper name for the LUKS2 physical volume.";
    };
    vgName = lib.mkOption {
      type        = lib.types.str;
      default     = "vg0";
      description = "LVM2 volume group name.";
    };
    thinPoolName = lib.mkOption {
      type        = lib.types.str;
      default     = "thinpool";
      description = "LVM2 thin-pool name inside `vgName`.";
    };
    sectorSize = lib.mkOption {
      type        = lib.types.int;
      default     = 4096;
      description = "LUKS2 physical sector size in bytes.";
    };
    allowDiscards = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Pass TRIM/discard through LUKS2 (`allowDiscards`).";
    };
  };

  config = {
    services.lvm = {
      enable           = true;
      boot.thin.enable = true;
      dmeventd.enable  = true;
    };

    disko.devices = {
      disk.main = {
        type   = "disk";
        device = cfg.disk;
        content = {
          type = "gpt";
          partitions = {
            esp = {
              size    = cfg.espSize;
              type    = "EF00";
              content = {
                type         = "filesystem";
                format       = "vfat";
                mountpoint   = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };
            luks = {
              size    = "100%";
              content = {
                type            = "luks";
                name            = cfg.mapperName;
                extraFormatArgs = [
                  "--type" "luks2"
                  "--sector-size" (toString cfg.sectorSize)
                  "--pbkdf" "argon2id"
                ];
                settings.allowDiscards = cfg.allowDiscards;
                content = {
                  type = "lvm_pv";
                  vg   = cfg.vgName;
                };
              };
            };
          };
        };
      };

      lvm_vg.${cfg.vgName} = {
        type = "lvm_vg";
        lvs = {
          ${cfg.thinPoolName} = {
            size    = "95%FREE";
            lvm_type = "thin-pool";
          };
          root = {
            size     = "40G";
            lvm_type = "thinlv";
            pool     = cfg.thinPoolName;
            content = {
              type         = "filesystem";
              format       = "xfs";
              mountpoint   = "/";
              mountOptions = [ "noatime" ];
            };
          };
          home = {
            size     = "80G";
            lvm_type = "thinlv";
            pool     = cfg.thinPoolName;
            content = {
              type         = "filesystem";
              format       = "xfs";
              mountpoint   = "/home";
              mountOptions = [ "noatime" "nodev" "nosuid" ];
            };
          };
          nix = {
            size     = "80G";
            lvm_type = "thinlv";
            pool     = cfg.thinPoolName;
            content = {
              type         = "filesystem";
              format       = "xfs";
              mountpoint   = "/nix";
              mountOptions = [ "noatime" "nodev" "nosuid" ];
            };
          };
          var_log = {
            size     = "10G";
            lvm_type = "thinlv";
            pool     = cfg.thinPoolName;
            content = {
              type         = "filesystem";
              format       = "xfs";
              mountpoint   = "/var/log";
              mountOptions = [ "noatime" "nodev" "nosuid" "noexec" ];
            };
          };
        };
      };
    };
  };
}
