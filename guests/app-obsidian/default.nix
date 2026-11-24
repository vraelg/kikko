# guests/app-obsidian/default.nix
/**
  Compartmentalized airgapped Obsidian Markdown knowledge-base App Guest VM definition
  (`guests.app-obsidian` / `guests.appObsidian`) lifted from Omarchy's productivity suite.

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
    name          = "app-obsidian";
    description   = "Compartmentalized Offline Obsidian Notes App VM (`waypipe --vsock`)";
    appCommand    = "obsidian --enable-wayland-ime";
    desktopName   = "Obsidian (Sandbox App VM)";
    hypervisor    = "qemu-kvm";
    maxCpuPercent = 40;
    maxRamPercent = 25;
    diskSizeGiB   = 16;
    swapFileGiB   = 2;
    extraPackages = [ "obsidian" ];
  };
}
