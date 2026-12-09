/**
  Plain, auditable 4K-aligned LUKS2 + Btrfs Disko layout for `templates/bare`.

  Edit `disk` inside `# --- config.h ---` before running Disko — Disko DESTROYS
  all data on `disk`. Keeps all device paths local to this file so standalone
  `disko --mode mount ./disko.nix` works identically during LiveUSB recovery.

  # Type

  ```nix
  NixOSModule
  ```
*/
{ ... }:
let
  # --- config.h ---
  disk          = "/dev/nvme0n1"; # CHANGE THIS — check `lsblk` first!
  espSize       = "1G";
  mapperName    = "crypted-root";
  sectorSize    = 4096;
  allowDiscards = true;
  csum          = "xxhash";
  compress      = "zstd:3";
  # --- /config.h ---
in
{
  disko.devices.disk.main = {
    type   = "disk";
    device = disk;
    content = {
      type = "gpt";
      partitions = {
        esp = {
          size    = espSize;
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
            name            = mapperName;
            extraFormatArgs = [ "--type" "luks2" "--sector-size" (toString sectorSize) "--pbkdf" "argon2id" ];
            settings.allowDiscards = allowDiscards;
            content = {
              type      = "btrfs";
              extraArgs = [ "-f" "--csum" csum ];
              subvolumes = {
                "@"          = { mountpoint = "/";           mountOptions = [ "compress=${compress}" "noatime" ]; };
                "@home"      = { mountpoint = "/home";       mountOptions = [ "compress=${compress}" "noatime" "nodev" "nosuid" ]; };
                "@nix"       = { mountpoint = "/nix";        mountOptions = [ "compress=${compress}" "noatime" "nodev" "nosuid" ]; };
                "@var_log"   = { mountpoint = "/var/log";    mountOptions = [ "compress=${compress}" "noatime" "nodev" "nosuid" "noexec" ]; };
                "@snapshots" = { mountpoint = "/.snapshots"; mountOptions = [ "compress=${compress}" "noatime" "nodev" "nosuid" "noexec" ]; };
              };
            };
          };
        };
      };
    };
  };
}
