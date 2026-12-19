#!/usr/bin/env bash
# Run from the upstream checkout. Only the existing JWT fix may add a crate.
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
packages() {
  awk '/^name = /{n=$3} /^version = /{v=$3; gsub(/"/,"",n); gsub(/"/,"",v); print n" "v}' Cargo.lock | sort -u
}
packages > "$tmp/before"
: > ../PATCHES
if grep -qE '^jsonwebtoken = "10\.[^"]*"$' server/Cargo.toml; then
  sed -i -E 's/^jsonwebtoken = "(10\.[^"]*)"$/jsonwebtoken = { version = "\1", features = ["aws_lc_rs"] }/' server/Cargo.toml
  echo "jsonwebtoken-aws_lc_rs" >> ../PATCHES
fi
python3 "$(dirname "$0")/patch-upstream.py"
echo "rustls-provider grpc-native-roots redact-credentials" >> ../PATCHES
cargo metadata --format-version 1 >/dev/null
packages > "$tmp/after"
removed="$(comm -23 "$tmp/before" "$tmp/after")"
added="$(comm -13 "$tmp/before" "$tmp/after" | grep -vxF 'untrusted 0.7.1' || true)"
if [ -n "$removed$added" ]; then
  echo "::error::unexpected Cargo.lock change. removed: [$removed] added: [$added]"
  exit 1
fi
