# guests/functional/default.nix
/**
  Functional programming and Lisp/Scheme Guest VM definition (`guests.functional`)
  including Haskell, OCaml, Standard ML, Clojure, SBCL, Guile, Gambit, Chicken, and Janet.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = (vmLib.combineDicts {} [ vmLib.mixins.functional vmLib.mixins.lisp ]) // {
    name        = "functional";
    description = "Functional & Lisp/Scheme VM (Haskell, OCaml, SML, Clojure, SBCL, Guile, Gambit, Chicken, Janet)";
  };
}
