![beacons: they're watching. watch back.](docs/img/banner.webp)

# beacons

**beacons** picks up the Wi-Fi and Bluetooth broadcasts of supported surveillance devices, such as license-plate readers, body cams, and drones, and shows them in the apps for iPhone, iPad, Mac, and Android. it runs on the beacon, our pocket-sized dual-radio detector, on Colonel Panic's OUI-Spy and Mesh-Detect boards, and on DIY ESP32-C5 boards (see [supported hardware](#supported-hardware)).

detection is passive: shipping firmware never probes, jams, spoofs, controls, or interferes with nearby devices. the board talks to the app over bonded, encrypted Bluetooth, and Mesh-Detect can also send alerts out as Meshtastic messages through its wired node.

read [limits](#limits) and [privacy](#privacy) before you rely on it.

## getting started

the apps are free, but live detection needs a [compatible board](#supported-hardware). without one, you can still use sample data and your saved Log.

- **try the app without hardware:** install it from the [App Store](https://apps.apple.com/us/app/beacons-surveillance-scanner/id6781841861) for iPhone, iPad, or Mac, or from [Google Play](https://play.google.com/store/apps/details?id=tech.soyboi.beacons) for Android, and tap **See How It Works** for a tour with made-up detections. requirements are under [the apps](#the-apps).
- **buy a beacon** on [Tindie](https://www.tindie.com/stores/soyboitech/) or [Etsy](https://www.etsy.com/shop/soyboitech): the slim model ([Tindie](https://www.tindie.com/products/soyboitech/beacon-slim-pocket-counter-surveillance-detector/), [Etsy](https://www.etsy.com/listing/4587255406/airtag-and-bluetooth-tracker-detector)) or the battery model ([Tindie](https://www.tindie.com/products/soyboitech/beacon-battery-pocket-counter-surveillance/), [Etsy](https://www.etsy.com/listing/4587261765/rechargeable-airtag-and-bluetooth)). [soyboi.tech](https://soyboi.tech) has current pricing and availability.
- **look up mapped license-plate cameras:** the [ALPR tracker](https://soyboi.tech/alpr-tracker) maps the cameras volunteers have put on OpenStreetMap in North America and Europe, and charts what was added and removed each day. it needs no app or hardware. data © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright).
- **flash your own OUI-Spy, Mesh-Detect, or ESP32-C5 board** with the [DIY flasher](https://soyboitech.github.io/beacons/); the [steps](#diy-oui-spy-mesh-detect-and-esp32-c5) are below.
- **connect a board:** turn it on, grant the connection access the app asks for, tap **Scan for Beacons**, pick your board, and approve the pairing request. the app then takes you through setup, including the optional location and notification permissions.
  - do the first pairing somewhere you trust: a board that has never been paired accepts the first device that asks.
  - to add another device later, or to pair again after one forgets the board, turn the board off and on and pair within two minutes; see the [pairing guide](docs/app-guide.md#try-it-or-connect-a-board).
- **get help** in the [getting-started guide](https://soyboi.tech/getting-started), the [app guide](docs/app-guide.md), and the [FAQ](https://soyboi.tech/faq), or [open an issue](https://github.com/soyboitech/beacons/issues).

<a id="the-beacon"></a>
<a id="firmware-targets"></a>

## supported hardware

every board runs the same detector engine and the same per-category settings. they differ in radio coverage, in where alerts go, and in how they update.

| hardware | radios | alerts | updates |
|---|---|---|---|
| **the beacon** (beacon slim and beacon battery) | nRF52840 dedicated to Bluetooth scanning; ESP32-S3 for Wi-Fi and the app link | app, onboard buzzer, optional encrypted offline buffer | in the app |
| **OUI-Spy** | Seeed XIAO ESP32-S3, one radio shared between Wi-Fi and Bluetooth | app, onboard buzzer, optional encrypted offline buffer | in the app |
| **Mesh-Detect** | the same XIAO build, plus a wired Heltec V3 running Meshtastic | app and mesh alerts (public channel by default; see [privacy](#privacy)), optional encrypted offline buffer | in the app |
| **ESP32-C5** (DIY) | Seeed XIAO ESP32-C5 or Espressif ESP32-C5-DevKitC-1 (8 MB); one radio shared between Bluetooth and 2.4 and 5 GHz Wi-Fi | app, a passive piezo if you wire one, optional encrypted offline buffer | USB reflash from the DIY flasher |

**the beacon:** about the size of an AirPods case and powered over USB-C; the battery model charges through the same port. retail units come pre-flashed; pair one with the app to choose detector categories, alerts, and optional location or offline logging. USB recovery is specific to each model (see [production beacon](#production-beacon)).

**Mesh-Detect:** [mesh setup](docs/mesh-setup.md) covers the Heltec wiring and the public or private channel options.

**ESP32-C5:**

- the DevKitC-1 needs 8 MB of flash (N8R4 or N8R8; community-tested on an N8R8). the 4 MB kits cannot hold the partition table.
- wire the piezo between D2 and GND on the XIAO, or between GPIO23 and GND on the DevKitC-1.
- 5 GHz listening costs 2.4 GHz time; see [what it can hear](#what-it-can-hear).

## what it detects

[confidence](#confidence) explains the strong and weak matches the notes mention.

| category | radio | default | notes |
|---|---|---|---|
| **Flock cameras** (license-plate readers) | Bluetooth + Wi-Fi | on | a camera's own Flock- network name, the FS Ext Battery name, or a name with Flock's manufacturer ID is strong evidence; other names and vendor-prefix matches need confirming |
| **Flock Raven** audio sensors | Bluetooth | on | matches Raven-specific services seen in field captures |
| **Remote ID drones** | Bluetooth + Wi-Fi | on | broadcasts can include the aircraft's position; a separate, opt-in vendor match flags drones without Remote ID, but a hit may be a controller or other vendor gear |
| **body cams** (Axon and Utility BodyWorn) | Bluetooth + Wi-Fi | on | Axon's device tag is the strongest match; the Motorola vendor match (Motorola Solutions and WatchGuard Video blocks) is broad, weak, and a separate opt-in |
| **item trackers** | Bluetooth | off | Find My, Find Hub, Tile, and SmartTag; Find My and Find Hub tags only count once separated from their owner; no buzzer alerts on the board |
| **smart or recording glasses** | Bluetooth | on | every bare company ID reports as a weak match: the Luxottica, Snap, and Vuzix IDs until a worn unit is captured, the Meta IDs because they also appear on other Meta hardware |
| **network cameras** | Wi-Fi | off | a vendor match may be a camera, recorder, hub, or accessory |

the [signature reference](docs/signatures.md) lists every supported manufacturer, the evidence behind each match, how confidence is set, and the matches we rejected. there are also [Axon notes](docs/axon.md) and [glasses research](docs/glasses.md). Remote ID decoding uses [OpenDroneID](https://github.com/opendroneid/opendroneid-core-c).

research-only capture builds (see [flashing from the command line](#flashing-from-the-command-line)) also log [capture candidates](docs/signatures.md#capture-only-alpr-vendor-prefix-candidates-206). these are not production detections and never reach the apps.

## limits

### confidence

**confidence describes how specific the evidence is.** it is not signal strength, and it is not the probability that a camera is there.

a decoded Remote ID payload or a device-specific signature is strong evidence. a match on a vendor's radio-address prefix (OUI) is weaker: it identifies the registered vendor, not the exact product. prefixes from chip suppliers that would flag unrelated consumer gear are excluded, with one exception: four Liteon Wi-Fi prefixes seen at Flock Falcon sites still match probe requests, so a laptop can trigger them.

open a detection to see how it was matched, its confidence, and the evidence. treat weak matches as leads to check.

### what it can hear

- the beacon, OUI-Spy, and Mesh-Detect listen on 2.4 GHz only. the ESP32-C5 builds also visit nine 5 GHz channels, which costs 2.4 GHz about 30% of its listening time (the app has a switch for it).
- OUI-Spy, Mesh-Detect, and the ESP32-C5 builds split one radio's time between Wi-Fi and Bluetooth; the beacon's dedicated Bluetooth scanner runs the whole time during normal scanning.
- Wi-Fi is scanned one channel at a time, so short transmissions can be missed, and Wi-Fi eco mode adds more gaps.
- no board can see equipment that never makes a supported broadcast, such as wired-only or purely optical gear.

an empty screen means nothing supported was recognized while the board was listening. **it does not mean you are unwatched.** [radio coverage](docs/radio-coverage.md) has the channel schedule, duty cycles, and Wi-Fi eco tradeoffs.

<a id="the-phone-apps"></a>

## the apps

| platform | requires | install | build from source |
|---|---|---|---|
| iPhone and iPad | iOS or iPadOS 18 or newer | [App Store](https://apps.apple.com/us/app/beacons-surveillance-scanner/id6781841861) | [iOS README](ios/README.md) |
| Mac | macOS 27.2 or newer | [App Store](https://apps.apple.com/us/app/beacons-surveillance-scanner/id6781841861) (same listing, from version 2.3.0) | [iOS README](ios/README.md#on-the-mac) |
| Android | Android 8 or newer | [Google Play](https://play.google.com/store/apps/details?id=tech.soyboi.beacons) | [Android README](android/README.md) |

every app has the same four tabs:

- **Status:** a radar of devices heard in the last 45 seconds, with a count for each category.
- **Map:** located sightings from the last 45 seconds, the last 15 minutes, or all history, plus a separate layer of community-mapped cameras (the same data as the [ALPR tracker](https://soyboi.tech/alpr-tracker)).
- **Log:** saved detections, filtered as active, new, or all, with search, filters, signal history, matching evidence, and CSV or GPX export. it works while disconnected.
- **Beacon:** the board's detectors, alerts, radios, offline buffer, firmware updates, and connection status, plus this device's notifications, Live Mode (not on the Mac), and display settings.

**most pins show where you were when the board heard a signal, not where the device is.** Remote ID drones are the exception, since they can broadcast their own position. the community camera layer is reference data, so a missing pin does not mean there is no camera.

- **Watch** or mute individual devices. permanent mutes sync to the board. timed and place mutes only apply in the app, so the board can still sound for that device.
- turn on notifications per category; they all start off.
- check counts at a glance with Live Mode or home-screen widgets (not on the Mac).
- use a screen reader, larger text (not on the Mac), or higher contrast. the apps are English-only for now.

on the Mac, the four tabs sit in a sidebar with the board's name and state under them. the menu bar adds tab shortcuts (⌘1 to ⌘4), CSV and GPX export, and **Settings…** (⌘,) for this Mac's notifications and display settings. its Dock badge counts new detections once you allow notifications.

the [app guide](docs/app-guide.md) covers pairing, permissions, sample data, alerts and mutes, tracker evidence, Live Mode, widgets, and accessibility.

## privacy

- there are no accounts, analytics, or third-party trackers, and nothing is uploaded automatically. detections stay on your board and your own devices unless you export or contribute them yourself.
- the apps do go online to load map tiles, firmware files, and the mapped-camera dataset (on by default; the map layers panel turns it off), but those requests never include your detections.
- Mesh-Detect is the exception to staying local: it sends detections out as mesh alerts, and the default build posts them on the public channel that anyone on the mesh can read. your location is attached only on a private channel, while the app is connected. from firmware 2.2.1 the public build never sends it; Mesh-Detect 2.2.0 and earlier also sent it on the public channel, so update an older board first.

if you allow location access, the app geotags sightings and sends your position to the board over the encrypted link. the offline buffer can keep that location. exports can include both where you were and the positions drones broadcast, so check an export before you share it.

two things these protections do not cover:

- **the board can be tracked.** it advertises a fixed factory Bluetooth address, because iPhones could not connect to a rotating one in testing.
- **offline encryption does not protect a seized board from forensic access.** the key is stored on the board while the offline buffer is on, and turning the buffer off neither erases the stored records nor reliably wipes the key from flash.

read the [privacy policy](https://soyboitech.github.io/beacons/privacy.html) and the [Bluetooth privacy details](docs/ble-protocol.md#peripheral-address-bonding-and-privacy) before you rely on any of this.

## flashing

### production beacon

normal updates come through the app. USB recovery depends on the model:

- [beacon slim flasher](https://soyboi.tech/flash.html), for the model with no power button
- [beacon battery flasher](https://soyboi.tech/flash-revb.html), for the model with a side button

**never flash one model's image onto the other, or a DIY image onto a production beacon.** the wrong image can leave the board needing USB recovery.

### DIY OUI-Spy, Mesh-Detect, and ESP32-C5

1. connect the XIAO ESP32-S3, or the ESP32-C5 board, to your computer with a USB-C cable that carries data, not a charge-only cable.
2. open the [DIY flasher](https://soyboitech.github.io/beacons/) in Chrome or Edge and pick the firmware for your board.
3. select the board when prompted and wait for flashing to finish.

the flasher uses Web Serial, so it needs a desktop browser; Safari and Firefox do not support it. the [web flasher docs](web/README.md) cover self-hosting and rebuilding the images.

the ESP32-C5 images are USB-only: the apps cannot update them over the air, so update by flashing again from the same page. the ESP32-C5-DevKitC-1 image was built for [issue #2](https://github.com/soyboitech/beacons/issues/2), where a community member confirmed it flashes and scans; we do not have that board ourselves, so report problems in a new issue.

### updating an older board

2.0.7 was a one-time transition release that rotated the OTA signing key. from 2.0.8 on, the source tree signs with the production key only.

- a board that installed 2.0.7 needs nothing more.
- a board still on 2.0.6 or older only trusts the retiring key, so it cannot verify any update published since 2.0.8. the 2.0.7 transition image is no longer served over the air, so an in-app update fails on such a board at the signature check. update it once over USB from its board's flasher.

the [key-rotation guide](firmware/tools/RELEASE.md#ota-key-rotation) has the details, and the steps for a future rotation. the [OTA protocol](docs/ble-protocol.md#firmware-update-ota) documents the update order.

<a id="how-the-project-is-organized"></a>

## developer documentation

| location | contents |
|---|---|
| [firmware/](firmware/) | shared detector engine, board entry points, tests, and release tools |
| [ios/](ios/) and [android/](android/) | native apps and system widgets; ios/ also builds the Mac app ([on the Mac](ios/README.md#on-the-mac)) |
| [web/](web/) | the DIY browser flasher and its release manifests |
| [docs/](docs/) | app guide, radio coverage, signature evidence, protocol, mesh setup, and map performance checks |

the companion nRF firmware and the beacon's hardware design files are not in this repository.

good places to start:

- the [BLE protocol](docs/ble-protocol.md), for app integration
- the [signature reference](docs/signatures.md), for detector work
- the [firmware release guide](firmware/tools/RELEASE.md), for signing and publishing
- the [map performance checks](docs/map-performance.md), for the shared map regression workload and each platform's benchmark tests
- the [false-positive log](docs/false-positives.md), for vendor matches that turned out to be other hardware

### flashing from the command line

for firmware development, use PlatformIO:

```bash
cd firmware
pio run -e oui-spy -t upload
# or, for Mesh-Detect:
pio run -e mesh-detect -t upload

pio device monitor -b 115200
```

[platformio.ini](firmware/platformio.ini) defines the shipping, capture, and bench environments. capture builds log nearby identifiers and raw payloads, so keep those logs private and reflash shipping firmware when you are done. `odid-sim` is a Remote ID simulator for bench use only.

the ESP32-C5 builds are `beacon-c5` (Seeed XIAO ESP32-C5) and `beacon-c5-devkitc` (Espressif ESP32-C5-DevKitC-1, 8 MB kits only); see [radio coverage](docs/radio-coverage.md#the-esp32-c5-builds-usb-only).

- their images are on the DIY flasher but not in the app's firmware manifest.
- on the DevKitC-1 either USB-C port flashes, and serial output is on the port marked UART.
- a plain `pio run` skips them, because their platform deletes framework versions the other builds need from whatever PlatformIO core folder it runs in. build them in a separate core folder, from `firmware/`: `PLATFORMIO_CORE_DIR=~/.platformio-c5 pio run -e beacon-c5 -t upload` (or `-e beacon-c5-devkitc`).

## project status

the source tree declares its own versions: the ESP32 firmware in `firmware/lib/acab_core/acab_version.h` (the beacon board overrides it in `firmware/platformio.ini`), the apps in `android/app/build.gradle.kts` and `ios/project.yml`. published releases can trail the source, so check the app's firmware update screen and the store listings for what is actually available.

the detector, mesh path, apps, and update flows have all been tested on real hardware. field testing continues, especially for the capture candidates.

## license

the project's own **application and ESP32 firmware code** (the ESP32-S3 and ESP32-C5 builds) in this repository is licensed under [Apache-2.0](LICENSE). bundled third-party components keep their own licenses; see [CREDITS.md](CREDITS.md) and their license files. keep the applicable [LICENSE](LICENSE), [NOTICE](NOTICE), and third-party notices with any distribution.

the **companion nRF firmware, hardware design, PCB layout, enclosure, manufacturing files, product name, and trademarks are not covered** by that license unless explicitly stated otherwise.

## credits

- the **Colonel Panic OUI-Spy** ecosystem, for compatible hardware and earlier work
- [OpenDroneID](https://github.com/opendroneid/opendroneid-core-c), for Remote ID decoding
- [DeFlock](https://deflock.me) and the independent researchers cited in the [signature reference](docs/signatures.md)

beacons is an independent project and is not affiliated with, endorsed by, or sponsored by Colonel Panic. "OUI-Spy" and "Mesh-Detect" are Colonel Panic's product names, used here only to identify compatible hardware.
