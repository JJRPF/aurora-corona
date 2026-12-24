#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# run-agent.sh NAME ARGS...: runs /tmp/NAME in the guest's GUI session as a throwaway LaunchAgent (so macOS's privacy checks
# see the program itself, not sshd), waits for it to finish, prints its output. Run from the host.
here=$(cd "$(dirname "$0")" && pwd); G="$here/../../scripts/guest.sh"; N=$1; shift
args=""; for a in "$@"; do args="$args<string>$a</string>"; done
"$G" ssh "L=corona.test.$N$TAG; P=\$HOME/Library/LaunchAgents/\$L.plist; mkdir -p \$HOME/Library/LaunchAgents; launchctl bootout gui/\$(id -u)/\$L 2>/dev/null
cat > \$P <<PL
<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict><key>Label</key><string>\$L</string><key>ProgramArguments</key><array><string>/tmp/$N</string>$args</array>
<key>StandardOutPath</key><string>/tmp/$N$TAG.out</string><key>StandardErrorPath</key><string>/tmp/$N$TAG.out</string><key>RunAtLoad</key><true/></dict></plist>
PL
rm -f /tmp/$N$TAG.out; launchctl bootstrap gui/\$(id -u) \$P; sleep 2; for i in \$(seq 1 600); do launchctl print gui/\$(id -u)/\$L 2>/dev/null | grep -q \"state = running\" || break; sleep 0.5; done; cat /tmp/$N$TAG.out; launchctl bootout gui/\$(id -u)/\$L 2>/dev/null; rm -f \$P"
