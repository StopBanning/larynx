#!/bin/zsh
# Once per Mac: creates a free self-signed code-signing certificate, "Larynx Local Signing", in your login keychain,
# so every rebuild of Larynx carries the same signature and macOS keeps its permissions (microphone, Accessibility,
# Input Monitoring) across updates. install.sh runs it before the first build. Without it each build is signed ad
# hoc, macOS sees a new app every time, and Larynx stops hearing its key until you add it again in System Settings.
#
# No program is allowed to use the certificate's key without asking: each build, macOS asks for your Mac's password
# to let codesign use it. That keeps another program on this Mac from quietly signing itself as Larynx and taking
# over its permissions. (Clicking "Always Allow" skips the question from then on, and gives up that protection.)
#
# LARYNX_KEYCHAIN (tests and CI only) puts it in that keychain file instead, and LARYNX_KEYCHAIN_PASSWORD lets
# codesign use it there without asking.
set -euo pipefail
NAME="Larynx Local Signing"
KC="${LARYNX_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
if security find-certificate -c "$NAME" "$KC" >/dev/null 2>&1; then echo "Already set up: $NAME"; exit 0; fi
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cert.cnf" 2>/dev/null
# The passphrase only protects the file for the moment it takes to import it; the file is deleted right after.
pass=$(/usr/bin/openssl rand -hex 16)
# macOS's own OpenSSL (LibreSSL), on every Mac: its .p12 uses the older encryption that security import reads.
# A newer OpenSSL from Homebrew earlier in PATH writes one macOS may import without its key.
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/cert.p12" -passout "pass:$pass"
if [[ -n "${LARYNX_KEYCHAIN:-}" && -n "${LARYNX_KEYCHAIN_PASSWORD:-}" ]]; then
  # A test keychain: codesign may use the key without asking, since no one is there to answer.
  security import "$TMP/cert.p12" -k "$KC" -P "$pass" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple: -s -k "$LARYNX_KEYCHAIN_PASSWORD" "$KC" >/dev/null
else
  # No -T: no program may use the key without asking (see the top of this file).
  security import "$TMP/cert.p12" -k "$KC" -P "$pass" >/dev/null
fi
echo "Created $NAME."
