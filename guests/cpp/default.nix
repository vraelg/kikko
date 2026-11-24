# guests/cpp/default.nix
/**
  Dedicated C, C++23/26, and Assembly systems Guest VM definition (`guests.cpp`)
  with Linux Wayland GUI forwarding.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.cpp // {
    name        = "cpp";
    description = "Dedicated C, C++23/26 & Assembly systems VM";
  };
}
