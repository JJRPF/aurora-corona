# GH-7: one macOS window as one Wayland window

## Try it (on your real screen)

One time, with the VM stopped: make the VM's display as big as your screen in pixels (the helper then switches the guest to the matching
HiDPI mode by itself, so tiles are sharp on a scale-2 screen):

    reims-ctl set macos --resolution 3024x1964

Then, in a terminal inside your Hyprland session, from this checkout:

    scripts/corona open Safari            # or Notes, "System Settings", Preview --file ~/some.pdf, Calculator ...

What to expect: the first time after the VM was off, about 40 seconds (start the VM, log in, start the helper); with the VM already
running, about 10 seconds. The app appears as a normal tiled window (a fixed-size app such as Calculator floats, centred). Cmd+N in it gives a
second tile. Resizing a tile resizes the Mac window. Popups, sheets, the clipboard (`--clipboard`) and fixed-size windows work.
The macOS menu bar is not part of any window: press **F10** in a tile (it also shows the bar), rest the pointer at the top edge (the bar, with the app's menus by name), or **middle-click its title/toolbar area**, to open the app's own menu
(then Left/Right switch menus, Esc closes).

Stop: Ctrl-C in that terminal (everything it started is gone about a second later), or `scripts/corona stop` (also shuts the VM down).
It needs about 10 GB of free memory (the VM has 8 GB), the guest password file from the GH-4 notes, and it never touches anything else of yours.

Options: `scale=1|2` (default: the scale of your focused monitor; `scale=1` is a lower-resolution guest, blurry on a scale-2 screen but
faster for apps that change every pixel), `fps=N`, `--clipboard`, `--file GUESTPATH`.
Speed at scale 2: a window where a part changes (typing, a spinner) runs at about 50 frames/s; a page that changes every pixel runs at about 9 to 10 frames/s
(22 MB per frame, the guest-to-host stream tops out near 200 MB/s); see window/test/evidence/speed-where-the-time-goes.txt and speed-scale-2.txt.
Known gaps: only a nested headless Hyprland was used for testing, never your real session; a banner can flash for under a second before the
helper closes it; Preview shows nothing without a document; a window taller than the guest screen minus its menu bar is cut by that much.

Started from the GH-4 branch (it needs the VM helper scripts from PR #6). See issue #7 for the plan, the prior art
and what is out of scope.
