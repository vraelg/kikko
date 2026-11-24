# guests/clojure/default.nix
/**
  Clojure and Clojure-dialect family Guest VM definition (`guests.clojure` / `guests.clojureDialects`)
  providing JVM Clojure, ClojureScript, Carp, ClojureDart, Jank, Jolt, and let-go.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.clojureDialects // {
    name        = "clojure";
    description = "Clojure & Dialects VM (Clojure, ClojureScript, Carp, ClojureDart, Jank, Jolt, let-go)";
  };
}
