# guests/linux-gui/default.nix
/**
  Linux Wayland and X11 GUI sandbox Guest VM definition (`guests.linux-gui` /
  `guests.gui` / `guests.linuxGui`) with `gui-run` and `gui-headless-shot`.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = vmLib.mixins.gui // {
    name        = "linux-gui";
    description = "Linux Wayland/X11 GUI sandbox VM (`gui-run` + `gui-headless-shot`)";
  };
}
