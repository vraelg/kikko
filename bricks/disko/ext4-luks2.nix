# bricks/disko/ext4-luks2.nix
/**
  Standalone Kikko Disko brick: dead-simple 4K-aligned LUKS2 (Argon2id) + Ext4
  with a hardened `1G` EFI System Partition (`fmask=0077`, `dmask=0077`,
  `nodev`, `nosuid`, `noexec`, `flush`).

  Dual-mode: works both as a NixOS module (`imports = [ kikko.diskoModules.ext4-luks2 ]`)
  and standalone with `disko --mode mount ./disko.nix` (`config ? null`). When
  vendored as `./disko.nix`, edit `# --- config.h ---` directly.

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
args@{ config ? null, lib, ... }:
let
  # --- config.h ---
  defaults = {
    disk          = "/dev/nvme0n1"; # Target block device WIPED by Disko (check `lsblk`)
    espSize       = "1G";           # EFI System Partition size mounted at `/boot`
    mapperName    = "crypted-root"; # dm-crypt mapper name for LUKS2 root container
    sectorSize    = 4096;           # LUKS2 physical sector size in bytes
    allowDiscards = true;           # Pass TRIM/discard through LUKS2
  };
  # --- /config.h ---

  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };

  mkDevices = c: {
    disk.main = {
      type   = "disk";
      device = c.disk;
      content = {
        type = "gpt";
        partitions = {
          esp = {
            size    = c.espSize;
            type    = "EF00";
            content = {
              type         = "filesystem";
              format       = "vfat";
              mountpoint   = "/boot";
              mountOptions = [ "fmask=0077" "dmask=0077" "nodev" "nosuid" "noexec" "flush" ];
            };
          };
          luks = {
            size    = "100%";
            content = {
              type            = "luks";
              name            = c.mapperName;
              extraFormatArgs = [ "--type" "luks2" "--sector-size" (toString c.sectorSize) "--pbkdf" "argon2id" ];
              settings.allowDiscards = c.allowDiscards;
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
  };
in
if !(args ? options) then
  { disko.devices = mkDevices defaults; }
else
  {
    options.kikko.disko = {
      disk          = mkOpt lib.types.str  "disk"          "Target block device WIPED and partitioned by Disko (verify with `lsblk`).";
      espSize       = mkOpt lib.types.str  "espSize"       "EFI System Partition size mounted at `/boot`.";
      mapperName    = mkOpt lib.types.str  "mapperName"    "dm-crypt mapper name for the LUKS2 root container.";
      sectorSize    = mkOpt lib.types.int  "sectorSize"    "LUKS2 physical sector size in bytes.";
      allowDiscards = mkOpt lib.types.bool "allowDiscards" "Pass TRIM/discard through LUKS2 (`allowDiscards`).";
    };

    config.disko.devices = mkDevices config.kikko.disko;
  }
