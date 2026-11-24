# guests/streaming/default.nix
/**
  Online Video Streaming & broadcast Guest VM definition (`guests.streaming`: OBS Studio +
  `wlrobs`/`obs-vkcapture`/`obs-pipewire-audio-capture`/`obs-websocket`, Streamlink, `ffmpeg-full`, `yt-dlp`, `mpv`, `v4l-utils`, mediated `audioMic`).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```

  # Notes

  Hardened VirtIO Guest kernels omit physical USB/V4L2 webcam capture (`USB = no`,
  `MEDIA_SUPPORT = no`); OBS Studio and FFmpeg capture Guest Wayland windows (`wlrobs`),
  mediated audio (`audioMic`), and network streams (SRT/RTMP/NDI).
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.streaming // {
    name        = "streaming";
    description = "Online Video Streaming VM (OBS Studio + wlrobs/websocket, Streamlink, FFmpeg-full, yt-dlp, audioMic)";
  };
}
