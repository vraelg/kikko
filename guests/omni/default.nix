# guests/omni/default.nix
/**
  Maximalist polyglot and multi-domain Guest VM definition (`guests.omni` / `guests.maximal`) enabling
  all 50 languages, all 15 domain stacks, Linux Wayland/X11 and Windows Wine GUI forwarding, and full cross-compilation.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.defaultVmDict;
  delta = vmLib.mixins.omni // {
    name        = "omni";
    description = "Maximalist polyglot & multi-domain VM (All 50 languages + All 15 Domains + Linux/Windows GUI + Full Cross-Compilation)";
  };
}
