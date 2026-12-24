#!/bin/bash
# guest.sh: ssh/scp to the test VM with the password from a mode-600 file (never printed).
# usage: guest.sh ssh CMD...   |   guest.sh scp SRC... DEST   (DEST like :path means in the guest)
PW=${REIMS_PW_FILE:-$HOME/.local/opt/reims/secret/guest-password}; U=testtesttest
d=$(mktemp -d); printf '#!/bin/sh\ncat %s\n' "$PW" > $d/ap; chmod 700 $d/ap
export SSH_ASKPASS=$d/ap SSH_ASKPASS_REQUIRE=force
O="-o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
m=$1; shift
if [ "$m" = ssh ]; then ssh $O -p 2222 $U@127.0.0.1 "$@"; r=$?
else args=(); for a in "$@"; do case $a in :*) args+=("$U@127.0.0.1$a");; *) args+=("$a");; esac; done; scp $O -P 2222 "${args[@]}"; r=$?; fi
rm -rf $d; exit $r
