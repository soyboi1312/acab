# The beacons web flasher

This is the little web page that lets anyone flash a board straight from their
browser, with nothing to install. It uses
[ESP Web Tools](https://esphome.github.io/esp-web-tools/), which talks to the
board over USB right from Chrome.

This page hosts the DIY builds only: OUI-Spy and Mesh-Detect (XIAO ESP32-S3) and the two
ESP32-C5 images (Seeed XIAO ESP32-C5, Espressif ESP32-C5-DevKitC-1), so anyone building that
hardware themselves has a no-toolchain way to flash it.

**The beacon you buy is not flashed from here.** It ships pre-flashed and takes its
updates over Bluetooth from the app, and its USB recovery images are model
specific and live on their own pages:
[beacon slim](https://soyboi.tech/flash.html) and [beacon battery](https://soyboi.tech/flash-revb.html).
Both beacon products are chipFamily ESP32-S3, exactly like the S3 builds here, so ESP
Web Tools cannot refuse a wrong image for us. Routing people in copy is the only guard
there is, which is why `index.html` opens with a caution box that names both pages. The two
ESP32-C5 manifests say chipFamily ESP32-C5, so ESP Web Tools does refuse those on an S3 and the
S3 images on a C5.

```
web/
├── index.html                    # the flasher page
├── privacy.html                  # the canonical privacy policy, linked from the flasher footer
├── manifest-oui-spy.json         # tells the flasher about the app-controlled OUI-Spy firmware
├── manifest-mesh-detect.json     # ...and the public Mesh-Detect firmware
├── manifest-mesh-detect-ch1.json # ...and the private-channel Mesh-Detect build
├── manifest-beacon-c5.json       # ...and the Seeed XIAO ESP32-C5 build (USB-only, 5 GHz)
├── manifest-beacon-c5-devkitc.json # ...and the ESP32-C5-DevKitC-1 build (8 MB kits, community-tested)
├── build-flasher.sh              # rebuilds the flashable firmware files
├── vendor/
│   └── esp-web-tools/            # self-hosted ESP Web Tools 10.2.1 (see below)
└── firmware/                     # per-part images, one set of four per build
    ├── acab-oui-spy-{bootloader,partitions,boot_app0,app}.bin
    ├── acab-mesh-detect-{bootloader,partitions,boot_app0,app}.bin
    ├── acab-mesh-detect-ch1-{bootloader,partitions,boot_app0,app}.bin
    ├── acab-beacon-c5-{bootloader,partitions,boot_app0,app}.bin
    └── acab-beacon-c5-devkitc-{bootloader,partitions,boot_app0,app}.bin
```

The two ESP32-C5 builds are USB-only: they have no entry in `firmware-latest.json`, so the apps
never offer them an over-the-air image and an update means flashing again from this page. Their
bootloader part goes to 0x2000, where the ESP32-C5 ROM looks for it; the other parts keep the S3
offsets. The DevKitC-1 image was built for GitHub issue #2 on a board nobody here owns; the
reporter confirmed on 2026-10-08 that it flashes and scans.

## One canonical privacy policy

`docs/signatures.md` designates `web/privacy.html` as the canonical privacy wording, and both apps
open the deployed GitHub Pages copy directly:
`https://soyboitech.github.io/beacons/privacy.html`. Do not point either app back
at a separately maintained site copy; the old `soyboi.tech/privacy.html` drifted and falsely said
the phone's GPS fix never left the phone after offline geotagging shipped.

`check-signature-drift.py` pins both app URLs to this page and checks the policy still discloses
the load-bearing facts from `docs/signatures.md`: the phone sends its fix to the board, the offline
buffer can retain that fix for about 18 hours, the board stores the buffer key, the buffer is not
sealed against a seized board, and the site host sees the app's firmware and dataset requests.

## Self-hosted ESP Web Tools

`index.html` loads ESP Web Tools from `vendor/esp-web-tools/install-button.js`, a local
copy pinned at **10.2.1**, rather than a live CDN. Serving it ourselves keeps the flash path
off a third-party host, so a hijacked future unpkg publish can't inject code into the flasher.

The vendored copy is the whole `?module` import graph from unpkg (27 JS chunks, all of them
relative imports, with the `?module` query stripped so each chunk loads by plain relative name).
It is JS only; there are no wasm or asset side-files to fetch.

To refresh it on an esp-web-tools bump:

1. Resolve the new exact version: `curl -sI "https://unpkg.com/esp-web-tools@10/dist/web/install-button.js?module"` and read the `location:` redirect.
2. Recursively pull every `./chunk.js?module` reachable from `install-button.js` into `vendor/esp-web-tools/`, then strip the `?module` query from every import.
3. Verify no `?module` and no bare (non-`./`) imports remain, and that every referenced chunk exists on disk, before committing. A half-vendored graph 404s at runtime.
4. Keep the sibling site repo's `vendor/esp-web-tools/` in lockstep: `soyboi.tech/flash.html` and `flash-revb.html` load a byte-identical copy of the same 28 files.

## Which browsers work

You'll need **Chrome, Edge, or Opera on a desktop or laptop.** Safari and Firefox
don't support the USB feature this relies on, and phones won't work either. The
page checks for you and shows a friendly warning if you're somewhere it can't run.

## Trying it on your own machine

You don't need to host anything to test it. Browsers allow this over `localhost`:

```bash
cd web
python3 -m http.server 8000
# then open http://localhost:8000 in Chrome and click Flash
```

## How it gets published

This repo publishes the flasher for you automatically. There's a GitHub Actions
workflow ([.github/workflows/pages.yml](../.github/workflows/pages.yml)) that
copies the `web/` folder up to GitHub Pages any time something in it changes, and
the live copy lands at https://soyboitech.github.io/beacons/.

That github.io URL is this page's public address. The sibling site's `soyboi.tech/flash.html`
installs `firmware/manifest-beacon.json`, the beacon slim image. Its "other supported hardware"
section links here using `#oui-spy` and `#mesh-detect`, which identify the matching installer
cards. Keep those IDs stable. The USB manifests and firmware parts for these boards stay here;
the sibling page provides discovery links. If you fork this, switch Pages on under
**Settings → Pages → Source: GitHub Actions** and yours will do the same.

## Rebuilding the firmware files

After you change the firmware, regenerate the flashable images:

```bash
./web/build-flasher.sh
```

It aborts rather than publish something it cannot stand behind:

- **No OTA signing key.** An empty signature ships a manifest every board rejects in the
  field. Pass `--unsigned-usb-only` to build an explicitly unsigned, USB-only cut instead.
- **No ESP32-C5 core dir.** The two C5 envs build with pioarduino in `~/.platformio-c5` (or
  `PLATFORMIO_C5_CORE_DIR`), never in the shared core dir; without it the script refuses to stage
  three of five images as if they were the whole set.
- **The key is there but cannot sign it, or it is the wrong valid key.** A passphrase-protected or
  corrupt PEM, an unreadable file, an openssl that rejects the arguments, or a key whose derived
  public DER differs from `firmware/lib/acab_core/ota_pubkey.h`: the run prints the failure and
  stops before building or changing either served tree, instead of producing an OTA every board
  rejects. The one exception is a declared key rotation cut (`OTA_ROTATION` in
  `firmware/tools/release_tools.py`): for that release only, the header must bake the new key and
  the PEM must be the retiring key, because fielded boards accept only an image signed by the key
  they already trust. The "OTA key rotation" section of `firmware/tools/RELEASE.md` walks the
  window. `--unsigned-usb-only` continues here too, with an empty sig, on your explicit say-so.
  The flag defines the output, so it deliberately leaves signatures empty even when a usable key
  is present; moving the same USB-only command to another machine cannot silently turn OTA back on.
- **The vendored ESP Web Tools graph is not what HEAD would deploy.** Every file under
  `web/vendor/esp-web-tools/` has to have exactly the same path set and bytes in HEAD as it has on
  disk. That is deliberately two-way: a new untracked chunk and a tracked chunk deleted locally
  both fail. Pages deploys from the pushed commit, so either mismatch can make the flash button
  404 partway through its dynamic imports. Only `install-button.js` keeps a stable name across
  upstream bumps; the other 26 JS chunks are content-hashed, so a refresh renames them all and
  `git commit -a` alone will not pick them up.
- **`ACAB_FW_VERSION` does not parse to one well-formed version.** The manifests and the page
  footer would keep advertising the previous version while fresh binaries got staged, and the
  manifest version is what the install dialog shows the person flashing.
- **A version stamp matched nothing to rewrite.** Each `web/manifest-*.json` must carry exactly
  one `"version"` field and `web/index.html` exactly one `beacons v<ver>` footer
  marker. Wording that drifts off either pattern used to be rewritten unchanged and reported as
  success, which is the same silently-stale advertisement as the bullet above, so the stamper
  now dies at the file it could not write.

That rebuilds all five DIY firmware variants (oui-spy, mesh-detect and mesh-detect-ch1 in the
shared core dir; beacon-c5 and beacon-c5-devkitc in the ESP32-C5 core dir)
and stages each as four separate part files flashed at their own offsets, kept
apart so a web flash preserves your pairing. Build outputs are frozen and signed before the first
served file changes. The GitHub Pages files plus the sibling site's app binaries and manifest are
then one rollback-guarded transaction, so a late copy or stamp failure restores both previous
trees. Commit the updated files under `web/` (the parts in `web/firmware/`, the five manifests and the
`index.html` footer) and push `main`, and the hosted page refreshes itself. Commit and push the
sibling clone's updated app binaries and `firmware-latest.json` separately.
