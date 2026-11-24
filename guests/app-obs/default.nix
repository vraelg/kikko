# guests/app-obs/default.nix
/**
  Compartmentalized OBS Studio Wayland broadcast App Guest VM definition (`guests.app-obs` / `guests.appObs`)
  with mediated playback + microphone audio (`audioMic`) and `domains.streaming = true`.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.streaming ];
    name          = "app-obs";
    description   = "Compartmentalized OBS Studio Streaming App VM (`waypipe --vsock` + mediated audioMic)";
    appCommand    = "obs";
    desktopName   = "OBS Studio (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 75;
    maxRamPercent = 50;
    diskSizeGiB   = 32;
    swapFileGiB   = 4;
  };
}
