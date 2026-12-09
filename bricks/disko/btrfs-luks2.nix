# bricks/disko/btrfs-luks2.nix
/**
  Standalone Kikko Disko brick: 4K-aligned LUKS2 (Argon2id) + Btrfs
  (`--csum xxhash`, `zstd:3`) with separated `@`, `@home`, `@nix`, `@var_log`,
  and `@snapshots` subvolumes and a `0077` EFI System Partition.

  When vendored as `./disko.nix`, edit `# --- config.h ---` directly so standalone
  `disko --mode mount ./disko.nix` always targets the real disk without relying
  on remote options.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ disko.nixosModules.disko kikko.diskoModules.btrfs-luks2 ];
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
    sectorSize    = 4096;           # LUKS2 physical sector size (4096 for 4Kn NVMe/SSD)
    allowDiscards = true;           # Pass TRIM/discard through LUKS2
    csum          = "xxhash";       # Btrfs checksum algorithm (`xxhash`/`blake2`/`sha256`/`crc32c`)
    compress      = "zstd:3";       # Btrfs transparent compression mount option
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
    csum          = mkOpt (lib.types.enum [ "xxhash" "blake2" "sha256" "crc32c" ]) "csum" "Btrfs checksum algorithm (`--csum`).";
    compress      = mkOpt lib.types.str  "compress"      "Btrfs transparent compression mount option.";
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
              type      = "btrfs";
              extraArgs = [ "-f" "--csum" cfg.csum ];
              subvolumes = {
                "@"          = { mountpoint = "/";           mountOptions = [ "compress=${cfg.compress}" "noatime" ]; };
                "@home"      = { mountpoint = "/home";       mountOptions = [ "compress=${cfg.compress}" "noatime" "nodev" "nosuid" ]; };
                "@nix"       = { mountpoint = "/nix";        mountOptions = [ "compress=${cfg.compress}" "noatime" "nodev" "nosuid" ]; };
                "@var_log"   = { mountpoint = "/var/log";    mountOptions = [ "compress=${cfg.compress}" "noatime" "nodev" "nosuid" "noexec" ]; };
                "@snapshots" = { mountpoint = "/.snapshots"; mountOptions = [ "compress=${cfg.compress}" "noatime" "nodev" "nosuid" "noexec" ]; };
              };
            };
          };
        };
      };
    };
  };
}
