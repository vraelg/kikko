# bricks/disko/zfs-native.nix
/**
  Standalone Kikko Disko brick: native OpenZFS (`aes-256-gcm`, `ashift=12`,
  `compression=zstd`) root pool with separated `root`, `home`, `nix`, and
  `var/log` datasets and a `0077` EFI System Partition.

  When vendored as `./disko.nix`, edit `# --- config.h ---` directly so standalone
  `disko --mode mount ./disko.nix` always targets the real disk without relying
  on remote options.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ disko.nixosModules.disko kikko.diskoModules.zfs-native ];
  kikko.disko = { disk = "/dev/nvme0n1"; zfsHostId = "8425e349"; };
  ```
*/
{ config, lib, ... }:
let
  # --- config.h ---
  defaults = {
    disk      = "/dev/nvme0n1"; # Target block device WIPED by Disko (check `lsblk`)
    espSize   = "512M";         # EFI System Partition size mounted at `/boot`
    poolName  = "rpool";        # OpenZFS root pool name
    ashift    = 12;             # ZFS pool ashift (`12` = 4K sectors)
    zfsHostId = "8425e349";     # 8-hex-digit per-machine hostId (`head -c4 /dev/urandom | od -An -tx4`)
  };
  # --- /config.h ---

  cfg   = config.kikko.disko;
  mkOpt = type: name: description: lib.mkOption { inherit type description; default = defaults.${name}; };
in
{
  options.kikko.disko = {
    disk      = mkOpt lib.types.str "disk"      "Target block device WIPED and partitioned by Disko (verify with `lsblk`).";
    espSize   = mkOpt lib.types.str "espSize"   "EFI System Partition size mounted at `/boot`.";
    poolName  = mkOpt lib.types.str "poolName"  "OpenZFS root pool name.";
    ashift    = mkOpt lib.types.int "ashift"    "ZFS pool ashift (`12` = 4K sectors).";
    zfsHostId = mkOpt lib.types.str "zfsHostId" "8-hex-digit `networking.hostId` required by OpenZFS.";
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
              content = { type = "zfs"; pool = cfg.poolName; };
            };
          };
        };
      };

      zpool.${cfg.poolName} = {
        type = "zpool";
        options = { ashift = toString cfg.ashift; autotrim = "on"; };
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
          root      = { type = "zfs_fs"; mountpoint = "/"; };
          home      = { type = "zfs_fs"; mountpoint = "/home";    options = { devices = "off"; setuid = "off"; }; };
          nix       = { type = "zfs_fs"; mountpoint = "/nix";     options = { devices = "off"; setuid = "off"; }; };
          "var/log" = { type = "zfs_fs"; mountpoint = "/var/log"; options = { devices = "off"; exec = "off"; setuid = "off"; }; };
        };
      };
    };
  };
}
