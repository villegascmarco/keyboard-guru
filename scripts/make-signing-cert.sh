#!/bin/zsh
# One-time setup: creates the self-signed certificate every release is signed with
# and adds it to the login keychain. Keep using the same one: macOS ties the
# Accessibility and Screen Recording permissions to it, so a new certificate makes
# users grant them again.
#
# Writes <out-dir>/KeyboardGuru-signing.p12 (for the CI secret). Keep a private
# backup of it; it is the only copy outside your keychain.
set -euo pipefail

NAME="Keyboard Guru Self-Signed"
OUT=${1:?usage: make-signing-cert.sh <out-dir>}
mkdir -p "$OUT"

if security find-certificate -c "$NAME" >/dev/null 2>&1; then
    echo "'$NAME' is already in your keychain; not creating another." >&2
    exit 1
fi

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null

PASS=$(/usr/bin/openssl rand -base64 18)
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -name "$NAME" -passout "pass:$PASS" -out "$OUT/KeyboardGuru-signing.p12"

security import "$OUT/KeyboardGuru-signing.p12" -k ~/Library/Keychains/login.keychain-db \
    -P "$PASS" -T /usr/bin/codesign

echo "Created '$NAME' (valid 10 years)."
echo "p12:      $OUT/KeyboardGuru-signing.p12"
echo "password: $PASS"
