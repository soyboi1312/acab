#!/usr/bin/env python3
"""check-signature-drift.py reads Swift as the iPhone build compiles it (iphone_source): the Mac
Catalyst arm of a targetEnvironment(macCatalyst) fence is dropped, everything else is kept."""

from pathlib import Path
import importlib.util
import unittest

spec = importlib.util.spec_from_file_location(
    "check_signature_drift", Path(__file__).resolve().parents[1] / "check-signature-drift.py")
drift = importlib.util.module_from_spec(spec)
spec.loader.exec_module(drift)


class IphoneSourceTest(unittest.TestCase):
    def test_drops_only_the_mac_arms(self):
        src = "\n".join([
            "a",
            "#if targetEnvironment(macCatalyst)", "mac", "#if DEBUG", "mac_debug", "#endif",
            "#else", "ios", "#if DEBUG", "ios_debug", "#else", "ios_release", "#endif",
            "#endif",
            "#if !targetEnvironment(macCatalyst)   // a trailing comment", "only_ios",
            "#else", "only_mac", "#endif",
            "z",
        ])
        self.assertEqual(drift.iphone_source(src), "\n".join([
            "a", "ios", "#if DEBUG", "ios_debug", "#else", "ios_release", "#endif", "only_ios", "z",
        ]))

    def test_elseif_on_a_mac_fence_is_refused(self):
        with self.assertRaises(ValueError):
            drift.iphone_source("#if targetEnvironment(macCatalyst)\nx\n#elseif os(iOS)\ny\n#endif")


if __name__ == "__main__":
    unittest.main()
