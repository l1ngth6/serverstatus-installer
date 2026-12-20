"""Apply the installer build fixes to a disposable upstream checkout."""
from pathlib import Path


def replace(file, old, new):
    path = Path(file)
    code = path.read_text()
    if code.count(old) != 1:
        raise SystemExit(f"Upstream changed in {file}. Review the installer patch before publishing.")
    path.write_text(code.replace(old, new))


# Older revisions enabled both aws-lc-rs and ring. Newer upstream initializes
# ring itself and no longer depends directly on tokio-rustls.
initializers = {
    "server": "crypto::install_providers();",
    "client": "tls::install_crypto_provider();",
}
patched_provider = False
for binary, initializer in initializers.items():
    main = Path(binary, "src/main.rs")
    if any(line.strip() == initializer for line in main.read_text().splitlines()):
        continue
    if "tokio-rustls =" not in Path(binary, "Cargo.toml").read_text():
        raise SystemExit(f"Unknown TLS initialization in {main}. Review the installer patch.")
    replace(main, "    pretty_env_logger::init();",
            """    tokio_rustls::rustls::crypto::aws_lc_rs::default_provider()
        .install_default()
        .expect("install rustls provider");
    pretty_env_logger::init();""")
    patched_provider = True

replace("server/src/config.rs", '    eprintln!("✨ admin_pass: {}", o.admin_pass.as_ref()?);\n', "")
replace("server/src/main.rs", '        debug!("{}", serde_json::to_string_pretty(&cfg).unwrap());\n', "")
replace("client/src/main.rs", "        dbg!(&args);",
        '        eprintln!("debug mode enabled");')

# Keep upstream's bundled public CAs when present. Add system CAs only to
# ordinary grpcs://; mTLS must continue using its explicit ca.pem.
grpc = Path("client/src/grpc.rs")
tls = "ClientTlsConfig::new()"
if f"{tls}.with_webpki_roots();" in grpc.read_text():
    tls += ".with_webpki_roots()"
replace(grpc, f"let tls_config = {tls};", f"let tls_config = {tls}.with_native_roots();")
replace("client/Cargo.toml", '"tls-ring"', '"tls-ring", "tls-native-roots"')
if patched_provider:
    print("rustls-provider")
print("grpc-native-roots redact-credentials")
