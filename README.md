# GShot

Photo-only camera for iOS. Every push builds `GShot.ipa` on `ubuntu-24.04-arm` with
owngoal-dev/xcodebuild-linux-action-arm64@v1. Download the `GShot-ipa` artifact from the Actions tab
and install it with Sideloadly. A free Apple ID signature expires after 7 days.

## Modes
- **Photo**: HDR (3-frame bracket), HDR+ (3-15 short frames), HDR+ Enhanced (short frames plus 3 long).
- **Night Sight**: 3-15 frames, adaptive brightening. "Phone is braced" allows a longer shutter.
- **Portrait**: depth from TrueDepth or LiDAR/dual camera when available, with HDR or Night Sight.
- **Zero**: one untouched Bayer RAW (DNG).

Skin smoothing (3 levels) applies at capture. The in-app gallery adds skin, texture, clarity, grain,
glow, warmth and exposure editing, and saves a new copy.

## Limits
- Editing sliders are inside GShot, not inside Apple's Photos app.
- Fast-moving subjects fall back to the single reference frame, so they look noisier.
