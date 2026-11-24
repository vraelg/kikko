# guests/rust/default.nix
/**
  Dedicated Rust, C, and Zig systems Guest VM definition (`guests.rust`) with
  Linux Wayland GUI forwarding.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.rust // {
    name        = "rust";
    description = "Dedicated Rust, C & Zig systems VM";
  };
}
