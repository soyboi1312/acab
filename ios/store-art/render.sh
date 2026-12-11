#!/bin/sh
# Renders frames.html over every shot into JPEGs (App Store Connect rejects an alpha channel).
# Captions and layout are in frames.html.
#   shots/<name>.png      -> out/6.9in/<name>.jpg (1320x2868, App Store 6.9-inch slot) and
#                            out/6.3in/<name>.jpg (1206x2622, its 6.1/6.3-inch slot, scaled: the two
#                            aspect ratios differ by 0.07%)
#   shots/play/<name>.png -> out/play/<name>.jpg  (1440x2560, Google Play phone screenshots)
#   shots/duo/<name>.png  -> out/duo/<name>.jpg   (2853x2007, App Store iPhone Duo slot)
#   shots/mac/<name>.png  -> out/mac/<name>.jpg   (2880x1800, Mac App Store, 16:10)
#
# iPhone shots: Debug build on the iPhone 17 Pro Max simulator (1320x2868), status bar set first with
#   xcrun simctl status_bar <udid> override --time 9:41 --dataNetwork wifi --wifiBars 3 \
#     --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
# launched with
#   xcrun simctl launch <udid> tech.beacons.app -demo -demoStream -noSampleBanner   (add -detail for 3-detail)
# and saved with `xcrun simctl io <udid> screenshot shots/<name>.png`. 5-lockscreen needs a real
# iPhone: sample mode never starts Live Mode.
# Duo shots: the same build and launch on the iPhone Duo simulator, posture open, saved with
#   xcrun simctl io <udid> screenshot --display=3 shots/duo/<name>.png   (the inner display)
# 3-detail there is the Log with a row open in the right pane.
# Play shots: Debug APK on a Pixel 7 Pro emulator (1440x3120), dark mode, SystemUI demo mode
# (clock 0941, full Wi-Fi, mobile hidden), launched with
#   adb shell am start -n tech.soyboi.beacons/tech.acab.app.MainActivity --ez no_sample_banner true
# then See How It Works > Skip, and saved with `adb exec-out screencap -p > shots/play/<name>.png`.
# Mac shots: a capture-only Debug build for Mac Catalyst, unsigned under its own app ID so it keeps
# its own settings (xcodebuild ... CODE_SIGNING_ALLOWED=NO PRODUCT_BUNDLE_IDENTIFIER=<capture id>).
# With Location allowed, sample data moves its pins to the Mac's own position
# (BLEManager.placeDemoDetections), so that build seeds with placeDemoDetections(around: nil) and
# skips startLocationIfNeeded() in seedDemoData: the pins stay on the San Francisco sample streets,
# as in the phone shots. A 1200x750 window (two columns, text large enough at 2880 wide):
#   defaults write <capture id> "NSWindow Frame MainSceneWindow" "156 99 1200 750 0 0 1512 948"
#   defaults write <capture id> mac.firstWindowSized -bool true
# launched in front (an inactive window draws grey traffic lights) with
#   open -n Beacons.app --args -ApplePersistenceIgnoreState YES -demo -demoStream -noSampleBanner -bluetoothIdle -tab <n>
# and saved with `screencapture -x -o -l <window id> shots/mac/<name>.png` while still in front.
# 3-detail is the Log with FlockSafety selected. Delete the capture ID's defaults, saved state and
# ~/Library/Preferences/group.tech.beacons.app.plist afterwards.
set -e
cd "$(dirname "$0")"
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
rm -rf out && mkdir -p out/6.9in out/6.3in out/play out/duo out/mac

# frame <target> <width> <height> <name>: renders out/<name>.png
frame() {
  "$CHROME" --headless=new --hide-scrollbars --force-device-scale-factor=1 --window-size="$2,$3" \
    --allow-file-access-from-files --virtual-time-budget=3000 \
    --screenshot="$PWD/out/$4.png" "file://$PWD/frames.html?target=$1&shot=$4" 2>/dev/null
}
jpeg() { sips -s format jpeg -s formatOptions 92 "$@" >/dev/null; }

for f in shots/*.png; do
  name=$(basename "$f" .png)
  frame iphone 1320 2868 "$name"
  jpeg "out/$name.png" --out "out/6.9in/$name.jpg"
  jpeg -z 2622 1206 "out/$name.png" --out "out/6.3in/$name.jpg"
  rm "out/$name.png"
  echo "out/6.9in/$name.jpg out/6.3in/$name.jpg"
done
for target in play duo mac; do
  case $target in play) size="1440 2560" ;; duo) size="2853 2007" ;; mac) size="2880 1800" ;; esac
  for f in shots/$target/*.png; do
    [ -e "$f" ] || continue
    name=$(basename "$f" .png)
    frame $target $size "$name"
    jpeg "out/$name.png" --out "out/$target/$name.jpg"
    rm "out/$name.png"
    echo "out/$target/$name.jpg"
  done
done
