# guests/web/default.nix
/**
  Full-stack Web and scripting Guest VM definition (`guests.web`) providing
  HTML/CSS, TypeScript/JavaScript, ReScript, PHP, Python, Go, Ruby, ClojureScript, Elm, and Gleam.

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.web // {
    name        = "web";
    description = "Full-stack Web & scripting VM (HTML/CSS, TS/JS, ReScript, PHP, Python, Go, Ruby, ClojureScript, Elm, Gleam)";
  };
}
