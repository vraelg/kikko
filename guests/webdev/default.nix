# guests/webdev/default.nix
/**
  Full-Stack Web Development Guest VM definition (`guests.webdev`), installing all 23 vendored
  Nix-managed starter project templates at `/usr/share/kikko/templates/webdev/<stack>` alongside
  their backing language toolchains.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.webdev // {
    name        = "webdev";
    description = "Full-Stack Webdev VM + 23 Vendored Starter Templates (`/usr/share/kikko/templates/webdev/<stack>`)";
  };
}
