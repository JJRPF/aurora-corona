#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# grant-pane.sh PANE PATH: in the TEST VM's System Settings, replace the entry for PATH in a Privacy & Security pane
# (Privacy_ScreenCapture or Privacy_Accessibility) by clicking through QMP; the guest password is typed from the file, never shown.
# Coordinates are for the 1920x1080 guest screen with the small Settings window of the base image; check with screenshots.
here=$(cd "$(dirname "$0")" && pwd); R="$here/../.."; Q=$HOME/.local/share/reims-ctl/vms/macos/qmp.sock; PW=$HOME/.local/opt/reims/secret/guest-password
V="python3 -I $R/scripts/vmin.py $Q"; pane=$1; path=$2
"$R/scripts/guest.sh" ssh "open \"x-apple.systempreferences:com.apple.preference.security?$pane\""; sleep 3
$V click 960 340; $V click 877 372; sleep 2; $V type "@$PW"; $V key ret; sleep 3          # remove the old entry (asks for the password)
$V click 853 353; sleep 2; $V shot ${SHOT:-/dev/null} 2>/dev/null
$V key meta_l+shift_l+g; sleep 2; $V type "$path"; sleep 1; $V key meta_l+a; sleep 1; $V type "$path"; sleep 2; $V key ret; sleep 2; $V key ret; sleep 3
