# bricks/disko/ext4-luks2.nix
/**
  Standalone Kikko Disko brick: dead-simple 4K-aligned LUKS2 (Argon2id) + Ext4
  with a `0077` EFI System Partition.

  When vendored as `./disko.nix`, edit `# --- config.h ---` directly so standalone
  `disko --mode mount ./disko.nix` always targets the real disk without relying
  on remote options.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ disko.nixosModules.disko kikko.diskoModules.ext4-luks2 ];
  kikko.disko.disk = "/dev/nvme0n1";
  ```
*/
{ config, lib, ... }:
let
  # --- config.h ---
  defaults = {
    disk          = "/dev/nvme0n1"; # Target block device WIPED by Disko (check `lsblk`)
    espSize       = "512M";         # EFI System Partition size mounted at `/boot`
    mapperName    = "crypted-root"; # dm-crypt mapper name for LUKS2 root container
    sectorSize    = 4096;           # LUKS2 physical sector size in bytes
    allowDiscards = true;           # Pass TRIM/discard through LUKS2
  };
  # --- /config.h ---

  cfg   = config.kikko.disko;
  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };
in
{
  options.kikko.disko = {
    disk          = mkOpt lib.types.str  "disk"          "Target block device WIPED and partitioned by Disko (verify with `lsblk`).";
    espSize       = mkOpt lib.types.str  "espSize"       "EFI System Partition size mounted at `/boot`.";
    mapperName    = mkOpt lib.types.str  "mapperName"    "dm-crypt mapper name for the LUKS2 root container.";
    sectorSize    = mkOpt lib.types.int  "sectorSize"    "LUKS2 physical sector size in bytes.";
    allowDiscards = mkOpt lib.types.bool "allowDiscards" "Pass TRIM/discard through LUKS2 (`allowDiscards`).";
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
            extraFormatArgs = [ "--type" "luks2" "--sector-size" (toString cfg.sectorSize) "--pbkdf" "argon2id" ];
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
