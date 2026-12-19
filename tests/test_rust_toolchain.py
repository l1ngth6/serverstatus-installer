import tempfile
import unittest
from pathlib import Path

from ci.rust_toolchain import minimum_version, select_version


class RustToolchainTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "Cargo.toml").write_text("[workspace]\n")
        for member in ("common", "client", "server"):
            (self.root / member).mkdir()
            self.member(member, "")

    def member(self, name, requirement):
        (self.root / name / "Cargo.toml").write_text("[package]\n" + requirement)

    def test_old_refs_and_numeric_maximum(self):
        self.member("server", 'rust-version = "1.94"')
        self.assertEqual(minimum_version(self.root), (1, 97, 0))
        self.member("client", 'rust-version = "1.100"')
        self.assertEqual(minimum_version(self.root), (1, 100, 0))
        self.member("common", 'rust-version = "1.100.2"')
        self.assertEqual(minimum_version(self.root), (1, 100, 2))

    def test_workspace_inheritance(self):
        self.member("server", "rust-version.workspace = true")
        with self.assertRaises(ValueError):
            minimum_version(self.root)
        (self.root / "Cargo.toml").write_text('[workspace.package]\nrust-version = "1.101"')
        self.assertEqual(minimum_version(self.root), (1, 101, 0))

    def test_only_accept_compatible_stable_patch(self):
        def select(version):
            return select_version((1, 100, 1), {"pkg": {"rustc": {"version": version}}})

        self.assertEqual(select("1.100.2 (build info)"), "1.100.2")
        for version in ("1.100.0", "1.101.0", "1.100.2-nightly"):
            with self.assertRaises(ValueError):
                select(version)
