#!/usr/bin/env bash
# Generates the self-signed TLS identity the app serves HTTPS with.
#
# Output (git-ignored, bundled into the app by project.yml):
#   Generated/server.p12   key + cert, password "doublerobot" (the app hard-codes it)
#   Generated/server.cer   DER cert, served at http://<ipad>:8080/cert for manual trust
#   Generated/server.pem   PEM cert
#   Generated/server.key   PEM private key
#
# EC P-256, 825 days (Apple's maximum for TLS server certs), serverAuth EKU, SAN with
# localhost, double-robot.local, 127.0.0.1, ::1, this Mac's IPv4 addresses (for the simulator)
# and any extra IPs in CERT_IPS (comma-separated, e.g. the iPad's DHCP reservation).
#
# The .p12 uses PBE-SHA1-3DES + SHA-1 MAC, because SecPKCS12Import rejects the
# AES/PBKDF2 default of OpenSSL 3+.
#
# Idempotent: does nothing if Generated/server.p12 exists. FORCE=1 regenerates.
set -euo pipefail

P12_PASSWORD="doublerobot"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Generated"
OPENSSL="${OPENSSL:-openssl}"

if [[ -f "$OUT/server.p12" && "${FORCE:-0}" != "1" ]]; then
    echo "gen-cert: $OUT/server.p12 exists (FORCE=1 to regenerate)"
    exit 0
fi

mkdir -p "$OUT"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

san="DNS:localhost,DNS:double-robot.local,IP:127.0.0.1,IP:::1"
local_ips="$(ifconfig 2>/dev/null | awk '$1 == "inet" && $2 !~ /^127\./ { print $2 }' | sort -u || true)"
extra_ips="${CERT_IPS:-}"
for ip in $local_ips ${extra_ips//,/ }; do
    if [[ ",$san," != *",IP:$ip,"* ]]; then san="$san,IP:$ip"; fi
done

"$OPENSSL" genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$tmp/server.key" 2>/dev/null
"$OPENSSL" req -x509 -new -key "$tmp/server.key" -out "$tmp/server.pem" -days 825 -sha256 \
    -subj "/CN=Double Robot" \
    -addext "subjectAltName=$san" \
    -addext "extendedKeyUsage=serverAuth" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "basicConstraints=critical,CA:FALSE"
"$OPENSSL" pkcs12 -export -inkey "$tmp/server.key" -in "$tmp/server.pem" \
    -name "Double Robot" -out "$tmp/server.p12" -passout "pass:$P12_PASSWORD" \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
"$OPENSSL" x509 -in "$tmp/server.pem" -outform der -out "$tmp/server.cer"

chmod 600 "$tmp/server.key"
mv "$tmp/server.key" "$tmp/server.pem" "$tmp/server.p12" "$tmp/server.cer" "$OUT/"
echo "gen-cert: wrote $OUT/server.p12 (SAN: $san)"
