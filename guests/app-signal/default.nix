# guests/app-signal/default.nix
/**
  Compartmentalized Signal Desktop encrypted messenger App Guest VM definition
  (`guests.app-signal` / `guests.appSignal`) lifted from Omarchy's communication suite
  with mediated playback audio and explicit clipboard isolation.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.audio vmLib.mixins.explicitClipboard ];
    name          = "app-signal";
    description   = "Compartmentalized Signal Messenger App VM (`waypipe --vsock` + explicit clipboard)";
    appCommand    = "signal-desktop --enable-wayland-ime";
    desktopName   = "Signal (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 40;
    maxRamPercent = 25;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    extraPackages = [ "signal-desktop" ];
  };
}
