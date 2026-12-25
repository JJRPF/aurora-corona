#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# guest.sh: ssh/scp to the test VM with the password from a mode-600 file (never printed).
# CORONA_SSH_PORT picks the VM (default 2222: the VM called macos; the no-copy copy VM listens on 2223).
# usage: guest.sh tunnel PORT   (reverse tunnel: guest 127.0.0.1:PORT -> host 127.0.0.1:PORT, stays in the foreground;
#                                opt-in CORONA_DIRECT_TCP=1 in scripts/corona skips this and uses QEMU slirp 10.0.2.2:PORT -> host 127.0.0.1:PORT)
#        guest.sh ssh CMD...   |   guest.sh scp SRC... DEST   (DEST like :path means in the guest)
PW=${REIMS_PW_FILE:-$HOME/.local/opt/reims/secret/guest-password}; U=testtesttest
d=$(mktemp -d); printf '#!/bin/sh\ncat %s\n' "$PW" > $d/ap; chmod 700 $d/ap
trap 'rm -rf $d' EXIT INT TERM
export SSH_ASKPASS=$d/ap SSH_ASKPASS_REQUIRE=force
O="$CORONA_SSH_OPTS -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
m=$1; shift
if [ "$m" = tunnel ]; then ssh $O -N -o ExitOnForwardFailure=yes -p ${CORONA_SSH_PORT:-2222} -R "$1:127.0.0.1:$1" $U@127.0.0.1; r=$?
elif [ "$m" = ssh ]; then ssh $O -p ${CORONA_SSH_PORT:-2222} $U@127.0.0.1 "$@"; r=$?
else args=(); for a in "$@"; do case $a in :*) args+=("$U@127.0.0.1$a");; *) args+=("$a");; esac; done; scp $O -P ${CORONA_SSH_PORT:-2222} "${args[@]}"; r=$?; fi
rm -rf $d; exit $r
