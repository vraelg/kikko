# guests/ux/default.nix
/**
  UX, usability, accessibility auditing, visual diffing, and vector/raster UI design Guest VM
  definition (`guests.ux`: Lighthouse, Playwright visual diff, Inkscape, Krita, GIMP, ImageMagick, WebP/AVIF).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.ux // {
    name        = "ux";
    description = "UX, Accessibility & UI Design VM (Lighthouse, Inkscape, Krita, GIMP, Playwright, WebP/AVIF)";
  };
}
