#!/usr/bin/env python3
"""verify-release-artifacts.py main(), end to end, against a synthetic staged tree.

Each class builds a tree its mode accepts, then each failing test flips ONE property and names the
FAIL rows that flip must produce. Rows it does not name fail the test too, so a flip cannot pass by
breaking the fixture somewhere else.
"""

from pathlib import Path
import contextlib
import hashlib
import io
import json
import os
import struct
import subprocess
import tempfile
import unittest
import zipfile

# First: importing test_release_tools is what puts firmware/tools on sys.path.
from test_release_tools import (
    declare_versions,
    generate_p256_key,
    json_text,
    load_verifier,
    make_image,
    write_ota_public_key_header,
)
from release_tools import OTA_FIRMWARE_BASE_URL, expected_project_for_artifact


VERSION = "9.9.9"
CANARY = b"fixture canary"
NRF_VERSION = 7
# Every source file is dated here and every artifact is written "now", so only a test that moves
# an mtime on purpose can make an artifact stale.
PAST = 1_000_000_000


def stage_web(verifier, repo: Path, tail: bytes = b"") -> None:
    """web/ as build-flasher.sh leaves it: five manifests, their four parts each, the footer."""
    firmware = repo / "web/firmware"
    firmware.mkdir(parents=True)
    for env in verifier.WEB_MANIFEST_ENVS:
        names = [f"acab-{env}-{part}.bin" for part in verifier.WEB_PART_NAMES]
        for name in names[:-1]:
            (firmware / name).write_bytes(b"part")
        (firmware / names[-1]).write_bytes(
            make_image(VERSION, expected_project_for_artifact(names[-1])) + tail)
        (repo / f"web/manifest-{env}.json").write_text(json_text({
            "version": VERSION,
            "builds": [{
                "chipFamily": "ESP32-C5" if env in verifier.C5_WEB_ENVS else "ESP32-S3",
                "parts": [{"path": f"firmware/{name}", "offset": offset}
                          for name, offset in zip(names, verifier.web_part_offsets(env))],
            }],
        }), encoding="utf-8")
    (repo / "web/index.html").write_text(f"<span>beacons v{VERSION}</span>\n", encoding="utf-8")


