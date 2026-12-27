#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# 4-arm 1440p tier wrapper for ab-passhoist-halfhold.sh (fits within 15-min corona test timeout).
exec env ARMS="1440_baseline 1440_passhoist 1440_halfhold 1440_combined" "$(dirname "$0")/ab-passhoist-halfhold.sh" "$@"
