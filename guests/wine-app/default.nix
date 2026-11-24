# guests/wine-app/default.nix
/**
  General-purpose Win32/.NET desktop application bottle Guest VM definition
  (`guests.wine-app` / `guests.wineApp`), layering mediated PipeWire audio playback
  (`mixins.audio`) atop `guests.windows-gui` (`wine-gui`, `wine-install`, `winetricks`,
  DXVK/VKD3D, ClearType subpixel smoothing, and synced `/usr/local/share/fonts`).

  Composes cleanly with any domain or language mixin (`guests.wine-app vmLib.mixins.embedded`,
  `guests.wine-app vmLib.mixins.dba`, `guests.ux-wine`).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }@args:
(import ../windows-gui args) vmLib.mixins.audio {
  name        = "wine-app";
  description = "General-Purpose Win32/.NET Application Bottle VM (Wine Wayland + DXVK, `wine-install`, ClearType, Audio)";
}
