# guests/ux-wine/default.nix
/**
  Wine-enabled UX, usability, prototyping, and UI design Guest VM definition
  (`guests.ux-wine` / `guests.uxWine`), layered cleanly atop `guests.wine-app` with
  `vmLib.mixins.ux` (Lighthouse, Playwright, Inkscape, Krita, GIMP, FreeRDP).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }@args:
(import ../wine-app args) vmLib.mixins.ux {
  name        = "ux-wine";
  description = "UX & Proprietary Win32/.NET Prototyping VM (`guests.wine-app` + `domains.ux`)";
}
