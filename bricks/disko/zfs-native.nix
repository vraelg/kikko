# bricks/disko/zfs-native.nix
/**
  Standalone Kikko Disko brick: native OpenZFS (`aes-256-gcm`, `ashift=12`,
  `compression=zstd`) root pool with separated `root`, `home`, `nix`, and
  `var/log` datasets and a `0077` EFI System Partition.

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.diskoModules.zfs-native` alongside `disko.nixosModules.disko`,
  or copy this single file straight into your own NixOS repository.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [
    disko.nixosModules.disko
    kikko.diskoModules.zfs-native
  ];
  kikko.disko = {
    disk      = "/dev/nvme0n1";
    zfsHostId = "8425e349";
  };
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
    poolName = lib.mkOption {
      type        = lib.types.str;
      default     = "rpool";
      description = "OpenZFS root pool name.";
    };
    ashift = lib.mkOption {
      type        = lib.types.int;
      default     = 12;
      description = "ZFS pool ashift (`12` = 4K sectors).";
    };
    zfsHostId = lib.mkOption {
      type        = lib.types.str;
      default     = "8425e349";
      description = "8-hex-digit `networking.hostId` required by OpenZFS (change to a per-machine value: `head -c4 /dev/urandom | od -A none -t x4`).";
    };
  };

  config = {
    networking.hostId             = lib.mkDefault cfg.zfsHostId;
    boot.supportedFilesystems     = [ "zfs" ];
    boot.zfs.forceImportRoot      = false;
    services.zfs.autoScrub.enable = true;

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
            zfs = {
              size    = "100%";
              content = {
                type = "zfs";
                pool = cfg.poolName;
              };
            };
          };
        };
      };

      zpool.${cfg.poolName} = {
        type = "zpool";
        options = {
          ashift   = toString cfg.ashift;
          autotrim = "on";
        };
        rootFsOptions = {
          acltype       = "posixacl";
          atime         = "off";
          canmount      = "off";
          compression   = "zstd";
          dnodesize     = "auto";
          encryption    = "aes-256-gcm";
          keyformat     = "passphrase";
          keylocation   = "prompt";
          mountpoint    = "none";
          normalization = "formD";
          xattr         = "sa";
        };
        datasets = {
          root = {
            type       = "zfs_fs";
            mountpoint = "/";
          };
          home = {
            type       = "zfs_fs";
            mountpoint = "/home";
            options = {
              devices = "off";
              setuid  = "off";
            };
          };
          nix = {
            type       = "zfs_fs";
            mountpoint = "/nix";
            options = {
              devices = "off";
              setuid  = "off";
            };
          };
          "var/log" = {
            type       = "zfs_fs";
            mountpoint = "/var/log";
            options = {
              devices = "off";
              exec    = "off";
              setuid  = "off";
            };
          };
        };
      };
    };
  };
}
