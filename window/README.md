# GH-11 early test: macOS windows without copying frames (opt in)

**Run this** in a terminal inside your Hyprland session, from this checkout (Safari shown as an example, any app works):

    scripts/corona open Safari nocopy=on

What is different: the pixels of the macOS windows reach your screen as a GPU image (dma-buf) that Hyprland shows directly, one Linux window per Mac window,
instead of copied frames. In the measurements (nested Hyprland, scale 2, 3024x1964@120, see `window/test/evidence/nocopy/vm-measure.txt`) typing and scrolling are
about 2 to 3 times faster than on the copy route and a window where a part changes (a spinner, a small video, typing) shows about 60 different pictures per second.
A page where every pixel changes (the full-window test page) still shows only 15 to 20 pictures per second: the guest's GPU needs 30 to 40 ms per such frame (measured, `window/test/evidence/nocopy/vm-gpu-time-full-html.txt`).

Which VM and disk: `nocopy=on` uses the VM **`macos-nocopy`**, a copy (reflink) of the `macos` disk, run with the changed Reims build that lives *beside* the installed one
(`~/.local/share/corona-reims-nocopy/built-qemu-path.txt`, or set `CORONA_NOCOPY_QEMU`). Safari data (tabs, logins, history) in `macos-nocopy` is separate from `macos`; what you
change in one is not in the other. The installed Reims and the `macos` disk are never touched. Only one macOS VM runs at a time: `nocopy=on` shuts `macos` down first,
and a plain `scripts/corona open Safari` shuts `macos-nocopy` down and starts `macos` again. The Reims window of the changed build is moved to a hidden special
workspace (a runtime window rule, gone when Hyprland reloads its config) and never takes focus.

**The way back:** `scripts/corona stop` (stops the VM too), then plain `scripts/corona open Safari` as before. To drop only the new route while it runs (the windows
keep working with copied frames): `touch ~/.cache/corona/nocopy.off` (and `rm` it to switch it on again). Ctrl-C in the terminal stops the helper; the VM keeps running until `scripts/corona stop`.

Memory: `macos-nocopy` is given **6 GB** (4 CPUs). Measured with Safari on 4 tabs: macOS stays at 67% free memory, no swap-outs, and starting it took about 8.4 GB of the host's
available memory (the VM process shows about 10 GB resident, most of it shared). `corona open nocopy=on` refuses to start when less than 9000 MB is available ("not starting: ... MB")
and starts nothing; the plain `macos` VM keeps 8 GB and the 11000 MB check. Stop the VM (`scripts/corona stop`) when you are done.

Times (measured, this host): VM off to window about 50 to 75 s, VM already running about 5 s.

**Known problems** (what to expect, none loses input):
- A window that another Mac window of ours overlaps (a popup, a menu, a second window on top) goes back to copied frames while it overlaps (the log says "back to frames"); so do menus and the Safari address-bar suggestions. It returns to the new route by itself after a short wait.
- Windows of other Mac apps over ours are not detected: the part under them is shown as the Mac drew it.
- The guest screen follows Reims' hidden window (the screen's points plus the 30-point menu bar); a screen of another size than the one `corona open` started on (moving the tile to a monitor of another size) is scaled, not re-sized.
- Dragging by the title moves the tile (tested with 25 pointer steps in the nested session; not with a real mouse). The green button never sends the Mac window into its own full-screen space: the click is taken by the helper and the tile goes full screen on the host (and back). A page's own full screen (a video) does open that space: the other tiles of the app disappear while it lasts and come back when it ends.
- On a 4K screen at scale 1.5 the sharp default (guest at 2x the tile's points) gives 12 to 42 pictures per second; `CORONA_DISPLAY=1920x1110@2` is a smaller, faster guest screen (bigger UI). See NOCOPY.md section 15.
- Every-pixel animations stay at 15 to 20 pictures per second (above); the cause is the guest's GPU time, not the copy (about 2 ms) or the route.
- Safari's WebGL page: the canvas clear colour shows, the page's own triangle strip did not draw in the VM on either route (test page problem or guest, not found).
- If the route ever stops (Reims says "detach", the connection drops, or no picture arrives 3 s after input) the window goes back to copied frames by itself.

Details and the measurements: `window/NOCOPY.md`. Everything below is the GH-7 text.

---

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
