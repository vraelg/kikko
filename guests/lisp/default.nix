# guests/lisp/default.nix
/**
  Lisp, Clojure-dialect, and Scheme family Guest VM definition (`guests.lisp` / `guests.scheme`)
  providing Clojure, ClojureScript, Carp, ClojureDart, Jank, Jolt, let-go, SBCL, Guile, Gambit,
  Chicken, Janet, and Fennel.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.lisp // {
    name        = "lisp";
    description = "Lisp, Clojure-dialect & Scheme VM (Clojure, CLJS, Carp, ClojureDart, Jank, Jolt, let-go, SBCL, Guile, Gambit, Chicken, Janet, Fennel)";
  };
}
