# guests/apple/default.nix
/**
  Apple & Darwin ecosystem Guest VM definition (`guests.apple`) providing Swift,
  Objective-C/C++, `cctools`, and `rcodesign` with Linux Wayland GUI forwarding.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.apple // {
    name        = "apple";
    description = "Swift, Objective-C/C++, cctools & rcodesign development VM";
  };
}
