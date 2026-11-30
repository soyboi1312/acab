# ACAB detection signatures (clean-room reference)

Every signature in this file is sourced from a public registry, a published standard,
or independent third-party research, **not** from the colonelpanichacks/oui-spy code.
Rebuild the firmware's detection tables from here and write your own parser.

## Why this is clean

Each entry cites the registry, standard, or observed radio signature used to build
these tables. The classifiers implement the matching independently. Reusing upstream
code or curated datasets requires following their respective licenses; see
`CREDITS.md` for project lineage and the current `flock-you` MIT license.

## Public registries (the backbone)

| Registry | What it gives you | URL |
|---|---|---|
| IEEE OUI registry | MAC OUI to manufacturer (free TXT/CSV) | https://regauth.standards.ieee.org/ |
| Bluetooth SIG Assigned Numbers | company IDs + 16-bit service UUIDs | https://www.bluetooth.com/specifications/assigned-numbers/ |

Bulk-OUI mirrors: macaddress.io, maclookup.app, github.com/Ringmast4r/OUI-Master-Database.

---

## Flock Safety (ALPR camera)

| Signature | Match on | Value | Public source |
|---|---|---|---|
| WiFi SSID | prefix + hex-only tail (4 or more digits) | `Flock-` + hex partial MAC (e.g. `Flock-A1B2C3`); a non-hex tail such as `Flock-Party` does not match | ryanohoro, GainSec |
| WiFi SSID | suffix | `-FALCON` **NOT SHIPPING** (`ext=1`, retired 2026-08-25): compiled out of every build, matches nothing, carries no confidence. See the retirement note below | none. the capture it was cited to holds this firmware's own diagnostic label, not a broadcast SSID |
| BLE name | prefix + digits-only tail | `Penguin-` + digits (research form: 10 digits) | ryanohoro |
| BLE name | substring (literal) | `FS Ext Battery` | ryanohoro |
| BLE name | prefix + hex-only tail (4 or more digits) | `FS-` + 4 or more hex digits (e.g. `FS-BEC46A`); `FS-100` no longer matches | own field capture (2026-06) |
| BLE name | prefix, loose | `Flock` | brand string, public |
| BLE mfg data | company ID | `0x09C8` (Flock's BT module per ryanohoro; registered to XUNTONG in the Bluetooth SIG list, checked 2026-11-30; shared silicon, conf 45 = weak-match band) | ryanohoro; Bluetooth SIG `company_identifiers.yaml` |
| MAC OUI | exact | `B4:1E:52` (Flock Safety, MA-L, reg. 2024-05-09) | IEEE / maclookup.app |
| WiFi probe-req | OUI, probe-req only | Liteon `24:B2:B9` `F4:6A:DD` `D8:F3:BC` `C0:35:32` (caught over probe requests at a DeFlock-confirmed Falcon site; the capture ties the OUI to the site, not to that camera's radio) | own field capture (2026-06) |

BLE names are matched ANCHORED, not substring-anywhere (except the specific
`FS Ext Battery` literal): `FS-` is a generic white-label model prefix and bare
`penguin`/`flock` substrings match phones and novelty gadgets. Only the
`FS Ext Battery` literal ranks strong (80) on its own. The prefix forms rank 80 only
when the `0x09C8` manufacturer ID backs them, and stay hint-grade (70) otherwise,
regardless of address bytes. This preserves the existing name-plus-manufacturer
tier; `0x09C8` identifies shared XUNTONG silicon and is not exclusive to Flock.
The public-address confidence boost was removed on 2026-09-01: a public address
provides no Flock-specific evidence, and the WiFi local-address bit cannot determine
BLE address type. A name-only `FS-` hit also needs at least four hex digits after the prefix
(`FLOCK_HEX_TAIL_MIN`, 2026-10-11): `FS-100` no longer matches at all, while `FS-1234` and the
captured `FS-BEC46A` stay at 70 for every address. The same floor applies to the `Flock-` SSID tail.
The bare 10-decimal-digit name ryanohoro documents as the post-Mar-2025
pattern is deliberately NOT matched: it false-positived in the field on a phone
advertising the placeholder name `0102000000` (removed 2026-06-18). Reconsider it
only with independent Flock-specific evidence.

**Detection-quality notes (read before you copy the old tables):**
- The WiFi/BT chip is a LiteOn WCBN3510A. Lite-On's OUIs are shared across millions of
  consumer devices, so matching them on *any* frame is a false-positive magnet, and the old
  ~67-OUI "superset" (ported curation + the source of the field false positives) stays dropped.
  `B4:1E:52` (Flock's own block) is the only OUI defensibly Flock-specific on its own.
- **Probe-request exception (Falcon as WiFi client):** Falcon cams join a network as WiFi
  clients (no `Flock-` AP of their own) and emit probe requests from a Liteon module. Four
  Liteon OUIs ship (`ext=0`): `24:B2:B9`, `F4:6A:DD`, `D8:F3:BC` and `C0:35:32`, each caught by us
  over probe requests at a DeFlock-confirmed Falcon site in 2026-06. **That is the whole of the
  evidence, and it is weaker than "validated at a live Falcon", which this file used to claim.** The
  capture ties the OUI to a place where a Falcon is mapped, not to that camera's own radio - nothing
  in it demonstrates the probes came from the camera rather than from something else at the site.
  All four also came out of ONE capture batch (`ca44071`), so the evidence behind them is one
  observation, not four independent ones: grade them together or not at all.
  They are matched on PROBE REQUESTS ONLY, but note the honest limit of
  that gate: it distinguishes APs from clients, not cameras from laptops - probe requests are
  exactly what a powered-on, not-yet-associated laptop emits, and Windows ships MAC
  randomization off, so consumer Liteon NICs (Dell/HP/Acer) probe with their real OUI. That is
  why it ships as a medium-confidence signal (conf 72), not proof. **The 2026-07-24 promotion this
  file used to describe never happened.** It said `D8:F3:BC` and `C0:35:32` were held-out candidates
  promoted after a drive recaptured both broadcasting `PROBE-FALCON` / `DATA-FALCON` SSIDs. Git says
  otherwise: all four rows landed in one 2026-06-19 commit with no `ext` field at all, so they have
  shipped unconditionally since the day the table was written, and there was nothing to promote. The
  two SSIDs were never on the air either; see the retirement note below. Behaviour of these rows is
  unchanged, and always was. Only the note about them was wrong. Earlier unconfirmed candidates lifted from community
  OUI lists (a set that tracked an upstream's curated selection) were removed for clean-room
  provenance, since a curated third-party OUI list is not ours to distribute and those entries
  were off by default and detected nothing anyway. Deliberately NOT matching `08:3A:88` (USI;
  our Molekule air-purifier FP) or its SiLabs "FS Ext Battery" OUI blocks, which the BLE name
  match already covers.
- **`-FALCON` SSID suffix: RETIRED to the non-shipping tier 2026-08-25.** The rule said Falcon
  cameras stand up per-function networks named `PROBE-FALCON` and `DATA-FALCON`, and it reported any
  SSID ending case-insensitively in `-FALCON` as an ALPR camera at conf 85 when the frame attested
  its own SSID, or conf 72 on the probe-borne half. Conf 85 sat above the field-validated Axon OUI
  at 75, and the suffix anchor keeps `Atlanta-Falcons` out but not `NET-FALCON` or a renamed router.
  The evidence was circular: those two strings were labels the capture build wrote into the `ssid=`
  field of its own `[wifi]` diagnostic line, and only after its Falcon-OUI match, so a capture
  containing them is our OUI table quoting itself. Two independent confirmations. A data
  frame carries no SSID element at all, so `DATA-FALCON` could not have come off the air. And the
  one capture holding the string (own capture lvt-2026-08-03, not published) shows
  `ssid="PROBE-FALCON"` followed immediately by a conf-72 `Falcon probe (OUI)` verdict, which is the
  verdict the classifier gives when the frame's own SSID does NOT end in `-FALCON`. Git dates the
  labels to 2026-06-19, five weeks before the drive they were credited to. The rule now sits behind
  the same `ext=1` gate as an unvalidated OUI row (`FLOCK_SSID_FALCON_SUFFIX_EXT`, read by
  `falconSsidSuffix()`), which is compile-time false with no runtime toggle, so both the conf-85 and
  the conf-72 half fold away in every build and no shipped firmware reports a `-FALCON` name as
  anything. Capture builds now write no Falcon label at all (2.2.0): a Falcon-OUI probe logs as
  `PROBE:<ssid>` with the SSID the frame carried, like every other prober, so the round trip cannot
  be made again. Older capture logs carry the interim `fwnote:falcon-oui-probe`, `FAL-DATA` and
  `FAL-MGMT` labels, which are firmware notes, not SSIDs. The `Flock-` prefix rules
  are untouched. To ship it: a capture of a real beacon (`0x8`) or probe-response (`0x5`) SSID IE
  ending in `-FALCON`, from a unit confirmed to be a Falcon by something other than this table.
- **Watchlist (diag only):** the BLE name `Pigvision` is a candidate Flock signature carried ONLY in
  the `ACAB_DIAG` build (it logs `*** PIGVISION CANDIDATE ***`), never in production. A confirmed
  field sighting is the trigger to promote it into `FLOCK_NAME_PATTERNS`.
- The bare 10-digit BLE name is inherently ambiguous (any device with a 10-digit name
  matches, including phones) and is NOT in the shipped tables. Reconsidering it requires
  independent Flock-specific evidence; neither public address type nor RSSI establishes
  what the device is.

## Flock Raven (audio sensor)

| Signature | Match on | Value | Source |
|---|---|---|---|
| BLE service UUID | 16-bit short on the Bluetooth base UUID, advertised in 128-bit form (parsed from 0x06 / 0x07 AD structures) | `0x3100` (GPS) `0x3200` (power) `0x3300` (network) `0x3400` (upload) `0x3500` (error) | own field capture |
| BLE service UUID | standard Bluetooth SIG profile shorts, weak backup only (never a match on their own) | `0x180A` (Device Information) `0x1809` (Health Thermometer, older fw) `0x1819` (Location and Navigation, older fw) | Bluetooth SIG |

Raven advertises its service UUIDs in 128-bit form on the Bluetooth base UUID
(`0000xxxx-0000-1000-8000-00805f9b34fb`); the parser pulls the 16-bit short back out.
Only the `0x31xx`-`0x35xx` shorts trigger a Raven detection; they are Raven-specific and
come from our own field capture (not a registry), so they are our own data, fully clean.
The `0x18xx` rows are public SIG profiles shared with thousands of devices: `0x1819`
feeds only the firmware-generation estimate on an already-matched Raven, and
`0x180A`/`0x1809` are recorded for reference but drive nothing today.

## Other ALPR brands: mostly NOT passively detectable

Most ALPR vendors backhaul over cellular (or wired) with no BLE/WiFi beacon, so a
2.4 GHz sniffer cannot see them - the same gap as the Ubicquia units we hit in the
field. Flock is the outlier: it beacons over BLE/WiFi for health and setup.

| Brand | Backhaul | Passively detectable on 2.4 GHz? |
|---|---|---|
| Flock Safety | cellular + BLE/WiFi beacons | yes (signatures above) |
| Motorola / Vigilant (L5Q) | cellular | no |
| Motorola / Vigilant (L6Q) | internal LTE modem, WiFi 802.11 a/b/g/n, Bluetooth 5 LE | **unknown, never captured** (see the note below) |
| Leonardo / ELSAG | cellular / wired | no |
| Genetec AutoVu | wired / WiFi / cellular | site-dependent, usually no |
| Neology, Jenoptik, Perceptics, Rekor, Ubicquia, Conduent | cellular / wired | no |

**The L6Q has 2.4 GHz radios; whether it is ever on the air with them is not known.** Motorola's
own L6Q data sheet (dated 10-2025) lists "Bluetooth 5 LE", "802.11 a/b/g/n" and "Internal LTE
modem" under Wireless Interface and says configuration and activation run from the Mobile
Companion phone app. Motorola's Technical Service Bulletin for L6Q camera firmware 1.1.0 (effective
30 October to 6 November 2023) lists an "Enter Bluetooth Pairing Mode" state reached by a double
press of the power button. Neither document says whether the camera advertises outside that
pairing mode, and a pairing mode entered by a button suggests it may not, so this row is a capture
target, not a signature. The capture build already logs Motorola Solutions' three SIG numbers
(`0x04EC`, `0xFD8E`, `0xFE04`, see "Capture-only SIG vendor identifiers" below); the experiment is
a bracketed capture at a mapped L6Q, and "nothing heard" is a result worth writing down. The L5Q
row is unchanged: nothing opened for this note describes that model's radios.

### Capture-only ALPR vendor-prefix candidates (2.0.6)

The field-capture firmware now calls out the exact IEEE assignments below. Every runtime line says
`vendor prefix candidate` and `product unknown`. A registration ties an address range to a company;
it does not prove that an ALPR product uses that range. These rows never enter a detector, never
create an `AcabDetection`, and never reach either phone app. Shipping firmware does not compile the
table at all.

| Related ALPR brand | Exact IEEE registrant | Registry | Canonical value / exact mask |
|---|---|---|---|
| Avigilon Alta | Avigilon Alta | MA-L | `70:1A:D5:00:00:00 / FF:FF:FF:00:00:00` |
| Ekin | Ekin Teknoloji San ve Tic A.S. | MA-M | `04:C3:E6:90:00:00 / FF:FF:FF:F0:00:00` |
| Genetec | Genetec Inc. | MA-L | `00:BF:15:00:00:00 / FF:FF:FF:00:00:00` |
| Genetec | Genetec Inc. | MA-L | `0C:BF:15:00:00:00 / FF:FF:FF:00:00:00` |
| Genetec | Genetec Inc. | IAB | `00:50:C2:BE:70:00 / FF:FF:FF:FF:F0:00` |
| Jenoptik | JENOPTIK | MA-L | `00:04:4C:00:00:00 / FF:FF:FF:00:00:00` |
| Jenoptik | JENOPTIK Advanced Systems GmbH | MA-L | `48:E3:C3:00:00:00 / FF:FF:FF:00:00:00` |
| Kapsch | KAPSCH AG | MA-L | `00:E0:6A:00:00:00 / FF:FF:FF:00:00:00` |
| Leonardo / ELSAG | Elsag Datamat spa | MA-L | `00:40:DE:00:00:00 / FF:FF:FF:00:00:00` |
| Leonardo / ELSAG | ELSAG | MA-S | `70:B3:D5:1C:50:00 / FF:FF:FF:FF:F0:00` |
| Leonardo / ELSAG predecessor | Selex ES Inc. | MA-S | `70:B3:D5:52:10:00 / FF:FF:FF:FF:F0:00` |
| Leonardo / ELSAG predecessor | Selex ES Inc. | MA-S | `70:B3:D5:F5:E0:00 / FF:FF:FF:FF:F0:00` |
| Neology | Neology | MA-L | `00:17:3D:00:00:00 / FF:FF:FF:00:00:00` |
| Ubicquia | Ubicquia LLC | MA-L | `94:7B:BE:00:00:00 / FF:FF:FF:00:00:00` |

Prefix length is part of the evidence. Ekin is one `/28`, not the whole `04:C3:E6/24`.
Genetec's IAB and the ELSAG/Selex MA-S rows are `/36`, not their shared first three bytes. The
matcher also rejects locally administered addresses.

The capture build checks the advertiser address on BLE and every address field present in a WiFi
management or data header. BLE ingest does not retain whether the scanner reported a public or
random address, so those lines explicitly say `addr_type=unknown`. A globally shaped BLE
address is still only a lead. WiFi summaries use `a=` as a bitmask for address fields 1 through 4,
and report total, data, management, management-subtype, and best-RSSI evidence. Output is throttled;
the raw capture and counters remain the evidence.

The Selex rows are related candidates, not direct proof. Leonardo's public ELSAG Plate Hunter price
list names Selex ES Inc as manufacturer, and its current LPR contact uses the same Greensboro
location as the Selex assignments. That supports collecting the prefixes next to visible ELSAG
hardware, but it does not promote them to product signatures.

Deliberate exclusions are just as important. Motorola parent assignments, Ubiquiti network-device
assignments, Ava Security `D0:3D:52`, broad Leonardo parent assignments, and unrelated ELSAG/Selex
corporate siblings are not included. PlateSmart, RedSpeed, and Rekor had no direct public assignment
under those registrant names in the checked data, so they remain documented gaps. Do not substitute
an integrator, parent company, or shared radio-module block.

Sources checked 2026-08-23: [IEEE MA-L](https://standards-oui.ieee.org/oui/oui.csv),
[IEEE MA-M](https://standards-oui.ieee.org/oui28/mam.csv),
[IEEE MA-S](https://standards-oui.ieee.org/oui36/oui36.csv),
[IEEE IAB](https://standards-oui.ieee.org/iab/iab.csv), and
[IEEE registry semantics](https://standards.ieee.org/faqs/regauth/). Relationship context:
[Leonardo ELSAG price list](https://www.leonardocompany-us.com/hubfs/DIR-CPO-4756%20Price%20List%203-26-21.pdf)
and [Leonardo US contact](https://www.leonardocompany-us.com/leonardo-contact-us).

For the cellular ones the detection path is the DeFlock map + optical (IR-illuminator
spotting), not RF. src: DHS ALPR Market Survey (2025); EFF Street-Level Surveillance.

**Motorola Solutions OUIs** are IEEE-confirmed, but they are the company's whole corporate
blocks: they cover any Motorola Solutions WiFi/BLE device (two-way radios, in-car routers,
body-cam docks, APs, infrastructure), NOT just ALPR, and NOT their LMR radios
(those are 700/800 MHz, below every band this board hears). Their dominant 2.4 GHz product
in the wild is the MOTOTRBO-class two-way radio carried by retail, school, and venue
staff, so a hit usually is NOT a camera of any kind. The first direct evidence: on 2026-11-14
(`nov142026.log`) the only Motorola hit, one `10:74:6F` device (13:12 to 13:39, best -73 dBm),
sent directed probe requests for the SSID `MOTOTRBO` in 54 of its 225 Wi-Fi frames, so it was a
MOTOTRBO radio. No earlier log has a `MOTOTRBO` probe. A probe like that on these blocks is the
first discriminator in hand between a radio and anything else; no rule reads it yet. As shipped, the match reports under
the body-cam type (the apps have no separate Motorola category), with the detail string
naming the honest source ("Motorola Solutions OUI") and confidence held at 45, below the
apps' weak-match threshold (50), so every hit renders as amber "weak match, verify"
rather than a calm partial match. Do not raise it above 50 and do not label it "ALPR
camera": either is a false-certainty bug, not a tuning choice. Since 2.1.0 the same detector
also matches WatchGuard Video's block `00:1D:96` (Motorola Solutions owns WatchGuard) from its own
table, under its own detail string "WatchGuard Video OUI", with the same toggle and the same 45;
see the WatchGuard Video subsection in the body cam section.

### Considered and REJECTED: Sierra Wireless AirLink and Cradlepoint vehicle routers (2026-08-02)

Proposed as rows in `bodycam_vendor_signatures.h`, on the reasoning that both vendors dominate
US cruiser connectivity and run WiFi APs from marked vehicles. The OUIs are real and the registrants narrow,
IEEE-confirmed against a fresh `standards-oui.ieee.org` pull:
`Sierra Wireless, ULC` = `50:13:9D 84:DB:2F 64:CE:6E CC:93:4A 00:A0:D5 28:A3:31`;
`CradlePoint, Inc` = `00:30:44 00:E0:1C`. **Rejected anyway**, for three independent reasons:

1. **The table could not say who it matched.** In 2026-08 `POLICE_OUI[][3]` had no per-row vendor
   field, and `police_detect.cpp` hard-coded `"Motorola Solutions OUI"` into the detail string
   (2.1.0 changed this; see the 2026-10-01 update below). Appending
   these blocks would report a Sierra AirLink on a transit bus **as a Motorola body cam** , a lie
   about the vendor on every hit. That is why this is not an "add the rows at low confidence"
   situation: the confidence would be honest and the vendor name would not.
2. **Our own field data says what a bare vendor-OUI row of this shape measures.** Of the 30
   body-cam rows in our capture, all **27** Motorola WiFi OUI hits were confirmed NOT body cams.
   These two vendors are broader still: their own marketing leads with transit, EMS, retail SD-WAN,
   utilities and school buses. The installs most likely to have an AP on and beaconing loudly are a
   bus running open passenger WiFi and a storefront failover router, i.e. the opposite of the
   target, and no payload byte, capability bit or IE separates a patrol install from a bus install.
3. **The crux is unresolved and may be fatal on its own.** Nothing published ties either vendor's
   OUI to the BSSID the radio actually transmits. Cradlepoint's own documentation says only that
   "BSSIDs are derived from the hardware MAC address of the broadcasting radio", which is a
   mechanism, not a prefix. The MG90 hardware guide describes the WiFi radios as modules, so the
   BSSID may carry the module maker's block instead , in which case the rows are dead on arrival
   and the tempting "fix" is to add the module block, which is exactly the shared-silicon trap this
   document and `netcam_signatures.h` both already forbid.

Re-proposing these needs a captured BSSID from a marked vehicle, and a per-row vendor field in
`POLICE_OUI` before any hit could be labelled honestly.

**Update 2026-09-30: field data answers point 3; points 1 and 2 still stand.**

- Cradlepoint radios do transmit on Cradlepoint's own block. `drive_home_9-4.log` (own capture,
  gitignored with the other raw logs in `firmware/tools/detection logs`) holds 67 distinct
  `00:30:44` BSSIDs, among them `00:30:44:B3:06:6B` advertising the fleet-style SSID `OPD 3484`.
  So the BSSID carries the vendor block, not a module maker's.
- That volume is also why point 2 holds. On the 2026-09-27 drive, Desert mode ran for 38 minutes
  on US-101 between Agoura Hills and Oxnard and logged 21 distinct `00:30:44` BSSIDs, about one
  every two minutes. On 2026-09-30, `00:30:44:B4:2D:33` appeared 25 s after two Axon hits beside
  patrol cars (owner-confirmed; see the body cam section). Desert ran for only 53 s there, and one
  router in 53 s is the freeway base rate, so the co-location is not evidence.
- The SSID is the only field that could tell a patrol install from a bus, and each fleet names
  its own, so there is no general pattern to match. Point 1 (no per-row vendor field in
  `POLICE_OUI`) is unchanged.

**Update 2026-10-01: a second agency SSID, and the reason it still is not a pattern.**

- `oct012026.log` (own capture, gitignored like the other raw logs): `00:30:44:B1:09:30` beaconed
  the SSID `VCSO 3425` at 08:42:27 PDT, one frame at -88 dBm, 89 s after an owner ground-truth
  marker for law enforcement on scene (08:40:57). `VCSO` reads as the Ventura County Sheriff's
  Office, which fits the place (a Camarillo SSID is in the same window). It has the same form as
  `OPD 3484`: agency letters, a space, a unit number.
- The same scene has a second tie to that agency. At 08:40:59, 2 s after the marker, a client with
  a randomized MAC (`0E:D0:97:9F:75:E2`, so no vendor block) sent a probe request for the SSID
  `VCSO-Radio`. On 2026-09-27 a Motorola unit probed for the same SSID; see the Motorola road
  ground truth below.
- Why this still does not make a rule: across all the raw logs in `firmware/tools/detection logs`,
  664 distinct SSIDs have the form "2 to 5 capitals, a space, 3 to 5 digits". `OPD 3484` and
  `VCSO 3425` are the only agency names among them. Most of the others are car hotspots such as
  `BMW 24631` and `MINI 45552`. A person can read an agency SSID; a matcher cannot.
- Point 2 again: this one log holds 154 distinct `00:30:44` BSSIDs in about 4 h 20 min, and 54
  never showed an SSID. The Cradlepoints near the owner's other markers that morning had no SSID,
  so they name no agency (the 2026-10-21 update below shows what the close ones do mark). A fleet
  with bare-number SSIDs (`2004`, `2408`, `2783`, ...) on
  `00:30:44:22` was beside the afternoon body cam scene, but the `aug-9-drive*.log` captures show
  the same block with a dozen other numbers, so it is a common fleet and not evidence.
- Point 1 changed in 2.1.0. `police_detect.cpp` now takes the detail string from the table that
  matched, and WatchGuard Video has its own table and label (see the WatchGuard Video subsection
  under body cams). The same route could name a Cradlepoint honestly, at the cost of a new table
  and a wire string both apps must learn. Point 2 still decides it: a patrol install and a bus
  install look the same on the air.
- `OPD 3484` is always the same BSSID, `00:30:44:B3:06:6B`, on four drives (2026-09-04, 09-13,
  09-27 and 10-01). It is a router at one place on the owner's route, not a car that follows the
  owner. The WatchGuard Video section below has two sightings from that same stretch of road.

**Update 2026-10-21: a pass over the raw logs up to 2026-10-18 near owner markers and Axon
adverts. Still no rule.**

- Close hidden-SSID Cradlepoints (`00:30:44`, no SSID, -75 dBm or stronger) cluster at owner
  markers. Of 30 events (owner markers and Axon adverts, merged within 60 s), 9 had one within
  60 s, against 2.2 expected from the same logs' base rate. The cluster sits at the markers: 6 of
  15 marker-only events (about 1.1 expected), against 3 of 15 events with an Axon advert (about
  1.0 expected). So a close hidden Cradlepoint goes with the vehicles the owner noted more than
  with body cams (the Axon count is small), and point 2 still decides it.
- `MDC` probers. In `drive_home_9-4.log` three clients on the Compex block `04:F0:21` probed for
  the SSID `MDC` within 13 s of three owner markers, and one of them was strongest (-53 dBm) in
  the same minute as a tagged Axon cam. The logs hold 8 `MDC` probers and the 2026-10-18 downtown
  control none. The same `04:F0:21` block (Compex, a WiFi-module maker) also carries the
  `lafdwifi` fleet's radios (14 MACs in the logs), so `MDC` cannot separate a patrol car from a
  fire rig. An observation, not a rule.
- `CP3N`. One Sierra Wireless router, `50:13:9D:18:78:66`, beaconed `CP3N` in `913.log` 30 s after
  two WatchGuard Video units probed for it. It is the only `CP3N` beacon in the logs, so most
  likely an in-car router and camera system on one network (see the WatchGuard Video section).

**Coverage went from 1 block to 7 (2026-07-19).** The table shipped only `4C:CC:34`, which
left six sibling blocks of the same vendor's gear invisible. This is now the COMPLETE set
registered to the Motorola Solutions entities, cross-checked against the IEEE registry via
the OUI-Master-Database merge (IEEE + Wireshark + Nmap).

| OUI | Registrant | Note | Source |
|---|---|---|---|
| `4C:CC:34` | Motorola Solutions, Inc. | reg. 2012-12-30; **field-observed** | IEEE / maclookup.app |
| `00:04:7D` | Motorola Solutions, Inc. | | IEEE / maclookup.app |
| `00:18:85` | Motorola Solutions, Inc. | | IEEE / maclookup.app |
| `00:1F:92` | Motorola Solutions, Inc. | | IEEE / maclookup.app |
| `10:74:6F` | Motorola Solutions Malaysia Sdn. Bhd. | same corporate group | IEEE / maclookup.app |
| `B8:E2:8C` | Motorola Solutions Malaysia Sdn. Bhd. | same corporate group | IEEE / maclookup.app |
| `9C:86:2B` | Motorola Solutions Malaysia Sdn. Bhd. | same corporate group | IEEE / maclookup.app |

The Malaysia registrant is Motorola Solutions' own manufacturing entity, the same corporate
group as the Holtsville blocks, so it is in scope. Motorola **MOBILITY** (the Lenovo-owned
consumer-phone business, 122 separate blocks) stays OUT: it is an unrelated company selling
handsets, and matching it would flag every Moto phone on the street.

**Why seven blocks is NOT the shared-silicon trap that forced the Flock Liteon reduction.**
The Liteon problem was vendor MISattribution: a Liteon OUI is commodity module silicon
sitting in millions of laptops and consumer gadgets, so the match could not even establish
that you were looking at Flock's supplier's part in a Flock product. These are Motorola
Solutions' OWN MA-L registrations, so a match attributes the device vendor CORRECTLY, and
widening from one block to all seven does not dilute that: every added block belongs to the
same company. The uncertainty here is a different thing, what the device IS (radio vs dock
vs camera vs infrastructure), and confidence 45 plus the apps' amber weak-match treatment
already communicate exactly that. Adding sibling blocks of a correctly attributed vendor is
therefore a coverage fix, not a precision regression.

`4C:CC:34` is field-observed on 2.4 GHz WiFi (own capture 2026-07-18, 3 distinct MACs at one
site), which is what establishes this vendor as detectable on this board at all; the six
siblings are the same product lines from the same registrant.
src: IEEE OUI registry -> https://maclookup.app/macaddress/4CCC34

**Road ground truth (2026-07-25 to 2026-10-21): on the road, these blocks have landed on
law-enforcement gear.** The 2026-07-23 airport result measured fixed equipment. Every Motorola
road hit the owner has confirmed since then was law-enforcement gear on scene. Hits is the app
CSV's `sightings` column; the 2026-09 rows come from app CSV exports that are not kept in the
repo. Three other road hits stayed unconfirmed; the owner did not check them either way:
`4C:CC:34:2E:C4:B4` on a residential block (`santabarbara.log`, 2026-09-02, one frame at -94),
`4C:CC:34:E8:FF:02` probing for the SSID `LACAPX`, which reads as an APX radio (`913.log`,
2026-09-13), and `4C:CC:34:90:84:84` next to a hotel (`los_angeles.log`, 2026-09-19, one frame).

| Date | Where | MAC | Hits | What the owner saw |
|---|---|---|---|---|
| 2026-07-25 | downtown San Diego waterfront | 8 MACs on `10:74:6F` | | body cams on scene, at the same spot as about a dozen tagged Axon cams (owner report; capture not kept) |
| 2026-09-27 | I-5, Anaheim | `4C:CC:34:93:56:02` | 3 | law enforcement on scene, at freeway speed |
| 2026-09-27 | US-101, Camarillo | `10:74:6F:66:E7:6F` | 3 | law enforcement on scene, at freeway speed |
| 2026-09-30 | Camarillo | `10:74:6F:66:D7:CF` | 66 | driving beside patrol cars, next to a tagged and an untagged Axon device |
| 2026-09-30 | Camarillo, 3.4 km further south | `10:74:6F:21:CF:8E` | 1 | driving past a patrol car |
| 2026-10-21 | downtown San Diego, Broadway courthouse blocks | `4C:CC:34:B1:66:D7` | 1 | body-cam wearers on scene, owner-confirmed, during a walk past six Axon rows; one WiFi frame (ch 6, -79) cannot tell a camera from an APX radio |

What this shows, and what it does not:

- A road hit on these blocks is worth surfacing. It is still not proof of a body cam. The owner
  confirmed law enforcement on scene, not the device type. On 2026-09-30 the same officers
  carried Axon gear, and agencies usually standardize on one body-cam vendor, so that Motorola
  unit was more likely a radio or in-car video. Conf 45, the amber "verify" treatment and the
  opt-in default all stay: fixed equipment, the airport failure mode, is still where the match
  goes wrong.
- **Moving vs fixed, measured once.** `10:74:6F:66:D7:CF` was first heard at 12:14:28 PDT, and
  its strongest reading came about 700 m further down the road, so it traveled with the
  observer. The airport's fixed unit logged 20 sightings from effectively one spot (see the
  ground-truth note in `bodycam_vendor_signatures.h`). The raw count does not separate the two;
  sightings spread over distance moved does. That header asks for exactly this worn-vs-mounted
  discriminator before any default change. It is an observation, not a shipped rule.
- The two Camarillo MACs four days apart, `10:74:6F:66:E7:6F` and `10:74:6F:66:D7:CF`, are 4,000
  addresses apart: one production run, probably one local fleet's model.
- **The 2026-09-27 Camarillo unit was looking for a radio network.** In the raw log
  (`sep272026.log`, 21:32:20 to 21:32:21 PDT, -90 to -92 dBm), all three frames from
  `10:74:6F:66:E7:6F` are probe requests for the SSID `VCSO-Radio`. A device that asks for a radio
  network reads as a radio, the same as `LACAPX` above, so this unit was probably not a body cam.
  On 2026-10-01 a client with a randomized MAC probed for the same SSID 2 s after an owner marker
  for law enforcement on scene (see the Cradlepoint update above).
- **Two more radio-network probers, at the 2026-10-01 downtown San Diego Axon scene**
  (`oct012026.log`). `4C:CC:34:B1:23:59` probed for `Fps_Radio@1!!24` at 12:21:14 PDT (-77), 13 s
  after a tagged Axon cam. `10:74:6F:B1:48:86` probed for `APXWiFi03` and `APXWiFi02` at 12:23:40
  (-79), 12 s before an owner marker and about half a minute before more tagged cams. Both read as
  radios on that scene; nothing ties either one to a person or to a car. Of the 10 Motorola probers in the serial logs, 4 asked for a
  radio network (`LACAPX`, `VCSO-Radio`, `APXWiFi03`, `Fps_Radio@1!!24`), 4 sent only wildcard
  probes and 2 asked for personal-style names.
- **The 2026-10-21 row is the second time the owner counts a Motorola hit as a body cam, after
  2026-07-25, and the first whose app export is kept.** The confirmation covers the scene, not which device on a person sent one
  frame. The app CSV keeps no SSID or frame type and the serial capture was asleep at that minute,
  so the frame cannot be checked for a radio-network probe; every other row on that walk was Axon.
  Its address is 17,278 above `4C:CC:34:B1:23:59`, so the shared `B1` byte means nothing. One hit
  does not move the 45, the opt-in default or the amber treatment.

> **Own toggle, opt-in on every board.** The Motorola OUI match
> is a SUB-TOGGLE of the body-cam category (`{"motorola":bool}` on the wire, `moto` in
> status, NVS-persisted). Classification needs BOTH switches: body cams on AND motorola on.
> Turning the category off silences every body-cam signature including this one; turning
> only `motorola` off leaves the conf-90 Axon `BWCDEVICE` tag and Utility BodyWorn running.
> Desert mode overrides both, as it does for every detector except the network-camera opt-in and the drone OUI fallback. It exists because the two used
> to share one switch, so quieting this broad match cost the user the best signature on the
> board. Since the 2026-07-23 airport ground truth (all 27 Motorola WiFi OUI hits confirmed
> NOT body cams), the sub-toggle boots **off** on every build. oui-spy, beacon-board, and
> mesh-detect all restore it OFF by default (`policeRestoreEnabled(false)`), so no board flags
> Motorola Solutions gear out of the box until the user opts in. Only an `on` persisted in NVS
> from before that change survives a reflash. Wire details in [docs/ble-protocol.md](ble-protocol.md).

### Considered and REJECTED: LiveView Technologies (LVT) mobile surveillance trailers (2026-08-03)

The solar-and-camera trailers parked in retail lots. Proposed as a detection target because they
are large, obvious, unmistakably surveillance, and sitting where people actually are.

**Rejected on our own field measurement: they emit nothing this hardware can hear.**

The raw capture was 50 minutes / 105,932 lines from `firmware/tools/capture-log.py`, on a
`-DACAB_DIAG -DACAB_DIAG_WIFI` build with Desert mode on. That file is gitignored (`*.log`, 9 MB),
and so is its distilled summary (own capture lvt-2026-08-03, not published: it lists the full
address of every bystander device heard, so it left `docs/captures/` on 2026-10-11). The summary
holds every typed
marker, every classifier detection, and every raw sighting inside the three LVT approach windows.
Two different LVT units were approached, one at 15 ft and both at 2 m. Nothing on either trailer produced a BLE advert or a
WiFi frame at any range.

**Why this is a measurement and not an absence of effort.** The same board, on the same drive, in
the same lots, caught every other target within seconds of the marker being typed:

| marker | detection | delta |
|---|---|---|
| `2 flock` 90.8s | ALPR camera, Falcon probe, -70 dBm | -1 s |
| `flock` 1621.1s | ALPR camera, Falcon probe | -10 s |
| `flock` 1701.7s | ALPR camera, Falcon probe | -6 s |
| `bodycam` 2587.9s | Body camera, BLE `BWC DEVICE` conf 90, **and** WiFi Axon OUI | -14 s |
| **`LVT#1 2m` 151.2s** | **nothing** | |
| **`LVT#2 15ft` 299.9s** | **nothing** | |
| **`LVT#2 2m` 341.5s** | **nothing** | |

(Detections precede their markers because the operator typed the note after seeing the alert.)

**The distance calibration, from the same capture, is what makes the negative solid.** RSSI on this
hardware, measured against known distances that day:

```
the board's own beacon          ~0 m    -17 dBm
operator's phone / car gear    ~1-2 m   -30 to -40 dBm
POS terminals inside a store    50+ ft  -65 to -92 dBm   (distance eyeballed on site)
loudest thing beside an LVT       2 m   -30 dBm ... and it was the operator's own gear
```

A transmitter at 2 m reads like the phone did. Nothing at either trailer came close. The four
strongest devices next to the trailers were the same four that followed the operator between both
stops and disappeared 300 s after he left , his own car and pocket.

**One near-miss worth recording so nobody re-chases it.** Thirteen BLE devices with a shared OUI
`CC:4D:74` / `38:3C:9C` and a structured name pattern `51idx0018xxxxxxx` appeared at both LVT stops
and nowhere else in the capture. That is exactly the shape of a vendor signature, and it is not
one: `CC:4D:74` is **Fujian Newland Payment Technology**, i.e. checkout card readers inside the
store, ~50 ft away and reading -65 to -92 dBm accordingly. Structured pattern, mundane cause. Look
the OUI up before believing a cluster.

**Consistent with the vendor material**, which describes cellular uplink with satellite backup and
never mentions WiFi, Bluetooth, or a local hotspot. This is the recording-is-not-transmitting case
from the top of this file, now measured rather than inferred.

**The one gap left.** That capture swept 2.4 GHz channels 1-13 only (`WIFI_HOP_SEQ`, still the whole
hop on every S3 build), so a 5 GHz-only service AP inside the enclosure would have been invisible to
it regardless. Settling that needs a dual-band receiver alongside the board (a phone WiFi analyser,
or the ESP32-C5 build `env:beacon-c5`, whose `WIFI_HOP_SEQ_5G` pass hears only 5 GHz channels
36-48 and 149-165), or the FCC ID off the unit's plate, which names every radio in it.
Neither changes the practical answer: **there is nothing here to add a row for.**

### Considered and REJECTED: consumer cellular GPS vehicle trackers (2026-08-05, registry pass)

The under-the-wheel-well class: LandAirSea, Tracki, Spytec, Optimus, Vyncs, Bouncie, and the
OBD-plug trackers. Proposed as the most important gap in the product, and that framing is right:
these are the devices in actual stalking prosecutions, and they are what someone searching their
own car is looking for. The BLE-tracker detector covers all four network ecosystems (Apple, Google
FMDN, Tile, Samsung) and none of them.

**Not rejected as a target. Rejected as an OUI signature, on the registry.** Pulled the
88k-vendor master OUI list (see the Public registries section) and looked up all six brands:

| brand | IEEE registration |
|---|---|
| LandAirSea | none |
| Spytec | none |
| Optimus | none |
| Vyncs | none |
| Bouncie | none |
| Tracki | none (the three name-matches are Katch Asset Tracking, Broadband Antenna Tracking Systems and Advanced Realtime Tracking GmbH, all unrelated companies) |

Not one of them holds a block. So any BLE these devices do emit for their setup app carries the
**module vendor's** OUI (a Nordic, TI or SIMCom part), which is the shared-prefix trap that already
killed OUI matching for Flock's Liteon modules and for Quercus/ELSAG/Selex on `70:B3:D5`. A 3-byte
match there is a false-positive bomb, not a signature.

**What that leaves, and what a field session should therefore look for.** If these are ever to be
detected it has to be an advertised **local name** or a **service UUID** captured off a real
device, not a MAC prefix. That is a weaker and more FP-prone class of signature than this project
normally accepts (see the Flock name-pattern rules and the `FS-100` consumer-gadget collision that forced the four-hex-digit floor), so
the bar for admitting one should be high. The honest experiment is still worth running, roughly
$100 of hardware and a bench day next to the nRF sniffer, but it should be scoped as **"harvest a
name or a UUID, or write the not-detectable finding"**, and nobody should expect an OUI out of it.

Until that capture happens, the honest public line is that cellular GPS trackers are **not
detectable** by this hardware, for the same reason as the cellular-backhaul ALPRs above: their
uplink is LTE, and LTE is not a band this device listens to.

**Addendum 2026-11-30: the OEMs hold Bluetooth SIG numbers, which changes what the bench day
looks for, not the conclusion.** The pass above looked up six retail brands in an OUI list. An
external registry review pointed at the manufacturers behind this class instead, and five of them
hold company identifiers in the SIG's own `company_identifiers.yaml` (pulled 2026-11-30): Queclink
`0x0E61`, Jimi `0x0FC3`, Teltonika `0x089A`, Digital Matter `0x064F`, Geotab `0x0275`. That these
five build the retail trackers named above is the review's attribution and was not checked here.
A SIG company ID rides in manufacturer data, so it is independent of the MAC and of whichever
module vendor's OUI the unit carries, which is exactly the trap described above. So the scope of
the bench day widens to **"harvest a name, a UUID or a company ID, or write the not-detectable
finding"**. All five are capture-only rows now (the tracker-makers group in "Capture-only SIG
vendor identifiers" below), so a capture build beside a real unit answers it either way. Nothing
has been heard, nothing ships, and the public line above stands: many of these units may carry no
Bluetooth at all.

## Network cameras

### Vendor-prefix additions (2026-09-01)

The following assignments extend vendors already supported by the opt-in network-camera
detector. OUI-Master-Database supplied the leads; each assignment was independently checked
against the [IEEE MA-L registry](https://standards-oui.ieee.org/oui/oui.csv) or
[IEEE MA-M registry](https://standards-oui.ieee.org/oui28/mam.csv).

| Vendor label | Exact IEEE registrant | Registered prefix |
|---|---|---|
| Ezviz | Hangzhou Ezviz Software Co.,Ltd. | `38:F2:5D:00:00:00/24` |
| Uniview | Zhejiang Uniview Technologies Co.,Ltd. | `14:BA:88:00:00:00/24` |
| Amcrest | Amcrest Technologies | `34:46:63:20:00:00/28` |
| Wyze | Wyze Labs Inc | `A4:DA:22:20:00:00/28` |
| Swann | SWANN COMMUNICATIONS PTY LTD | `0C:0E:C1:40:00:00/28` |

The MA-L rows join `CAMERA_VENDOR_OUI`; the MA-M rows live in `CAMERA_VENDOR_PREFIX`
and use `acabOuiPrefixMatches` to retain all 28 registered bits. The existing MA-L binary
search stays in place. A three-byte comparison of an MA-M entry would include fifteen
neighboring blocks outside the vendor's assignment.

All five entries keep `validated=0` and the existing confidence of 65. The local
`firmware/tools/detection logs/camarillo_drive.log` contains two addresses in the Wyze assignment:
`A4:DA:22:2E:FE:07` and `A4:DA:22:2E:A7:BE`. These establish that the block was heard;
neither was visually confirmed as a camera. A vendor match can also identify a hub,
recorder, or another product from that company. The detector remains opt-in and reports
the existing `<Vendor> on wifi` detail.

### Captured vendor additions (2026-09-01)

These 13 assignments add five vendor labels to the opt-in WiFi detector. Each was checked
against the [IEEE MA-L registry](https://standards-oui.ieee.org/oui/oui.csv) or
[IEEE MA-M registry](https://standards-oui.ieee.org/oui28/mam.csv); OUI-Master-Database
and local captures supplied the leads.

| Vendor label | Exact IEEE registrant | Registered prefixes |
|---|---|---|
| Blink | Blink by Amazon | `3C:A0:70:00:00:00/24`, `70:AD:43:00:00:00/24`, `74:13:48:00:00:00/24`, `74:AB:93:00:00:00/24`, `C8:19:D8:00:00:00/24`, `F0:74:C1:00:00:00/24` |
| Night Owl | Night Owl SP | `54:2B:57:00:00:00/24` |
| SkyBell | SKYBELL, INC | `D0:C1:93:00:00:00/24` |
| Juan OEM | Guangzhou Juan Intelligent Tech Joint Stock Co.,Ltd | `08:3A:2F:00:00:00/24` |
| Juan OEM | Guangzhou Juan Optical and Electronical Tech Joint Stock Co., Ltd | `9C:A3:A9:00:00:00/24` |
| Juan OEM | Guangdong Juan Intelligent Technology Joint Stock Co., Ltd. | `84:D0:DB:00:00:00/24`, `A4:86:DB:00:00:00/24` |
| WUUK | WUUK LABS CORP. | `B0:B3:53:70:00:00/28` |

The review covered all 23 files under `firmware/tools/detection logs/`, including ignored
captures and CSV exports. Counts below deduplicate full WiFi MAC addresses across that
collection; they are observed addresses, not physical-device counts or visual confirmations.

| Vendor | Distinct WiFi addresses | Product evidence and limits |
|---|---:|---|
| Blink | 7 | [Blink documents](https://support.blinkforhome.com/wi-fi-or-network-issues/what-is-the-blink-wifi-connection) temporary `BLINK-XXXX` networks from both Sync Modules and cameras. Captures include `BLINK-5AJB`. |
| Night Owl | 14 | [Night Owl documents](https://nightowlsp.com/pages/fwip2-series-camera-features-and-specifications) 2.4 GHz cameras and compatible recorders. Captured names include `NVR542b5707c2a1`, so a hit may identify a recorder. |
| SkyBell | 1 | [SkyBell's network requirements](https://support.skybell.com/hc/en-us/articles/360003105312-Network-Requirements) cover both doorbells and the SkyBell Chime. The capture includes `SkybellHD_2151974911`; the OUI alone does not establish a model. |
| Juan OEM | 64 | [Juan's catalogue](https://www.juancloud.com/products/) includes WiFi cameras, NVRs, and DVRs. Captured names include `NVR083a2f4cc78b`. The label names the manufacturer, not a retail brand or camera model. |
| WUUK | 3 | [WUUK documents](https://support.wuuklabs.com/hc/en-us/articles/7702681660185-Introducing-WUUK-Base-Station) a base station that creates a 2.4 GHz network for cameras and doorbells, so the transmitting device may be the base station. |

Only Blink's `3C:A0:70/24` and `74:AB:93/24` appear in these captures; its other four
assignments are registry additions. The earlier Blink exclusion overlooked its separate
`Blink by Amazon` registrations. Generic Amazon Technologies blocks still cover unrelated
products and remain excluded.

All 13 entries have `validated=0` and use `NETCAM_OUI_CONFIDENCE` (65). The WUUK entry
uses `CAMERA_VENDOR_PREFIX` and preserves its full /28 assignment; the adjacent blocks
are not WUUK matches. Network-camera detection remains off by default, with the existing
`<Vendor> on wifi` detail. A captured name supports further review but does not earn the
visually validated OUI tier of 75. No new SSID rule is added; the existing Arlo base-station
SSID rules remain at `NETCAM_SSID_CONFIDENCE` (88).

### Completed vendor sets (2026-10-03)

These 4 assignments complete two vendors: SkyBell already had `D0:C1:93`, and Canary is a new
label. Each was checked against Wireshark's IEEE-derived
[`manuf` file](https://www.wireshark.org/download/automated/data/manuf), because
standards-oui.ieee.org refused scripted downloads that day.

| Vendor label | Exact IEEE registrant | Registered prefixes |
|---|---|---|
| SkyBell | SkyBell Technologies Inc. | `68:F0:D0:00:00:00/24`, `9C:54:DA:00:00:00/24` |
| Canary | Canary Connect, Inc. | `D8:42:E2:00:00:00/24`, `7C:70:BC:50:00:00/28` |

Counts below deduplicate full WiFi MAC addresses across `firmware/tools/detection logs/` and
`docs/captures/`. They are observed addresses, not visual confirmations.

| Vendor | Distinct WiFi addresses | Product evidence and limits |
|---|---:|---|
| SkyBell (new blocks) | 3 | Both blocks broadcast SkyBell-named SSIDs: `68:F0:D0:07:DB:7A` sent `Skybell_A1BC331571` (`drive_home_9-4.log`) and `9C:54:DA:02:F0:13` sent `Skybell_938524580` (`los_angeles.log`). That ties "SkyBell Technologies Inc." to the same doorbell company as `SKYBELL, INC`. The third address, `9C:54:DA:1F:2B:A8`, sent only probe requests (`913.log`). |
| Canary | 1 | [Canary sells three cameras](https://www.security.org/security-cameras/canary/): Pro, View, and Flex. The Pro adds a siren and air-quality sensors but is still a camera. `D8:42:E2:01:FA:8A` sent one probe request (`sep202026.log`). |

All 4 entries keep `validated=0` and `NETCAM_OUI_CONFIDENCE` (65). The Canary MA-M row lives
in `CAMERA_VENDOR_PREFIX` and keeps all 28 registered bits.

### ADMITTED 2026-08-05: Arlo, and the base-station SSID rule

The first netcam vendor admitted on **our own field capture** rather than on a registry pull.

- **3 blocks, `A4:11:62` / `FC:9C:98` / `48:62:64`, registrant "Arlo Technology".** Narrower than
  Wyze: nothing with a radio in their catalogue but cameras, doorbells and the hubs that serve
  them. Arlo had been named in `netcam_signatures.h`'s "why not" line with no reason given while
  Nest and Blink each got one, i.e. swept in by association. That was wrong and is corrected.
- **The evidence.** The 2026-07-24 A/B drive logged **12 distinct Arlo devices** across the route,
  all three blocks firing, and three of them broadcast an `ARLO_VMB_<digits>` SSID naming
  themselves. Until now every one of those fell through to a bare "Nearby device", confidence 0.
- **`ARLO_VMB_` SSID prefix, confidence 88, same tier as the Flock SSID.** An SSID is a vendor
  self-attestation, so it beats an OUI on both halves: it names the vendor *and* says what the box
  is. It also reaches what the OUI cannot. The hub is mains-powered and beacons constantly while
  the battery cameras sleep, which is why 11 of the 12 drive hits were single sightings; and
  pre-2018 Arlo broadcasts the same SSID form while its MAC sits in NETGEAR's 76 unusable blocks.
  `NTGR_VMB_` covers that legacy case and earns its keep: across our drive logs from 2026-07-24 to
  2026-09-02 it caught 33 hubs, 15 of them on NETGEAR blocks that no OUI row could have reached.
- **The label is "Arlo base station", not "camera".** A hub serves cameras and has no other
  purpose, but the SSID does not prove a lens is pointed at anyone.
- **Stated misses**, so nobody reads this as complete: 5GHz-only installs (Ultra on a VMB5000 hub,
  dual-band Pro 5S/6), which no S3 build hears (the ESP32-C5 build `env:beacon-c5` can, on
  channels 36-48 or 149-165), the LTE-only Arlo Go 1st gen, and all pre-spinoff hardware by OUI. The
  discontinued Arlo Security Light talks BLE to a bridge, so this match stays **WiFi-only** or a
  porch light gets labelled a camera.

### ADMITTED 2026-10-18: the fleet dashcam SSID rule (`Dash-` plus four digits)

The first netcam rule that names a camera from its SSID, admitted on our own logs plus the
vendor's documentation.

- **What it matches.** The Surfsight AI-12 fleet dashcam names its hotspot `Dash-` plus the last
  four digits of its IMEI ([Surfsight knowledge base](https://kb.surfsight.net/hc/en-us/articles/360019637380-Troubleshooting-WiFi-and-Hotspot-Issues)).
  The rule is `NETCAM_SSID_FLEET_DASH_PREFIX` plus exactly four ASCII digits, nine characters,
  case-insensitive, on beacons and probe responses only.
- **The evidence.** The 2026-10-18 downtown capture logged 15 `Dash-NNNN` SSIDs, 10 of them inside
  13 seconds. A scan of every capture log that day (`[wifi]` lines, probe requests excluded) found
  630 distinct MACs with the exact shape in 20 of 37 logs.
- **No OUI gate.** 467 of the 630 sit on `7C:0C:F6` (Guangdong Huiwei High-tech Co., Ltd. per
  maclookup.app, an ODM, not Surfsight). 111 are locally administered and 52 spread over four other
  blocks. A gate would miss about a quarter of them, and the OUI path drops every locally
  administered MAC before it looks.
- **Exact shape, not a bare prefix.** The same logs carry consumer dashcams named `Dash-Cam-...`.
  A bare `Dash-` prefix would report those as fleet hardware.
- **Confidence 65, not 88.** `Dash-1234` is short enough for anyone to choose as a hotspot name,
  and nobody has yet tied one to a camera by eye. An SSID rule has no validated flag, so the tier is
  the only control. Because 65 does not outrank the OUI tiers, an OUI row on the same frame wins.
  Raise it after an eyeball check.
- **The label is "fleet dashcam".** Unlike the Arlo hub, this box is the camera. The apps show the
  SSID as the row title and the generic SSID explainer; neither app parses the label.
- **Inside the network-camera opt-in**, so it is off by default like every other netcam rule.
- **Stated misses.** The hotspot is a setting, and a fleet can turn it off. Other fleet dashcams
  use other SSID forms.
- **Not added: Motive.** `Motive <serial>` SSIDs appear in our logs, but Motive's hotspot
  belongs to its Vehicle Gateway, a telematics box. The SSID does not prove a camera.

### Registry-checked, NOT yet admitted: SimpliSafe and Vivint outdoor cameras (2026-08-05)

Both proposed as netcam rows on the Lorex/Swann pattern. Registry pull, for the record, so the next
person starts from data rather than from the proposal:

- **SimpliSafe: 1 block, `F8:51:28`, registrant "SimpliSafe".** Passes the narrow-registrant test
  as cleanly as Lorex did. A camera-centric company with a single block is exactly the shape the
  netcam table admits.
- **Vivint: 4 blocks, and they are NOT all one product line.** `84:EB:3E` (Vivint Smart Home) and
  `84:EB:3F` (Vivint Inc) are plausibly the smart-home/camera side. `A0:FE:61` and `5C:2B:F5` are
  **Vivint Wireless Inc**, which was the fixed-wireless ISP business, i.e. home internet CPE rather
  than cameras. Admitting those two would flag a router as a camera, which is the TP-Link rejection
  in miniature.

Neither is added. A registered OUI establishes the assigned vendor, not whether a product will
be heard or whether it is a camera. The table admits unvalidated vendor hints at confidence 65;
visual confirmation is required for the validated OUI tier of 75. These candidates still need
captures that establish which product line transmits.

If either is pursued, SimpliSafe is the clean one and needs a single capture of a real unit
broadcasting. For Vivint, take `84:EB:3E`/`84:EB:3F` only, and only after a capture proves which
line actually transmits.

## Drone (Remote ID primary, vendor-OUI fallback)

Vendor in **opendroneid-core-c (Apache-2.0)** and call its decoder. It is ASTM F3411
compliant and covers BLE legacy/extended plus WiFi NAN/beacon Remote ID. **What the shipped radios
receive is BT4 legacy only.** No shipped radio does BT5 extended or coded-PHY scanning: the S3
builds pin NimBLE-Arduino with `CONFIG_BT_NIMBLE_EXT_ADV` left off (`nimconfig.h`), and the nRF
co-processor scans legacy adverts only, through Bluefruit's scanner on the 1M PHY primary channels.
A Remote ID module that broadcasts only on BT5 Long Range is therefore not heard, and the decoder's
extended-advertising branches (like the 36-byte Find Hub frame in `tracker_detect.cpp`) are
unreachable on today's hardware.
- Library: https://github.com/opendroneid/opendroneid-core-c  (Apache-2.0, commercial-OK with attribution)
- Spec: https://github.com/opendroneid/specs  (standard: ASTM F3411)
- nRF52 reference for Chip B: https://github.com/sxjack/remote_id_bt5  (check its license first)

**Vendor-OUI fallback (secondary, lower confidence).** Remote ID is the primary path; a
craft that doesn't broadcast RID (older units, RID disabled, non-US firmware) can still be
flagged by its MAC OUI. These are each vendor's OWN corporate IEEE blocks, not commodity
module silicon, so they pass the no-shared-silicon rule. Matched only when the RID decode
finds nothing, at low confidence (60), on either radio, and the detail string names the
vendor. These makers randomise their MAC in some Wi-Fi modes, so treat an OUI hit as
"vendor gear nearby", not a guaranteed airborne drone. It runs only when the user turns it on (and drones are on);
Desert mode does not force it. On Wi-Fi the fallback fires only on
access-point frames (beacons, probe responses) and NAN Remote ID frames, never on a client's
probes or association frames: every Parrot hit in the field logs was a client probing for a
home network, while a captured ANAFI beacons. `90:3A:E6` (Parrot SA) is also one of the two OUIs
the Remote ID beacon vendor IE is heard under (the other is ASD-STAN's CID `FA:0B:BC`; the
opendroneid Wireshark dissector lists exactly these two), but that is an information-element match
(OUI type `0x0D`; other `90:3A:E6` vendor IEs are skipped) decoded as RID first, not a
transmitter-MAC match, so it does not double-count. The French DRI vendor IE (`6A:5C:35`, OUI type
`0x01`, upstream `frdid_wifi_build_beacon_frame`) is not decoded; the vendored `wifi.c` carries no
French builder.

Deliberately NOT matched: Beijing Autelan (`4C:48:DA` / `00:1F:64`, a WLAN vendor, not
Autel Robotics the drone maker). The WatchGuard exclusion is a body-cam question, not a
drone one, so it lives in the body-cam section below.

| Vendor | Match on | Value | Source |
|---|---|---|---|
| DJI | MAC OUI (BLE, or WiFi addr2), no RID decoded | `60:60:1F` `34:D2:62` `48:1C:B9` `E4:7A:2C` `58:B8:58` `04:A8:5A` `8C:58:23` `0C:9A:E6` `88:29:85` `4C:43:F6` plus DJI Baiwang `9C:5A:8A` `EC:72:F7` `34:91:F0` `C8:A1:62` | IEEE (SZ DJI Technology and wholly owned UAV manufacturer DJI Baiwang Technology) |
| Parrot | MAC OUI, no RID decoded | `00:12:1C` `00:26:7E` `90:03:B7` `90:3A:E6` `A0:14:3D` | IEEE (Parrot SA) |
| Skydio | MAC OUI, no RID decoded | `38:1D:14` | IEEE (Skydio Inc) |
| Autel | MAC OUI, no RID decoded | MA-M `EC:5B:CD:E` | IEEE (Autel Robotics USA LLC) |
| Yuneec | MAC OUI, no RID decoded | MA-M `E0:B6:F5:8` | IEEE (Yuneec) |
| Freefly | MAC OUI, no RID decoded | `EC:71:5E` | IEEE (Freefly Systems Inc) |
| Teal | MAC OUI, no RID decoded | `B0:30:C8` | IEEE (Teal Drones, Inc.) |
| AeroVironment | MAC OUI, no RID decoded | `00:1A:F9` and MA-S `8C:1F:64:B0:7` | IEEE (AeroVironment) |
| Inspired Flight | MAC OUI, no RID decoded | MA-M `34:B5:F3:2` | IEEE (Inspired Flight) |
| Quantum Systems | MAC OUI, no RID decoded | MA-M `AC:86:D1:7` | IEEE (Quantum-Systems GmbH) |
| ideaForge | MAC OUI, no RID decoded | MA-S `8C:1F:64:0F:1` | IEEE (ideaForge Technology Limited) |
| ACSL | MAC OUI, no RID decoded | MA-S `8C:1F:64:A2:D` | IEEE (ACSL Ltd.) |
| Zipline | MAC OUI, no RID decoded | `74:B8:0F` | IEEE (Zipline International Inc.) |
| Cyon Drones | MAC OUI, no RID decoded | MA-M `24:A1:0D:7` | IEEE (Cyon Drones) |
| UAV Navigation | MAC OUI, no RID decoded | MA-M `B4:4D:43:A` | IEEE (UAV Navigation) |
| Shield AI | MAC OUI, no RID decoded | `14:DD:48` | IEEE (Shield AI) |
| Anduril | MAC OUI, no RID decoded | MA-M `E8:B4:70:C` | IEEE (Anduril Industries) |

Every block above is the vendor's OWN corporate IEEE registration, not commodity module
silicon, so each passes the same no-shared-silicon rule that keeps the Falcon Wi-Fi OUI list at
its four probe-gated entries. Parrot ANAFI and Skydio in particular are the most-deployed US
public-safety
craft, which is why they earn a fallback despite the low confidence.

`18:D7:93:6` is deliberately excluded. IEEE assigns it to Autel Intelligent Technology,
whose radio-bearing products include automotive diagnostic equipment, not specifically to
Autel Robotics. It should not return without an aircraft capture that proves the block is used
by an EVO or another Autel aircraft.

## Body cams and activation accessories (Axon, Utility, i-PRO, Getac)

| Signature | Match on | Value | Public source |
|---|---|---|---|
| MAC OUI | exact | `00:25:DF` (Axon Enterprise, ex-TASER; their registered IEEE block) | IEEE / maclookup.app |
| MAC OUI | exact | `D8:1F:65` (Axon; **field-attributed, registry lists holder as Private**) | own field capture, 2026-08-09 + 2026-09-19 |
| BLE payload | service bytes contain (no space!) | `BWCDEVICE` (Axon) | own field capture, 2026-06; **field-validated 2026-07-19** |
| BLE SIG number | exact, with a payload (`0x034D`: serial-shaped) | service data `0xFE6B` / company ID `0x034D` (Axon, registered as TASER International) | Bluetooth SIG Assigned Numbers + own field capture, 2026-08-09 .. 2026-10-01 |
| BLE name | contains | `BodyWorn Remote` (Utility Inc. BodyWorn) | nite-oui-collection capture, 2025-08 |
| MAC OUI | exact | `00:09:BC` / `00:16:ED` (Utility Inc.; weak fallback) | IEEE / nite-oui-collection |

**The two Axon OUIs carry different kinds of evidence, and the difference is about who vouches for
them, not about whether they show up.** Both are well observed. Recounted 2026-10-21 over the serial
logs: 13 distinct MACs on `00:25:DF` (across `aug-9-flock-o`, `drive_home_9-4`, `lvt-lot1`,
`sep252026`, `sep272026` and `oct012026`, several firing conf 90 on the tag; one appears only as a
detection line) and 10 on `D8:1F:65`. Counting the app CSV exports and the owner's field notes as
well, which carry no advert bytes, the totals are 33 and 22. The difference is that the registry
names Axon for the first and names nobody for the second:

- **At admission (2026-09-19): nine distinct MACs, zero non-Axon devices seen on the block.** Eight carry the `BWCDEVICE`
  tag (five at Adams Ave Street Fair, San Diego, 2026-09-19, **all five owner-confirmed by eye**;
  three in `aug-9-flock-o.log`, 2026-08-09). The ninth, `D8:1F:65:04:A2:57`, carries Axon's own SIG
  service UUID `0xFE6B` (AD 0x16, ASCII `D01AT522D`) and no `BWCDEVICE` tag, so before this block
  landed it scored conf 0 "hardware OUI" - a missed detection, and the case the entry exists for.
- Two independent vendor identifiers on one block clears the "two independent vendor co-signals"
  rung of the confidence ladder, which is why this is not a bare-OUI add.
- **The registrant is unknowable from the registry, and that is a finished answer.** Checked
  2026-09-19: the IEEE CSV row is `MA-L,D81F65,Private,` - a real allocation whose holder withheld
  their name, one of 107 "Private" rows in 40,180. Do not re-run the lookup. There is no MA-M or
  MA-S subdivision, so the full 24-bit prefix has one holder and a bare 24-bit entry is correct.
  The module-maker risk can therefore only ever be closed by more field ground truth: if a non-Axon
  device appears on this block, it is the Liteon trap and the entry must come out.
- **What it bought was one device**, `D8:1F:65:04:A2:57`. The other eight already fire at conf 90
  on the MAC-independent tag. Since the SIG-number rule below (2026-10-20) it buys **no** device in
  the serial logs: each of the 10 `D8:1F:65` devices there carries the tag or `0xFE6B`. It stays as
  the fallback for Axon gear on this block that sends neither. On WiFi it is the only match on
  this block (`axonClassifyWiFi` has no tag or SIG check): rows 6 and 7 of the 2026-10-21 record
  (owner-confirmed) reached the app through this entry alone, and row 6 is a device no other rule
  caught. Do not oversell the entry, and do not undersell it either.
- **2026-10-21 added six owner-confirmed MACs on the block, two of them on WiFi: the first
  `D8:1F:65` WiFi frames in any capture.** See the 2026-10-21 record below. Still zero non-Axon
  devices on the block.
- `0xD8` looks like a BLE random-static prefix (top two bits set) but its locally-administered bit
  is clear, so it is a globally-administered block. Nine MACs at admission sharing three bytes across two cities
  six weeks apart is not something a random-address generator produces.

- **The registered block's OUI-only path has its own ground truth.** Three `00:25:DF` BLE hits that
  carried NO `BWCDEVICE` tag (one weak packet each, -88 dBm or below, conf 75 "OUI match") were
  owner-confirmed as body cams worn by officers: `00:25:DF:54:7B:5A` (2026-09-16) and
  `00:25:DF:7D:8C:DE` + `00:25:DF:F8:38:3F` (2026-09-23, Agoura Hills area, two officers on scene,
  one second apart). All three come from app CSV exports, not serial logs, so which advert each
  one sent is not known. The serial logs say it was probably not "an untagged advert at the edge
  of range". Recounted 2026-10-21, every BLE advert on either Axon block in the serial logs (39
  adverts) is one of four forms: the `BWCDEVICE` tag, the `METROPOLISDEVICE` tag (below), `0xFE6B`
  service data with a `D01A` serial, or `0x034D` with an `X8` serial. None carries no Axon
  identifier. A 2.2.1
  board reports the last three as "Axon OUI" 75 (2.2.2 reports the two SIG numbers as "Axon
  Bluetooth ID" 75), so an OUI-only row was one of those three forms. Five MACs on the Axon blocks
  sent `0xFE6B` only.
  At least one tagged cam also alternates its two faces: one `D8:1F:65` MAC sent a `BWCDEVICE`
  advert and an `0xFE6B` advert 0.7 s apart (`oct012026.log`). The nRF forwards a MAC again only
  when its forward window (`DEDUP_WINDOW_MS`, 20 s) runs out or the signal jumps by
  `PEAK_JUMP_DB` (6 dB) (`firmware/nrf-ble-scan/src/main.cpp`; the table lives in
  `nrf_dedup.h`), so for a whole window such a cam shows only its `0xFE6B` face. That alternation
  is rare: the other 12 tagged MACs in the serial logs sent 26 forwarded adverts between them,
  every one tagged. Row 4 of the 2026-10-21 record below is an owner-confirmed cam that reached
  the phone only through `0xFE6B` (four sightings, none at 90); whether it also sends the tag is
  not known. The OUI tier stays: 3 of 3 confirmed, no non-cam Axon device seen
  on the block yet. It is NOT a reason to raise the 75; a dock or other Axon gear on the same
  block would look identical on the air.
- **Two more OUI-only hits came from traffic, with law enforcement confirmed on scene but no
  camera seen on a person.** `00:25:DF:C0:AF:44` (2026-09-30, Camarillo; its strongest reading
  came one second after that of the tagged cam `00:25:DF:8E:FD:66`, conf 90, while the owner drove
  beside patrol cars) and `00:25:DF:7F:D6:19` (2026-09-27, I-5 at Camp Pendleton, the BLE side of
  the WiFi device in the next bullet). Both come from app CSV exports. They count as Axon gear
  present, not as confirmed worn cams: worn cams stay at 3 of 3, and Axon gear on scene is 5 of 5.
  The serial capture beside the second one (`sep272026.log`) shows its advert was not untagged: it
  carried the `METROPOLISDEVICE` tag, which no rule matches, so the app could only say "Axon OUI".
  An OUI-only `00:25:DF` hit from a car can also be in-car or other Axon equipment.
- **The WiFi path (`axonClassifyWiFi`, conf 65) now has eight field hits, and wherever a hit's
  BLE side was heard too, the two were one device (on `D8:1F:65` probably: two pairs).** On `00:25:DF` the WiFi address is one below
  the BLE address. 2026-08-03 (own capture lvt-2026-08-03, not published): WiFi
  `00:25:DF:A3:5D:7B` four seconds after BLE `00:25:DF:A3:5D:7C`, whose advert carried the
  `BWCDEVICE` tag, so that WiFi transmitter was a body cam's. 2026-09-27, I-5 at Camp Pendleton
  (app CSV export): WiFi `00:25:DF:7F:D6:18`, 22 hits at -72 dBm, and at the same spot BLE
  `00:25:DF:7F:D6:19`, one packet, which the serial capture shows carried the `METROPOLISDEVICE`
  tag; the owner confirmed law enforcement on scene. 2026-10-04, downtown San Diego (app CSV
  export): three WiFi hits the owner confirmed as body cams, `00:25:DF:4B:E7:93`,
  `00:25:DF:4B:FA:55` and `00:25:DF:53:23:63`, no BLE side heard. 2026-10-21: three more, in the
  record below. Count a pair once.
- **On `D8:1F:65` the pair form is different, and it rests on two pairs (provisional).** On
  2026-10-21, BLE `D8:1F:65:04:FC:17` (tag, conf 90) and WiFi `D8:1F:65:84:FC:16` (conf 65) were
  pinned 10 m and 12 minutes apart. WiFi = (BLE - 1) + 0x800000: the same one-below step as on
  `00:25:DF`, plus the top bit of the device part. The block's structure fits it. All 20
  `D8:1F:65` BLE addresses seen so far are odd and below `D8:1F:65:06:00:00`, and both WiFi
  addresses are even with that top bit set. Of 40 WiFi x BLE combinations on the block, only this
  pair lines up, against about 0.002 expected by chance. On 2026-11-14 (`nov142026.log`) a second
  pair lined up the same way: BLE `D8:1F:65:05:BE:7D` (tag, conf 90, 13:12 to 13:38) and WiFi
  `D8:1F:65:85:BE:7C` (conf 65, 13:16 to 13:31), heard over the same quarter hour. Both fit the
  block pattern: an odd BLE address below `06:00:00`, an even WiFi address with the top bit set.
  Count each as probably one device until a capture ties both sides to one unit.
- In every pair so far the WiFi side's best reading was stronger than its BLE twin's (by 10, 22,
  22 and 14 dB; the first `D8:1F:65` pair's two readings were 12 minutes apart), which fits WiFi-only hits
  (2026-10-04, two of 2026-10-21) being common. So WiFi is not only docks,
  terminals and Fleet: body cams transmit on it. The 65 stays, because eight hits do not say how
  often a WiFi Axon hit is fixed station gear.

**2026-10-21 record, downtown San Diego: nine body-cam rows, all confirmed accurate by the owner.**
App CSV export `acab-detections 6.csv`, 10:44 to 11:30 PDT. The serial capture beside it
(`moto_downtown.log`, `downtown2.log`) was asleep at every one of these times, so no advert bytes
were kept; the rule and confidence below come from the export.

| Row | Local time | MAC | Radio | Rule (detail) | Conf | RSSI |
|---|---|---|---|---|---|---|
| 1 | 10:44:30 | `D8:1F:65:04:FC:17` | BLE | tag (`BWC DEVICE`) | 90 | -84 |
| 2 | 10:44:34 | `00:25:DF:53:29:2F` | WiFi ch 7 | WiFi OUI (`Axon OUI`) | 65 | -79 |
| 3 | 10:45:14 | `D8:1F:65:04:C6:BF` | BLE | tag | 90 | -83 |
| 4 | 10:50:26 | `D8:1F:65:04:9A:23` | BLE | `0xFE6B` (`Axon Bluetooth ID`) | 75 | -89 |
| 5 | 10:52:33 | `4C:CC:34:B1:66:D7` | WiFi ch 6 | Motorola opt-in (`Motorola Solutions OUI`) | 45 | -79 |
| 6 | 10:55:38 | `D8:1F:65:80:2A:2E` | WiFi ch 10 | WiFi OUI | 65 | -84 |
| 7 | 10:56:32 | `D8:1F:65:84:FC:16` | WiFi ch 6 | WiFi OUI | 65 | -62 |
| 8 | 11:24:44 | `D8:1F:65:05:AA:5F` | BLE | tag | 90 | -89 |
| 9 | 11:29:31 | `00:25:DF:8B:67:F2` | BLE | tag | 90 | -84 |

- Rows 1 to 7 sit within about 320 m of each other (the Broadway courthouse blocks; the six Axon
  rows within about 120 m); rows 8 and 9 came on the drive home. Rows 1 and 7 are probably one device (the `D8:1F:65` pair form above), so
  nine rows are eight devices: seven Axon and one Motorola Solutions.
- Row 4 is the first owner-confirmed hit of the `0xFE6B` rule. It reached the phone only as that
  rule, from a 2.2.2 board. The 2.2.1 app that exported it left `maker` blank because it predates
  the `Axon Bluetooth ID` string (the release order for new wire strings is in
  `firmware/tools/RELEASE.md`).
- The board's `[diag]` counters show a second MAC carrying an Axon SIG number during the walk that
  never became a row of its own. It may have been cam 1 or 3 in its `0xFE6B` phase, though rows 1
  and 3 each show one sighting, which argues against a merge; or it was another Axon device sending
  a form that day's rule did not match (an Axon number in a UUID list, `0xFC81` or `0xFE6C`, or no
  payload; that build had no `0x034D` serial gate yet). The capture line that would name it fell in
  a gap.
- Row 5: see the Motorola road table.
- From the 2.2.2 apps on, the detection CSV ends with a `bodycam_signature` column that names the
  body-cam rule as a `BodyCamSignature` value such as `BWC DEVICE` or `Axon Bluetooth ID` (blank on
  every other row, on a replayed row, and for a detail string the app does not know), so for a live
  row the rule no longer has to be inferred from `matched_on` and `confidence`.

**A second Axon tag, `METROPOLISDEVICE`: recorded 2026-10-21, not matched.** Two adverts in the
serial logs, byte for byte the same:
`020106 1221 45434956454453494C4F504F5254454D 01 0512A0002003`. The AD `0x21` UUID reads
`METROPOLISDEVICE` once its bytes are reversed, the same scheme as `AXJANUSBWCDEVICE`. The layout
is the `BWCDEVICE` layout (flags, AD `0x21` of length 0x12, payload `0x01`) plus an AD `0x12`
peripheral connection-interval range (200 ms to 1 s).

- Sightings: `00:25:DF:53:52:7C` (`sep252026.log`, 10:46:20 PDT, -84, while driving) and
  `00:25:DF:7F:D6:19` (`sep272026.log`, 19:26:46 PDT, -87, I-5 at Camp Pendleton). Within one
  second the second one's WiFi side `00:25:DF:7F:D6:18` probed `AMO_Cisco`, `AMO_CradlePoint`,
  `AMO_Agile`, `AMO_Dejero`, `Cradlepoint_Niagara`, `Agile_Niagara` and `EnGo-5260875`:
  vehicle-router network names that appear in no other log. Zero sightings in the 2026-10-18
  downtown control and in the 2026-10-21 logs.
- What the rules do today: the tag rule searches for `BWCDEVICE`, so it never fires on this tag.
  On `00:25:DF` both units were caught as "Axon OUI" (75 on BLE, 65 on WiFi). From a random
  address it would be missed.
- The product class is open: in-car video (Axon Fleet), a worn cam riding in a car, or other Axon
  gear. The probe list leans toward a vehicle, but a worn cam can join in-car WiFi too. No public
  source names it.
- No matcher yet: on `00:25:DF` it would add no detection. Add one when it shows up off the Axon
  blocks, or when an eyes-on sighting settles the class. Then: an exact 16-byte compare on AD
  `0x21` only, conf 75 with a new detail string that both apps learn first, never the conf-90
  `BWC DEVICE` path.

Both OUIs share one confidence: an OUI-only BLE hit on either block reports the fixed 75 in
`axonClassifyBLE` (`axon_detect.cpp`). Splitting them would be a code change, not a table edit.

The Axon payload needle is `BWCDEVICE` with NO space: the on-wire capture is the
little-endian-reversed `AXJANUSBWCDEVICE`, and the matcher (`axon_signatures.h` via
`ascii_match.h`) searches the raw service bytes in both byte orders. `BWC DEVICE` with a
space exists only as the app-facing display string (`axon_detect.cpp`); a table rebuilt
with the spaced form would silently never match a real Axon cam - do not reintroduce it.
FCC teardowns: Axon FCC IDs under `X4G...` (e.g. X4GS01200, Body 3) on fccid.io. OUI alone
cannot separate a body cam from other Axon gear; the `BWCDEVICE` payload narrows it.

**The `BWCDEVICE` tag is FIELD-VALIDATED against a visually confirmed scene** (2026-07-19):
two units fired at confidence 90 from roughly 20 feet, rssi -89 and -85, with the cameras
confirmed by eye at the same location. That moves the tag from "captured once, matched in a
lab sense" to a signature with a real ground truth behind it, and it is why the tag is the
highest-confidence signature on the board. It is also MAC-independent (it lives in the
service data, not the address), so it survives BLE MAC randomization where an OUI match does
not. Two consequences for anything downstream: do not let a category or sub-toggle change
silence it as a side effect (the reason the broad Motorola OUI proxy was split onto its own
sub-toggle, see the Motorola section above), and do not lower its confidence below the
OUI-only tier at 75.

**Utility Inc. "BodyWorn"** is a separate body-worn camera brand (an Axon competitor). Its
activation remote advertises a Complete Local Name containing `BodyWorn Remote` on Utility's
public OUI `00:09:BC` - the NAME is the strong MAC-independent signal, the OUI a weak fallback.
A vendor UUID `0cf1640c-1c36-4c68-b411-08f344e1d6d1` exists but only post-connect, so it is not
passively usable. Rides the same body-cam detector + toggle as Axon, and is unaffected by the
Motorola sub-toggle. Third-party field-observed (not own-captured yet).
src: https://github.com/nitekry/nite-oui-collection

Both Utility OUIs (`00:09:BC`, `00:16:ED`) now live in `axon_signatures.h` as
`UTIL_BWC_OUI[]`; they were previously inline literals in `axon_detect.cpp`. No behaviour
change, this keeps every OUI in a signatures header next to its citation, the same
clean-room provenance discipline `flock_signatures.h` and `bodycam_vendor_signatures.h`
follow.

### i-PRO and Getac capture candidates (2.0.6)

i-PRO BWC4000 cameras and IPS-BTS holster sensors, plus Getac BC-02/BC-03/BC-04 cameras,
TB-02/TB-03 vehicle trigger boxes and HS-01 holster sensors, are now first-class capture targets.
The capture build annotates advertised local names containing `BWC4000`, `IPS-BTS`, `BC-02`,
`BC-03`, `BC-04`, `TB-02`, `TB-03`, or `HS-01` as `BODYCAM CAPTURE CANDIDATE` while preserving
the full raw advert. These annotations never reach the apps and do not classify a device.

That boundary is intentional. Vendor documentation confirms BLE/WLAN operation and confirms that
Getac trigger boxes can be wired to lightbars, doors and weapon releases, but neither vendor
publishes a stable passive advertising value. Getac corporate OUIs are shared with rugged laptops
and tablets, so an OUI rule would create a large and misleading body-camera false-positive set.
Promote a candidate only after a bracketed near/left capture ties a stable payload, UUID or name
to visually confirmed hardware; label a trigger as `camera activation accessory`, not `body camera`.

**Body-cam decoy deliberately NOT matched.** `00:01:21` and `00:90:7F` are **WatchGuard
Technologies** (a network-firewall vendor), a different company from WatchGuard Video (the
in-car / body camera brand now folded into Motorola Solutions), so they are not body-cam
signals and stay off the table.

### ADMITTED 2026-10-20: Axon's own Bluetooth SIG numbers (`0xFE6B`, `0x034D`)

The second MAC-independent Axon signal, beneath the `BWCDEVICE` tag. Constants `AXON_SIG_SVC_UUID`
and `AXON_SIG_COMPANY_ID` in `axon_signatures.h`; matched in `axonClassifyBLE`.

- **What it matches.** AD `0x16` service data under the 16-bit UUID `0xFE6B` with at least one
  payload byte, or AD `0xFF` manufacturer data under company ID `0x034D` whose payload starts with
  the byte `0x02` and then nine uppercase letters or digits (`AXON_SIG_CID_SERIAL_LEN`, checked by
  `axonCidSerial`; see the serial-shape bullet below). The Bluetooth
  SIG lists both as "TASER International, Inc.", Axon's former name. A `0xFE6B` in a UUID list
  (AD `0x02` / `0x03`) or in a solicitation (AD `0x14`) does not match: only the AD types it was
  captured in count. `0xFC81` and `0xFE6C` are also Axon numbers, but nothing has sent them yet, so
  they stay capture-only.
- **The evidence, own capture only.** Counted 2026-10-20 over every serial log in `firmware/tools`,
  with AD structures parsed (rechecked 2026-10-21). `0xFE6B`: 7 distinct devices in
  `aug-9-drive.log`, `aug-9-flock-o.log`, `sep252026.log` and `oct012026.log`; 5 on `D8:1F:65`, 1
  on `00:25:DF`, 1 on one fixed address whose top bits mark a BLE non-resolvable private address.
  Each payload holds serial-shaped ASCII: a `D01A` form on the six on Axon blocks, and an `X7` form
  on the private address, which sent two different serials about seven weeks apart (`X705F29H7` in
  `aug-9-drive.log`, `X70542CTN` in `sep252026.log`). `0x034D`: 2 distinct devices. One is on
  `00:25:DF` (`drive_home_9-4.log`, the `X8` serial `X870054FW`, one second before a tagged cam).
  The other is on an unregistered random-static address (`aug-9-drive.log`), and its payload is not
  serial-shaped: it starts with the device's own address. No device on any other public block
  carried either value.
- **The private address is shared, not one device (2026-11-14, `nov142026.log`).** Four more `X7`
  serials came from `20:70:3A:01:1F:AC` within 40 minutes (`X705F22R5`, `X705F22QW`, `X705D2F9L`,
  `X705D2F7F`), interleaved, each with its own 8 bytes after the leading `02 01`. So the address is
  a fixed one that many units send from, not one device changing its serial: six `X7` serials on it
  so far. The rule matches the service data, never the address, so it catches every unit, but
  anything keyed by MAC (the app's Log, its CSV export) shows them all as one row: four cams on
  2026-11-14 became one Body Camera row with 19 sightings. Fixed in the firmware after 2.2.3 and
  the matching apps: off the known blocks the board sends the serial in `id` (ble-protocol.md), its
  dedup keys on it, and both apps key the row on it as they do a drone's UAS ID, so each cam gets
  its own row, titled by its serial (and the CSV's `uas_id` column carries it). On a known block
  the MAC stays the key, because a cam there can alternate a tagged advert with no serial. Ceiling:
  the dual-radio board's nRF still forwards that shared address once per window (`nrf_dedup.h`),
  so a cam whose advert loses the window to another's is missed until the next one. The same capture adds three on-block
  `0x034D` devices on `00:25:DF:BD:xx` (`X8700K0PT`, `X8700K12C`, `X8700K12V`), all serial-shaped.
- **It is on body cams.** One `D8:1F:65` device in `oct012026.log` alternated a `0xFE6B` advert
  with a `BWCDEVICE`-tagged one, which ties the `D01A` form to a body cam. On 2026-10-21 the owner
  confirmed a `D8:1F:65` device that reached the app only through this rule as one of nine body-cam
  rows (row 4 of the 2026-10-21 record above): the first eyes-on hit. The `X7` and `X8` forms are
  not tied to any product yet.
- **What it buys.** Devices the OUI path cannot see: the `0xFE6B` `X7` units on one shared private
  address, conf 0 before this rule and not confirmed by eye. On an Axon block it also names the
  stronger evidence: a device with both reports the SIG number, not "Axon OUI".
- **`0x034D` needs its serial shape (owner decision, 2026-10-21).** The only `0x034D` evidence off
  the Axon blocks was the random-static advert above, whose payload starts with its own address, so
  it may be a reused company ID rather than Axon gear; without a gate it would report as a body cam.
  `0x034D` now counts only when its payload starts with `0x02` and then nine uppercase letters or
  digits, as in `X870054FW`. That drops the random-static advert and keeps the `X8` device. The
  cost: an Axon product with a different `0x034D` payload off the Axon blocks stays unmatched until
  a capture shows its shape; on the blocks the OUI path still reports it at the same 75, as "Axon
  OUI". `0xFE6B` has no such gate: every one of its sightings carries a serial. `test_axon.cpp`
  walks every edge of the shape (first byte, length, character ranges).
- **Conf 75, detail `Axon Bluetooth ID`.** The confidence ladder (`bodycam_vendor_signatures.h`)
  lets one official SIG number claim "<vendor> equipment", never a device type. 75 is the Axon OUI
  tier, which makes the same claim. The tag keeps 90 and outranks it. The method is
  `M_SERVICE_DATA` or `M_MFG_ID`, so `acabApplyDurability` does not cut it on a random address.
- **The detail string is a new member of the body-cam wire contract.** Both apps carry it
  (`BodyCamSignature.axonSigID` on iOS, `AXON_SIG_ID` on Android). An app that predates the string
  shows the generic body-cam fallback.

### WatchGuard Video `00:1D:96`: matched behind the Motorola opt-in (2.1.0)

`00:1D:96` is WatchGuard Video's own MA-L block (registrant "WatchGuard Video", Plano TX;
re-checked 2026-10-01). Motorola Solutions owns WatchGuard. Until 2.1.0 the block sat in the
field-validation queue in `bodycam_vendor_signatures.h`; the owner promoted it on 2026-10-01 on
the field record below. A pass over all the raw logs in `firmware/tools/detection logs` found nine
MACs on the block:

| Date | Log | MAC | Radio | Frames | RSSI (dBm) | What it sent |
|---|---|---|---|---|---|---|
| 2026-09-07 | `drive_to_camarillo_9-7.log` | `00:1D:96:28:BA:3D` | WiFi | 1 | -94 | probe for `CPenPD` |
| 2026-09-13 | `913.log` | `00:1D:96:28:9B:AC` | WiFi | 3 | -93 to -88 | probes for `CPenPD`, `CP3N` |
| 2026-09-13 | `913.log` | `00:1D:96:28:BA:25` | WiFi | 1 | -92 | wildcard probe |
| 2026-09-13 | `913.log` | `00:1D:96:28:B9:D4` | WiFi | 5 | -93 to -90 | probes for `CPenPD`, `CP3N`, wildcard |
| 2026-09-13 | `913.log` | `00:1D:96:28:BA:1C` | WiFi | 9 | -93 to -90 | probes for `CPenPD`, `CP3N`, wildcard |
| 2026-09-13 | `913.log` | `00:1D:96:29:2D:40` | WiFi | 3 | -94 to -92 | probes for `CPenPD`, `CP3N`, wildcard |
| 2026-09-19 | `los_angeles.log` | `00:1D:96:29:24:C5` | WiFi | 5 | -95 to -87 | probes for `CPenPD`, `CP3N`, wildcard |
| 2026-09-27 | `sep272026.log` | `00:1D:96:28:BA:46` | WiFi | 1 | -91 | probe for `CPenPD` |
| 2026-10-01 | `oct012026.log` | `00:1D:96:E7:97:4F` | BLE | 2 | -88 to -82 | one 128-bit service UUID, nothing else |

- **The eight WiFi MACs are one fleet with one configuration.** Every frame is a probe request
  (a client looking for its network, never an access point), every MAC is in the narrow range
  `00:1D:96:28:9B:AC` to `00:1D:96:29:2D:40`, and every named probe asks for `CPenPD` or `CP3N`.
  `CPenPD` is not decoded. `CP3N` was beaconed by one router in all the logs, the Sierra Wireless
  `50:13:9D:18:78:66`, in one 2 s burst in `913.log` (16:18:03 PDT), 30 s after two of these units
  probed for it (see the Cradlepoint update of 2026-10-21). So this fleet's cameras most likely join
  an in-car router's network, and those two units and that router were probably one vehicle's
  system. No owner marker came within 10 minutes of any of them, so none is
  tied to a scene. Two of them (2026-09-13 at 16:17 and 2026-09-27 at 19:19 PDT) came from the
  same stretch of road, where the same fixed SSIDs show up both times, including the Cradlepoint
  `OPD 3484` (see the Cradlepoint update above).
- **The BLE device is the first one on this block that is tied to a scene.** It sent two frames at
  08:40:47 and 08:40:48 PDT, 10 s before an owner ground-truth marker for law enforcement on scene
  (08:40:57). The same window holds the `VCSO-Radio` probe and the `VCSO 3425` Cradlepoint (see the
  Cradlepoint update above). The advert is a single AD structure, type 0x07 (complete list of
  128-bit service UUIDs), with the UUID `9525af9d-b772-4229-bbe3-41dcc7218167`: no flags, no name,
  no manufacturer data. That UUID is vendor-defined (it is not on the Bluetooth base UUID) and
  shows up in no other log. The 2.0.9 board logged it as a Desert row, conf 0, and the phone was
  not connected at that moment, so the app did not show it.
- **What 2.1.0 ships.** `WATCHGUARD_VIDEO_OUI` in `bodycam_vendor_signatures.h`, matched by
  `police_detect.cpp` on BLE and on WiFi management frames (transmitter, then BSSID), the same
  path as the Motorola blocks. Same gates: the `motorola` sub-toggle (opt-in, default off on every
  board) and the body-cam category; Desert mode forces it, as it forces every detector except
  the network-camera opt-in and the drone OUI fallback. Same
  confidence, 45, so a hit renders as amber "weak match, verify". Its own detail string,
  `"WatchGuard Video OUI"`, which both apps resolve to the maker "WatchGuard Video" with their own
  explainer; an app that predates the string shows the generic body-cam fallback. Host test:
  `test_police.cpp` section 4b.
- **What the evidence does not show.** One BLE device, two frames, one scene, and the owner saw
  law enforcement on scene, not the device. It does not say what the device is: in-car video, a
  body cam, or other WatchGuard gear, so the type claim stays at the 45 "verify" tier. The 128-bit
  UUID is not matched. More BLE sightings of it at marked scenes, best of all a bracketed
  near/left capture, would be the case for a payload rule.
- **`V300` SSIDs are a decoy.** SSIDs that start with `V300_` or `V300-` appear in 11 of the raw
  logs, on nine other blocks (`BC:FD:0C`, `34:A6:EF`, `0C:C1:19`, `CC:B8:5E` and others) and never
  on `00:1D:96`. They share the model name of WatchGuard's V300 body camera, but the name alone is
  not evidence. Do not match on it.

### Capture-only SIG vendor identifiers: Axon, Motorola Solutions, PCAM (2.0.8)

The field-capture firmware also matches Bluetooth SIG assigned numbers, listed in
`firmware/lib/acab_core/vendor_capture.h`. Every hit is logged, counted, and bracketed by the
marker windows. These rows never enter a detector, never create an `AcabDetection`, and never
reach either phone app. Only `beacon-board-capture` and `beacon-board-revb-capture` compile them:
`acab_scanner.cpp` includes the header inside its `ACAB_CAPTURE_BUILD` guard, and every use of the
table and its routines sits inside the same guarded regions, so no production translation unit
references any of it. The table has internal linkage and every routine is inline, so an include
that references nothing emits nothing; the guard is what keeps capture code out of a shipping
image by construction, rather than trusting the linker to discard it.

Two of these rows graduated on 2026-10-20: shipping builds now also classify `0xFE6B`, and
`0x034D` when its payload is serial-shaped (since 2026-10-21), through `axon_detect.cpp` (see
"Axon's own Bluetooth SIG numbers" above). The capture rows did not change: they still log every
`0x034D`, shaped or not, and every `0xFE6B` beside the advertised name.

| Vendor group | Exact SIG registrant | Assigned number | Value | Runtime tag |
|---|---|---|---|---|
| Axon / TASER | TASER International, Inc. | company ID | `0x034D` | `AXON-CID` |
| Axon / TASER | Axon Enterprise, Inc. | 16-bit service UUID | `0xFC81` | `AXON-SVC` |
| Axon / TASER | TASER International, Inc. | 16-bit service UUID | `0xFE6B` | `AXON-SVC` |
| Axon / TASER | TASER International, Inc. | 16-bit service UUID | `0xFE6C` | `AXON-SVC` |
| Motorola Solutions | Motorola Solutions | company ID | `0x04EC` | `MOTO-CID` |
| Motorola Solutions | Motorola Solutions | 16-bit service UUID | `0xFD8E` | `MOTO-SVC` |
| Motorola Solutions | Motorola Solutions, Inc. | 16-bit service UUID | `0xFE04` | `MOTO-SVC` |
| PCAM | Phillips Connect Technologies LLC (see the `0x087F` note below) | company ID | `0x087F` | `PCAM-CID` |
| Tracker makers | CHIPOLO d.o.o. | company ID | `0x08C3` | `CHIP-CID` |
| Tracker makers | CHIPOLO d.o.o. | 16-bit service UUID | `0xFE65` | `CHIP-SVC` |
| Tracker makers | CHIPOLO d.o.o. | 16-bit service UUID | `0xFE33` | `CHIP-SVC` |
| Tracker makers | Queclink Wireless Solutions Co., Ltd. | company ID | `0x0E61` | `QUEC-CID` |
| Tracker makers | Shenzhen Jimi loT Co.,Ltd | company ID | `0x0FC3` | `JIMI-CID` |
| Tracker makers | Private limited company "Teltonika" | company ID | `0x089A` | `TELT-CID` |
| Tracker makers | Digital Matter Pty Ltd | company ID | `0x064F` | `DGMT-CID` |
| Tracker makers | Geotab | company ID | `0x0275` | `GEOT-CID` |
| Wearables | PLAUD Inc. | company ID | `0x0FB2` | `PLAU-CID` |
| Wearables | Beijing SuperHexa Century Technology CO. Ltd | company ID | `0x0A67` | `SHEX-CID` |
| Cloud cameras | Verkada Inc. | 16-bit service UUID | `0xFD3B` | `VERK-SVC` |
| Cloud cameras | Verkada Inc. | 16-bit service UUID | `0xFD3A` | `VERK-SVC` |
| Cloud cameras | Verkada Inc. | 16-bit service UUID | `0xFC2C` | `VERK-SVC` |
| Cloud cameras | RHOMBUS SYSTEMS, INC. | company ID | `0x075D` | `RHOM-CID` |
| Cloud cameras | Rhombus Systems, Inc. | 16-bit service UUID | `0xFDA9` | `RHOM-SVC` |

Every registrant string above is as listed in the Bluetooth SIG's own `company_identifiers.yaml`
and `member_uuids.yaml` (bitbucket.org/bluetooth-SIG/public), pulled 2026-11-30. `Jimi loT` is
the list's own spelling, with a lowercase L.

**The last 15 rows (tracker makers, wearables, cloud cameras) were added 2026-11-30 from an
external registry review, and none of them has been heard on the air.** They are the bottom rung
of the ladder: a registry row says who HOLDS a number, not that any product transmits it, and
never which product. Which products these registrants sell is the review's attribution, not the
registry's, and was not checked here. So these rows are questions for a capture, and a zero beside
a known unit is as much a result as a hit:

- **Tracker makers.** Chipolo's three numbers are, per the review, for its own-network tags; its
  Find My and Find Hub tags are already matched by the network frames (see BLE trackers below).
  Queclink, Jimi, Teltonika, Digital Matter and Geotab are, per the review, manufacturers of
  cellular GPS trackers, which is a different list from the six retail brands the 2026-08-05
  registry pass looked up (see the rejected GPS-tracker section above). Teltonika's registrant is the company as a whole, not a
  telematics-only arm, so that row cannot tell a vehicle tracker from another Teltonika product.
- **Wearables.** PLAUD (the review: wearable audio recorders) and SuperHexa (the review: camera
  glasses). Even Realities `0x10F9` is registered too and is left out because the review lists its
  glasses as display-only.
- **Cloud cameras.** Verkada's and Rhombus's MAC-independent numbers. Verkada's own MAC block
  already ships as a Wi-Fi row in the network-camera table; a BLE number could reach a camera that
  is wired on the network side, and may equally be on the air only during setup. The home-camera
  registrants in the same review (Arlo, SimpliSafe, Vivint, Wyze, Nest) are not in this batch:
  they sell far more than cameras and would fill the table.

The 11 rows that review itself flagged as resting on a registrant name alone are not used here or
anywhere else in this file, and its IEEE address blocks are out of scope for this table, which
carries SIG numbers only.

#### Held back: DULT service data `0xFCB2` (owner decision 2026-11-30)

`0xFCB2` is a known capture candidate that is deliberately NOT a row yet. It is registered to
Apple Inc. in `member_uuids.yaml`, and the IETF draft `draft-ietf-dult-accessory-protocol-01` (27
October 2026) uses it for the cross-vendor unwanted-tracking advert: service data (AD type `0x16`)
under `0xFCB2`, then a one-byte network ID, then a byte whose least significant bit is the
near-owner bit (1 near-owner, 0 separated), then an optional proprietary payload (Table 1 and
sections 3.6, 3.7 and 3.9). An accessory MUST send it in separated mode and MAY send it in
near-owner mode (section 3.3, Figure 1), and its address rotates every 15 minutes near its owner
and every 24 hours when separated (section 3.5.1). That draft version lists no network ID values;
its registry section has been removed.

Why it waits. It is a protocol number, not a vendor's, so it needs a group of its own; and by the
draft's own rules a tag near its owner is a new address every 15 minutes. On a town drive that
would overflow any table sized like the others, which turns `vendor_full` non-zero for the whole
capture, and every such tag would hold a protected row in the 24-row marker window beside the Axon
visit the capture build exists for. The row goes in once that volume is handled (for example by
keeping it out of the marker window's evidence test, or by slotting only near-owner bit 0).
`test_vendor_capture.cpp` fails if the row is added before then.

What a capture should settle when it does go in: whether any tag on the air sends it at all
(nothing opened or captured here shows one; the review reports that second-generation AirTags do),
the network ID values in use, and whether the near-owner bit reads as the draft says. The eventual
shipping rule would be the same as Find Hub's `0x41`: match only the separated state.

A SIG assigned number is a better class of evidence than the MAC OUIs most of this file leans on.
An OUI names whoever made the radio module and is shared across millions of unrelated devices; a
SIG company ID or a 16-bit service UUID is issued to the product vendor, so a match says "this is
that company's equipment" with far less ambiguity.

What it still does not say is WHICH product. Axon's identifiers span body cameras, holster
sensors, vehicle gear, and TASER handles and batteries. Motorola Solutions' span two-way radios,
cameras, and in-car video, and the same identifiers are carried by unrelated fire, EMS, security,
and retail hardware. So the eventual shipping label would be "<vendor> equipment, device type
unknown", never a named product. The two Axon rows that shipped follow that rule: their detail is
`Axon Bluetooth ID`. The advertised local name is logged beside every hit because it
is the only field likely to separate one product of a vendor's from another.

Field note on `0xFE04` (recounted 2026-10-21): 7 devices in the serial logs sent it, all on
random-static addresses and all named `oprpx...`; one, `F7:D5:2B:88:12:D1`, was heard downtown
on both 2026-10-01 and 2026-10-18. By name these read as Openpath door readers (an
access-control brand Motorola Solutions owns): fixed building hardware, one more reason a Motorola
SIG number can never claim a device type.

Solicitation is held apart from confirmation. AD `0x02` / `0x03` (the 16-bit service UUID lists)
and AD `0x16` (service data) are a device saying what it is. AD `0x14` is service solicitation: a
peripheral inviting centrals that PROVIDE the named service. An Axon UUID in `0x14` is therefore a
device looking FOR Axon equipment, plausibly a bystander's handset running Axon's app, and it must
never count as vendor equipment. Only a confirmed identifier opens a vendor record; a
solicitation-only advert is still carried into the marker window and rendered on its own axis.

Group routing is decided per ADVERT, from the identifiers that packet carries. Every group the
advert names is counted, and the advert is then slotted into ONE table, the lowest-numbered group
present (Axon, then Motorola Solutions, then PCAM, then tracker makers, wearables and cloud
cameras), so a single packet takes at most one slot and an advert with no Axon identifier never
touches the Axon table. The three groups added 2026-11-30 sit last on purpose: none of them can
take a slot from the vendors the capture was built for. One row per DEVICE is not
enforced: nothing looks a MAC up across tables before slotting it, so the table an advert reaches
depends on its lowest group alone. Adverts from one MAC that share a lowest group reach the same
table and, once the MAC holds a row there, the same row: a company ID in one advert and the same
vendor's service UUID in the next accumulate in that row when neither advert also carries a lower
group's identifier. A row's `hits` mask, printed as `seen=` on the `[vendor]` line, holds the
identifiers from THAT MAC's adverts that reached its table, and its `n`, printed as `n=`, counts
those adverts. That line is throttled per row so a parked radio cannot bury the capture, but any
change to `seen=` prints straight away (`acabVendorShouldEmit` in `vendor_capture.h` owns that
rule), so a row's final mask always reaches the log as a printed LINE. A second line for one MAC is
not by itself a new identifier, though: the throttle still expires on its own, so a device that
only stays in range prints again once the window (5 s) has passed. Compare the two lines' `seen=`
masks to tell those apart - a mask that grew is the row learning something, an identical mask is
the throttle and the device showed nothing new. One limit on that comparison: the field is rendered
into a 64-byte buffer and each entry costs about 14 bytes, so it holds roughly four identifiers.
A row that already prints four can gain a fifth and print a byte-identical `seen=`, which reads as
a heartbeat. The emit decision itself is unaffected, since it tests the mask rather than the text. Adverts from one MAC whose
lowest groups differ (an Axon identifier in one, only a Motorola one in the next) reach different
tables, and the MAC holds a row in each of them that
still had a free slot when it first reached that table, so the `vendor_macs` figure, summed over
every group's table, counts rows rather than distinct devices. Each group also has its own
per-advert counter on the `wifi_diag` line: `axon_ble`, `moto_ble`, `pcam_ble`, `trk_ble`,
`wear_ble` and `cam_ble`. The tables hold 12 (Axon), 8 (Motorola
Solutions), 32 (PCAM), 32 (tracker makers), 8 (wearables) and 8 (cloud cameras) distinct MACs,
the last three being guesses with no capture behind them yet,
with no eviction and no ageing, so the first arrivals own a table for the whole boot and a group
that sees more distinct MACs than it has slots loses the aggregate row for every device after the
last one that fitted. The PCAM table was widened from 8 to 32 on 2026-09-19: the row matches the
company ID rather than the `PCAM_` name it was sized from, and the measured population runs 12 to
23 distinct MACs per capture (worst: 23 on `drive_to_camarillo_9-7`). This is capture-build-only
storage, so the extra rows never ship in a product image. Widening buys headroom, not fairness -
arrival order still decides who gets a row, which on 2026-09-19 refused the day's strongest 0x087F
sighting at -80 dBm.
Those adverts are still counted, and the overflow prints as an explicit
`TABLE FULL (<group>, <n> slots) dropped=<n> refused=<mac> - this capture is INCOMPLETE` notice.
A table's FIRST refusal always prints, so an early overflow can no longer pass silently, and the
`refused=` address lets one turned-away device be recovered straight from the log.
Read `dropped=<n>` as REFUSED ADVERTS, not devices: it is bumped on every call that finds no free
slot, and only the MAC that triggered each printed notice is named, so one unslotted device on a
long dwell can account for the whole figure. The count also lags the throttle, which makes
`vendor_full` the authoritative total and the notice a per-table signal plus a sample. While `vendor_full` is 0 no table has refused a MAC, so `vendor_macs` is never
below the distinct-MAC count; once `vendor_full` is above 0, `vendor_macs` is only a floor on the
rows the capture needed and bounds the distinct-MAC count in neither direction, and no counter
records how many MACs got no row at all.

**The `0x087F` row is the one whose registrant was unknown when it was added.** It asks a
different question from the two vendors above: not which of a known company's products carry an
identifier, but who makes a device family that keeps turning up and cannot be attributed at all.
Every address seen so far is BLE random-static, so there is no OUI to look up and the company ID
is the only durable vendor evidence these devices emit. `0x087F` (2175) resolves to **Phillips
Connect Technologies LLC** in the Bluetooth SIG published company-identifier list (re-confirmed
2026-11-30 against the SIG's own `company_identifiers.yaml`), and the
project's own drive data corroborates that from inside the same device population: a device in
`docs/captures/vendor-cid-087f-2026-09-04.txt`, extracted from a drive log that is not in this
repository, advertises the local name `PCTGW_83955`, i.e.
Phillips Connect Technologies GateWay, under that same company ID. Phillips Connect is a
trailer-telematics vendor.

The registrant is settled: the first resolution came from an external copy of the list, and the
2026-11-30 pull of the SIG's own file gives the same name. Two limits remain, both load-bearing.
The registry names who holds the number, not what the devices are. The
`PCAM` advertised name is a label the vendor chose for itself and is NOT evidence of a camera;
reading a product out of a broadcast string is a mistake this project has already paid for once,
so the name is logged, not believed. And whether a trailer-telematics family belongs in this list
at all is an open product decision, not a settled one.

src: Bluetooth SIG Assigned Numbers (`company_identifiers.yaml` and `member_uuids.yaml`, pulled
2026-11-30); `draft-ietf-dult-accessory-protocol-01` for the DULT note; own field capture, with
the `0x087F` working notes in `docs/captures/vendor-cid-087f-2026-09-04.txt`. The table, the
identifier scan, the confirmation-versus-solicitation split, the group routing, and the per-MAC
reservation are host-tested in `firmware/tools/host-tests/test_vendor_capture.cpp`. The ingest site
in `acab_scanner.cpp` is not host-compiled, so no host test would catch a cross-table lookup added
there.

## BLE trackers

| Tracker | Match on | Value | Public source |
|---|---|---|---|
| Apple AirTag / Find My | mfg company ID + type + length | `0x004C` + payload type `0x12` + length `0x19` (separated form only; the shorter near-owner form is skipped) | Bluetooth SIG + arXiv 2501.17452 |
| Samsung SmartTag | 16-bit service data (AD 0x16 with a real payload; a bare UUID-list entry is deliberately not matched) | `0xFD5A` | arXiv 2501.17452 + Bluetooth SIG |
| Tile | 16-bit service data (AD 0x16 with a real payload; a bare UUID-list entry is deliberately not matched) | `0xFEED` | Bluetooth SIG |
| Google Find Hub / FMDN (separated) | service data UUID + frame type | `0xFEAA` + frame type `0x41` **only** | Google Find Hub Network Accessory Spec, tables 15/16 |

**Find Hub covers the whole Android ecosystem, not one brand.** The `0xFEAA` + `0x41` match is
network-wide, so Moto Tag, Chipolo Point and the compatible Pebblebee tags are already detected
with no per-manufacturer signature. Do not add brand rows for them. The same holds on the Apple
side: third-party Find My accessories ride the existing Find My offline frame above.

**The Find My row's name follows the status byte; the match does not.** The byte after `0x19`
declares a device type in bits 5:4: `00` an Apple device (an offline iPhone, iPad or Mac), `01`
an AirTag, `10` a third-party accessory, `11` AirPods (AirGuard; Shafqat et al., PoPETs 2023).
Only type `01` is named "Apple AirTag"; every other frame keeps "Apple Find My", and every type
matches at 85. The byte is unauthenticated (a cloned tag sends `00` to dodge Apple's own alerts),
so it is never a gate. In our own captures from August to October 2026, 73% of the Find My rows
the beacon alerted on were type `00` and 13.5% were AirTags. A second-generation AirTag (2026)
appears to declare type `10` (AirGuard 3.1.0, a single source) and then keeps the generic name.

**Frame type `0x40` is deliberately NOT matched.** `0x41` is the *separated* state, a tag away
from its owner, which is the only state that means anything for following. `0x40` is the
near-owner state and would fire on every pair of earbuds sitting beside their owner. Same rule,
and the same reason, as the Apple length byte `0x19` above, which is what selects the separated
form (the `0x12` payload type is common to both forms). The implementation and the
accepted-miss note are in `firmware/lib/acab_core/tracker_detect.cpp`.

**Tile and SmartTag are the exception: they match in every state.** Their service-data frames
(`0xFEED`, `0xFD5A`) carry no separated bit the firmware decodes, so a Tile (65) or a SmartTag (60)
fires beside its owner as readily as away from them. The separated-only rule above applies to Apple
and Google only. Matching only their separated states needs a capture with a known-separated tag to
pin the state-field layout first; until then read those two rows as "a tag is nearby", not "a tag
is following".

**SmartTag's state field is published. Here it is a hypothesis until one own capture confirms
it, and nothing in the firmware reads it yet.** Yu, Henderson, Tiu and Haines (arXiv 2210.14702v2,
section 3.3, Figure 3 and Table 1) reverse-engineered the registered-tag advert under `0xFD5A`
from SmartTags on firmware 1.01.26 and 1.02.06 and put the operating state in "bits 5-7 of byte
0":

| State | Name in the paper | When, per the paper |
|---|---|---|
| 1 | premature lost mode | on disconnecting from the owner device, or a reboot |
| 2 | lost mode | after 15 minutes in state 1 |
| 3 | overmature lost mode | after 24 hours in state 2 |
| 4 | paired with one device | not timed |
| 5 | connected to one device | not timed |
| 6 | connected to two devices | not timed |

Values 0 and 7 are not listed. The paper says a helper phone reports only tags in states 2 and 3,
which makes those two the candidates for a separated-only match and leaves state 1 (the first 15
minutes) as a decision. Two limits before any of this becomes a rule:

- **The bit order is not stated in words, and the figure reads the unusual way round.** Figure 3's
  example byte `0x15` is labelled info version 1, adv type 0, tag state 5. That only works with bit
  0 as the MOST significant bit, which puts the state in the LOW three bits (`byte0 & 0x07`), not
  the top three that "bits 5-7" means in the usual numbering. This reading is ours, from the one
  example. A capture of a tag beside its phone (expect 5) and the same tag left alone for 20
  minutes (expect 2) settles it.
- **The layout is from two firmware versions, 1.01.26 and 1.02.06.** Whether later firmware or
  later SmartTag models keep it has not been checked here, so the capture should name the tag's
  model and firmware.

Tile has no published state field that we have opened, so it stays "a tag is nearby".

## Smart / recording glasses

Its own category (`t=9`, not trackers, not body cam). **Three match surfaces**, all
payload-borne so they survive the MAC randomization these devices do. Every surface is scored and
the HIGHEST-confidence hit wins, never the first hit. They are listed here in the firmware's own
evaluation order (`glasses_detect.cpp`), and that order is part of the contract because it decides
**ties**: the comparison is `<=`, so an equal-confidence later surface does not displace an
earlier one. First-listed wins a tie, deliberately.

1. the HeyCyan SDK's 128-bit service UUID, read out of the AD `0x06`/`0x07` 128-bit UUID lists or
   AD `0x21` service data (method `M_SERVICE_DATA`, `meth:8`);
2. 16-bit SIG **member** service UUIDs, a separate namespace from company IDs, read out of the
   AD `0x02`/`0x03` UUID lists and the first two bytes of an AD `0x16` service-data record
   (method `M_SERVICE_UUID`, `meth:4`);
3. the BLE manufacturer-specific data (AD type `0xFF`) company ID, first two payload bytes,
   little-endian (method `M_MFG_ID`, `meth:3`) - the first table below.

Surfaces 1 and 2 are the second table below, and they need no manufacturer data at all, which is
why they run first: an advert can carry a UUID list and no `0xFF` record whatsoever. A detector
that reads only manufacturer data is blind to two of the three, which is what the firmware was
until 2026-07-31.

**Get the tie rule wrong and you emit the wrong `meth`.** A Snap Spectacles advert carrying both
member UUID `0xFE45` (conf 49) and company ID `0x03C2` (conf 49) reports `meth:4`, not `meth:3`,
because surface 2 set the best score first. Same for `0xFEB7` (45) beside `0x01AB` (45). The
detail strings are identical on both paths, so `meth` is the only field that shows which surface
fired, and it is the field someone triaging a hit reads.

A 2026-07-31 field capture confirmed advertise-while-worn (`0x01AB` fired twice during the
worn window, and nowhere else in the 1568-row capture, while three Meta glasses were
worn); the Quest discriminator token's byte framing is still
capture-pending, so every bare company-ID row sits below 50 and names the vendor rather than the
type ("Luxottica device, possible glasses"). Background and provenance in
[docs/glasses.md](glasses.md); the tables here are the shipped ones.

| Product | Match on | Value | Registrant | Eyewear-only? | Shipped? | Public source |
|---|---|---|---|---|---|---|
| Ray-Ban Meta frames | mfg company ID | `0x0D53` (conf 49, "Luxottica device, possible glasses") | Luxottica Group S.p.A | yes, but a company ID names the vendor, not the type | on by default (never heard in a capture; fired zero times beside worn Meta glasses 2026-07-31) | Bluetooth SIG |
| Snap Spectacles | mfg company ID | `0x03C2` (conf 49, "Snap device, possible glasses") | Snapchat Inc | yes (Snap's only BLE hardware), but a company ID names the vendor, not the type | on by default (never heard in a capture) | Bluetooth SIG |
| Vuzix AR eyewear (Blade/M400/Shield carry cameras; the Z100 is a camera-less display) | mfg company ID | `0x060C` (conf 49, "Vuzix equipment, type unknown") | Vuzix Corporation | yes, but not camera-only, and a company ID names the vendor, not the type | on by default (never heard in a capture) | Bluetooth SIG |
| Ray-Ban / Oakley Meta glasses | mfg company ID | `0x058E` (conf 49 if ever enabled) | Meta Platforms Technologies, LLC | **no**, shared with Meta Quest VR | **gated OFF** (token-confirmed hits only) | Bluetooth SIG |
| Meta hardware (corporate ID) | mfg company ID | `0x01AB` (conf 45) | Meta Platforms, Inc. | **no**, corporate/parent ID | **on** (weak match, un-gated 2026-07-31) | Bluetooth SIG |
| RayNeo AR/smart glasses | mfg company ID | `0x0BC6` (conf 45 if ever enabled) | TCL COMMUNICATION EQUIPMENT CO.,LTD. | **no**, TCL phones/tablets/TVs | **gated OFF** (no token to rescue it) | Bluetooth SIG |
| Rogbird VisionPro / Rollme VistaView camera glasses | mfg company ID | `0x05D6` (conf 40 if ever enabled) | Zhuhai Jieli Technology Co. | **no**, a Bluetooth AUDIO SoC vendor | **gated OFF** (no token to rescue it) | Bluetooth SIG |
| RayNeo (no dedicated SIG ID) | - | none | no SIG entry for "RayNeo" (re-checked 2026-11-30: no company identifier or member UUID registrant contains it) | n/a | n/a | Bluetooth SIG (absence) |

**Notes:**
- **Meta Quest false positive (why the shared IDs are gated off).** `0x058E` (Meta
  Platforms Technologies) is shared across Meta's hardware line including the Quest VR
  headset, and `0x0BC6` covers TCL's phones/tablets/TVs, so a match on either alone
  cannot prove glasses. Worse, a Quest advertises from a rotating private BLE
  address, so a bare shared-ID match re-alerts on every rotation and an exact-MAC Ignore
  can never silence it: a Quest in the living room would beep forever. The shipped
  firmware therefore gates the bare match on `0x058E`, `0x0BC6`, and the Jieli audio-SoC
  ID `0x05D6` (`sharedId` gate in `glasses_signatures.h` / `glasses_detect.cpp`,
  compile-time, no user toggle); a `0x058E` advert still emits when the `META_RB_GLASS`
  token confirms glasses. Their table confidences are held below 50 so that even a build
  that re-enables them lands in the apps' weak-match "verify this" band. The corporate
  parent ID `0x01AB` (Meta Platforms, Inc.) was UN-GATED 2026-07-31 on a field capture:
  `0x01AB` fired twice during the worn window (and nowhere else in the 1568-row capture)
  while three Ray-Ban/Oakley Meta glasses were worn, and Luxottica `0x0D53`
  fired ZERO times, so a bare `0x01AB` now emits a conf-45 weak match (Quest caveat kept,
  since it is still a corporate ID). That capture also disproved the old fallback: Ray-Ban
  Meta coverage rides the un-gated `0x01AB`, not `0x0D53`, which never fired against real
  worn frames. Luxottica `0x0D53`, Snapchat `0x03C2`, and Vuzix `0x060C` are
  eyewear-leaning registrants that no capture here has ever heard: on by default, capped at 49
  with vendor-not-type wording (`Luxottica device, possible glasses`, `Snap device, possible
  glasses`, `Vuzix equipment, type unknown`) until a worn-unit capture exists, because one SIG
  company ID names the vendor, never the device type (the same ladder as
  `bodycam_vendor_signatures.h`).
- **Vuzix `0x060C`.** Vuzix Corporation is an enterprise AR-eyewear maker. Blade, M400 and
  Shield carry on-board cameras, but the Z100 is a camera-less waveguide display, so even a
  confirmed Vuzix hit is not automatically a recording device. Same `0xFF` manufacturer-data
  company-ID mechanism as the Luxottica and Snap entries, so it survives MAC randomization; it
  carries the same uncaptured-registrant confidence (49) and reports `Vuzix equipment, type
  unknown`.
- **Meta Quest discriminator (capture-pending).** The documented way to separate the
  Ray-Ban/Oakley Meta glasses from a Quest under `0x058E` is the manufacturer-data payload,
  not a service UUID: the glasses' payload is reported to carry the ASCII token
  `META_RB_GLASS`. The shipped matcher searches the manufacturer data for it in both byte
  orders (`acabBytesContainAscii`) and, on a hit, emits a confirmed-glasses detection at
  conf 72 (below the field-validated Axon tier at 75, because the token framing is still
  capture-pending); the report stays under the `M_MFG_ID` method. With `0x058E` still gated,
  the token is the only way that Quest-shared ID produces a detection; the parent ID `0x01AB`
  was un-gated 2026-07-31 and now weak-matches on its own (see above). No
  distinguishing 16-bit service UUID has been documented: the member UUIDs in the
  service-UUID table below are split by REGISTRANT, which is an inference about who ships what,
  not a glasses-versus-Quest discriminator.
- **Name is pairing-only.** A device name identifies the glasses but is generally exposed
  only during pairing, so it is rarely visible against a covert user who paired in advance.
  Continuous field detection scores the three payload surfaces above, never the name.
- `0x03C2`'s authoritative registry string is **"Snapchat Inc"** (not "Snap Inc" as sometimes
  reported).
- **RayNeo has no SIG number, but it does hold an IEEE address block.** "No dedicated ID" in the
  table above is true of the Bluetooth SIG lists and only of them. The IEEE MA-M registry
  (`mam.csv`, pulled 2026-11-30) assigns `00:6A:5E:50:00:00/28` to "Rayneo (wuxi) ltd". The width
  matters: the 14 other /28 blocks listed under `00:6A:5E` in that pull belong to unrelated
  companies, so a three-byte match would be wrong. An address block is not a BLE signature for
  glasses, which this section treats as randomizing their addresses; it could only ever show on a
  link where the device uses its registered address, and nothing here has captured a RayNeo unit
  on any link. It is a capture candidate and is in no table. The capture build's width-aware
  prefix watchlist (`alpr_candidates.h`) holds ALPR vendors only today; whether a glasses block
  belongs in something like it is a separate decision.
- **Glasses decoys deliberately NOT matched.** `0x0820` is **Brilliant Home Technology** (a
  smart-home hub vendor), a different company from the Brilliant Labs AR-glasses startup, so it
  is not a glasses signal. `0x00A3` is **Meta Watch Ltd**, a defunct smartwatch company
  unrelated to today's Meta Platforms, so it is not a Ray-Ban/Oakley Meta glasses signal.

### Glasses: service-UUID signatures

The other half of the detector, and a **separate namespace** from the company IDs above: the SIG
allocates 16-bit "member UUIDs" in the `0xFDxx`/`0xFExx` range independently of company
identifiers, so `0xFEB7` is not company ID `0xFEB7`. A vendor can expose itself through either
namespace, so a device that advertises no manufacturer data at all can still be matched here.

| Product | Match on | Value | Registrant | Shipped? | Public source |
|---|---|---|---|---|---|
| Meta hardware (corporate registrant, same as `0x01AB`) | 16-bit SIG member service UUID | `0xFEB7` (conf 45) | Meta Platforms, Inc. | on by default | Bluetooth SIG `member_uuids.yaml` |
| Meta hardware (corporate registrant, same as `0x01AB`) | 16-bit SIG member service UUID | `0xFEB8` (conf 45) | Meta Platforms, Inc. | on by default | Bluetooth SIG `member_uuids.yaml` |
| Meta hardware (Quest registrant, same as `0x058E`) | 16-bit SIG member service UUID | `0xFD5F` (conf 49 if ever enabled) | Meta Platforms Technologies, LLC | **gated OFF** | Bluetooth SIG `member_uuids.yaml` |
| Snap Spectacles | 16-bit SIG member service UUID | `0xFE45` (conf 49, "Snap device, possible glasses", same grade as `0x03C2`) | Snapchat Inc | on by default | Bluetooth SIG `member_uuids.yaml` |
| HeyCyan-SDK glasses (Nilox Smart AI Glasses and rebrands) | 128-bit service UUID, **full 16 bytes**, both byte orders | `7905FFF0-B5CE-4E99-A40F-4B1E122D00D0` (conf 68) | n/a, a vendor SDK UUID rather than a SIG allocation | on by default | yj_nearbyglasses README; HeyCyanSmartGlassesSDK |

**Notes:**
- **All four 16-bit UUIDs were verified 2026-07-31 against the SIG's own `member_uuids.yaml`**
  (708 entries, pulled from bitbucket.org/bluetooth-SIG/public), not taken on trust from a
  third-party repo. That list contains exactly these Meta/Snap allocations and no others. The
  third-party source that supplied `0xFD5F`/`0xFEB7`/`0xFEB8` missed Snap's `0xFE45` and cited
  nothing.
- **The gate follows the registrant, exactly as it does for the company IDs.** "Meta Platforms,
  Inc." is the registrant of `0x01AB`, the ID confirmed on real worn glasses, so `0xFEB7`/`0xFEB8`
  ship un-gated at the same weak-match confidence (45). "Meta Platforms Technologies, LLC" is the
  registrant of `0x058E`, the documented Quest ID, so `0xFD5F` is gated off for the same Quest
  false-positive reason. This is an inference by registrant, **not** a capture of these UUIDs:
  none of them has been observed in any capture here, and the CSV export carries no service
  UUIDs, so the 2026-07-31 capture could neither confirm nor refute them.
- **The HeyCyan UUID's base is Apple's ANCS, and that is why it must only ever match on the full
  16 bytes.** Apple's Notification Center Service is `7905F431-B5CE-4E99-A40F-4B1E122D00D0`: the
  same entire 96-bit base and the same leading `7905`, differing only `F431` to `FFF0` (`0xFFF0`
  being the stock "cheap BLE module" service). A prefix or partial match would fire on every
  device that consumes Apple notifications, which is a huge slice of all wearables. Verified
  against the published ANCS UUID 2026-07-31 precisely because the near-collision looked like a
  transcription error. Both byte orders are matched, since advertisers have been seen to get the
  order wrong and a full 16-byte match carries no realistic collision risk either way.
- **HeyCyan is the best-shaped signal in the whole glasses section**, which is why it sits above
  the corporate-ID tier at 68: it identifies the glasses SOFTWARE rather than a corporate
  registrant, so it has neither the Quest ambiguity nor the earbud ambiguity. It stays below the
  field-validated tier (Axon OUI at 75) because, unlike the `0x01AB` un-gate, no capture here has
  ever seen it.

---

## Sources

- IEEE OUI registry: https://regauth.standards.ieee.org/
- Bluetooth SIG Assigned Numbers: https://www.bluetooth.com/specifications/assigned-numbers/
- Flock teardown (CEHRP): https://www.cehrp.org/dissection-of-flock-safety-camera/
- Flock RF signatures (ryanohoro): https://www.ryanohoro.com/post/spotting-flock-safety-s-falcon-cameras
- Flock WiFi research (GainSec): https://gainsec.com/2025/09/27/button-presses-to-shell-on-flock-safety-license-plate-cameras-over-wi-fi/
- ALPR Watch wiki: https://wiki.alprwatch.org/index.php/Flock_Safety
- DeFlock map (locations, OSM/ODbL open data): https://deflock.me
- OUI 00:25:DF (Axon Enterprise): https://maclookup.app/macaddress/0025DF
- OUI B4:1E:52 (Flock Safety): https://maclookup.app/macaddress/b41e52
- Motorola Solutions OUI blocks (Motorola Solutions, Inc. + Motorola Solutions Malaysia Sdn. Bhd.): https://maclookup.app/vendors/motorola-solutions-inc
- OUI 00:09:BC / 00:16:ED (Utility, Inc.): https://maclookup.app/macaddress/0009BC
- OpenDroneID core library (Apache-2.0): https://github.com/opendroneid/opendroneid-core-c
- DJI OUI blocks (SZ DJI Technology Co.,Ltd and DJI Baiwang Technology): https://standards-oui.ieee.org/oui/oui.csv
- DJI Baiwang C8:A1:62, listed 2026-10-02 and not yet in Wireshark's manuf on 2026-10-03: https://api.maclookup.app/v2/macs/C8A162
- Parrot OUI blocks (Parrot SA): https://maclookup.app/vendors/parrot-sa
- Skydio OUI block (Skydio, Inc.): https://maclookup.app/vendors/skydio-inc
- Autel Robotics OUI blocks (Autel Robotics Co., Ltd.): https://maclookup.app/vendors/autel-robotics-co-ltd
- Yuneec OUI block (Yuneec): https://maclookup.app/vendors/yuneec
- Current MA-L, MA-M, and MA-S registries for the remaining aircraft vendors: https://standards-oui.ieee.org/
- Vuzix company ID 0x060C (Vuzix Corporation), Bluetooth SIG: https://www.bluetooth.com/specifications/assigned-numbers/
- Tracker research: https://arxiv.org/abs/2501.17452 and https://arxiv.org/pdf/2401.13584
- SmartTag state field (Yu, Henderson, Tiu, Haines, "Security and Privacy Analysis of Samsung's Crowd-Sourced Bluetooth Location Tracking System", v2 of 20 July 2025, section 3.3, Figure 3 and Table 1): https://arxiv.org/abs/2210.14702
- DULT accessory protocol, `draft-ietf-dult-accessory-protocol-01` (27 October 2026; the `0xFCB2` advert held back from the capture table): https://datatracker.ietf.org/doc/draft-ietf-dult-accessory-protocol/
- Motorola L6Q data sheet (dated 10-2025; Wireless Interface rows): https://www.motorolasolutions.com/content/dam/msi/docs/products/license-plate-recognition-systems/l6q-quick-deploy-lpr-system/l6q-quick-deploy-lpr-camera-datasheet.pdf
- Motorola Technical Service Bulletin, L6Q Camera Firmware 1.1.0 (the Bluetooth pairing-mode button action): https://www.motorolasolutions.com/content/dam/msi/docs/products/license-plate-recognition-systems/vigilant-vehiclemanager/tsb/L6Q_Camera_Firmware_v1.1.0_TSB.pdf
- Bluetooth SIG company identifiers, `company_identifiers.yaml` (pulled 2026-11-30 for `0x09C8`, `0x087F` and the capture-only rows): https://bitbucket.org/bluetooth-SIG/public
- IEEE MA-M registry, `mam.csv` (pulled 2026-11-30 for the RayNeo block): https://standards-oui.ieee.org/oui28/mam.csv
- Nordic company-ID mirror (glasses company IDs): https://github.com/NordicSemiconductor/bluetooth-numbers-database
- Bluetooth SIG 16-bit member UUIDs, `member_uuids.yaml` (the glasses service-UUID surface): https://bitbucket.org/bluetooth-SIG/public
- Apple Notification Center Service UUID `7905F431-B5CE-4E99-A40F-4B1E122D00D0` (the near-collision the HeyCyan full-16-byte rule exists for): Apple's published ANCS specification
- HeyCyan SDK service UUID and the glasses service-UUID surface: yj_nearbyglasses README; HeyCyanSmartGlassesSDK
- Recording-glasses name is pairing-only (Help Net Security): https://www.helpnetsecurity.com/

---

*Drafted 2026-06-18 from public sources; last synced against the shipped firmware tables
2026-07-19. The Raven service UUIDs are field-captured and shipped (see the Raven table
above). Flock's BLE company ID `0x09C8`: the registrant half is closed. The SIG's own
`company_identifiers.yaml`, pulled 2026-11-30, lists `0x09C8` as XUNTONG, which matches
ryanohoro's attribution, and no company identifier or member UUID in that pull has a registrant
containing "Flock". Still open: exclusivity. A registry names who holds a number, not who
transmits it, so it cannot show that only Flock gear sends `0x09C8`; that takes captures. Until
then it ships at conf 45, in the apps' weak-match band.*

---

## Copy truthfulness: the two facts every privacy statement must accommodate

Written down 2026-08-06 after an audit found three separate places claiming location "is never
transmitted" or is "used only on your device". Both statements were false, and one of them was the
iOS permission dialog, i.e. shown by the operating system itself.

Anything written about privacy, in the apps, on the site, in store listings, or in a permission
string, has to be true against these two facts:

1. **The phone pushes its GPS fix to the board over BLE.** On connect, iOS runs
   `sendPhoneLocation()` in `BLEManager.swift`; Android's `setLocation()` in
   `AcabBleManager.kt` writes `{"lat","lon"}` to Config. That automatic path is a LOCAL, encrypted
   link to the user's own hardware, but it is still a transmission, so "never transmitted" and
   "used only on your device" are both wrong. A separate user-initiated export or field
   contribution can send selected data off-device. The honest framing is that the automatic
   location path is limited to the user's own beacon over local encrypted Bluetooth; detection or
   location data reaches another recipient only when the user explicitly exports or sends it.
2. **Opening the map fetches tiles from a third party.** Apple Maps on iOS, OpenStreetMap on
   Android. That provider sees an ordinary map request and the user's IP address. It never sees
   detections. This also means the tile fetch belongs in Google's Data Safety form, which treats
   an off-device transmission as collection regardless of what it carries.

The connect screen (its subtitle and its footnote) should describe DETECTION as passive, not claim
the board never transmits. The board never probes, jams, or spoofs nearby devices; it does use its
encrypted BLE link to exchange results and settings with the user's phone. Keep both halves in the wording so "passive" cannot
drift back into the false absolute "never transmits".

Canonical wording lives in `web/privacy.html`. The FAQ answer (`faq-content.json`, byte-identical
on both platforms and enforced by `check-signature-drift.py`) and the iOS
`NSLocationWhenInUseUsageDescription` in `ios/project.yml` are the two other places that must
agree with it.
