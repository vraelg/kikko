# guests/systems/default.nix
/**
  Systems programming Guest VM definition (`guests.systems`) providing C, C++,
  Rust, Zig, Assembly, Ada/SPARK, D, Hare, Nim, and V toolchains.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.systems // {
    name        = "systems";
    description = "Systems programming VM (C, C++, Rust, Zig, Assembly, Ada, D, Hare, Nim, V)";
  };
}
