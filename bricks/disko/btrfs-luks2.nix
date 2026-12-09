# bricks/disko/btrfs-luks2.nix
/**
  Standalone Kikko Disko brick: 4K-aligned LUKS2 (Argon2id) + Btrfs
  (`--csum xxhash`, `zstd:3`, monthly `autoScrub`) with separated `@`, `@home`,
  `@nix`, `@var_log`, and `@snapshots` subvolumes and a hardened `1G` EFI
  System Partition (`fmask=0077`, `dmask=0077`, `nodev`, `nosuid`, `noexec`,
  `flush`).

  Dual-mode: works both as a NixOS module (`imports = [ kikko.diskoModules.btrfs-luks2 ]`)
  and standalone with `disko --mode mount ./disko.nix` (`config ? null`). When
  vendored as `./disko.nix`, edit `# --- config.h ---` directly.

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
args@{ config ? null, lib, ... }:
let
  # --- config.h ---
  defaults = {
    disk          = "/dev/nvme0n1"; # Target block device WIPED by Disko (check `lsblk`)
    espSize       = "1G";           # EFI System Partition size mounted at `/boot`
    mapperName    = "crypted-root"; # dm-crypt mapper name for LUKS2 root container
    sectorSize    = 4096;           # LUKS2 physical sector size (4096 for 4Kn NVMe/SSD)
    allowDiscards = true;           # Pass TRIM/discard through LUKS2
    csum          = "xxhash";       # Btrfs checksum algorithm (`xxhash`/`blake2`/`sha256`/`crc32c`)
    compress      = "zstd:3";       # Btrfs transparent compression mount option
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
                type      = "btrfs";
                extraArgs = [ "-f" "--csum" c.csum ];
                subvolumes = {
                  "@"          = { mountpoint = "/";           mountOptions = [ "compress=${c.compress}" "noatime" ]; };
                  "@home"      = { mountpoint = "/home";       mountOptions = [ "compress=${c.compress}" "noatime" "nodev" "nosuid" ]; };
                  "@nix"       = { mountpoint = "/nix";        mountOptions = [ "compress=${c.compress}" "noatime" "nodev" "nosuid" ]; };
                  "@var_log"   = { mountpoint = "/var/log";    mountOptions = [ "compress=${c.compress}" "noatime" "nodev" "nosuid" "noexec" ]; };
                  "@snapshots" = { mountpoint = "/.snapshots"; mountOptions = [ "compress=${c.compress}" "noatime" "nodev" "nosuid" "noexec" ]; };
                };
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
      csum          = mkOpt (lib.types.enum [ "xxhash" "blake2" "sha256" "crc32c" ]) "csum" "Btrfs checksum algorithm (`--csum`).";
      compress      = mkOpt lib.types.str  "compress"      "Btrfs transparent compression mount option.";
    };

    config = {
      services.btrfs.autoScrub = {
        enable      = lib.mkDefault true;
        interval    = lib.mkDefault "monthly";
        fileSystems = lib.mkDefault [ "/" ];
      };
      disko.devices = mkDevices config.kikko.disko;
    };
  }
