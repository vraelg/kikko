# guests/app-pinta/default.nix
/**
  Compartmentalized airgapped Pinta raster image editor App Guest VM definition
  (`guests.app-pinta` / `guests.appPinta`) lifted from Omarchy's creative suite.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.offline ];
    name          = "app-pinta";
    description   = "Compartmentalized Offline Pinta Image Editor App VM (`waypipe --vsock`)";
    appCommand    = "pinta";
    desktopName   = "Pinta (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 40;
    maxRamPercent = 20;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    extraPackages = [ "pinta" ];
  };
}
