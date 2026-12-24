# Resume file for GH-7 (written before the GH-5 kernel reboots; /tmp is cleared by a reboot)

State when written:
- PR #6 (GH-4) is open and not merged, results in tests/reims/NOTES.md. The VM `macos` (macOS 27.2.1, local account
  `testtesttest`, password in ~/.local/opt/reims/secret/guest-password, mode 600) is stopped. Never leave it running.
- This branch (GH-7-OneWindow) was cut from GH-4-ReimsOnAurora and has its scripts (merge GH-4 into it again if GH-4 moved).
- Issue #7 has the plan, prior art (WSML, x86-64 only, no licence: facts only, no code), and a question for the user.

Tools (the shell loses its environment on reboot):
- reims-ctl: `ls ~/.local/opt/reims/pkg/*/bin/reims-ctl`; start with `reims-ctl start macos --headless`.
- Guest over SSH on 127.0.0.1:2222, user testtesttest, password from the file via SSH_ASKPASS (see the `g()` function in
  scripts/reims-load-test.sh). Guest shutdown: `sudo -S shutdown -h now` over SSH, then `reims-ctl stop macos`.
- Pointer and keyboard: scripts/vmin.py <qmp.sock> click|drag|key|type|shot; screenshots: `shot FILE.png`.
  The login window needs the password typed (click 960 940, type @file, Return).
- Host test web server for the guest: scripts/reims-report-server.py LOG ROOT (guest reaches it as 10.0.2.2:8099).
- Before every VM start: `free -g` >= 10 GB available, no fio or benchmark running. 8 GB and 4 CPUs.
- Passwordless sudo is allowed, narrowly, and every use is listed in the report. No reboot by me.

