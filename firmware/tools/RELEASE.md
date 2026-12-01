# Firmware release gate

`release.sh` builds, stages, and verifies a release. It does not commit, tag, push, or publish.

For a beacon release, rev-A and rev-B are separate products at the artifact boundary:

- rev-A reports `beacon board` and stages as `beacon-app.bin`.
- rev-B reports `beacon board rev-B` and stages as `beacon-revb-app.bin`.
- Each image must carry its declared version and exact runtime label in raw `esp_app_desc` bytes.
- The app manifest must contain both exact keys. A rev-B entry never reuses a rev-A URL.

The two ESP32-C5 builds, `beacon-c5` (Seeed XIAO ESP32-C5) and `beacon-c5-devkitc`
(ESP32-C5-DevKitC-1), ride the `colonel-panic` profile as USB-only DIY images: `web/build-flasher.sh`
builds them in their own core dir, stages their four parts and manifests next to the Colonel Panic
ones, and the verifier checks them (C5 bootloader at 0x2000). They have NO app manifest entry and
no OTA signature on purpose, so the apps never offer them an image; an update is a USB reflash
from the DIY page. Adding them to `firmware-latest.json` is a separate decision that needs the C5
OTA path bench-tested first.

The firmware repository owns `stage_beacon_revb.py`, but the sibling `soyboi.tech` repository owns
the browser page. That sibling must provide `flash-revb.html` with an install button that references
`./firmware/manifest-beacon-revb.json`. The sibling provides that page today; if it is ever absent
or points elsewhere, the release preflight fails before either site stager runs. This is
intentional: falling back to `flash.html` would install rev-A firmware on rev-B hardware and leave
USB recovery as the only repair.

The rev-B stager publishes distinct bootloader, partition,
boot_app0, and app files. It replaces each complete artifact atomically and writes both manifests
last, so an interrupted run cannot leave a partial binary or a new manifest that names absent
bytes.

For an allowed dirty tree, provenance is a SHA-256 of Git's full binary patch from `HEAD` plus the
path, type, mode, and exact bytes of every untracked file. Moving the same final bytes between the
index and worktree does not change the digest, while changing dirty content does.

Focused tooling tests:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover \
  -s firmware/tools/tests -p 'test_*.py' -v
