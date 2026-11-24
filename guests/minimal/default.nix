# guests/minimal/default.nix
/**
  Minimal headless CLI sandbox Guest VM definition (`guests.minimal`) with only
  core systems/scripting toolchains (C, Lua, Fennel, Janet, Perl) and GUI disabled.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimal;
  delta = vmLib.mixins.minimal // {
    name        = "minimal";
    description = "Minimal CLI sandbox VM (C, Lua, Fennel, Janet, Perl; no GUI)";
  };
}