Step 3 order (Endgame comment on #1): (1) one window, read-only; (2) input and focus; (3) resizing from Hyprland;
(4) popups and menus. Public macOS APIs only (CGWindowList, ScreenCaptureKit, Accessibility), no Apple code,
no decompiled listings. In this test VM only: grant Screen Recording and Accessibility; keep SIP on. Test in a nested or
headless Hyprland (never the real session; never touch its lock) with the user's Omarchy tiling settings.
No Command Line Tools in the guest (no compiler): a guest agent must be JXA/AppleScript/shell or a binary built
elsewhere without Apple SDK files; check what is possible first.

Open items from GH-4 worth a look when there is time: WebGL page starves beside a compute job (NOTES.md round 2).
Do not merge anything. Nothing is posted in other people's repositories.

## Update after the host side (2026-12-24, no VM used)
- window/DESIGN.md: the design. window/agent/build.sh: guest binary built on Linux with no SDK (hello builds; whether
  macOS runs it is the FIRST thing to test once the VM may start again: copy window/agent/out/hello to the guest by scp, run it).
- window/host/{corona-win,fake-guest}.c + window/proto.h, window/test/run-headless.sh: works in a headless Hyprland with
  the Omarchy tiling; results and known gaps in window/test/README.md.
- Next, in order: (1) run hello in the guest; (2) JXA window list + screencapture -l (rung 0); (3) C agent with
  SCStream and AX; (4) popups on the host; (5) input.

## Where I stopped (2026-12-24, for the kernel reboot) - UNFINISHED, not tested
Written but only COMPILED, never run: protocol v2 in window/proto.h (damage rects, title, focus, pointer, key, popup,
close), host client window/host/corona-win.c rewritten (shadow copy + up to 4 shm buffers, damage, xdg_popup with grab,
seat pointer/keyboard to guest, close, popup_done, guest vanishing, stats fps/latency, CORONA_FIT=clip|scale, default clip:
content stays 1:1, cropped when the tile is smaller, empty when larger, never squashed), window/host/fake-guest.c
(rewritten for it: mode=die, fps=, popup on click), window/host/inject.c (virtual pointer test driver, my own
test/virtual-pointer.xml: opcode order from memory, check that clicks arrive).
Next: (1) rewrite window/test/run-headless.sh for these scenarios (tile+resize, titles, move/click -> popup -> click outside
-> popup_done, keys via hyprctl dispatch send_shortcut/send_key_state (signature not checked), host close with
hl.dsp.window.close(), mode=die then reconnect, clip vs scale screenshots, stats lines); run, fix, commit evidence;
(2) fix two misleading-indentation warnings in fake-guest.c; (3) guest helper source: window/agent/winlist.c (CG window list
via dlsym, C API only) and winstream.c (ScreenCaptureKit through the objc runtime and hand-built blocks), built with
agent/build.sh; cannot be run until the VM may start.
The old window/test/run-headless.sh and README results describe the OLD protocol and will not work with the new binaries.

## Update after the VM session (2026-12-24)
Done in the VM: hello runs; winlist works; winstream streamed a real Safari window to corona-win in the headless Hyprland (evidence in
window/test/evidence/, notes in window/agent/README.md including the three macOS privacy traps: responsible process, grant tied to cdhash,
Local Network blocking 10.0.2.2 from a LaunchAgent -> use `scripts/guest.sh tunnel 7077`).
How to repeat: window/test/hl.sh start; scripts/guest.sh tunnel 7077 (background); copy window/agent/out/winstream to the guest /tmp (grant it Screen
Recording again if rebuilt); window/agent/run-agent.sh winstream Safari fps=15 secs=20 host=127.0.0.1.
Still untested: the v2 host features against the fake guest (run-headless.sh is for the old protocol), input, resize, popups.
The guest is logged in at the desktop; Settings windows are open there. VM was shut down at the end of this session.

## Where things stand (steps 1 to 4 of the launcher's list; all with the real guest)

Done and pushed, with evidence in window/test/evidence/:
1. Resize: three tiles (Linux terminal, real Safari, real TextEdit). AX resize round trip 100 to 220 ms. The guest screen caps a
   window's height (1050 with the Dock hidden, tile wants 1056); the tile letterboxes or clips as chosen (CORONA_FIT).
2. Input: click, scroll, typing from the host into the real window; focus follows Hyprland (the agent raises the window).
   Ctrl and Super are passed 1:1 (Super is Command), not remapped.
3. Speed (window/test/evidence/speed-sck.txt). CGWindowListCreateImage: about 5.6 fps at 1896x1050, 160 ms per grab.
   ScreenCaptureKit with one stream per window: only 8.5 to 10 fps, even when not reading pixels (the lock of the pixel buffer
   takes 90 to 130 ms). ScreenCaptureKit with ONE whole-display stream, cropped per window in the callback (`sck=display`):
   58 fps delivered inside macOS for an animated Safari page, and the HOST confirms it: corona-win received 58.0 and committed 58.0 fps
   for 60 s (evidence/host-stats-animation-page-60s.txt), delivery 12 ms, input to frame 40 to 75 ms (was 200 to 500).
   CORRECTION (checked on the Linux side, no fps cap): that is for a page where little changes. A page where EVERY pixel changes
   (window/test/web/full.html, 1896x1050) reaches only 19.5 fps received and committed on the host, 154 MB/s, delivery 30 to 40 ms
   (evidence/host-stats-full-change-page-60s.txt). The limit is inside the guest: ScreenCaptureKit delivers about 20 frames/s and the
   pixel-buffer lock/copy in its callback takes about 50 ms (evidence/guest-perf-full-change-page-60s.txt). The host drops nothing.
   So: 58 fps for mostly static or small-change content, about 20 fps when the whole window changes.
   Costs: windows must sit unoccluded on the guest screen (each in its own slot, as before), 70 MB/s on loopback at full motion.
   Caveat: the 30 fps goal is met for the animated test page at 941x521 and 1896x1050; a page that changes everywhere is
   bounded by the copy and by the host's wl_shm upload, not measured separately.
4. Popups, close, quit (window/test/evidence/step4-*.txt, popup-*.png): menus and popovers of a streamed app (same process,
   layer above 0) become xdg_popup with the parent's offset; the shadow is trimmed to the AXMenu frame (hit test at the
   window's centre, then AXParent up to AXMenu); submenus become popups of the menu and may leave the parent's tile. Clicking outside
   makes the compositor dismiss them: the host sends POPUP_DONE and the agent presses Escape. A menu that closes in the guest
   (Escape typed there) sends WIN_REMOVE and the host destroys the popup. Host close (Hyprland's close) presses the window's
   AXCloseButton; the window disappears from the guest list and the agent sends WIN_REMOVE. Cmd+Q typed on the host quits the
   app, its windows vanish and are removed; the agent exits when every streamed window is gone.
   Not done: menu bar menus (outside every window: no tile to click), tooltips, windows that appear later as new toplevels,
   rounded-corner transparency of menus (the capture shows the desktop behind the corners), a save sheet on close.
   Pitfall found: raising the window on a focus event closes an open menu, so focus events are ignored while a popup is open.

Guest facts needed again: keep `caffeinate -d -i -u` running (display sleep stops capture and AX), unlock from the password file,
the Dock auto-hides (defaults write com.apple.dock autohide -bool true), the agent is signed as identifier corona.winstream with the
self-signed corona-dev identity so the Screen Recording and Accessibility grants survive rebuilds. `printf` in the agent flushes
on every call (output is read from a file). Tests: window/test/run-headless.sh DIR (fake guest, 0 failures); with the real guest:
window/agent/run-agent.sh winstream "#WINDOWID" ... sck=display fps=60 secs=N host=127.0.0.1 with `scripts/guest.sh tunnel 7077`
and `window/test/hl.sh start` on the host.

## Steps 2 to 4 finished (2026-12-24, launcher's second list), all with the real guest

- `scripts/corona open APP [--clipboard]` (evidence/corona-open-*.txt, *.png): checks memory (10 GB) and starts the VM if needed, logs in the
  console user from the password file, installs the signed helper at /private/tmp/winstream (the permission grants are for that path) and ONE
  LaunchAgent (`corona.agent`, arguments from `~/.corona/args`), opens the reverse tunnel, starts corona-win in the current Wayland session and
  `open -a APP`. Windows of the app become tiles; Cmd+N makes a new tile, Cmd+W removes one and the other grows back; closing the last one
  ends the helper and the command, which stops only what it started (by pid). The VM stays up; `corona stop` shuts it down.
  Save sheet: TextEdit's "keep this document" sheet appears inside its tile and its buttons work (evidence/corona-open-save-sheet-inside-tile.png).
  Known gaps: macOS banners ("winstream can run in the background") still show up in tiles under them; the helper is not run at login;
  the CLI assumes the test VM's user and paths (REIMS_CTL, CORONA_QMP, REIMS_PW_FILE override some).
- Clipboard (evidence/clipboard-test.txt): plain text both ways, only with `--clipboard`; nothing is logged, not even the length.
  Not done: images, files, rich text, and no check that the text came from a user action (macOS may start asking for paste permission).
- Fixed-size apps: Calculator floats at 230x408 (evidence/fixed-size-calculator-floats.png). Rounded corners are transparent
  (the helper masks them with the radius it knows, 16 pt by default; windows with another radius show a thin rim).

## Launcher's findings (round 3), what was wrong and what changed

1. Cold start failed with OS_REASON_CODESIGNING. Real cause (guest log: amfid "adhoc signed or signed by an unknown certificate chain",
   kernel "Launch Constraint Violation", syspolicyd "GK evaluateScanResult" for the same path): the FIRST launch of a new file by launchd is
   refused; the same file started once by hand, or a second kickstart, runs fine. /private/tmp is empty after every guest boot, so every cold
   start hit it. Not a bad signature (`codesign -v` was valid). Now: the signed master copy lives in ~/.corona (survives boots, verified with
   `codesign -v`); /private/tmp/winstream (the path the permission grants are for) is refilled from it only when missing or different, via a
   temporary name + verify + rename; a new file is started once by hand; the start is retried (twice at most) if launchd still refuses.
   `corona open` now reports a helper that never showed a window as an ERROR with launchd's reason and the helper's own log, and the log
   is emptied before each start, so old lines are never shown. Also: a start-up window (Safari's small first window, no accessibility element
   yet) is no longer taken for the app's window, and in app mode the helper waits (4 s after something was shown, 60 s before) for the next window
   before it ends; both were found by the cold test (1 failure in 3, then 0 in 3, evidence/corona-e2e-run*.txt).
2. Safari floated: the fixed-size probe only tried to grow the window, and a window already as big as the screen cannot grow. Now a window is
   fixed only if it refuses to grow AND to shrink.
3. (Launcher's correction: not a bug.) Still covered by the test, and the cleanup is now stronger: every wait is interruptible, the tunnel
   runs in its own process group that is killed as a whole (the old code killed the script and left its ssh child, which kept the guest's
   port 7077; one such orphan from the old version was found on the host and stopped by pid), cleanup also runs on EXIT, also during start-up.
4. Banners: the helper closes the banners itself (the Notification Center exposes each banner's "Close" action through the accessibility
   API; a button search finds nothing); 20 were closed in one pass. The test VM is put into Do Not Disturb (defaults, reapplied by `corona open`
   when missing); I could not tell from a single try whether that alone would have prevented them. Per-window or per-app capture filters
   stay out: they halve the speed (measured before).
5. The VM is started with the real user runtime dir and bus (`XDG_RUNTIME_DIR=/run/user/UID`), also when the caller sits in a nested session.
   (In the nested test session this was checked only in the sense that no warning is printed; I did not inspect the systemd scope.)
New: window/test/corona-e2e.sh cold|warm APP [second] OUT (VM off or warm; tiled within a limit; Cmd+N second tile; SIGINT; nothing left:
no tiles, no host client on the port, no tunnel, no helper in the guest). Results in evidence/corona-e2e*.txt.

Speed, round 3 (evidence/speed-where-the-time-goes.txt): for the page that changes everywhere, the cap is the pixel-buffer lock inside
ScreenCaptureKit's callback (34 of 36 ms), about 200 MB/s through the virtual GPU. Three worker threads do not help (each lock takes 2.2 x
longer), sending nothing gives the same 25 fps, and the tunnel keeps up without drops. So no shared-memory path was built. The helper
keeps `workers=N` (default 1) and `nosend=1` for measuring.

## Round 4: scale 2 (the user's laptop screen is 3024x1964 at scale 2, 1512x982 logical)
- Seen first: with the guest at scale 1 and the 1512x982 host tile, buffers were attached 1:1 in points, so a scale-2 compositor upscaled them: blurry.
- Now: the helper switches the guest display to the HiDPI mode of the host's logical size (`display=WxH@S`, public CoreGraphics:
  CGDisplayCopyAllDisplayModes with the "show duplicate low-resolution modes" option, CGConfigureDisplayWithDisplayMode, for this login session
  only), captures at pixel size (SCStreamConfiguration width/height = points x scale) and sends frames in pixels with `scale` in the frame header
  (`cw_win_frame.scale`, `cw_win_add.scale_milli`); sizes, positions, popups, pointer and configure stay in points. The host uses
  wp_viewport (source in buffer pixels, destination in points), popups use wl_surface.set_buffer_scale, so every buffer pixel lands on a device pixel
  when the output scale equals the guest's. `scripts/corona` reads the focused monitor with `hyprctl monitors -j` (read-only); `scale=1|2` overrides.
- The VM needs a display of the screen's pixel size: `reims-ctl set macos --resolution 3024x1964` (macOS offers the HiDPI mode from 2880 pixels wide).
- Test: `HL_MODE=3024x1964@120 HL_SCALE=2 window/test/hl.sh start` gives the nested output at scale 2; corona-e2e.sh passes it through and checks
  that the guest reports scale 2. Results: evidence/corona-e2e-scale2.txt (cold 3, warm 3, scale 1 once) and corona-e2e-scale2-final-build.txt.
- Checked at scale 2 by screenshot: sharp text, pointer click lands on the right icon, the Safari tab-group popup opens under the pointer, a second
  tile after Cmd+N and its resize, Calculator (fixed size) floats at 230x408 points and is sharp.
- Menu bar: CW_MENU (host to guest), F10 or middle-click on the top 48 points of a tile, the helper presses the app's menu bar item 1 through
  AXMenuBar/AXPress; the menu is then one more popup. Left/Right move to the next menu: the popup of the next menu has another size, a popup cannot be
  resized, so the helper closes it and opens a new one when the size of its window changes.
- Tried and dropped: a QEMU host forward (guest helper listens, host client connects, no ssh) instead of the reverse ssh tunnel. Raw guest to host
  through the user-mode network is 190 MB/s, the same as ssh, so it gained nothing (evidence/speed-scale-2.txt). The helper cannot connect to 10.0.2.2
  at all (macOS "No route to host", local network privacy), which is why the tunnel exists.


## Round 5: latency, full screen, dragging, helper windows (from the user's first try on the real screen)
- Host (`corona-win.c`): TCP_NODELAY, one write per message, pointer motion coalesced, CW_ACK after each frame, fullscreen from the configure states and from
  CW_FULLSCREEN (`xdg_toplevel_set_fullscreen`), CW_MOVE (`xdg_toplevel_move` with the last button serial), p50/p95 input-to-frame, and a seat fix: the
  wl_pointer is released and requested again when the seat loses and regains the pointer capability (`inject pointer hold` keeps one in the test session).
- Guest (`winstream.c`): TCP_NODELAY, at most one frame in flight (`inflight=N`), input served between 256 KB chunks of a frame write (other replies wait until the
  frame is out: sending them in the middle corrupted the stream), AXFullScreen put back and reported, drag detection (the window left its slot while the
  button is down in the title area: mouse up, window back, CW_MOVE), out-of-slot windows put back, Cmd+W if no close button, and only windows with
  AXStandardWindow / AXDialog / AXSystemDialog / AXFloatingWindow become tiles (others are ignored if inside the tile, popups if outside; logged with role, subrole, layer, size).
- Measured: window/test/evidence/latency-before-after.txt (the 40 ms is gone; typing and scrolling are limited by the guest readback and frame size).
- e2e: Safari checks suggestions and tab preview. Warm Safari, Notes, TextEdit, System Settings pass at scale 2.
- Not done: tearing a tab off, zoom (double click on the title), the auto-hiding bar (#10), the no-copy work.

## Round 6: full-screen strip, panels, bar (issue #10)
- Full screen: `scripts/corona open` asks for a guest display 30 points taller than the host screen (the guest menu bar takes the top 30 points), so a window as tall as the tile fits: 1512x982 in a 1512x982 tile (before: 952, a strip of desktop).
- Floating panels (layer 3, AXFloatingWindow: TextEdit Fonts) are tiles of their own now; a page's drop-down list and Safari's share popover are popups at the right place; tab tear-off makes a new tile (checked by hand). Tooltips: none appeared.
- The bar (`window/host/bar.inc`, `CW_MENUS` from the guest): drawn by the host as a wl_subsurface with cairo/pango, theme colours from the current Omarchy theme's colors.toml, font from `omarchy font current`.
  A click on a menu name sends CW_MENU (item i + 1), the real menu opens as a popup. Float/tile runs `hyprctl dispatch 'hl.dsp.window.float({ action = "toggle" })'` (override: CORONA_FLOAT_CMD).
  The layout changes with the tile's size, so a click within 300-600 ms of a resize is ignored (it could hit a button that moved; a stale layout once closed a window in testing).
  Idle frame rate with the bar shown and hidden is the same (4 fps, 2 kB/s of empty frames).
- Not done: `bar=always` over the window instead of its own space; the app menus' right-to-left/overflow when the tile is narrow; keyboard use of the bar.
- Latency idea (sourceRect / dirty rectangles): not tried. The guest captures the whole display and the lock costs scale with the captured surface; a crop would only help tiles much smaller than the display, not a full-size Safari tile, which is where typing is slow.

## Round 7: an app with no window we can show
- Reported: `corona open Safari` said "no window found" four times after Safari had started with a small first window, until killall. The guest looked for windows bigger than 100 points only. Now after 12 s the helper also accepts a small real window (accessibility subrole standard/dialog/panel), and `scripts/corona open` asks the app to open one (`open -a`, as the Dock does) and restarts the helper once before it gives an error that says what to do. It never quits an app. Not reproduced exactly (a tiny first window could not be made without killing/automation); e2e `E2E_NOWINDOW=1` runs an app with all its windows closed (TextEdit: passes, tile after 32 s).
- bar=always with its own space: tried, reverted (see README).
