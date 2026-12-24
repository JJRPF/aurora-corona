# Host side test with no guest (GH-7)

`run-headless.sh OUTDIR [SECONDS]` starts a headless Hyprland 0.57 (virtual 1920x1080 monitor, its own runtime
directory, `LIBSEAT_BACKEND=noop`: it cannot see or touch the real session), loads the user's Omarchy look-and-feel,
input-free window rules and `~/.config/hypr/looknfeel.lua` through `hyprland-test.lua` (no autostart, no bindings,
no shell), runs `corona-win` and the fake guest, and has Hyprland resize through its own tiling (`hyprctl dispatch`).
Build first: `make -C window/host` (two small C files, a few seconds, no heavy build).

## Result (first run, 2026-12-24, kernel 7.3.0-1-92, Hyprland 0.57.2)
Works, with the tiling settings of the Omarchy session (dwindle, gaps_in 5, gaps_out 10, border 2):
- Two guest windows show up as two `xdg_toplevel`s (class `corona.fake`) and tile side by side at 941x1056 each.
- A Hyprland resize (split moved by 200 px) reaches the guest as `configure`, the guest redraws at 1141x1056 and 741x1056,
  and the new size is acknowledged with `geom`. One configure in flight per window.
- Removing a window in the guest removes the toplevel; the other grows to 1896x1056.
- `wp_viewporter` scales the last frame while the guest catches up (no black flash seen in the screenshots).
- A guest that refuses a size (window two has a 400x300 minimum): the host learns the minimum from the refusal and
  sends it as `xdg_toplevel.set_min_size`.

Not good yet:
- Hyprland does not re-clamp a window that is already tiled below a newly announced minimum: window two stayed 86 px
  wide with a 400 px frame scaled into it. The hint helps later layouts only. To fix: announce minimums early (the
  guest can read them once from the app), or float such windows.
- Before the first tiling pass Hyprland configures a window at the full monitor size, so the guest briefly gets one
  full-screen configure per window. Harmless here; a real app would redraw twice. Fix: wait for the first non-full size.
- Popups (xdg_popup), input, focus and titles are not implemented yet; only toplevels with frames and resize.
- Frames are whole copies through a loopback socket, no dirty rects, no compression, no zero-copy: not measured yet.

Evidence: `evidence/shot-1-two-tiled.png`, `shot-2-resized.png`, `shot-2b-min-size.png`, and the two logs.
(The yellow-red bar in the screenshots is Hyprland's own "started without start-hyprland" warning.)

## Real-guest checks for step 4 (by hand, evidence in evidence/step4-*.txt and popup-*.png)
Right-click in the TextEdit tile for a context menu (inject click X Y 273), click "Font" for a submenu, click the Linux terminal to
dismiss, press Escape in the guest (vmin.py key esc) to dismiss from the guest, `hyprctl dispatch "hl.dsp.window.close()"` on
Calculator's tile to close from the host, `inject key +125 16 -125` (Super+Q) to quit it. The `m64` token of inject did not give Command.
