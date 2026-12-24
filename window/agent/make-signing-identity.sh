#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Creates a self-signed code signing identity in a dedicated keychain in the GUEST (throwaway password, test VM only), so
# that a rebuilt helper keeps its privacy grants (the requirement is then "this identifier + this certificate", not a hash).
# Run from the host: window/agent/make-signing-identity.sh
here=$(cd "$(dirname "$0")" && pwd); "$here/../../scripts/guest.sh" ssh 'set -e; cd /tmp; K=$HOME/Library/Keychains/corona-dev.keychain-db
[ -f $K ] && { echo identity exists; security find-identity -p codesigning corona-dev.keychain-db | head -3; exit 0; }
cat > /tmp/cs.cnf <<CNF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=corona-dev
[ext]
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
basicConstraints=critical,CA:false
CNF
openssl req -x509 -newkey rsa:2048 -nodes -keyout /tmp/cs.key -out /tmp/cs.crt -days 3650 -config /tmp/cs.cnf 2>/dev/null
openssl pkcs12 -export -inkey /tmp/cs.key -in /tmp/cs.crt -out /tmp/cs.p12 -passout pass:corona 2>/dev/null
security create-keychain -p corona corona-dev.keychain; security unlock-keychain -p corona corona-dev.keychain; security set-keychain-settings corona-dev.keychain
security import /tmp/cs.p12 -k corona-dev.keychain -P corona -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k corona corona-dev.keychain >/dev/null 2>&1 || true
security list-keychains -d user -s corona-dev.keychain $(security list-keychains -d user | tr -d "\"")
rm -f /tmp/cs.key /tmp/cs.crt /tmp/cs.p12 /tmp/cs.cnf
security find-identity -p codesigning corona-dev.keychain | head -3'
