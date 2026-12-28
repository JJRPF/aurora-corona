-- SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
-- Test config for the headless Hyprland used by window/test/run-headless.sh.
-- Same look-and-feel, input and window rules as the user's Omarchy session (read from ~/.config/hypr and the
-- Omarchy package), but NO autostart, NO bindings, NO shell, and a virtual monitor instead of real ones.
local home = os.getenv("HOME")
local omarchy = os.getenv("OMARCHY_PATH") or "/usr/share/omarchy"
package.path = home .. "/.local/state/?.lua;" .. home .. "/.config/?.lua;" .. omarchy .. "/?.lua;" .. package.path

require("default.hypr.helpers")
hl.monitor({ output = "HEADLESS-1", mode = "1920x1080@60", position = "0x0", scale = 1 })
require("default.hypr.looknfeel")     -- dwindle, gaps_in 5, gaps_out 10, border 2, animations
require("default.hypr.windows")       -- Omarchy's window rules
require("hypr.looknfeel")             -- the user's own overrides
hl.config({ xwayland = { enabled = false } }) -- never clobber host /tmp/.X11-unix/X0
