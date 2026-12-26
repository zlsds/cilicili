"""Source guard tests; no network, build, signed artifact or user data."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("provenance", ROOT/"Scripts/test-provenance.py")
p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)


class ProvenanceTests(unittest.TestCase):
    def test_baseline_inventory_and_universal_app(self):
        source = p.snapshot(ROOT)
        self.assertGreaterEqual(len(source["shared"]["canonical_links"]), 19)
        self.assertTrue(source["ios_target"]["mpv_link_declared"])
        self.assertEqual(source["ios_target"]["target"], "bili")
        # A known blocker is never silently reclassified as full parity.
        self.assertEqual(source["shared"]["complete_backend_parity"],
                         not source["shared"]["unshared_backend_blockers"])

    def test_mac_actual_target_and_mpv_dependency(self):
        source = p.snapshot(ROOT)
        desc = {"targets":[{"name":"CiliciliMac","path":"Sources/CiliciliMac",
                             "sources":source["shared"]["mac_source_membership"]}]}
        mpv = {"targets":[{"name":"CiliciliMac","dependencies":[{"product":["MPVKit","MPVKit",None,None]}]}]}
        p.verify_mac_description(desc, source, mpv)
        with self.assertRaisesRegex(ValueError, "does not include MPVKit"):
            p.verify_mac_description(desc, source, {"targets":[{"name":"CiliciliMac","dependencies":[]}]})
        desc["targets"][0]["sources"] = []
        with self.assertRaisesRegex(ValueError, "membership differs"):
            p.verify_mac_description(desc, source, mpv)

    def test_actual_xcode_config(self):
        settings = [{"target":"bili","buildSettings":{"CONFIGURATION":"Debug","TARGETED_DEVICE_FAMILY":"1, 2",
                     "PLATFORM_NAME":"iphonesimulator"}}]
        p.verify_xcode_settings(settings, "Debug", "iphonesimulator")
        with self.assertRaises(ValueError):
            p.verify_xcode_settings(settings, "Release", "iphonesimulator")
        with self.assertRaises(ValueError):
            p.verify_xcode_settings(settings, "Debug", "iphoneos")
        settings[0]["buildSettings"]["TARGETED_DEVICE_FAMILY"] = "1"
        with self.assertRaises(ValueError):
            p.verify_xcode_settings(settings, "Debug", "iphonesimulator")

    def test_cli_rejected_before_symbol_inspection(self):
        with self.assertRaisesRegex(ValueError, "real .app"):
            p.app_identity(ROOT, ROOT/"MacClient/Package.swift", "macos")

    def test_tracked_link_realpath_and_copy_rejected(self):
        with tempfile.TemporaryDirectory(prefix="cili-provenance-test-") as d:
            root=Path(d).resolve()
            canonical=root/"bili/Sources/Shared.swift"
            canonical.parent.mkdir(parents=True)
            canonical.write_text("struct Shared {}")
            link=root/p.MAC/"Shared.swift"
            link.parent.mkdir(parents=True)
            link.symlink_to(os.path.relpath(canonical, link.parent))
            subprocess.run(["git","init","-q",str(root)],check=True)
            subprocess.run(["git","-C",str(root),"add","."],check=True)
            contract={"canonical_shared":{link.relative_to(root).as_posix():canonical.relative_to(root).as_posix()},
                      "native_adapter_allowlist":{},"unshared_backend_blockers":{},"required_unified_behaviors":[]}
            self.assertTrue(p.check_shared(root,p.git_index(root),contract)["complete_backend_parity"])
            # Identical bytes are insufficient: the file is a copy, not symlink.
            link.rename(link.with_suffix(".saved"))
            link.write_bytes(canonical.read_bytes())
            with self.assertRaises(ValueError):
                p.check_shared(root,p.git_index(root),contract)
            link.rename(link.with_suffix(".copy"))
            link.symlink_to("/dev/null")
            with self.assertRaisesRegex(ValueError,"absolute symlink"):
                p.check_shared(root,p.git_index(root),contract)

    def test_dirty_manifest_detects_byte_change(self):
        self.assertNotEqual(p.canonical_digest({"file":p.digest(b"a")}),p.canonical_digest({"file":p.digest(b"b")}))
        self.assertEqual(p.canonical_digest({"a":1,"b":2}),p.canonical_digest({"b":2,"a":1}))


if __name__ == "__main__":
    unittest.main()
