# av28 correction and validation

## Changes
- Request canonical portrait capture raster with a 1080-pixel short side.
- Apply ScreenCaptureKit per-frame CGImagePropertyOrientation in the encoder.
- Pace on source presentation timestamps rather than callback arrival time.
- Report separate received, submitted, and completed encoding counts.
- Windows receiver preserves embedded source timestamps with stream-copy.

## Checklist
- [x] Source-contract tests pass on Windows.
- [ ] Actual Swift pacer execution and unsigned iOS compilation pass in CI.
- [x] Windows parser/clock tests pass.
- [x] Windows Rust compile check passes.
- [x] Saved av27 regression retains 974 frames over 21.497 seconds.
- [ ] av28 IPA installed and moving PUBG footage visibly upright/full aspect.
- [ ] Incoming/submitted/encoded rates verified on the phone.
- [ ] Audio audibility and synchronization verified.

## Known limits
A 60 fps target is not proof of 60 unique frames. OS delivery, encoder and
thermal limits remain measurable device-side questions. Audio packets do not
yet carry shared source timestamps, so sample-accurate A/V alignment is not
established. Existing av27 recordings remain preserved, including incorrect
constant-rate diagnostic conversions; those are not corrected captures.
