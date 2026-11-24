# guests/hyprland-dev/default.nix
/**
  Hyprland Core C++26, QuickShell, and Qt6/QML desktop development Guest VM definition
  (`guests.hyprland-dev` / `guests.hyprland` / `guests.hyprlandDev`).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.hyprland // {
    name        = "hyprland-dev";
    description = "Hyprland Core C++26, QuickShell & Qt6 QML desktop development VM";
  };
}
