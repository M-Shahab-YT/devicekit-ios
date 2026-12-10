# Simple USB capture preset — 2.7 / build 27

- ScreenCaptureKit output short side: 1080 pixels.
- Long side: screen aspect ratio, rounded to the nearest even pixel.
  For 2796x1290, requested landscape output is 2340x1080.
- Fixed encoder/pacing target: 60 fps. Actual delivered/encoded fps requires
  real-device measurement and is not guaranteed by this setting.
- No Flip control or 180-degree processing; use the grip that worked with
  Flip OFF in av26. No FPS selector or saved FPS override.
- Existing 110 Mbps bitrate target, audio, rings and USB transport retained.
- Desktop recorder must still be set to 60 fps and rotation 0.
- Start capture with the phone already in the desired landscape orientation.
- This preset applies to native capture on iOS 27+, not ReplayKit fallback.

Validation: Python source-contract checks and unsigned iOS CI compilation.
On-device verification still needed: actual output size, orientation, sustained
frame rate, audible audio and A/V synchronization.
