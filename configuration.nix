# configuration.nix
# =============================================================================
# Kikko Workstation Top-Level NixOS Module Importer
# =============================================================================
# User-facing Single Source of Truth lives in `./kikko.nix`.
# System architecture is modularized under `./modules/`:
#   - `./modules/kernel`  : Kernel selection, GRUB2 cryptodisk, LUKS2/bcachefs initrd & sysctl/modprobe hardening
#   - `./modules/host`    : Neutered Host hypervisor, bcachefs quotas, `/etc` gomplate, Hjem dotfiles & Hyprland desktop
#   - `./modules/guest`   : Polyglot Sandbox Guest VM synthesis engine (`mkGuestVmProfile` & SquashFS deduplication)
#   - `./modules/microvm` : Compartmentalized Desktop GUI App VMs (`appVms` & `kikko-app` Wayland forwarding)
#   - `./modules/cli`     : Host VM orchestration (`ai-vm-ctl`, `vmshell`, `vmfind`, `vmgui`, `kikko-menu`) & alignment validator
# =============================================================================
/**
  Top-level NixOS module aggregator importing Kikko's modular subsystems under
  `./modules/{options,kernel,host,guest,microvm,cli}`.

  # Type

  ```nix
  NixOSModule
  ```
*/
{ ... }:

{
  imports = [
    ./modules/options
    ./modules/kernel
    ./modules/host
    ./modules/guest
    ./modules/microvm
    ./modules/cli
  ];
}
