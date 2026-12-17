#!/usr/bin/env bash
# One-time setup: creates a self-signed "Glide Local Signing" code-signing certificate in your
# login Keychain. build-app.sh then signs with it, so the app keeps the same identity across
# rebuilds and macOS keeps its Accessibility / Screen Recording / Microphone grants.
# The private key never leaves your Keychain. No password or trust change is needed.
set -euo pipefail
NAME="Glide Local Signing"
if security find-identity -p codesigning | grep -q "\"$NAME\""; then
  echo "\"$NAME\" already exists."; exit 0
fi
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
cat > "$W/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$W/key.pem" -out "$W/cert.pem" -days 3650 -config "$W/cert.cnf" 2>/dev/null
PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$W/key.pem" -in "$W/cert.pem" -name "$NAME" -out "$W/id.p12" -passout "pass:$PASS"
security import "$W/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$PASS" -T /usr/bin/codesign
echo "Created \"$NAME\". Run ./scripts/build-app.sh, then grant permissions once more; they'll stick from now on."
