#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# deploy.sh NAME: copy window/agent/out/NAME to the guest as /tmp/NAME and sign it with the guest's self-signed identity
# (made by make-signing-identity.sh) and a fixed identifier, so macOS privacy grants survive a rebuild.
here=$(cd "$(dirname "$0")" && pwd); G="$here/../../scripts/guest.sh"; N=${1:?name}
"$G" scp "$here/out/$N" :/tmp/$N && "$G" ssh "security unlock-keychain -p corona corona-dev.keychain; H=\$(security find-identity corona-dev.keychain | awk '/corona-dev/{print \$2; exit}'); codesign -f -s \$H -i corona.$N --keychain ~/Library/Keychains/corona-dev.keychain-db /tmp/$N 2>&1 | tail -1; codesign -dr - /tmp/$N 2>&1 | tail -1"
