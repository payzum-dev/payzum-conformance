#!/usr/bin/env bash
# Generate the test-only CA and server certificate for the conformance server.
#
# These certificates exist so the SDKs can be exercised over real TLS without
# relaxing their "https:// only" rule.
#
# The CA carries name constraints for localhost/127.0.0.1 only. That makes the
# private key harmless if it leaks: it cannot impersonate any real host, so it
# cannot be used to MITM a production API even by someone who trusts this CA by
# accident. Never install ca.crt in a system trust store; the runners use an
# isolated cert pool.
set -euo pipefail
cd "$(dirname "$0")"

# server.key is gitignored, so a fresh clone has the certificates but not the
# key the server needs. Checking only the .crt files would report "already
# exist" and leave the server unable to start; the pair is regenerated instead.
if [ -f ca.crt ] && [ -f server.crt ] && [ -f server.key ] && [ "${1:-}" != "--force" ]; then
  echo "certs already exist; pass --force to regenerate"
  exit 0
fi

openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
  -keyout ca.key -out ca.crt \
  -subj "/C=US/O=Payzum Conformance/CN=Payzum Conformance Test CA" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -addext "nameConstraints=critical,permitted;DNS:localhost,permitted;DNS:conformance,permitted;IP:127.0.0.1/255.255.255.255,permitted;IP:0.0.0.0/255.255.255.255"

openssl req -newkey rsa:2048 -sha256 -nodes \
  -keyout server.key -out server.csr \
  -subj "/C=US/O=Payzum Conformance/CN=conformance"

cat > server.ext <<'EOF'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:localhost,DNS:conformance,IP:127.0.0.1
EOF

openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
  -out server.crt -days 3650 -sha256 -extfile server.ext

rm -f server.csr server.ext
echo "wrote ca.crt, server.crt, server.key (test-only; see the warning above)"
