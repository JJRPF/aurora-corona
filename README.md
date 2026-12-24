# aurora-corona

macOS apps as normal windows on [Aurora](https://github.com/aurora-silicon) Linux, on an Apple Silicon Mac: tiled by
Hyprland, next to your Linux apps.

> [!WARNING]
> **Very much a work in progress.** It works, and it is buggy and laggy. It has run on one Mac (M2 Pro), setup is manual,
> and things will break. Don't rely on it for anything yet.

![A Linux terminal, Safari and TextEdit tiled side by side in Hyprland](docs/three-tiles.png)

*A Linux terminal, Safari and TextEdit, each its own tile. Taken in a nested test session.*

## How it works

- macOS runs in a KVM virtual machine, using [reims-vgpu](https://github.com/steelbrain/reims-vgpu) by steelbrain. Reims is
  what makes this possible: it boots macOS and lets it draw on the Mac's real GPU, through Aurora's GPU driver.
- A small helper inside macOS captures each window and passes on its size, title and menus.
- A Linux program shows each macOS window as its own Wayland window. Mouse, keyboard, resizing and closing go back the other way.

Linux keeps the hardware. macOS is only a guest.

## What works

Tested on a MacBook Pro with M2 Pro (J414s), Aurora kernel 7.3, macOS 27.2.1 as the guest.

| App | State |
|---|---|
| Safari | Opens, tiles, resizes, several windows. Also used on a real desktop: usable, laggy |
| TextEdit | Typing, menus, save dialog |
| Notes, System Settings | Open and tile. Little else tested |
| Preview | Opens a PDF. Shows nothing without a file |
| Calculator | Floats at its own fixed size |

Also working: mouse, scrolling, keyboard, right-click menus, the app's menu bar on F10 and in the bar at the top of each tile (below), sharp text on a 2x screen, and
copying text between Linux and macOS (off unless you ask for it).

macOS takes about 40 seconds to start. After that, an app opens in about 10.

## The bar at the top of a tile

Rest the pointer at the top edge of a tile for a moment (about a quarter of a second), or press F10, and a bar slides over the top of the window:
the app's menus by name on the left (File, Edit, ... a click opens the real macOS menu), float/tile, full screen and close on the right (they act on
the Linux window), and the empty part drags the tile. It hides half a second after the pointer leaves, and stays while a menu is open. The bar is drawn by the
host in the colours and font of the current Omarchy theme; showing it sends nothing to macOS and changes no frame.
`corona open Safari bar=off` never shows it, `bar=always` keeps it shown. Today `always` draws the bar over the top 30 points of the window (it hides the top of Safari's toolbar); it does not yet
take its own space above the window. A first try (guest window 30 points shorter, window geometry starting 30 points above the picture) did not work in Hyprland: the bar landed above the tile. It needs the picture to move into its own subsurface.

## Known problems

- **Lag.** There is a noticeable delay between an action and the picture. Every frame is copied out of the GPU, sent to Linux
  and loaded back onto the GPU. A 40 ms wait between small messages (Nagle's algorithm and delayed ACK) is fixed in #8
  (best round trip 42 ms to 1.5 ms), but typing still takes about 140 ms to show and scrolling a page about 130 ms: that is the readback
  of each frame in the guest and, for a full-window change, the 22 MB frame itself. Numbers in window/test/evidence/latency-before-after.txt.
- **Slow full-window motion.** 9 to 10 frames per second on a 3024x1964 screen when every pixel changes. Small changes run at
  about 50.
- **Dragging a macOS window by its title or tab bar** shows the wrong picture. Fixed in #8, tested in a nested Hyprland with Safari
  (the tile is moved by the compositor, the macOS window goes back to its slot). Not tested: tearing a tab off.
- **The green full-screen button** traps the window in full screen. Ctrl+Cmd+F inside macOS gets it out. Fixed in #8, tested in a nested
  Hyprland with Safari: the tile goes full screen on Linux, macOS stays put, and Hyprland can leave full screen and close it.
  The guest display is made 30 points taller than the host screen (room for its menu bar), so the window fills the tile.
- **Helper windows.** Only real windows (standard window, dialog, panel) become tiles; checked in the end-to-end test: Safari's tab preview, the address bar's suggestions and TextEdit's Fonts panel (its own tile). Checked by hand: a page's drop-down list and Safari's share popover (popups in the right place). Not seen: tooltips (none appeared in the test, so nothing is known), downloads popover, TextEdit's colour panel.
- **WebGL** goes black while something else uses the GPU heavily.
- **Not there yet:** drag and drop, tooltips, images or files on the clipboard, microphone and camera, the Neural Engine.
- **Not tested:** audible sound, sleep while macOS runs, any other Mac.

## Trying it

There is no installer, and the scripts still assume the test VM's user name and paths, so expect to read and edit them.

The window code is in the draft pull request [#8](https://github.com/JJRPF/aurora-corona/pull/8), not on `main` yet. Its
`window/README.md` has the commands. How the VM was made is in [tests/reims/NOTES.md](tests/reims/NOTES.md).

You need an Apple Silicon Mac running Aurora, about 10 GB of free memory, a
[Reims release](https://github.com/steelbrain/reims-vgpu/releases), and a macOS restore image from Apple.

## Plan

1. Fix the lag that isn't the GPU's fault, dragging, and full screen.
2. **Stop copying frames:** show the picture macOS already drew on the GPU directly in Hyprland.
3. Make setup simple: no fixed names or paths, launcher entries for macOS apps.
4. Sound, video codecs and the Neural Engine through Aurora's drivers.
5. Research: run Apple-compiled GPU code directly, on top of the work in Aurora's Mesa.

Details and history: [#1](https://github.com/JJRPF/aurora-corona/issues/1). The project first planned to use
[xnulinux](https://github.com/AFK-surf/xnulinux); Reims already did what those steps were working toward, so that path is parked.

## Related work

[WSML](https://github.com/akitaonrails/WSM-Linux) shows Mac apps as Linux windows on Intel and AMD PCs, also on top of Reims.
aurora-corona is separate code for Apple Silicon Macs.

## Rules

- **Nothing of Apple's is in this repository:** no code, firmware, decompiled listings or disk images. You bring your own macOS.
- **Your own Mac only.** This is not a way to run macOS on other hardware. Apple's licence terms are yours to read and accept.
- **macOS's protections stay on** in the guest, including System Integrity Protection.

## Licence

`GPL-2.0-or-later OR LGPL-3.0-or-later`, the same as reims-vgpu. See [LICENSE](LICENSE).

Not affiliated with or endorsed by Apple or Aurora Silicon. macOS and Metal are trademarks of Apple Inc.
