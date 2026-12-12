# bricks/disko/xfs-thin-lvm.nix
/**
  Standalone Kikko Disko brick: 4K-aligned LUKS2 (Argon2id) + LVM2 thin-pool
  (`90%FREE` leaving VG headroom for `_tmeta` and data expansion) + XFS logical
  volumes (`root`, `home`, `nix`, `var_log`) with `dmeventd` auto-extension
  explicitly configured (`threshold = 80`, `percent = 20`) and a hardened `1G`
  EFI System Partition.

  Dual-mode: works both as a NixOS module (`imports = [ kikko.diskoModules.xfs-thin-lvm ]`)
  and standalone with `disko --mode mount ./disko.nix` (`config ? null`). When
  vendored as `./disko.nix`, edit `# --- config.h ---` directly.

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
args@{ config ? null, lib, ... }:
let
  # --- config.h ---
  defaults = {
    disk          = "/dev/nvme0n1"; # Target block device WIPED by Disko (check `lsblk`)
    espSize       = "1G";           # EFI System Partition size mounted at `/boot`
    mapperName    = "crypted-root"; # dm-crypt mapper name for LUKS2 PV
    vgName        = "vg0";          # LVM2 volume group name
    thinPoolName  = "thinpool";     # LVM2 thin-pool name inside `vgName`
    rootSize      = "40G";          # Virtual size of thin XFS `/` logical volume
    homeSize      = "80G";          # Virtual size of thin XFS `/home` logical volume
    nixSize       = "80G";          # Virtual size of thin XFS `/nix` logical volume
    varLogSize    = "10G";          # Virtual size of thin XFS `/var/log` logical volume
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
              content = { type = "lvm_pv"; vg = c.vgName; };
            };
          };
        };
      };
    };

    lvm_vg.${c.vgName} = {
      type = "lvm_vg";
      lvs = {
        # Reserve 10% free VG extents so dmeventd has room to auto-extend thinpool data + _tmeta.
        ${c.thinPoolName} = { size = "90%FREE"; lvm_type = "thin-pool"; };
        root    = { size = c.rootSize;   lvm_type = "thinlv"; pool = c.thinPoolName; content = { type = "filesystem"; format = "xfs"; mountpoint = "/";        mountOptions = [ "noatime" ]; }; };
        home    = { size = c.homeSize;   lvm_type = "thinlv"; pool = c.thinPoolName; content = { type = "filesystem"; format = "xfs"; mountpoint = "/home";    mountOptions = [ "noatime" "nodev" "nosuid" ]; }; };
        nix     = { size = c.nixSize;    lvm_type = "thinlv"; pool = c.thinPoolName; content = { type = "filesystem"; format = "xfs"; mountpoint = "/nix";     mountOptions = [ "noatime" "nodev" "nosuid" ]; }; };
        var_log = { size = c.varLogSize; lvm_type = "thinlv"; pool = c.thinPoolName; content = { type = "filesystem"; format = "xfs"; mountpoint = "/var/log"; mountOptions = [ "noatime" "nodev" "nosuid" "noexec" ]; }; };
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
      mapperName    = mkOpt lib.types.str  "mapperName"    "dm-crypt mapper name for the LUKS2 physical volume.";
      vgName        = mkOpt lib.types.str  "vgName"        "LVM2 volume group name.";
      thinPoolName  = mkOpt lib.types.str  "thinPoolName"  "LVM2 thin-pool name inside `vgName`.";
      rootSize      = mkOpt lib.types.str  "rootSize"      "Virtual size of thin XFS `/` logical volume.";
      homeSize      = mkOpt lib.types.str  "homeSize"      "Virtual size of thin XFS `/home` logical volume.";
      nixSize       = mkOpt lib.types.str  "nixSize"       "Virtual size of thin XFS `/nix` logical volume.";
      varLogSize    = mkOpt lib.types.str  "varLogSize"    "Virtual size of thin XFS `/var/log` logical volume.";
      sectorSize    = mkOpt lib.types.int  "sectorSize"    "LUKS2 physical sector size in bytes.";
      allowDiscards = mkOpt lib.types.bool "allowDiscards" "Pass TRIM/discard through LUKS2 (`allowDiscards`).";
    };

    config = {
      services.lvm = {
        enable           = true;
        boot.thin.enable = true;
        dmeventd.enable  = true;
      };
      # Upstream LVM2 defaults threshold=100 (disabled); use NixOS slash notation so it merges cleanly with services.lvm.
      environment.etc."lvm/lvm.conf".text = ''
        activation/thin_pool_autoextend_threshold = 80
        activation/thin_pool_autoextend_percent = 20
      '';
      disko.devices = mkDevices config.kikko.disko;
    };
  }
