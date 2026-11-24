# guests/app-kdenlive/default.nix
/**
  Compartmentalized offline Kdenlive non-linear video editor App Guest VM definition
  (`guests.app-kdenlive` / `guests.appKdenlive`) with mediated playback audio and `network.mode = "offline"`.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.video vmLib.mixins.offline ];
    name          = "app-kdenlive";
    description   = "Compartmentalized Offline Kdenlive Video Editor App VM (`waypipe --vsock` + audio)";
    appCommand    = "kdenlive";
    desktopName   = "Kdenlive (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 75;
    maxRamPercent = 60;
    diskSizeGiB   = 64;
    swapFileGiB   = 8;
  };
}
