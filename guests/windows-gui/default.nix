# guests/windows-gui/default.nix
/**
  Lean Windows (`.exe`/`.msi`) and Linux GUI sandbox Guest VM definition (`guests.windows-gui` /
  `guests.windowsGui` / `guests.wine`) built on `minimalGui` + `windowsGui` (Wine Wayland,
  DXVK/VKD3D, `wine-gui`, `wine-install`, and automatic ClearType/font-synced `~/.wine` init)
  without pulling in multi-language compiler toolchains.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.windowsGui // {
    name        = "windows-gui";
    description = "Lean Windows (.exe/.msi) & Linux GUI sandbox VM (Wine Wayland + DXVK + `wine-gui` + `wine-install`)";
  };
}