class VerifierMainCase(unittest.TestCase):
    def setUp(self) -> None:
        self.verifier = load_verifier()
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name) / "repo"
        self.site = Path(self.temp.name) / "soyboi.tech"
        self.web = self.repo / "web"

    def run_main(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = self.verifier.main(list(argv), repo=self.repo, site=self.site)
        return code, list(self.verifier.FAIL), out.getvalue()

    def assert_fails_only_on(self, mode: str, *expected: str) -> None:
        code, failures, out = self.run_main(mode)
        unexpected = [m for m in failures if not any(e in m for e in expected)]
        missing = [e for e in expected if not any(e in m for m in failures)]
        self.assertEqual((code, unexpected, missing), (1, [], []), out)


class ProductionGateTests(VerifierMainCase):
    """--production over both checkouts: everything release.sh step 4 relies on."""

    def setUp(self) -> None:
        super().setUp()
        v = self.verifier
        fw = self.repo / "firmware"
        self.site_fw = self.site / "firmware"
        for directory in (fw / "tools/ota_signing", fw / "nrf-ble-scan/src", self.site_fw):
            directory.mkdir(parents=True)

        # Source: the declared versions, the trust root and the nRF version.
        declare_versions(fw, VERSION, VERSION)
        self.key = Path(self.temp.name) / "key.pem"
        der = generate_p256_key(self.key)
        write_ota_public_key_header(fw / "lib/acab_core/ota_pubkey.h", der)
        subprocess.run(
            ["openssl", "pkey", "-in", self.key, "-pubout", "-out",
             fw / "tools/ota_signing/beacon_ota_pub.pem"],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        (fw / "nrf-ble-scan/src/main.cpp").write_text(
            f"#define NRF_APP_VERSION {NRF_VERSION}\n", encoding="utf-8")
        for path in fw.rglob("*"):
            os.utime(path, (PAST, PAST))
        # The two tables that name real releases: the recorded root and the per-version canaries.
        v.INTENDED_OTA_KEY_SHA256 = hashlib.sha256(der).hexdigest()
        v.CANARIES = {VERSION: [CANARY.decode()]}
        self.tail = der + CANARY

        stage_web(v, self.repo, self.tail)
        for name in v.COLONEL_OTA_FILES.values():
            (self.site_fw / name).write_bytes((self.web / "firmware" / name).read_bytes())
        for page, manifest, files in (
            (v.REV_A_FLASHER_PAGE, v.REV_A_MANIFEST, v.REV_A_FILES),
            ("flash-revb.html", v.REV_B_MANIFEST, v.REV_B_FILES),
        ):
            parts = v.beacon_usb_parts(files)
            for name, _ in parts[:-1]:
                (self.site_fw / name).write_bytes(b"part")
            app = parts[-1][0]
            (self.site_fw / app).write_bytes(
                make_image(VERSION, expected_project_for_artifact(app)) + self.tail)
            (self.site_fw / manifest).write_text(json_text({
                "version": VERSION,
                "builds": [{"chipFamily": "ESP32-S3",
                            "parts": [{"path": p, "offset": o} for p, o in parts]}],
            }), encoding="utf-8")
            (self.site / page).write_text(
                f'<esp-web-install-button manifest="firmware/{manifest}">', encoding="utf-8")

        package = self.site_fw / v.NRF_PACKAGE_FILE
        with zipfile.ZipFile(package, "w", compression=zipfile.ZIP_STORED) as archive:
            archive.writestr("manifest.json", json.dumps({"manifest": {"application": {
                "init_packet_data": {"application_version": NRF_VERSION},
                "bin_file": "firmware.bin", "dat_file": "firmware.dat"}}}))
            archive.writestr("firmware.bin", b"app")
            archive.writestr("firmware.dat",
                             struct.pack("<HHIHHH", 82, 0xFFFF, NRF_VERSION, 1, 0xFFFE, 0))
        nrf = dict(self.descriptor(v.NRF_PACKAGE_FILE), version=NRF_VERSION, ota=True)
        self.latest = self.site_fw / "firmware-latest.json"
        self.write_latest({"schema": 1, "builds": {
            label: dict({"version": VERSION, "ota": True, "app": self.descriptor(name)},
                        **({"nrf": nrf} if label in v.BEACON_OTA_FILES else {}))
            for label, name in v.OTA_APP_FILES.items()
        }})

    def descriptor(self, name: str) -> dict:
        """url, sha256, size and a real signature for one file staged in the site tree."""
        path = self.site_fw / name
        data = path.read_bytes()
        signature = subprocess.run(["openssl", "dgst", "-sha256", "-sign", self.key, path],
                                   check=True, stdout=subprocess.PIPE).stdout
        return {"url": OTA_FIRMWARE_BASE_URL + name, "sha256": hashlib.sha256(data).hexdigest(),
                "size": len(data), "sig": signature.hex()}

    def write_latest(self, manifest: dict) -> None:
        self.latest.write_text(json_text(manifest), encoding="utf-8")

    def test_a_consistent_staged_tree_passes(self) -> None:
        code, failures, out = self.run_main("--production")
        self.assertEqual((code, failures), (0, []), out)

    def test_an_image_older_than_the_source_fails(self) -> None:
        # The sibling copy of a Colonel Panic image is in no USB manifest, so the STALENESS loop
        # in main() is the only row that reads its mtime.
        os.utime(self.site_fw / "acab-oui-spy-app.bin", (PAST - 1, PAST - 1))
        self.assert_fails_only_on("--production", "built after the last source edit")

    def test_a_stale_web_part_fails(self) -> None:
        # A partition table is in no OTA manifest and neither the VERSION nor the STALENESS loop
        # reads it, so the Pages-manifest check (check_web_manifests with the source mtime) is
        # the only row that can notice it. Dropping that call from --production left every other
        # test here green.
        os.utime(self.web / "firmware/acab-oui-spy-partitions.bin", (PAST - 1, PAST - 1))
        self.assert_fails_only_on(
            "--production",
            "part staged after the last source edit: firmware/acab-oui-spy-partitions.bin")

    def test_a_manifest_sha256_that_is_not_the_staged_bytes_fails(self) -> None:
        manifest = json.loads(self.latest.read_text())
        manifest["builds"]["ACAB-ouispy"]["app"]["sha256"] = "0" * 64
        self.write_latest(manifest)
        self.assert_fails_only_on("--production", "ACAB-ouispy: sha256 matches")

    def test_a_descriptor_version_the_source_does_not_declare_fails(self) -> None:
        # A USB-only C5 image has no OTA manifest entry, so the VERSION loop is its only reader.
        name = "acab-beacon-c5-app.bin"
        (self.web / "firmware" / name).write_bytes(
            make_image("9.9.8", expected_project_for_artifact(name)) + self.tail)
        self.assert_fails_only_on("--production", f"{name} raw esp_app_desc version '9.9.8'")

    def test_a_missing_required_artifact_fails(self) -> None:
        (self.site_fw / "beacon-revb-app.bin").unlink()
        self.assert_fails_only_on(
            "--production",
            "required artifact exists",
            "required staged app beacon-revb-app.bin not found locally",
            "names a part that is not staged: beacon-revb-app.bin",
        )

    def test_an_empty_signature_fails(self) -> None:
        manifest = json.loads(self.latest.read_text())
        manifest["builds"]["beacon board"]["app"]["sig"] = ""
        self.write_latest(manifest)
        self.assert_fails_only_on("--production",
                                  "beacon board: OTA signature present and non-empty")


class CommittedWebTests(VerifierMainCase):
    """--committed over web/ alone, as firmware-ci.yml and pages.yml run it on a fresh checkout."""

    def setUp(self) -> None:
        super().setUp()
        stage_web(self.verifier, self.repo)

    def rewrite_manifest(self, env: str, edit) -> None:
        path = self.web / f"manifest-{env}.json"
        manifest = json.loads(path.read_text())
        edit(manifest)
        path.write_text(json_text(manifest), encoding="utf-8")

    def test_a_consistent_tree_passes_with_no_source_no_sibling_and_any_mtime(self) -> None:
        # The fixture has no firmware/ and no sibling at all, and every file here is older than
        # any source could be, which --production would call stale.
        for path in self.web.rglob("*"):
            os.utime(path, (1, 1))
        code, failures, out = self.run_main("--committed")
        self.assertEqual((code, failures), (0, []), out)
        self.assertFalse(self.site.exists() or (self.repo / "firmware").exists())

    def test_a_missing_manifest_fails(self) -> None:
        # The inventory row is the only thing that fails --committed over a web/ short a manifest:
        # the per-manifest rows iterate what is there.
        (self.web / "manifest-oui-spy.json").unlink()
        self.assert_fails_only_on(
            "--committed", "web carries exactly the 5 profile-required USB manifests")

    def test_a_manifest_that_is_not_a_regular_file_fails(self) -> None:
        # A dangling symlink (or a directory) under a manifest's name used to satisfy the
        # inventory by name and then be skipped by every per-manifest row: with all five in that
        # state the gate printed "2 passed, 0 failed".
        path = self.web / "manifest-oui-spy.json"
        path.unlink()
        path.symlink_to(self.web / "nowhere.json")
        self.assert_fails_only_on(
            "--committed", "web carries exactly the 5 profile-required USB manifests")

    def test_a_moved_partition_offset_fails(self) -> None:
        def move(manifest):
            manifest["builds"][0]["parts"][1]["offset"] = 0x9000
        self.rewrite_manifest("oui-spy", move)
        self.assert_fails_only_on("--committed",
                                  "manifest-oui-spy.json names only its own parts")

    def test_a_part_that_was_not_committed_fails(self) -> None:
        (self.web / "firmware/acab-mesh-detect-bootloader.bin").unlink()
        self.assert_fails_only_on(
            "--committed", "names a part that is not staged: firmware/acab-mesh-detect-bootloader")

    def test_an_image_newer_than_its_manifest_fails(self) -> None:
        # New binaries committed under manifests and a footer the stamp never reached.
        name = "acab-beacon-c5-app.bin"
        (self.web / "firmware" / name).write_bytes(
            make_image("9.9.10", expected_project_for_artifact(name)))
        self.assert_fails_only_on("--committed", f"{name} raw esp_app_desc version '9.9.10'")

    def test_another_products_image_under_this_name_fails(self) -> None:
        # The private-channel flasher installing the public-channel image: same version, same
        # layout, every part present.
        (self.web / "firmware/acab-mesh-detect-ch1-app.bin").write_bytes(
            (self.web / "firmware/acab-mesh-detect-app.bin").read_bytes())
        self.assert_fails_only_on("--committed",
                                  "acab-mesh-detect-ch1-app.bin raw esp_app_desc project_name")

    def test_a_footer_the_manifests_do_not_match_fails(self) -> None:
        (self.web / "index.html").write_text("<span>beacons v9.9.8</span>\n", encoding="utf-8")
        self.assert_fails_only_on("--committed", f".json version {VERSION!r} == '9.9.8'")

    def test_a_footer_with_no_version_stamp_fails(self) -> None:
        (self.web / "index.html").write_text("<span>beacons</span>\n", encoding="utf-8")
        self.assert_fails_only_on("--committed", "footer advertises exactly one version",
                                  f".json version {VERSION!r} == None")


if __name__ == "__main__":
    unittest.main()
