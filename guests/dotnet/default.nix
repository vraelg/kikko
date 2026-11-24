# guests/dotnet/default.nix
/**
  .NET C# and F#/Fable Guest VM definition (`guests.dotnet`) with Linux Wayland GUI forwarding.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.dotnet // {
    name        = "dotnet";
    description = ".NET C# & F#/Fable development VM";
  };
}
