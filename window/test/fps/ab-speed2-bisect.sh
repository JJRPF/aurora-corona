#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
export ARMS="srgb_only nosplit_only scoped_only trust_only rt_off"
exec "$(dirname "$0")/ab-speed2.sh" "$@"
