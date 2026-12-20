#!/usr/bin/env bash
# Exercise the actual server and client on loopback, with no external probes.
set -euo pipefail
server="$(realpath "$1")"
client="$(realpath "$2")"
tmp="$(mktemp -d)"
spid='' cpid=''
cleanup() {
  if [ -n "$cpid" ]; then kill "$cpid" 2>/dev/null || true; wait "$cpid" || true; fi
  if [ -n "$spid" ]; then kill "$spid" 2>/dev/null || true; wait "$spid" || true; fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT
cd "$tmp"
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 1 -subj /CN=local-ca 2>/dev/null
for who in server client; do
  openssl req -newkey rsa:2048 -nodes -keyout "$who.key" -out "$who.csr" -subj "/CN=$who" 2>/dev/null
  openssl x509 -req -in "$who.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -out "$who.pem" -days 1 \
    -extfile <(echo 'subjectAltName=IP:127.0.0.1,DNS:localhost')
done

for mode in 1 2; do
  cat > config.toml <<EOF
http_addr = "127.0.0.1:18080"
grpc_addr = "127.0.0.1:19394"
grpc_tls = $mode
tls_dir = "."
admin_pass = "test-admin-secret"
jwt_secret = "test-jwt-secret"
[[hosts]]
name = "test"
password = "test-host-secret"
EOF
  "$server" -t -c config.toml
  RUST_LOG=debug "$server" >server.log 2>&1 &
  spid=$!
  curl -fsS --retry 6 --retry-delay 1 --retry-connrefused --max-time 3 http://127.0.0.1:18080/ >/dev/null
  # Exercise the selected JWT backend, including token verification.
  token="$(curl -fsS --max-time 5 -H 'Content-Type: application/json' \
    -d '{"username":"admin","password":"test-admin-secret"}' http://127.0.0.1:18080/api/admin/authorize \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["access_token"])')"
  curl -fsS --max-time 5 -H "Authorization: Bearer $token" http://127.0.0.1:18080/api/admin/stats.json >/dev/null
  opts=()
  if [ "$mode" = 2 ]; then opts=(--mtls --tls-dir .); fi
  SSL_CERT_FILE="$tmp/ca.pem" SSR_PASS=test-host-secret "$client" -u test -a grpcs://127.0.0.1:19394 \
    --disable-tupd --disable-ping --disable-extra --online 1 --debug "${opts[@]}" >client.log 2>&1 &
  cpid=$!
  for _ in {1..15}; do
    kill -0 "$spid" && kill -0 "$cpid" || break
    if curl -fsS --max-time 3 http://127.0.0.1:18080/json/stats.json | grep -q '"online4":true'; then break; fi
    sleep 1
  done
  curl -fsS --max-time 3 http://127.0.0.1:18080/json/stats.json | grep -q '"online4":true' || {
    echo "gRPC reporting failed (grpc_tls=$mode)"; tail -n 20 server.log client.log; exit 1;
  }
  kill "$cpid" "$spid"
  wait "$cpid" || true
  wait "$spid"
  cpid='' spid=''
  if grep -Eq 'test-(admin|jwt|host)-secret' server.log client.log; then
    echo "Credential present in logs"; exit 1
  fi
  echo "grpc_tls=$mode reporting and JWT authentication OK"
done
