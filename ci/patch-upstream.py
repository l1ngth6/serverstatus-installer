"""Apply the installer build fixes to a disposable upstream checkout."""
from pathlib import Path


def replace(file, old, new):
    path = Path(file)
    code = path.read_text()
    if code.count(old) != 1:
        raise SystemExit(f"Upstream changed in {file}. Review the installer patch before publishing.")
    path.write_text(code.replace(old, new))


# Both aws-lc-rs and ring are enabled in the combined server/client build.
# Select one before tonic constructs its first TLS configuration.
for binary in ("server", "client"):
    replace(f"{binary}/src/main.rs", "    pretty_env_logger::init();",
            """    tokio_rustls::rustls::crypto::aws_lc_rs::default_provider()
        .install_default()
        .expect("install rustls provider");
    pretty_env_logger::init();""")

replace("server/src/config.rs", '    eprintln!("✨ admin_pass: {}", o.admin_pass.as_ref()?);\n', "")
replace("server/src/main.rs", '        debug!("{}", serde_json::to_string_pretty(&cfg).unwrap());\n', "")
replace("client/src/main.rs", "        dbg!(&args);",
        '        eprintln!("debug mode enabled");')

# Use the system CA store for grpcs://. mTLS still uses its explicit ca.pem.
replace("client/Cargo.toml", '"transport","tls-ring"', '"transport","tls-ring","tls-native-roots"')
replace("client/src/grpc.rs", "let tls_config = ClientTlsConfig::new();",
        "let tls_config = ClientTlsConfig::new().with_native_roots();")
