"""Xcode, the Swift package, and binary releases must use the same dependencies."""

import json
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


def resolved_revisions(path: Path) -> dict[str, tuple[str, str]]:
    # Swift tools 5.5 uses the original lockfile format. Xcode uses identities.
    lock = json.loads(path.read_text(encoding="utf-8"))
    pins = lock.get("object", lock)["pins"]
    return {
        (pin.get("identity") or pin["package"]).lower(): (
            pin["state"]["version"],
            pin["state"]["revision"],
        )
        for pin in pins
    }


class PackagePinTests(unittest.TestCase):
    def test_xcode_and_swift_package_resolve_the_same_revisions(self) -> None:
        expected = resolved_revisions(ROOT / "Package.resolved")
        self.assertIn("plcrashreporter", expected)
        for workspace in ("Backtrace.xcworkspace", "Backtrace.xcodeproj/project.xcworkspace"):
            with self.subTest(workspace=workspace):
                lockfile = ROOT / workspace / "xcshareddata/swiftpm/Package.resolved"
                self.assertEqual(resolved_revisions(lockfile), expected)
