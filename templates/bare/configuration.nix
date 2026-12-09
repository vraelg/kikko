/**
  Minimal, boring, human-auditable NixOS host configuration for `templates/bare`.

  Boots stock Linux 6.18 LTS to a plain TTY with `vim`, `git`, and a single `wheel`
  user. Everything beyond this base is added explicitly by importing standalone bricks
  (or writing plain NixOS options right here).

  # Type

  ```nix
  NixOSModule
  ```
*/
{ lib, pkgs, ... }:
{
  # Generate on target machine with `nixos-generate-config --no-filesystems --root /mnt`
  # and uncomment once `./hardware-configuration.nix` exists:
  # imports = [ ./hardware-configuration.nix ];

  networking.hostName = "myhost";
  time.timeZone       = "UTC";
  i18n.defaultLocale  = "en_US.UTF-8";

  boot.kernelPackages                  = lib.mkDefault pkgs.linuxPackages_6_18;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.grub = {
    enable     = true;
    efiSupport = true;
    device     = "nodev";
  };

  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # Minimal TTY baseline: no display manager, no SSH daemon running by default.
  services.openssh.enable = lib.mkDefault false;

  users.users.admin = {
    isNormalUser = true;
    extraGroups  = [ "wheel" ];
    # NOTE: `nixos-install` sets ONLY `root`'s password. Set `initialHashedPassword`
    # via `mkpasswd -m yescrypt`, or run `sudo nixos-enter --root /mnt -c 'passwd admin'`
    # before rebooting (required when `pam-hardening` disables root console login).
  };

  environment.systemPackages = with pkgs; [
    git
    vim
  ];

  # Keep this pinned to the NixOS release you originally installed.
  system.stateVersion = "26.05";
}
