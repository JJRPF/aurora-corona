#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# 2-arm 3K (2880x1800@120 scale 2) wrapper for ab-track5-mrt.sh.
exec "$(dirname "$0")/ab-track5-mrt.sh" --mode 3k "$@"
