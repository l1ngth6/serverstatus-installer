"""Check both supported upstream TLS layouts without downloading Rust crates."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


PATCH = Path(__file__).resolve().parents[1] / "ci/patch-upstream.py"


class PatchTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for member in ("client", "server"):
            (self.root / member / "src").mkdir(parents=True)
        self.write("server/src/config.rs", '    eprintln!("✨ admin_pass: {}", o.admin_pass.as_ref()?);\n')
        self.write("server/src/main.rs", '    pretty_env_logger::init();\n'
                   '    crypto::install_providers();\n'
                   '        debug!("{}", serde_json::to_string_pretty(&cfg).unwrap());\n')
        self.write("client/src/main.rs", '    pretty_env_logger::init();\n'
                   '    tls::install_crypto_provider();\n        dbg!(&args);\n')
        self.write("server/Cargo.toml", 'jsonwebtoken = "12.0.0"\n')
        self.write("client/Cargo.toml", 'tonic = { features = ["tls-ring", "tls-webpki-roots"] }\n')
        self.write("client/src/grpc.rs", 'let tls_config = ClientTlsConfig::new().with_webpki_roots();\n'
                   'let tls_config = ClientTlsConfig::new().ca_certificate(ca).identity(client_identity);\n')

    def write(self, name, content):
        (self.root / name).write_text(content)

    def read(self, name):
        return (self.root / name).read_text()

    def apply(self, check=True):
        return subprocess.run([sys.executable, PATCH], cwd=self.root, capture_output=True,
                              text=True, check=check)

    def test_upstream_ring_and_webpki(self):
        self.assertEqual(self.apply().stdout.split(), ["grpc-native-roots", "redact-credentials"])
        for member in ("client", "server"):
            self.assertNotIn("aws_lc_rs", self.read(f"{member}/src/main.rs"))
        self.assertIn("tls-native-roots", self.read("client/Cargo.toml"))
        tls = self.read("client/src/grpc.rs")
        self.assertIn(".with_webpki_roots().with_native_roots();", tls)
        self.assertIn("ClientTlsConfig::new().ca_certificate(ca).identity(client_identity);", tls)
        self.assertNotIn("admin_pass", self.read("server/src/config.rs"))
        self.assertNotIn("to_string_pretty", self.read("server/src/main.rs"))
        self.assertNotIn("dbg!(&args)", self.read("client/src/main.rs"))

    def test_legacy_provider_and_system_roots(self):
        for member in ("client", "server"):
            name = f"{member}/src/main.rs"
            self.write(name, "".join(line for line in self.read(name).splitlines(True)
                                     if "install_" not in line))
            self.write(f"{member}/Cargo.toml", 'tokio-rustls = "0.26"\n'
                       'tonic = { features = ["transport","tls-ring"] }\n')
        self.write("client/src/grpc.rs", "let tls_config = ClientTlsConfig::new();\n")
        self.assertIn("rustls-provider", self.apply().stdout.split())
        for member in ("client", "server"):
            self.assertIn("aws_lc_rs", self.read(f"{member}/src/main.rs"))
        self.assertIn("ClientTlsConfig::new().with_native_roots();", self.read("client/src/grpc.rs"))

    def test_unknown_tls_layout_stops_build(self):
        self.write("client/src/grpc.rs", "let tls_config = custom_tls();\n")
        result = self.apply(check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("client/src/grpc.rs", result.stderr)
