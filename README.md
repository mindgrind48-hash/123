# GShot, stage 1

## Build on Windows
1. Every push to this repo builds the app on ubuntu-24.04-arm with owngoal-dev/xcodebuild-linux-action-arm64@v1.
2. Open the repo's Actions tab, wait for "Build IPA", download GShot-ipa and unzip it.
3. Install GShot.ipa with Sideloadly and your Apple ID.
4. On iPhone: turn on Settings > Privacy & Security > Developer Mode, and trust your profile under Settings > General > VPN & Device Management.

A free Apple ID signature expires after 7 days; sideload again then.

## In this stage
Zero process (Bayer RAW DNG) and HDR+ style merge (3-15 frames), back main camera.

## Not yet
Night Sight, Portrait, skin smoothing, texture editing, moving-object ghost removal.
