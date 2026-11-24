# guests/app-filen/default.nix
/**
  Compartmentalized Filen end-to-end encrypted cloud storage App Guest VM definition
  (`guests.app-filen` / `guests.appFilen`).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.filen ];
    name          = "app-filen";
    description   = "Compartmentalized Filen E2EE Cloud Drive App VM (`waypipe --vsock`)";
    appCommand    = "filen-desktop";
    desktopName   = "Filen Drive (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 35;
    maxRamPercent = 25;
    diskSizeGiB   = 32;
    swapFileGiB   = 4;
  };
}
