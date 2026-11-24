# guests/jvm/default.nix
/**
  JVM and GraalVM/Mandrel Guest VM definition (`guests.jvm`) providing Java 25,
  Scala 3, Clojure, ClojureScript, and Mandrel `native-image`.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.jvm // {
    name        = "jvm";
    description = "JVM & GraalVM/Mandrel VM (Java 25, Scala 3, Clojure, ClojureScript, Mandrel native-image)";
  };
}
