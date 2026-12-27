#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# 4-arm 3K tier wrapper for ab-passhoist-halfhold.sh (fits within 15-min corona test timeout).
exec env ARMS="3k_baseline 3k_passhoist 3k_halfhold 3k_combined" "$(dirname "$0")/ab-passhoist-halfhold.sh" "$@"
