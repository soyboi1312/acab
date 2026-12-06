#!/bin/sh
# Renders frames.html over every shots/<name>.png into out/6.9in/<name>.jpg (1320x2868, App Store
# Connect's 6.9-inch slot) and out/6.3in/<name>.jpg (1206x2622, its 6.1/6.3-inch slot, scaled: the
# two aspect ratios differ by 0.07%). JPEG, as App Store Connect rejects an alpha channel. Captions
# are in frames.html.
#
# Shots: Debug build on the iPhone 17 Pro Max simulator (1320x2868), status bar set first with
#   xcrun simctl status_bar <udid> override --time 9:41 --dataNetwork wifi --wifiBars 3 \
#     --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
# launched with
#   xcrun simctl launch <udid> tech.beacons.app -demo -demoStream -noSampleBanner   (add -detail for 3-detail)
# and saved with `xcrun simctl io <udid> screenshot shots/<name>.png`. 5-lockscreen needs a real
# iPhone: sample mode never starts Live Mode.
set -e
cd "$(dirname "$0")"
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
rm -rf out && mkdir -p out/6.9in out/6.3in
for f in shots/*.png; do
  name=$(basename "$f" .png)
  "$CHROME" --headless=new --hide-scrollbars --force-device-scale-factor=1 --window-size=1320,2868 \
    --allow-file-access-from-files --virtual-time-budget=3000 \
    --screenshot="$PWD/out/$name.png" "file://$PWD/frames.html?shot=$name" 2>/dev/null
  sips -s format jpeg -s formatOptions 92 "out/$name.png" --out "out/6.9in/$name.jpg" >/dev/null
  sips -s format jpeg -s formatOptions 92 -z 2622 1206 "out/$name.png" --out "out/6.3in/$name.jpg" >/dev/null
  rm "out/$name.png"
  echo "out/6.9in/$name.jpg out/6.3in/$name.jpg"
done
