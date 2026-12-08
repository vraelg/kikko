/**
  Plain, auditable 4K-aligned LUKS2 + Btrfs Disko layout for `templates/bare`.

  Edit `device` below before running Disko — Disko DESTROYS all data on `device`.

  # Type

  ```nix
  NixOSModule
  ```
*/
{ ... }:
{
  disko.devices = {
    disk.main = {
      type   = "disk";
      device = "/dev/nvme0n1"; # CHANGE THIS — check `lsblk` first!
      content = {
        type = "gpt";
        partitions = {
          esp = {
            size    = "512M";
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
              name            = "crypted-root";
              extraFormatArgs = [
                "--type" "luks2"
                "--sector-size" "4096"
                "--pbkdf" "argon2id"
              ];
              settings.allowDiscards = true;
              content = {
                type       = "btrfs";
                extraArgs  = [ "-f" "--csum" "xxhash" ];
                subvolumes = {
                  "@" = {
                    mountpoint   = "/";
                    mountOptions = [ "compress=zstd:3" "noatime" ];
                  };
                  "@home" = {
                    mountpoint   = "/home";
                    mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" ];
                  };
                  "@nix" = {
                    mountpoint   = "/nix";
                    mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" ];
                  };
                  "@var_log" = {
                    mountpoint   = "/var/log";
                    mountOptions = [ "compress=zstd:3" "noatime" "nodev" "nosuid" "noexec" ];
                  };
                };
              };
            };
          };
        };
      };
    };
  };
}