```

The cases that read or run the sibling's `build-beacon-flasher.sh` skip when `../soyboi.tech` is
absent, and the last line of the run counts them (`skipped=N`). Prefix the command with
`SIBLING_REQUIRED=1` on a machine that has the sibling: a skip is then a failure.

`python3 firmware/tools/verify-release-artifacts.py --committed` is the check CI and the Pages
deploy run on `web/` as committed. It reads no file time, source version or sibling: each manifest
must name its own four parts at its chip's offsets, each app image's `esp_app_desc` must carry its
manifest's version and its filename's product, and the page footer must match the manifests.

## New wire strings ship app-first

When a firmware release adds a detail string that the apps match exactly, the apps that know the
string must be live in both stores before the OTA manifest that carries the firmware is published.
The exact-match sets: the body-cam signature strings in `axon_detect.cpp` and `police_detect.cpp`
(both apps read them through `BodyCamSignature`), the tracker names in `tracker_detect.cpp` (both
apps map them in `Detection.maker`), and the Desert address labels in `desert_detect.cpp` (both
detail screens). An older app falls back to a generic row: on 2026-10-21 a 2.2.1 app paired with
a 2.2.2 capture board exported an owner-confirmed `0xFE6B` body cam (`service data` at conf 75, so
detail `Axon Bluetooth ID`) with a blank maker. For 2.2.2: both 2.2.2 apps live first, then
`release.sh` and the soyboi.tech push.

The same order applies when a firmware release changes what an existing setting does and the
shipped apps describe that setting. 2.2.3 is the case: `buzzer:false` no longer mutes the power
sounds, but the 2.2.1 and 2.2.2 apps gate their "all board sounds off" captions and Desert note
on `muteCoversPowerCues` with no upper bound, so they would tell a muted 2.2.3 board's owner it is
silent. For 2.2.3: both 2.2.3 apps (the Power sounds toggle and its captions) live first, then
`release.sh` and the soyboi.tech push.

## OTA key rotation

The board pins one OTA trust root, `firmware/lib/acab_core/ota_pubkey.h`, and accepts only an
image signed by the root it already runs. A rotation therefore takes exactly one transition
release: that image bakes the new root but is signed by the retiring key, so every fielded board
accepts it and trusts the new root from its next boot. The tooling admits a signer that differs
from the baked root for that one release and for nothing else.

The 2.0.7 cut is the transition release: it bakes the production key (SPKI SHA-256
`c5d86430652e89c02dc357a1ee15601f95ea18726dbeed486d9b98f57c0399e9`) and is signed by the retiring
development key (`39e03b1581db574822be12631df557ac136a3c5b9c00b8e32e07dc4a9b6d3df1`), which signed
every image through 2.0.6. Every image from 2.0.8 on is signed by the production key alone.
The 2.0.8 source tree closes the transition exception (`OTA_ROTATION = None`); signing still
requires the production key setup described in step 7 below before release artifacts are staged.

boards still trusting the development key must install the transition image before moving to
production-key-only releases. a board that skips the transition needs a USB flash once the
development-key update path is retired.

### Keeping the transition image reachable

Nothing in the tooling enforces this. It is an operator requirement, and the steps below are
satisfied literally by a same-day follow-on release.

The app manifest carries exactly one `version` per product key, and neither app knows which root a
board trusts: the offer gate is a plain version comparison (`updateAvailable(latest:)` on iOS,
`s3UpdateStale` on Android). Publishing the next release over the transition release therefore
deletes the only image a development-key board can install, while still offering that board an
update it must reject.

- Leave the transition release published as each product's `version` long enough for fielded
  boards to reconnect and take it. There is no soak gate in the tooling and no dwell criterion in
  the steps below, so the release owner picks the interval. The dwell is a PUSH decision, not a
  state either tree holds: once `release.sh` completes its build-and-stage step (3/5) for the next
  version, each stager its profile selects has rewritten its products' `firmware-latest.json`
  entries and app artifacts in the sibling repository's working tree with the next release's
  bytes, at the same published paths. `build-beacon-flasher.sh`, which runs
  `stage_beacon_revb.py` for rev-B, covers both beacon revisions and the nRF package;
  `web/build-flasher.sh` covers the three Colonel Panic images and the two ESP32-C5 images and
  also writes them, with their
  other USB flash parts, to this repository's `web/firmware/`. A run that stops before a stager
  commits leaves that stager's files as they were, because staging follows preflight and tests
  and each stager restores every file it replaced when it fails. After a `--profile all` run
  nothing staged still carries the transition release; a single-profile run leaves the other
  profile's entries and images where they were. Only what the published URLs serve still carries
  it, and that changes when the sibling's `main` is pushed or anything deploys the sibling's
  working tree directly, such as a local `npx wrangler deploy` (and, for `web/`, when this
  repository's `main` is pushed, since Pages deploys `web/` on push). Cutting the next SOURCE
  version does not close the window; pushing or deploying its staged manifest does.
- Keep the transition artifacts installable for as long as any board may still be below them.
  Each stager replaces a product's app artifact at its published path, so the next push
  overwrites those bytes at the same URL and the manifest has no second entry to fall back to.
  Once a product's next version has been staged, its transition signature survives only in the
  sibling's `firmware-latest.json` history, and its transition image only in git history (the
  sibling's, plus this repository's `web/firmware/` for the three Colonel Panic images and the
  two ESP32-C5 images) and at the
  still-served URLs, so retain a copy outside the publish path before staging if it must be
  retrievable afterwards.
- A board that misses the window needs a USB flash. The revision-specific browser flashers are the
  supported path, `flash.html` for rev-A and `flash-revb.html` for rev-B. Never cross-flash
  revisions.

If this is ignored, the board is not bricked and loses no data: `otaDoFinish` verifies the detached
signature against the baked root after size and CRC and before `Update.end(true)`, aborts with
`OTA_ERR_SIG`, and the unit keeps running its current firmware and keeps detecting. What the owner
gets instead is a full image transfer over Bluetooth that fails at the very end, every time it is
retried, with no in-app route to the image that would work. When the cut also carries an nRF
package, the one-click flow runs the nRF leg first and that leg is accepted, because both apps
carry a two-key trusted list, so the board is also left with an advanced co-processor and an S3
that never moved.

To rotate:

1. Generate the new P-256 keypair offline and back up the private half. Do not put it on the
   release machine yet: the transition cut is signed by the retiring key, and
   `require_ota_signing_key_identity` refuses the new key as signer inside the window.
2. Regenerate `firmware/lib/acab_core/ota_pubkey.h` from the new public key (SubjectPublicKeyInfo
   DER; the header comment gives the openssl form). This stales every product's binaries.
3. Declare the window in `firmware/tools/release_tools.py`: set `OTA_ROTATION` to
   `{"release": <transition version>, "trust_root_sha256": <SHA-256 of the new SPKI DER>,
   "signer_sha256": <SHA-256 of the retiring SPKI DER>}`. In the same change set
   `INTENDED_OTA_KEY_SHA256` in `verify-release-artifacts.py` to the new root, because the
   verifier requires the header, the declaration's new root, and that constant to agree. Set both
   declared versions, `ACAB_FW_VERSION` in `firmware/lib/acab_core/acab_version.h` and
   `-DACAB_FW_VERSION` in `firmware/platformio.ini` under `[env:beacon-board]`, to the transition
   release; `ota_rotation_for_versions` refuses a cut in which only one of them names it. Add the
   new key FIRST to both phone apps' trusted lists (`trustedPublicKeyPEMs` in
   `ios/Beacons/BLE/NrfDfuSignature.swift` and `TRUSTED_SPKI_B64` in
   `android/app/src/main/java/tech/acab/app/ble/NrfDfuSignature.kt`, new key first, retiring key
   second) so the apps accept the nRF package of the transition cut and of every release after it;
   the two lists must stay identical.
4. Leave the retiring private key at `firmware/tools/ota_signing/beacon_ota_key.pem` with its
   public half as `beacon_ota_pub.pem`, and run `release.sh` as usual. The verifier reads the
   `.pem` and falls back to the git-tracked `beacon_ota_pub.der` only when the `.pem` is absent, so
   the two must hold the same key. Both stagers
   call `require_ota_signing_key_identity` before they build or stage anything; inside the window
   it requires the header to bake the new root AND the key to be the retiring signer, and fails
   closed on any other pairing.
5. `python3 firmware/tools/verify-release-artifacts.py --production` must pass. Inside the window
   its OTA KEY IDENTITY block prints a `ROTATION CUT` notice, requires the header to equal
   `INTENDED_OTA_KEY_SHA256`, requires every staged app image to contain the header's DER
   verbatim (a stale image that still bakes the old root fails this row even though its
   signature verifies), and requires the pub file to be the retiring signer. Outside the window the
   pub file must be the recorded root. A declaration whose release either declared version has
   moved past, or that only one declared version names, is a FAIL row, not a skip.
6. Smoke-test a real board, then publish the manifest. Leave it published as each product's
   `version` for the dwell chosen under *Keeping the transition image reachable* above, before any
   production-key-only release replaces it.
7. Before the next version is cut: place the new private key at
   `firmware/tools/ota_signing/beacon_ota_key.pem`, its public half at `beacon_ota_pub.pem`, and
   the same public key as the git-tracked `beacon_ota_pub.der` (that file is what a fresh clone
   verifies against; it is public, so commit it), and set `OTA_ROTATION` back to `None`. Once either declared version moves past the
   transition release, `ota_rotation_for_versions` raises `delete the stale declaration` and both
   gates fail until it is gone. `INTENDED_OTA_KEY_SHA256` already names the new root and changes
   only at the next rotation. Retire the old key from both apps' lists, together with the
   dev-signed test vector in `NrfDfuSignatureTests.swift` and `NrfDfuSignatureTest.kt`, once every
   fielded board and app has passed the transition release.

`OtaSigningKeyIdentityTests` and `VerifierOtaKeyIdentityTests` in
`firmware/tools/tests/test_release_tools.py` cover the window, the stale and mixed declarations,
the verbatim-DER image row, and the rule that the pub file inside the window is the retiring signer.

## Rev-B hardware gate

Before publishing a rev-B image, record the pairing-window serial signature for each distinct
start path on a real prototype:

- cold power-on through the Panasonic button
- wake from deep sleep through the button
- warm OTA restart, which must not reopen the physical pairing window
- USB-only or no-cell auto-on

Also verify the reported board label is `beacon board rev-B`, the software UART cross reaches the
nRF co-processor, committed-off behavior survives the intended power transitions, and both phone
apps can complete a real rev-B S3 update. Keep only one nearby beacon in legacy Nordic DFU during
the co-processor portion of the bench pass.
