# bricks/disko/btrfs-luks2.nix
/**
  Standalone Kikko Disko brick: 4K-aligned LUKS2 (Argon2id) + Btrfs
  (`--csum xxhash`, `zstd:3`) with separated `@`, `@home`, `@nix`, `@var_log`,
  and `@snapshots` subvolumes and a `0077` EFI System Partition.

  Zero custom DSL, zero `specialArgs`, zero coupling to any other Kikko file.
  Import as `kikko.diskoModules.btrfs-luks2` alongside `disko.nixosModules.disko`,
  or copy this single file straight into your own NixOS repository.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [
    disko.nixosModules.disko
    kikko.diskoModules.btrfs-luks2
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
      description = "LUKS2 physical sector size in bytes (4096 for modern NVMe/SSD 4Kn alignment).";
    };
    allowDiscards = lib.mkOption {
      type        = lib.types.bool;
      default     = true;
      description = "Pass TRIM/discard through LUKS2 (`allowDiscards`).";
    };
    csum = lib.mkOption {
      type        = lib.types.enum [ "xxhash" "blake2" "sha256" "crc32c" ];
      default     = "xxhash";
      description = "Btrfs checksum algorithm (`--csum`).";
    };
    compress = lib.mkOption {
      type        = lib.types.str;
      default     = "zstd:3";
      description = "Btrfs transparent compression mount option.";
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
              type      = "btrfs";
              extraArgs = [ "-f" "--csum" cfg.csum ];
              subvolumes = {
                "@" = {
                  mountpoint   = "/";
                  mountOptions = [ "compress=${cfg.compress}" "noatime" ];
                };
                "@home" = {
                  mountpoint   = "/home";
                  mountOptions = [ "compress=${cfg.compress}" "noatime" "nodev" "nosuid" ];
                };
                "@nix" = {
                  mountpoint   = "/nix";
                  mountOptions = [ "compress=${cfg.compress}" "noatime" "nodev" "nosuid" ];
                };
                "@var_log" = {
                  mountpoint   = "/var/log";
                  mountOptions = [ "compress=${cfg.compress}" "noatime" "nodev" "nosuid" "noexec" ];
                };
                "@snapshots" = {
                  mountpoint   = "/.snapshots";
                  mountOptions = [ "compress=${cfg.compress}" "noatime" "nodev" "nosuid" "noexec" ];
                };
              };
            };
          };
        };
      };
    };
  };
}
