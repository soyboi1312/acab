# beacons, iOS

The iPhone app. It pairs with a beacon, OUI-Spy, Mesh-Detect, or ESP32-C5 board over
Bluetooth and shows you what it's picking up as it happens. It's the free, open-source
companion to the beacon (the board we sell), and it works just the same with the DIY
OUI-Spy, Mesh-Detect, and ESP32-C5 builds (the ESP32-C5 boards update over USB, not in
the app). How it talks to the board is written up in
[../docs/ble-protocol.md](../docs/ble-protocol.md).

> You'll need a real iPhone to do anything useful with it. Bluetooth doesn't work
> in the iOS Simulator, so actually connecting to a board only happens on a
> physical phone. The app itself builds and runs in the Simulator if you just
> want to look around.

## Opening it in Xcode

The Xcode project is generated from `project.yml` with
[XcodeGen](https://github.com/yonaskolb/XcodeGen), so it isn't stored in the repo.
First time through:

```bash
brew install xcodegen      # if you don't already have it
cd ios
xcodegen generate          # creates Beacons.xcodeproj
open Beacons.xcodeproj
```

Then in Xcode, pick your signing team for both targets, Beacons and BeaconsWidget
(under Signing & Capabilities), plug in your iPhone, and press Run. `project.yml` bakes in
the maintainer's team (`DEVELOPMENT_TEAM`), bundle IDs and App Group, and `xcodegen
generate` puts them back, so to build on your own team, change them in `project.yml` and
regenerate. The first run on a new phone
also needs Developer Mode turned on, under Settings → Privacy & Security →
Developer Mode, and you'll need to unlock the phone so Xcode can finish setting
it up.

Not a fan of XcodeGen? A hand-made project needs more than `Beacons/` now: the
NordicDFU Swift package (pinned in `project.yml`), a widget extension built from
`BeaconsWidget/` plus the files in `Beacons/Shared/`, the App Group on both targets, and
the Info.plist keys `project.yml` sets. XcodeGen is the supported path.

## On the Mac

The same target builds for Mac Catalyst: pick **My Mac (Mac Catalyst)** as the run
destination. It runs in the Mac idiom (device family 6: real Mac controls at full size, with
the Mac's own sizes in the Mac fences of `Beacons/Views/Theme.swift`) and needs macOS 27.2 or
later. Its four tabs are a sidebar, with the board's name and state under them. It scans,
pairs and connects like the phone app. **Settings…** (⌘,) opens this Mac's notification and
display settings in a sheet. The widget, Live Activities and
Live Mode stay iPhone-only (the Mac keeps Live Mode's "hide details" switch, on its
Notifications screen), and the Mac build signs with `Beacons/Beacons-Mac.entitlements`
(sandbox, Bluetooth, network, location, user-picked files, and a keychain access group, which
makes Xcode sign it with a provisioning profile).

For bench work, run the **Beacons Dev** scheme. It is a Debug build with bundle ID
`tech.beacons.app.dev` and no App Group, so it installs beside the store app without touching
the store app's widget or Live Mode setting. It does have its own offline-log key, though, so
give it a bench board: an iPhone shares one link per board between apps, and when both apps are
paired to the same board each pushes its own key, the board reports a key mismatch, and the store
app offers to erase the board's retained history. It logs every CoreBluetooth callback and every
call the app makes on the board link: discovery, connect and disconnect with error codes and
the app's reason for dropping a link, pairing, MTU, each read, write and notify with its size,
every parsed Status frame, and the co-processor updater's steps.
`Beacons/BLE/BLETrace.swift` describes the format and what is kept out of the log. Follow it
live with:

```bash
/usr/bin/log stream --predicate 'subsystem == "tech.beacons.app.dev"'
```

Each launch also writes a file named after the launch time. On the Mac it goes to
`~/Library/Containers/tech.beacons.app.dev/Data/Documents/ble-trace/`, and on a phone to the
app's Documents folder.

On the Mac, Beacons Dev also has **Debug > USB Console…** (⌥⌘U), a read-only view of a
plugged-in board's USB serial port. It shows the same text `firmware/tools/capture-log.py`
records: the boot report, `[ACAB]` detection lines and `[diag]`. It lists each port with the
board's MAC, opens it without resetting the board, reopens it after an unplug or a restart, and
saves the lines with Save…. It never writes to the board. Close any other reader of the port
first, because two readers split the text. Only the Dev build carries the serial entitlement
(`Beacons/Beacons-Mac-Dev.entitlements`).

## What's inside

```
ios/
├── project.yml                  # XcodeGen spec: app, widget and test targets, NordicDFU package
├── Beacons/
│   ├── ACABApp.swift            # the app entry point
│   ├── Models/                  # the data: device types, detections, status, firmware manifest
│   ├── BLE/
│   │   ├── ACABProfile.swift    # the Bluetooth service + characteristic IDs
│   │   ├── BLEManager.swift     # all the Bluetooth and location plumbing
│   │   └── BLEManager+OTA.swift # in-app firmware updates (+NrfDFU, +CombinedUpdate for the second radio)
│   ├── Shared/                  # code the widget extension compiles too
│   ├── Resources/               # fonts, Info.plist and the FAQ (faq-content.json)
│   └── Views/
│       ├── Theme.swift          # the look: dark, crimson accent, JetBrains Mono for telemetry
│       ├── Components.swift     # shared bits (wordmark, signal bars, radar, ...)
│       ├── RootView.swift       # the connect screen or the four tabs (MainTabView)
│       ├── ConnectView.swift    # find and pick a board
│       ├── DashboardView.swift  # Status: the radar "what's around me" home screen
│       ├── MapTabView.swift     # Map: everything located, on a map
│       ├── DetectionsView.swift # the Log: active / new / all, search, tools menu, CSV + GPX export
│       ├── DetectionDetailView.swift
│       └── SettingsView.swift   # the Beacon tab (DeviceView): radios, buzzer, firmware, about
├── BeaconsWidget/               # widget extension: home-screen widget, Live Activity, Drive Mode control
├── BeaconsTests/                # unit tests
└── BeaconsUITests/              # UI tests (the Log tools menu while the feed streams)
```

## How it talks to the board

The app looks for a board advertising the ACAB service, subscribes to its
detection and status updates, and writes settings back when you flip a radio or
the buzzer. If you ever change the firmware's IDs or message format, update
`ACABProfile.swift` and the matching models so the two stay in step.

On connect the firmware negotiates a **512-byte ATT MTU** so the status and richer
drone records fit one notify; iOS decides the final value, and `BLEManager+OTA`
reads back `maximumWriteValueLength` for its chunk size rather than assuming 512.
Dual-radio beacon boards add a co-processor-alive flag (`co`) to the status JSON;
`SettingsView.swift` (the Beacon tab's `DeviceView`) shows a fault banner when it reads `false`, meaning the board's
companion BLE scanner has gone silent (its half of detection is dark).

## Where it's at

It's a working app: connect to a board, watch detections on a radar dashboard and
a map, browse and export the Log, check the board's firmware version, and tune
its radios and buzzer. Firmware updates are built in: the app checks a hosted
manifest for the latest version (no App Store release needed when firmware ships)
and, on OTA-capable boards, pushes the update over Bluetooth with progress and a
safe rollback; older boards get pointed at the browser flasher.
