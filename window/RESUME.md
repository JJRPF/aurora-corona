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
