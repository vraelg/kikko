# guests/enterprise/default.nix
/**
  Enterprise polyglot Guest VM definition (`guests.enterprise`) combining JVM
  (Java 25, Scala 3, Mandrel), .NET (C#, F#), and Apple (Swift, Objective-C) toolchains.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.enterprise // {
    name        = "enterprise";
    description = "Enterprise JVM, .NET & Swift/ObjC VM (Java 25, Scala, Mandrel, C#, F#, Swift, Objective-C)";
  };
}
