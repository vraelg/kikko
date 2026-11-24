# guests/app-libreoffice/default.nix
/**
  Compartmentalized airgapped LibreOffice & document productivity Wayland App Guest VM definition
  (`guests.app-libreoffice` / `guests.appLibreoffice`), forwarding LibreOffice, Xournal++, and
  PDF Arranger windows over `waypipe --vsock` with `domains.office = true` and `network.mode = "offline"`.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = {
    mixins        = [ vmLib.mixins.minimal vmLib.mixins.gui vmLib.mixins.office vmLib.mixins.offline ];
    name          = "app-libreoffice";
    description   = "Compartmentalized Offline LibreOffice & Document Suite App VM (`waypipe --vsock`)";
    appCommand    = "libreoffice";
    desktopName   = "LibreOffice (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 50;
    maxRamPercent = 25;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
  };
}
