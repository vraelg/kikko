# guests/video/default.nix
/**
  Non-Linear Video & Audio Editing Guest VM definition (`guests.video` / `guests.videoEditing`:
  Kdenlive, Shotcut, `ffmpeg-full`, MediaInfo, MKVToolNix, HandBrake, Frei0r, Audacity, SoX).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.video // {
    name          = "video";
    description   = "Video & Audio Editing VM (Kdenlive, Shotcut, FFmpeg-full, MKVToolNix, HandBrake, Audacity)";
    diskSizeGiB   = 128;
    maxRamPercent = 80;
  };
}
