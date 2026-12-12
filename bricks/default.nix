# bricks/default.nix
/**
  Index of Kikko's standalone, zero-`kikkoVars` NixOS utility bricks exported as
  `flake.nixosModules.*`.

  Every brick in this directory uses only standard NixOS module arguments
  (`{ config, lib, pkgs, ... }:`) and plain `options.kikko.bricks.<name>.*` so
  skeptical humans can audit one small file, import it cleanly into any plain
  NixOS configuration, or copy-paste the single file straight out of Kikko.

  # Type

  ```nix
  AttrSet
  ```
*/
{
  polkit-ban             = ./polkit-ban.nix;
  mounts-softpanorama    = ./mounts-softpanorama.nix;
  etc-overlay-audit      = ./etc-overlay-audit.nix;
  boot-secure-limine     = ./boot-secure-limine.nix;
  ephemeral-root         = ./ephemeral-root.nix;
  pam-hardening          = ./pam-hardening.nix;
  wifi-iwd-impala        = ./wifi-iwd-impala.nix;
  net-dnscrypt-nftables  = ./net-dnscrypt-nftables.nix;
  ssh-sftp-airlock       = ./ssh-sftp-airlock.nix;
  kernel-hardened        = ./kernel-hardened.nix;
  desktop-hyprland-seatd = ./desktop-hyprland-seatd.nix;
  vm-isolated-host       = ./vm-isolated-host.nix;
  vm-gui-wayland         = ./vm-gui-wayland.nix;
  vm-patch-airlock       = ./vm-patch-airlock.nix;
  vm-app-guests          = ./vm-app-guests.nix;
  vm-gpu-passthrough     = ./vm-gpu-passthrough.nix;
  vm-sys-gui             = ./vm-sys-gui.nix;
}
