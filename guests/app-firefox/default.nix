# guests/app-firefox/default.nix
/**
  Compartmentalized Firefox Wayland App Guest VM definition (`guests.app-firefox` / `guests.appFirefox`),
  forwarding Firefox windows over `waypipe --vsock` (or opt-in `guests.app-firefox vmLib.mixins.crosvmGpu`
  for zero-copy `virtio-gpu` cross-domain Wayland) with mediated playback-only audio and Host-confirmed
  CTAPHID FIDO2 WebAuthn passkey support.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.audio vmLib.mixins.fido2 ];
    name          = "app-firefox";
    description   = "Compartmentalized Firefox Wayland App VM (mediated audio + CTAPHID FIDO2)";
    appCommand    = "firefox";
    desktopName   = "Firefox (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 50;
    maxRamPercent = 25;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    extraPackages = [ "firefox" ];
  };
}
