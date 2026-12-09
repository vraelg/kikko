# bricks/disko/xfs-thin-lvm.nix
/**
  Standalone Kikko Disko brick: 4K-aligned LUKS2 (Argon2id) + LVM2 thin-pool +
  XFS logical volumes (`root`, `home`, `nix`, `var_log`) with `dmeventd`
  auto-extension enabled.

  When vendored as `./disko.nix`, edit `# --- config.h ---` directly so standalone
  `disko --mode mount ./disko.nix` always targets the real disk without relying
  on remote options.

  # Type

  ```nix
  NixOSModule
  ```

  # Examples

  ```nix
  imports = [ disko.nixosModules.disko kikko.diskoModules.xfs-thin-lvm ];
  kikko.disko.disk = "/dev/nvme0n1";
  ```
*/
{ config, lib, ... }:
let
  # --- config.h ---
  defaults = {
    disk          = "/dev/nvme0n1"; # Target block device WIPED by Disko (check `lsblk`)
    espSize       = "512M";         # EFI System Partition size mounted at `/boot`
    mapperName    = "crypted-root"; # dm-crypt mapper name for LUKS2 PV
    vgName        = "vg0";          # LVM2 volume group name
    thinPoolName  = "thinpool";     # LVM2 thin-pool name inside `vgName`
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
    mapperName    = mkOpt lib.types.str  "mapperName"    "dm-crypt mapper name for the LUKS2 physical volume.";
    vgName        = mkOpt lib.types.str  "vgName"        "LVM2 volume group name.";
    thinPoolName  = mkOpt lib.types.str  "thinPoolName"  "LVM2 thin-pool name inside `vgName`.";
    sectorSize    = mkOpt lib.types.int  "sectorSize"    "LUKS2 physical sector size in bytes.";
    allowDiscards = mkOpt lib.types.bool "allowDiscards" "Pass TRIM/discard through LUKS2 (`allowDiscards`).";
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
                extraFormatArgs = [ "--type" "luks2" "--sector-size" (toString cfg.sectorSize) "--pbkdf" "argon2id" ];
                settings.allowDiscards = cfg.allowDiscards;
                content = { type = "lvm_pv"; vg = cfg.vgName; };
              };
            };
          };
        };
      };

      lvm_vg.${cfg.vgName} = {
        type = "lvm_vg";
        lvs = {
          ${cfg.thinPoolName} = { size = "95%FREE"; lvm_type = "thin-pool"; };
          root    = { size = "40G"; lvm_type = "thinlv"; pool = cfg.thinPoolName; content = { type = "filesystem"; format = "xfs"; mountpoint = "/";        mountOptions = [ "noatime" ]; }; };
          home    = { size = "80G"; lvm_type = "thinlv"; pool = cfg.thinPoolName; content = { type = "filesystem"; format = "xfs"; mountpoint = "/home";    mountOptions = [ "noatime" "nodev" "nosuid" ]; }; };
          nix     = { size = "80G"; lvm_type = "thinlv"; pool = cfg.thinPoolName; content = { type = "filesystem"; format = "xfs"; mountpoint = "/nix";     mountOptions = [ "noatime" "nodev" "nosuid" ]; }; };
          var_log = { size = "10G"; lvm_type = "thinlv"; pool = cfg.thinPoolName; content = { type = "filesystem"; format = "xfs"; mountpoint = "/var/log"; mountOptions = [ "noatime" "nodev" "nosuid" "noexec" ]; }; };
        };
      };
    };
  };
}
