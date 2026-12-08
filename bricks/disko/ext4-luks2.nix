# bricks/disko/ext4-luks2.nix
/**
  Standalone Kikko Disko brick: dead-simple 4K-aligned LUKS2 (Argon2id) + Ext4
  with a `0077` EFI System Partition.

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.diskoModules.ext4-luks2` alongside `disko.nixosModules.disko`,
  or copy this single file straight into your own NixOS repository.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [
    disko.nixosModules.disko
    kikko.diskoModules.ext4-luks2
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
      description = "dm-crypt mapper name for the LUKS2 root container.";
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

  config.disko.devices.disk.main = {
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
              type         = "filesystem";
              format       = "ext4";
              mountpoint   = "/";
              mountOptions = [ "noatime" ];
            };
          };
        };
      };
    };
  };
}
