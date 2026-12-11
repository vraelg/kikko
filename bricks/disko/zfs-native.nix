# bricks/disko/zfs-native.nix
/**
  Standalone Kikko Disko brick: native OpenZFS (`aes-256-gcm`, `ashift=12`,
  `compression=zstd`) root pool with `canmount=noauto` datasets (`root`,
  `home`, `nix`, `var/log`), `boot.zfs.devNodes = "/dev/disk/by-partlabel"`
  aligned with Disko GPT labels, and a hardened `1G` EFI System Partition.

  Dual-mode: works both as a NixOS module (`imports = [ kikko.diskoModules.zfs-native ]`)
  and standalone with `disko --mode mount ./disko.nix` (`config ? null`). When
  vendored as `./disko.nix`, edit `# --- config.h ---` directly (and ALWAYS
  `sudo umount -R /mnt && sudo zpool export rpool` before rebooting from a
  LiveUSB because `boot.zfs.forceImportRoot = false`).

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ disko.nixosModules.disko kikko.diskoModules.zfs-native ];
  kikko.disko = { disk = "/dev/nvme0n1"; zfsHostId = "a1b2c3d4"; };
  ```
*/
args@{ config ? null, lib, ... }:
let
  # --- config.h ---
  defaults = {
    disk      = "/dev/nvme0n1"; # Target block device WIPED by Disko (check `lsblk`)
    espSize   = "1G";           # EFI System Partition size mounted at `/boot`
    poolName  = "rpool";        # OpenZFS root pool name
    ashift    = 12;             # ZFS pool ashift (`12` = 4K sectors)
    zfsHostId = "a1b2c3d4";     # Unique 8-hex hostId (`head -c4 /dev/urandom | od -An -tx4 | tr -d ' \n'`; never 8425e349)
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
          zfs = {
            size    = "100%";
            content = { type = "zfs"; pool = c.poolName; };
          };
        };
      };
    };

    zpool.${c.poolName} = {
      type = "zpool";
      options = { ashift = toString c.ashift; autotrim = "on"; };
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
        root      = { type = "zfs_fs"; mountpoint = "/";         options = { canmount = "noauto"; }; };
        home      = { type = "zfs_fs"; mountpoint = "/home";     options = { canmount = "noauto"; devices = "off"; setuid = "off"; }; };
        nix       = { type = "zfs_fs"; mountpoint = "/nix";      options = { canmount = "noauto"; devices = "off"; setuid = "off"; }; };
        var       = { type = "zfs_fs"; options = { canmount = "off"; mountpoint = "none"; }; };
        "var/log" = { type = "zfs_fs"; mountpoint = "/var/log";  options = { canmount = "noauto"; devices = "off"; exec = "off"; setuid = "off"; }; };
      };
    };
  };
in
if !(args ? options) then
  { disko.devices = mkDevices defaults; }
else
  {
    options.kikko.disko = {
      disk      = mkOpt lib.types.str "disk"      "Target block device WIPED and partitioned by Disko (verify with `lsblk`).";
      espSize   = mkOpt lib.types.str "espSize"   "EFI System Partition size mounted at `/boot`.";
      poolName  = mkOpt lib.types.str "poolName"  "OpenZFS root pool name.";
      ashift    = mkOpt lib.types.int "ashift"    "ZFS pool ashift (`12` = 4K sectors).";
      zfsHostId = mkOpt lib.types.str "zfsHostId" "Unique 8-hex-digit `networking.hostId` required by OpenZFS.";
    };

    config = {
      assertions = [
        {
          assertion = builtins.match "[0-9a-fA-F]{8}" config.kikko.disko.zfsHostId != null
            && lib.toLower config.kikko.disko.zfsHostId != "8425e349";
          message = "kikko.disko.zfsHostId must be an 8-hex-digit ID distinct from the NixOS Minimal ISO default (8425e349).";
        }
      ];
      networking.hostId             = lib.mkDefault config.kikko.disko.zfsHostId;
      boot.supportedFilesystems     = [ "zfs" ];
      boot.zfs.devNodes             = lib.mkDefault "/dev/disk/by-partlabel";
      boot.zfs.forceImportRoot      = false;
      services.zfs.autoScrub.enable = true;
      disko.devices                 = mkDevices config.kikko.disko;
    };
  }
