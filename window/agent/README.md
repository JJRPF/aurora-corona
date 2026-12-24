# Guest helper: first test results (2026-12-24, macOS 27.2.1 VM, kernel 7.3.0-1-92-ARCH)

Built on Linux with `build.sh` (clang + ld64.lld + our own libSystem stub): no Apple SDK, Xcode or Command Line Tools.
- `hello`: runs on macOS 27.2.1 (dyld accepts the hand-linked, linker-signed binary; CoreGraphics found at run time). **Proven.**
- `winlist` (window list with CGWindowListCopyWindowInfo, C only): works over ssh. Titles of other apps' windows are empty without the Screen Recording grant.
- `winstream OWNER|#ID [fps= host= port= secs=]`: finds a window, captures it with `CGWindowListCreateImage` (still present in macOS 27),
  sends WIN_ADD and damage-box frames (proto.h). **A real Safari window showed up as a tiled xdg_toplevel in the headless
  Hyprland** (`../test/evidence/real-safari-window-on-host.png`), with its title, content 1:1.
  Measured with a canvas animation at 15 fps requested: about 5 frames per second arrive, about 6 MB/s, 1042x762, each frame a big
  damage box (the page animates over most of its area). The capture call, not the network, is the likely limit (not separated yet).
  Delivery latency shows 61.9 s: guest and host clocks differ (guest uptime vs host), a clock-offset ping is needed; no latency number yet.

## What it took (the non-obvious parts)
1. **Screen Recording is attributed to the responsible process.** Started from ssh, macOS checks `sshd-keygen-wrapper` (not grantable, prompting denied).
   Started as a LaunchAgent in the GUI domain (`run-agent.sh`), the program itself is checked. A non-bundle binary never shows a prompt and never
   appears in the list on its own: it must be added in System Settings > Privacy & Security > Screen & System Audio Recording with "+" (password,
   then the file picker, Cmd+Shift+G for a path). Done for the test VM only.
2. **The grant is tied to the binary's hash.** Every rebuild (ad-hoc signature, new cdhash) loses it: remove the entry with "-" and add the new file.
   To fix for development: sign with a self-signed certificate made in the guest's keychain so the requirement is stable (not tried yet).
3. **Local Network privacy blocks 10.0.2.2 from a LaunchAgent** ("No route to host"), while ssh-started programs are exempt. No prompt appears for a
   non-bundle binary. Workaround used: a reverse ssh tunnel (`scripts/guest.sh tunnel 7077`) so the agent connects to the guest's own 127.0.0.1:7077.
4. Hyprland headless: the runtime dir path must be short (unix socket limit), see `../test/hl.sh`.

## Not done yet
Menu bar menus (outside every window), tooltips, drag and drop, rich clipboard types (images, files), several guest displays or Spaces,
windows on another Space, per-window capture without the other windows (see the filter finding below), a signed and notarised helper.

## Capture modes and arguments (winstream)
Normally run through `scripts/corona open APP`; by hand: `winstream (OWNER|#ID...|app=NAME|@ARGFILE) [options]`.
- `app=NAME` follows an app: all its windows become tiles, new windows become new tiles, a closed window removes its tile, and the helper
  ends when the last one is gone (it waits up to 60 s for the first window). `OWNER` or `#ID` streams just those windows.
- `@FILE` reads the arguments from a file (used by the one LaunchAgent the CLI installs; a new LaunchAgent plist each run makes macOS
  show a "can run in the background" banner each time).
- `fps=N` (default 30), `host=IP`, `port=N`, `secs=N`, `clip=1` (clipboard text both ways, the host must allow it too), `radius=N` (corner
  radius in points that is made transparent, default 16), `noshadow=1`.
- `sck=1` (default) ScreenCaptureKit; `sck=0` CGWindowListCreateImage (about 5 fps). `filt=none` (default), `filt=exclude`, `filt=include`.
  FINDING: any window filter on the display stream halves ScreenCaptureKit to about 10 fps, so the default is ONE unfiltered display stream,
  cut into windows in the callback: 58 fps when little changes, about 20 fps when every pixel changes (measured on the Linux side).
  Consequences: whatever macOS draws above a tile (notification banners, another window over it) is captured too. The helper packs the
  tiles into the guest screen so they do not overlap each other, and every new LaunchAgent plist adds a banner, hence the single plist.
- Sheets and save dialogs (AXSheet) get no tile of their own: they are drawn inside their window's tile and clicks reach them.
- Fixed-size windows (Calculator): the helper tries to enlarge each new window once; if it stays, min = max is sent in the add message and
  Hyprland floats the tile at that size.
