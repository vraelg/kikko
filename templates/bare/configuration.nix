/**
  Minimal, boring, human-auditable NixOS host configuration for `templates/bare`.

  Boots stock Linux 6.18 LTS to a plain TTY with `vim`, `git`, and a single `wheel`
  user. Edit `# --- config.h ---` below directly; everything beyond this base is
  added by copying bricks into `./bricks/` (and listing them in `flake.nix`).

  # Type

  ```nix
  NixOSModule
  ```
*/
{ lib, pkgs, ... }:
let
  # --- config.h ---
  hostName              = "myhost";
  timeZone              = "UTC";
  locale                = "en_US.UTF-8";
  user                  = "admin";
  hashedPasswordFile    = "";    # Optional path (e.g. "/persist/static/passwords/admin") when users.mutableUsers = false
  stateVersion          = "26.05";
  includeHardwareConfig = false; # Flip to true after running nixos-generate-config --no-filesystems
  # --- /config.h ---
in
{
  imports = lib.optional includeHardwareConfig ./hardware-configuration.nix;

  networking.hostName = hostName;
  time.timeZone       = timeZone;
  i18n.defaultLocale  = locale;

  boot.kernelPackages                  = lib.mkDefault pkgs.linuxPackages_6_18;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.grub = {
    enable             = true;
    efiSupport         = true;
    device             = "nodev";
    configurationLimit = lib.mkDefault 10;
  };

  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # Minimal TTY baseline: no display manager, no SSH daemon running by default.
  services.openssh.enable = lib.mkDefault false;

  users.users.${user} = {
    isNormalUser = true;
    extraGroups  = [ "wheel" ];
    # NOTE: `nixos-install` sets ONLY `root`'s password. Set `hashedPasswordFile`
    # above (required when `users.mutableUsers = false`, e.g. `etc-overlay-audit`
    # or `ephemeral-root`), or run `sudo nixos-enter --root /mnt -c 'passwd admin'`
    # before rebooting (required when `pam-hardening` disables root console login).
  } // lib.optionalAttrs (hashedPasswordFile != "") {
    inherit hashedPasswordFile;
  };

  environment.systemPackages = with pkgs; [
    git
    vim
  ];

  # Keep this pinned to the NixOS release you originally installed.
  system.stateVersion = stateVersion;
}
