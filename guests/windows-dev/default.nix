# guests/windows-dev/default.nix
/**
  Full Windows GUI cross-compilation and runtime Guest VM definition
  (`guests.windows-dev` / `guests.windowsDev`) combining MinGW-w64, MSVC `cargo-xwin`,
  NSIS/MSI packaging, and Wine Wayland + DXVK execution.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.windowsDev // {
    name        = "windows-dev";
    description = "Full Windows GUI cross-compilation (MinGW + MSVC `cargo-xwin`) & Wine Wayland VM";
  };
}
