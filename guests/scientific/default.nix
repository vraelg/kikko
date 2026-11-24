# guests/scientific/default.nix
/**
  Numerical and scientific computing Guest VM definition (`guests.scientific`)
  providing Python, Julia, and C/C++ toolchains with Linux Wayland GUI forwarding.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.scientific // {
    name        = "scientific";
    description = "Python, Julia & C/C++ numerical computing VM";
  };
}
