# GH-11: showing macOS windows without copying frames (reading and answer)

Status: **read from source, nothing run yet.** Source: reims-vgpu at release commit `6f5b0c81` (the installed release,
`reims-vgpu-2026-12-22.6f5b0c8`), read-only clone in `~/.local/share/corona-reims-src`. Marked as **read** (seen in the code),
**measured** (a number from a run; none yet in this file) or **guess**. Nothing of Apple's is used. File names below
are Reims' (GPL-2.0-or-later OR LGPL-3.0-or-later, the same terms as this repo); anything we take from them is marked as theirs.

## 1. How a frame is presented (read)

- The guest's display ("scanout") lives in guest RAM / the device region. Reims' window (`reims-vgpu-window`, SDL3 on Linux)
  has a render thread per window. It draws only while the window is at least partly visible, one draw per swapchain image.
  The normal path (`graphics/rt_window.rs`, `RtScanoutSink`) imports the scanout pages as a no-copy buffer and draws them into
  the window's **Vulkan swapchain image with a render pass**. The image is the pacing.
- **There is already a second route, "direct"** (`reims-vgpu/src/graphics/direct.rs`, `reims-vgpu-window/src/direct.rs`,
  `native/linux/plane.rs`, `syncobj.rs`), on Linux under Wayland. When the surface macOS presented lies on *exported memory*,
  the window does not draw at all: the surface's own **dma-buf** is imported by the compositor (`zwp_linux_dmabuf_v1`)
  and attached to a **subsurface** of the window, scaled with `wp_viewport.set_destination`, with **explicit sync**
  (`wp_linux_drm_syncobj_v1`: an acquire point signalled at the show, a release point the compositor signals when it stops reading).
- Format: `DRM_FORMAT_XRGB8888` (Metal `BGRA8Unorm`, alpha not shown). Memory is `DRM_FORMAT_MOD_LINEAR` for the exported blocks
  in `rt_platform/export.rs` (that file says it for the VA-API buffers; I have **not** confirmed the same code makes the scanout surface,
  so "linear" is a **guess** for it until we print the layout).
- "Frame is done": the show is made after the GPU work that wrote the surface; the acquire point is signalled at the show.
  The release is read per surface; a release later than 0.5 refresh counts as late and the route falls back to the draw path
  (reported measurements in the code: 0.03 to 0.19 refresh on sway, mutter, KWin).
- When the direct route is refused (each counted as `window-direct-path-<reason>`): compositor lacks a global, is on another GPU,
  lists the format/modifier in no tranche or only in a scanout tranche, refused the import, frame is not the drawable's size,
  colour is not identity, the host draws the guest cursor or an overlay, the guest CPU wrote the surface, format is not BGRA8.
- Keeps up to 8 imported surfaces (a guest compositor uses two or three).

## 2. What can be exported today (read)

- **A dma-buf of the presented surface: yes, already**, but only inside the Reims process, to its own window's subsurface.
  Nothing hands it to another process. There is no socket, no fd passing.
- **QEMU `-display dbus` does not help**: the device gives QEMU a console whose surface is a **CPU copy** of the display (the
  console is filled by `rvg_graphics_device_read_display`, used by screendump and cursor). That is a readback again, the cost we want to remove.
- Reims runs QEMU with `-display none` and its own window; the window is created by the device itself.

## 3. Smallest change (proposal)

Put a small exporter next to the direct route, in a **fork built beside the release** (never replacing `~/.local/opt/reims/pkg`):

1. A new implementation of `DirectPlane` (the trait is the seam; its calls are `import(fd, layout)`, `show(id, size)`, `released`,
   `force_release`, `detach`) that does not talk to Wayland but to a Unix socket (path from an env var, as the other
   `REIMS_VGPU_WINDOW_*` switches). It sends, with `SCM_RIGHTS`: the dma-buf fd, `PlaneLayout` (fourcc, modifier, size, offset, pitch),
   the release timeline's syncobj fd once, and per show: buffer id, acquire point, release point. The consumer returns nothing
   per frame except releases (it signals the release point itself on the shared timeline).
2. `corona-win` (our Wayland client, C) reads that socket, imports each dma-buf once with `zwp_linux_dmabuf_v1`, and for each macOS window
   makes a `wl_surface` with that same `wl_buffer`, `wp_viewport.set_source(x, y, w, h)` (the crop) and `set_destination(...)`,
   plus the syncobj acquire/release points. Window positions/sizes still come from our agent over TCP; input too. No pixel goes over TCP.
3. The window crate must keep the render thread running with no visible window (it stops drawing hidden windows); a headless mode
   that always "shows" is part of the change. **Guess:** around 400 to 700 lines of Rust plus about 300 lines in `corona-win`.

Rejected: (a) our client code inside the Reims window process (couples Wayland windows to the VM process, hard to restart);
(b) QEMU dbus (copy, above). Left open: a Wayland client inside Reims' process could also be one subsurface per window directly, but
then the exporter owns xdg-shell too; the socket variant keeps `corona-win` as is.

## 4. Risks (guess unless marked)

1. **Occlusion.** A crop of the whole macOS screen shows what macOS composited: a window under another shows the one above.
   The current ScreenCaptureKit path captures each window alone. Possible answers: keep the guest windows non-overlapping (tile them
   in the guest by position, which our agent already moves), or a hybrid. This is the main design question.
2. **Size rule.** The direct route needs the frame to equal the drawable size, and the guest screen must be big enough to hold every window at its size
   (up to 4 displays supported; one large virtual display is the plan).
3. **Cursor and overlay** must stay off the exported frame (the route refuses when the host draws them): the guest cursor is composited in guest (read: the host window draws it; to be checked).
4. **Compositor support** (Hyprland: needs linux-drm-syncobj-v1 and the surface tranche listing XRGB8888 + the modifier). Not yet checked on the user's Hyprland.
5. **Fences/backpressure:** a late release switches off the route; our consumer must signal releases within half a refresh or the exporter falls back for the boot.
6. **Copy-on-write cases:** CPU-written surfaces (guest CPU drawing) are refused by the route; unknown how often macOS does this.
7. **Fork upkeep:** 2771 commits sit after the release. Files of the direct route changed by only a few lines
   (plane.rs +28, direct.rs +26 across the later commits, plus a feedback refactor, "Reach a window's Wayland connection in one place",
   and new touch handling `fingers.rs`); **no new export of the surface to another process** appears in that range (read from paths only,
   not the whole log). Building beside the release at `6f5b0c81` avoids the drift.

## 5. Test plan without macOS (not run yet)

A Vulkan producer on the host that allocates a linear XRGB8888 image, exports a dma-buf and a syncobj timeline, and speaks the socket to
`corona-win` in the nested headless Hyprland (`window/test/hl.sh`), drawing moving crops. This tests import, crop, acquire/release and the release timing without touching the VM.
The macOS prototype and the numbers (input to picture, fps with every pixel changing, CPU) need the VM, which belongs to wFH and the user: **stop and ask at that point.**

## 6. Baseline to beat (measured, GH-7 evidence)

Typing about 140 ms, scrolling about 130 ms (scale 2); the guest readback is 40 to 70 ms per frame and a full-window change moves 22 MB, about 110 ms.
