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

## 7. Compositor facts (measured, 2026-12-24)

Hyprland 0.57, nested headless and the real session alike (read-only probe `nocopy/dmabuf-probe`): `wp_linux_drm_syncobj_manager_v1` v1,
`zwp_linux_dmabuf_v1` v5 (feedback), `wp_viewporter`, `wp_presentation`. One tranche, main device `226:128` (renderD128), **no scanout flag**,
`XR24` and `AR24` with modifiers `0x0` (LINEAR), `0xffffffffffffff` (INVALID) and two vendor ones (`0xc00000000000001`, `...02`).
The Vulkan driver (Borealis, Apple M2 Pro) offers the same three for `B8G8R8A8_UNORM` (LINEAR among them). So Reims' direct route's
conditions on the compositor side are met here: syncobj present, format listed, not a scanout tranche, same GPU.

## 8. Prototype without macOS (measured, synthetic, 2026-12-24)

`window/nocopy/` (see its README). A Vulkan producer exports a linear 3024x1964 XRGB8888 dma-buf (3 buffers) and speaks `nocopy-proto.h`;
`nocopy-win` shows one `xdg_toplevel` per window as a crop of it. Pixel checks on screenshots of the nested Hyprland
(`window/test/evidence/nocopy/*.txt`):
- **crops:** 3 windows, each tile shows its own colour in its top-left patch and nothing of a neighbour inside; **resize** by Hyprland
  (tile 941 to 1141 to 841 px) re-crops and keeps the picture right; a window **appearing and disappearing** (churn) retiles; a crop
  **changing size every frame** (animate) works. All pass.
- **explicit sync:** release points come back through the compositor (no message): show to release p50 17.8 ms at 60 Hz, 9.5 ms at 120 Hz.
- **consumer killed:** the producer keeps going, a new consumer connects and gets the buffers again (connections=2, cuts=0).
- **consumer stopped (SIGSTOP):** the producer never waits: 28 frames skipped while all 3 buffers were held, then cut off at 500 ms
  with its points signalled by the producer; after SIGCONT the consumer saw the closed socket and reconnected.
- **numbers** (`perf.txt`, nested Hyprland 3024x1964@120 scale 2): producer asked for 60/120/240 fps; the consumer committed 60.0, 119.0 and 226
  frames/s; producer CPU 3.2 / 5.1 / 8.2 %, consumer 0.5 / 0.8 / 1.2 % of one core. Every frame is a whole 24 MB image the compositor reads;
  nothing is copied by the CPU. **These are not input-to-picture times** (no guest): the 40 to 70 ms readback and the 22 MB/110 ms transfer
  of GH-7 are absent by construction here. What it does show is that the compositor side keeps up at the screen's rate with several crops.
- **found on the way:** a crop that lies outside the buffer, or a window the consumer has not configured yet, never gets its release point.
  The producer must only send valid crops, and relies on the later points of the same timeline (they are monotonic) or its own cut-off.
  Hyprland first configures every new toplevel at the full monitor size; a guest that makes such a window as big as that overlaps the others
  (the test producer clamps windows to a quarter of the screen).

## 9. The Reims change, built (2026-12-24)

**Revision of section 3.** The crops do not belong in Reims: Reims does not know where the guest's windows are, our guest agent does. So
Reims exports whole buffers, as its direct route already shows them, and the peer (`nocopy-win --plane`) crops. The v1 rig (crops in the
producer, `nocopy-proto.h`) stays as the first test of the compositor side; the protocol that matters is `plane-proto.h`.

**The patch** (`window/nocopy/reims-socket-plane.patch`, one commit on top of Reims `6f5b0c81`, about 520 lines of which 100 are a test and docs):
`native/linux/socket_plane.rs`, a `DirectPlane` whose "compositor" is a peer on a `SOCK_SEQPACKET` unix socket, chosen by
`REIMS_VGPU_WINDOW_EXPORT=/path` in place of the Wayland plane (a 5-line hook in `sdl_thread/render.rs`, one `features.md` entry).
It reuses the plane's own `Timeline` (drm syncobj), so acquire/release semantics are exactly the Wayland plane's, and the route's logic (late
release, forced release, fallback to the window's own draw) is untouched. No peer, or a peer that goes or stops reading: `ready` is `Pending` /
`show` returns `None`, and the window draws by itself as before. It listens; the peer connects, says hello with the compositor's device and the
XRGB8888 modifiers it takes (that is the plane's feedback), then gets the acquire timeline and every buffer again (reconnect works).
Built beside the installed release in `~/.local/share/corona-reims-work` (nightly-2026-11-03 in `~/.local/share/corona-rust`, `-j6`); nothing under
`~/.local/opt/reims` was touched. **Tested:** the crate's 252 unit tests pass, including a new one with a fake peer (hello, timeline, buffer, show,
release, peer gone). **Not built or run:** the full QEMU/`reims-ctl` package, and never run against a guest.

**Peer, crops in the consumer** (`nocopy-win --plane`): imports the buffers, one `xdg_toplevel` per window with its crop (here a model of the agent
in 4 fixed cells), its own release timeline per window, and signals the buffer's release point in Reims' timeline once every window that shows it
has been released by the compositor (polled each millisecond while something is pending). A buffer never waits on a window that was not configured.
`nocopy-producer --plane` plays Reims' side of the protocol from C (a protocol check, not the Rust code).

**Measured** (same nested Hyprland, evidence `plane*.txt`): crops right, resize by tiling, consumer killed and stalled, as in section 8, all pass; one
cold-start run of six had a 500 ms cut that did not repeat. 60 fps asked: 59.9 delivered, give-back p50 17.3 ms; 120 fps: 119.4, p50 9.4 ms, p95 12.1 ms;
consumer CPU 0.9 / 1.4 %. The consumer's extra hop (compositor release, then Reims' point) is inside those numbers.

**Found and fixed in the rig:** after a reconnect the consumer had destroyed timelines it owns; and a buffer must never be attached without its
acquire and release points (a protocol error that kills the client).

**What still stands between this and a macOS window (needs the VM, so not started):**
1. The direct route only takes a frame when the window's drawable equals the frame and the host window is drawn (visible, no cursor or overlay).
   A Reims window that stays visible but out of the way (a workspace of its own) and sized to the guest's screen has to be checked; a hidden window stops drawing.
2. Reims' route needs the surface on exported memory and not CPU-written (`window-direct-path-*` counts say which); unknown for macOS' compositor until run.
3. The guest agent must send window rectangles (it already has them) and the host side must turn them into crops, and stay in step with the picture;
   the viewing of stacking order (the overlap question) is the launcher's note: mirror Hyprland's workspace in the guest.
4. The build of the whole package beside the release, and a boot of the VM with `REIMS_VGPU_WINDOW_EXPORT` set.

## 10. The VM test, 2026-12-24: the direct route is not taken, and why (measured, then read)

**Setup (done as planned):** the `macos` VM was shut down cleanly (`corona stop`), its disk reflink-copied (btrfs) into `macos-nocopy` (own mac and ssh port, registered
in `vms.toml` next to the original), started with the changed QEMU (`97156b3ca`, beside the release) and `REIMS_VGPU_WINDOW_EXPORT=<sock>`, **with a window**: in my own
nested Hyprland, on a second headless output (3100x2100), floating, which came up at exactly 3024x2024 and logged `window shown: display 0`. The export socket
was listening; `nocopy-win --plane` connected and sent its hello (device 226:128, 4 XR24 modifiers). The guest booted and drew (login screen, then the desktop).

**Result: no frame took the route.** The peer received no buffer and no show in minutes; the window drew every frame itself (`rt-presents 1100` at the first minute's counts);
and Reims' counts line has **no `window-direct-path-*` count of any reason**. So it is not size, cursor, overlay, format or modifier: none of those conditions was ever
reached. Quoted from Reims' own log: `window shown: display 0`, counts `rt-imports-scanout 2, rt-presents 1100`, nothing named `window-direct*` (`test/evidence/nocopy/vm-direct-route.txt`).

**Why (read in the source, `6f5b0c81` and current `origin/master` alike):**
- The route decides a frame only if the surface is a *candidate*: `ScanoutDraw::on_plane` (`graphics/sink.rs`) makes one only where `ApiPlatform::exported_plane(surface)` is `Some`.
  That trait method **defaults to `None`, and the doc says so: "None where it did not, by default: every texture on the Vulkan platform today"**. `RtPlatform` (`platform/rt.rs`),
  the platform this host runs, does not override it (0 uses); the only other implementation is a test fake. Refusals are counted only for candidates, hence the empty counts.
  **So Reims' own Wayland direct route, as built, is wired and tested against a stand-in compositor but is never taken on any real host.** My socket plane sits on that
  same seam, so it inherits the gap. (Section 2's reading, "an exported block, linear, can be attached", was right about the plane; it did not check this producer side.)
- What the shown frame is: the counts say the display's scanout is `rt-imports-scanout`, "a no-copy buffer over its pages in the region" (docs/degradation-codes.md): the picture
  the guest composited lies in **guest-RAM pages the host imports** (QEMU's memory backend), and the window's pass draws from them. It is not a host-allocated image that carries
  an export. The platform's exported surfaces (`rt_platform/surface.rs`, `graphics/decode/surface_cache/exported.rs`) exist for the host's video pictures only.

**What would have to change (not done; unclear and large, so stopped as asked):** an `exported_plane`/`exported_file` for `RtPlatform`, and a scanout the platform can name as a
dma-buf in a layout a compositor imports. Two ways, neither small: (a) have the presented surface made as an exported (in-place, linear) surface and copy or render the scanout
into it on the GPU, which is a GPU copy per frame but no readback to the CPU and no CPU copy (it answers this issue's "without a readback"); (b) export the guest-RAM pages themselves
(the `dma-buf of the pages` machinery that `rt-imports-*` already uses for *importing* them, i.e. the memfd as a udmabuf) when the scanout is linear and its pages are contiguous
enough, which would be true zero-copy but depends on the guest's layout and on the pages' alignment: **a guess**, not checked. Both touch Reims' graphics core, and (a) needs
a decision by its author on where the copy belongs. Not started.

**Not measured:** input-to-picture, fps, CPU with the direct route, tearing, WebGL, resizing, double pointer: all need the route, so none was run; the rig's synthetic numbers
(section 8, 9) are the only ones. The current path's numbers are wFH's (section 1).

**Restored:** copy stopped; the original `macos` VM started again with the **installed release** (sha256 of its QEMU unchanged, process exe in `~/.local/opt/reims/pkg`) and left running.
`corona open Safari` works cold (tile 1896x1056), but warm after an earlier Safari launch with no usable window it said "no window found" four times until `killall Safari` in the guest:
that is wFH's known "first small window without accessibility element" case (RESUME), not caused by this work; TextEdit worked at once. The copy `macos-nocopy` is kept (reflink,
registered, stopped, shares nothing running with the original; delete with `reims-ctl delete macos-nocopy` when not wanted). `vms.toml` backup: `~/.config/reims-ctl/vms.toml.before-nocopy`.

## 11. Option 2 (dma-buf of the guest's own pages, no GPU copy): what the facts allow (2026-12-24, read and measured on the running host; the build for it follows)

**Why it can work here.** On this host (Apple GPU under Linux, unified memory: rt's `has_unified_memory`, so `shapes_in_place`) a guest surface's device-cache shape is a *linear image in place over the
guest's own pages* (`graphics/decode/surface_pages.rs`, `surface_cache` "In place"); the guest's GPU work writes the pixels there, and `rt-imports-pages-view 286` / `rt-imports-dma-buf 287` in the counts
show the pages are imported as dma-bufs today. So the pixels a window would show are in guest RAM, in the form a compositor can read (BGRA, linear), and Reims already makes udmabuf dma-bufs of exactly such pages.
Where a surface is *not* in place (a copy, a tiled image, a CPU-written surface) the route stays off, as it did before.

**Seals (measured, `fcntl(F_GET_SEALS)` on the running QEMU's fds):** guest RAM is `memfd:memory-backend-memfd`, 8 GiB, seals `F_SEAL_SEAL|F_SEAL_SHRINK|F_SEAL_GROW` (7), no write seal; the device region
`memfd:reims-vgpu` 1 GiB, seals SHRINK|GROW (6). udmabuf needs `F_SEAL_SHRINK` on the memfd and refuses `F_SEAL_WRITE`: both are met, which the 287 dma-bufs already made prove. `/dev/udmabuf` is `root:kvm 0660` plus an ACL
that lets this user open it. No kernel change.

**Layout.** A udmabuf holds whole pages of the memfd in order; the surface's own byte 0 is at `address % page` (host page 16 KiB here). The surface is linear, rows `bytes_per_row` apart, BGRA: that is a one-plane
`XRGB8888`/`LINEAR` dma-buf with offset and stride, which Hyprland's list here contains (modifier 0). The offset is not required to be 0.

**The one hard limit: udmabuf's `list_limit` (1,024 runs, `/sys/module/udmabuf/parameters/list_limit`, root-writable only).** One dma-buf holds at most that many runs of file pages; the guest's pages for a surface are
"nearly each a run of their own" (Reims' own measured note; 8 MiB in about 1,970 one-page runs on x86), here 16 KiB pages: a full 3024x2024 BGRA surface (24.5 MB) is up to ~1,500 runs. A compositor needs *one* dma-buf, so
a surface past the limit is refused (logged once with the counts). Raising it is `echo 8192 > .../list_limit` as root (runtime, not a reboot; persistent through `modprobe.d`); that is a sudo, so it is asked for at the test,
not done. `size_limit_mb` is 2,147,483,647 (no limit in practice). Whether the real surfaces fit the stock limit is **unmeasured**: the test counts it.

**What is not covered:** no fence is needed for the guest's writes (the present completes them before the route sees the frame, as for any surface); the guest reusing a buffer the compositor still reads is
Reims' own `DisplayHold` job (a present is answered only after the compositor releases); coherency of CPU-written pages is not an issue because the route refuses CPU-written surfaces (`window-direct-path-cpu-written`).

## 12. Option 2 run in the VM: it does not work on this stack; the pixels are not in the guest's pages (measured 2026-12-24)

Built (`corona-reims`, branch `nocopy-plane`, `f0ec8455f`: `RtTexture::plane_source`, `RtPlatform::exported_plane/exported_file`, gated by `REIMS_VGPU_WINDOW_EXPORT`; compiles, nothing else changes) and run in the
reflinked copy, same nested setup as section 10. Reims' counts line: **`window-export-no-pages 1139` against `rt-presents 1137`**: for every presented surface `plane_source()` was `None`, so the route again had no candidate and the peer got nothing.

**Why, from the same counts line and the source:** `RtPlatform::SURFACE_VIEWS = false`, "rt keeps no view of an IOSurface's pages: a surface is a device image whose bytes the device cache's copies move at the guest's events".
Measured: `rt-shape-in-place 1` (one 1 MiB shape in place) against `rt-shape-in-place-refused-no-pages 20`; `rt-over-copies-pitch 1292` / 7.9 GB: the textures over guest buffers are **copied into images of the runtime's own** because the guest's
row pitch is not one the driver takes in place. The frame a guest shows therefore lives in an rt-owned device image (the driver's own tiling), not in guest RAM, so no udmabuf of guest pages holds it, whatever the seals, runs or `list_limit`
(section 11's facts are true but moot here). Option 2 would need the surfaces to be in place over linear pages, which is a different design of Reims' surface cache (the `SURFACE_VIEWS` and in-place machinery its own notes describe for other platforms), not a small change.

**Therefore option 1** (a GPU copy of the shown texture into a small ring of exported linear dma-buf images, then the socket plane as built) is the way. It is not started; the design as far as read:
- the exportable image: `GpuDevice::new_exported_surface` (rt's exported surface, `rt_platform/surface.rs`; used for host video pictures today) gives a linear plane texture and a dma-buf fd per make; a ring of 3, made only when a peer is connected;
- the copy: in `ScanoutDraw` (`graphics/sink.rs`), where the window's own pass already encodes the shown texture on the GPU, one blit of the shown texture into the ring's next free image on the display's queue;
- "a frame is finished": the copy is the only reader of the guest's surface, and it is committed after the surface's writers (`SurfacePresent.writers`, which the present already waits for); the peer is told of a slot only when
  the copy's command buffer has completed (so the acquire point is real, not assumed), and the guest's present is answered when the copy has completed, not when the compositor releases: the compositor reads the ring, never the guest's buffer, so a guest frame cannot change under it;
  the ring slot is reused only after the compositor's release point; if none is free the frame is skipped (the guest is never blocked);
- tearing then can only come from the ring slot being rewritten while shown, which the release point forbids; the check is a frame counter written into the copied image's corner by the producer rig, compared in the screenshot.
Honest estimate: a few hundred lines in the graphics core plus two or three build and VM cycles.

**State:** copy stopped, `macos-nocopy` kept; the original `macos` is started again below.

## 13. Option 1, step 1 (2026-12-24): frames reach the peer, as four crops of macOS; measured and not yet measured

**What was built** (corona-reims, public fork of reims-vgpu, branch `nocopy-ring`, last commit `68c4c932d`; nothing posted to Reims' repo):
- `graphics/plane_ring.rs` + `ScanoutDraw::ring_copy` (`sink.rs`): with `REIMS_VGPU_WINDOW_EXPORT` set and a peer possible, the presented frame is **drawn by the window's own pass** (colour, size and format conversion as today) into the next free of **3 exported surfaces** (`new_exported_surface`, dma-buf, 3024x2024 BGRA8) instead of the swapchain's image, the command buffer is waited for, and the plane shows that slot. A slot is free when the route no longer holds its `DisplayHold`; none free = the frame is skipped (`window-ring-full`), so the guest is never blocked. Nothing changes where the variable is not set.
- **Linear, not tiled.** rt's exported-surface spec names no DRM modifier, so the images are LINEAR (modifier 0, which Hyprland lists). A tiled modifier would need rt's surface spec to take modifiers (`SurfaceSpec::modifiers`): not tried.
- **Why a draw and not a blit** (measured): the macOS surface is `RGBA16Float` (Metal format 115, 8 bytes a pixel); the compositor takes 8-bit XRGB, so the frame needs the converting pass, which is the window's own. The pointer is not in these frames (the peer's compositor draws its own), which is also what keeps it from being drawn twice.
- Three more things the VM showed, each fixed (all in the branch): the peer's hello has its formats at byte 24 (8-aligned; my first parser read byte 20, and the peer sent 4 bytes short: the plane never started); `LATE` (a release is late after half a refresh) is wrong for a peer: its releases came in 9 to 17 ms against 4 ms at 120 Hz, so the first show turned the route off for the boot; with a peer, 20 refreshes (a ring slot is all that waits on it); and a window the OS calls hidden drew nothing, so a user whose Reims window is on another workspace got no frames: with a peer, the window draws while hidden (`export_requested` in `set_visible`).

**Measured (this VM run, lock-screen guest, 3024x2024, scale 2, `window/test/evidence/nocopy/vm-ring.txt`):**
- 4 windows show 4 crops of macOS from the 3 imported buffers (`vm-ring-four-crops-reims-hidden.png`, with Reims' own window on a hidden special workspace).
- Frames keep coming with Reims' window hidden: 125 s window, `rt-presents` +1193, `window-ring-copies` +1193.
- The draw into the slot, by GPU timestamps (`CompletedInfo.gpu_times_ns`): **mean 1.91 ms** a frame (5.62 s over 2950 frames). Mean only; no p95 yet, and it is the whole converting draw, not a plain copy.
- `window-ring-full` 1 in 2950: the ring was empty once.

**Not measured yet (do not read as results):** tearing and stale frames (the frame counter check), input-to-picture p50/p95 for typing and scrolling, the every-pixel-changing page, CPU, resizing, a dying peer, WebGL, memory after a stop. Known costs of this first version: the render thread **waits for the GPU** after each slot draw (`wait_until_completed`), ~2 ms a frame, to make the acquire point real; a fence the peer waits on would remove it. The guest here only presented ~10 frames a second (lock screen), so the load is untested.
**Where a frame is finished:** the slot's draw is committed after the present's writes (the same rule as a swapchain draw) and waited for before the show; the compositor reads only the slot, never the guest's surface, so a guest frame cannot change under it; a slot is rewritten only after its release point. Tearing can then only come from a slot rewritten while shown, which the release forbids; this is the claim the counter check will test.
**State:** `macos-nocopy` stopped and kept; original `macos` running with the installed release (sha256 unchanged) and `corona open Safari` works.

## 14. Early test version: corona nocopy=on (2026-12-24, measured in a nested headless Hyprland, scale 2, 3024x1964@120; the host also had the user's apps running, load average about 3)

Evidence: `window/test/evidence/nocopy/vm-measure.txt` (first full run, Reims ring12 build), `vm-measure-ring12b.txt` (second, after the watchdog and leaving the capture stream running),
`vm-gpu-time-full-html.txt` (where the guest GPU time goes), `vm-ring-stamp.txt` (step 2: stamped=2938, torn=0, stale=0). `vm-measure.txt` was replaced: the first runs typed the URL as a search and the route had died (fixed in Reims 41fed5101, d857bd19f, 9fed1afdc).

| change | what it showed | proves |
|---|---|---|
| ring of 3 → 5 slots, host 8 buffers, agent backs off after a refusal | small.html 58-60 different pictures/s, gaps p50 16.5 ms, p95 31 ms, longest 52 ms; no route flip-flop | bursts of frames no longer fill the ring |
| Reims recovers alone after a late release (ring12) | one session: full.html 17-19/s, then small.html 60/s again, then typing 24 samples p50 40-75 ms, p95 103-133 ms | the route no longer dies |
| host watchdog (no picture 3 s after input: back to frames, agent asked again after 2 s) | the window falls back by itself; not yet shown with a real silent stall | a stalled route can not hold input |
| guest capture stream stopped while every window is on the ring | no change in presents (16-19/s); and the first input after a fall back waited about 1.9 s while it restarted | not worth it: removed. The 1.9 s outlier in the bursts was this (max after: 129 ms); one 1.87 s gap remains in steady scrolling, most likely scrolling at the end of the page where nothing changes (not confirmed) |
| resolution scale 1 vs 2, quarter-size window | presents 26/s vs 15-18/s; quarter window 21/s | guest GPU time per frame is mostly a fixed cost (30-40 ms at full.html), not copy (2 ms) |

Results (ring12b, one session): full.html 17 pictures/s (gaps p50 57 ms, p95 92 ms), small.html 60/s (p50 16.6, p95 31, longest 52 ms), typing p50 75 / p95 133 ms, scrolling bursts p50 49 / p95 118 ms, steady scrolling 17-21 pictures/s with p50 gap 49 ms.
Native Chromium on full.html in the same session showed page fps 58: the 60 fps goal is not reached for full-window animations; small changes reach it.
Checks done: resize, popup/menu fall back to frames and return, second window (two tiles, both on the ring, each its own rectangle), Cmd+Tab/tab overview without an extra window, fullscreen by key and by Hyprland (works; the picture stays the Mac window's size), WebGL clear colour, video (30 pictures/s, no sound), client killed and reopened (ring resumes), Ctrl-C (no process left, exit 130), `corona stop` (no process, socket removed),
swap both ways (nocopy → plain: `macos` on the installed Reims, Safari shown; plain → nocopy). Cold start to first ring picture: 75, 52, 51 s; VM already running: 39 (first), 9, 9 s.
Not verified: window drag with a real mouse (the synthetic drag did not move the tile), the 6 GB guest, the user's real session (never opened by me).
Memory: guest 8 GB, VM process about 10.7 GB resident; `corona open` refuses below about 11000 MB available.

## 15. The user's 4K screen (3840x2160@144, scale 1.5) and the fixes of wfq-fix1 (2026-12-24; nested Hyprland with that monitor, measured)

Why it died: corona-win read guest messages into a 32 MB buffer; one full frame of the 5056x2832 guest screen is 57 MB, so the host closed the connection ("64 bytes of a partial message dropped", the guest said "host closed"). The limit is 128 MB now.
Why the ring was 0x0: three separate reasons, all fixed. (1) Reims' ring route refused a frame whose window drawable differs from the guest surface or whose damage region is partial (counts `window-ring-blocked-size`, then `window-ring-size-region`): the ring slot is now the surface's own size and always drawn whole (Reims `fc34cdb83`, `a77234994`, fork branch `nocopy-ring`). (2) corona-win demanded a ring exactly the guest screen's size: it now accepts any ring of the screen's shape and scales the rectangle into it. (3) Reims numbers ring slots on when a ring is made again; the host only knew ids below 8, so every later buffer was given back unseen (1.5 pictures/s, route flapping): ids are mapped mod 64.
Also merged: GH-7's three commits (merge `80e215f`). Full screen: the green button of a tile that is already full screen asks "on" again (the guest window never is full screen); the host now takes that as "off". Tested at 2560x1440 logical: green in/out twice, Ctrl+Cmd+F in/out four times, window tile 2536x1416 and no menu-bar strip. Caveat of the test, not the code: `inject key` has no modifier state, so the host's own Ctrl+Cmd+F shortcut was not exercised (the guest saw the keys and went full screen itself, which the host then shows as the tile full screen); after a click on the traffic lights the injected keys did not reach the guest again until a click in the page.
Drag by the title with the pointer: the tile moves (floating tile, 25 steps; with 12 steps nothing moved).
Black strip at the bottom of a tile: the guest display could only be as large as Reims' own window (its mode list follows it). The hide rule now makes Reims' window a floating one of the screen's points (+30 tall), hidden on the special workspace: the guest gets a mode of 2560x1469 points, the Mac window fits the tile exactly, no strip.

| guest display (at scale 2) | small.html pictures/s | Reims gpu per frame (small) | full.html pictures/s | gpu per frame (full) |
|---|---|---|---|---|
| 3792x2124 px (1896x1062 pt; 1:1 with the 3840x2160 screen; macOS UI 1.35 times larger than a native scale 1.5) | 65 | 5.9 ms | 16.5 | 43.7 ms |
| 5056x2832 px (2528x1416 pt, closest mode; strip at the bottom) | 32 | 7.3 ms | 13.5 | 50.1 ms |
| 5120x2938 px (2560x1469 pt, the default now) | 42 | 7.1 ms | 12 | 64 ms |
| original `macos` VM, copied frames, guest 3024x2024 px (its own resolution setting; the Mac window is 1512x958 pt in a 2536x1416 tile) | 26-29 | | 7 | |

The default (sharp, the guest at 2x of the tile's points) costs speed on a 4K screen: a guest of about the screen's own pixel count is 1.5 to 1.6 times faster. `CORONA_DISPLAY=1920x1110@2 scripts/corona open Safari nocopy=on` tries that size (UI larger, window 1896 points wide in a 2560-point tile: it does not fill the tile). Not decided here: which to make the default.
Plain `corona open` on that screen works, but its guest display follows the `macos` VM's own resolution setting (3024x2024): for a 4K screen run `reims-ctl set macos --resolution 2560x1470` once, with the VM stopped.
Two monitors in one nested session: the tile moved from HEADLESS-1 (scale 1.5) to HEADLESS-2 (scale 2) and back, resized each time, ring route kept; the guest display follows the focused monitor at start only.
Memory: macos-nocopy runs with 6 GB: Safari with 4 tabs, macOS 67% free, no swap-outs; it took about 8.4 GB of the host's available memory. `corona-e2e.sh warm Safari second` (plain route, merged branch): PASS.

## 16. 60 fps on full.html: what the trace says (2026-12-24, read with no VM; branch GH-11-SixtyFps)

Script: `window/test/fps/trace-gpu-groups.py TRACE` (assigns each `cbdone` to the guest buffer whose `cenc`..`cbwalked` span holds its commit time, then groups GPU time by the buffer's encoders and dispatches). Trace: the 15.8 s full.html run in section 14 (ring12).

- One kind of guest command buffer holds 64% of all GPU time: 31 render encoders, 0 dispatches, 30.4-31.2 KB of ops, always on the same guest queue. 550 of them in 15.8 s (35/s, one every 22 ms at the median), 13.0 ms median (p10 9.1, p90 17.6, p99 27.6), 7.3 s of the 11.3 s. The next: 6 encoders (4-5 KB of ops), 742 buffers, 3.1 s, about 4.2 ms each. 715 one-encoder buffers cost 0.3 s in all.
- Counters over the same 15.7 s (`rtcounts`): 894 render passes/s, 1787 barriers/s (two per pass), 47 texture clears/s (167 MB/s), 63 over-copies/s of 4 KB each (258 KB/s). So the 31-encoder buffer is almost all of the 894 passes/s, the over-copies (a pass that reads what it renders) and the texture clears are small.
- A frame is about 2 such buffers plus about 2.5 of the 6-encoder ones: 34-42 ms of GPU per presented frame; 60 fps leaves 16.6 ms in all.
- The cost does not follow the window: a tile of 1/5 the area took 29 ms a frame instead of 34-42 (section 14). It follows the guest display: gpu per frame at 3792x2124 / 5120x2938 px was 43.7 / 64 ms (section 15), a fit of about 20 ms fixed plus 2.9 ms per megapixel of the display.
- metal2vulkan-runtime begins every pass with a render area of the whole smallest attachment (`pass.rs` `reach`; the draws' scissors only cut inside it) and the loads and stores Metal named. On a tile-based GPU (this host: Apple M2 Pro, Borealis) each pass with LOAD then reads and STORE writes back the attachment's tiles whatever the draws cover.

Likeliest causes, in order: (1) each of the 31 passes loads and stores a display-sized attachment (per-pixel part, about 0.4 ms a pass at 3024x1964), (2) a fixed cost per pass and per barrier pair (fixed part), (3) the GPU's clock under this load (not looked at: nothing in the trace). Not the cause: ring copy (1.5-2 ms), over-copies, texture clears, ScreenCaptureKit, the CPU.

## 17. 60 fps on full.html: what the pass timing says (night of 24 Dec)

Tools: `window/test/fps/fps-expA.sh` (nested session, VM with the changed Reims, legs of 15 s with the Reims pacing line, one table at the end; `LEGS="1512x982 1512x982:preempt 1512x982:skip 1512x982:timed"`), `fps-summary.py`, the metal2vulkan patches in `window/test/fps/m2v/` (opt-in `M2V_PASS_TIMES=<file>`, recording only while `<file>.on` exists; `.skip`, `.preempt` switch the two experiments in a running process), `build-reims-fps.sh` (Reims branch `fps-passes` of the public fork, own build folder).

What was measured (one Safari window with full.html at 3024x1964 guest pixels, 1176x676 point tile):
- GPU timestamps around each rendering cost a lot on this tile GPU (36 -> 115 ms per frame in one run, 28 -> 46 in another): use them for shares, not for absolute times.
- Not the render area: a full-window (2560x1470, 8 bytes a pixel) rendering that loads and stores everything costs 100-180 us; the whole-attachment load/store of cause 1 is cheap here.
- Not merging: only 204 of 25 567 renderings load what the previous one in the same command buffer stored into the same image.
- It is renderings that were interrupted and resumed: 15% of the renderings, 59-67% of the rendering time, all from one place, `feedback_moves` (render_encoder.rs: a draw reads an attachment of its own pass as a texture, so the rendering ends, one barrier moves the whole image to the attachment feedback loop layout, the rendering begins again and loads it). A resumed 2560x1470 rendering costs 2.5 ms (9.7 draws), a fresh one 0.35 ms. Every one of those draws reads at its own pixel (`beyond=0`), so the read does not need a layout change in principle.
- Bound: with `.skip` (feedback_moves does nothing, pictures wrong, a timing probe only) the same page, same session: 28-32 -> 15-19 ms GPU per frame, heavy command buffers 11 -> 1.8 ms, presents 25 -> 30-37/s (the page itself runs at 30 there). That is what the interruption and the layout moves cost together.
- `M2V_NO_FEEDBACK_LOOP=1` (input attachments, render pass objects, shadow copies, the path of a device without the loop) is worse: 11.7 presents/s, 59 ms.
- `.preempt` (a pass of a shape that needed a move before begins with the move recorded ahead of the rendering, no interrupt; correct pictures by construction) got the heavy command buffers from 8.4 to 3.1 ms in the best leg but the whole frame only from 28 to 26 ms; the runs are noisy (the page's state changes between runs), so it is not proven yet. The rest of the bound must be the two whole-image layout moves and rendering in the loop layout.
- Driver: Mesa Borealis has `VK_EXT_attachment_feedback_loop_layout` and `VK_KHR_dynamic_rendering_local_read` but not `VK_EXT_shader_tile_image`.

Cause 2 (barriers): the two barriers a pass costs are `PassStartBarriers` (memory barrier + layout moves of the attachments, render_encoder.rs ~1626) and `PassHomeBarriers` (~6503); a draw that reads an attachment adds a by-region barrier inside the rendering (`InPassBarriers`) and the move at `feedback_moves`. Merging consecutive passes on one attachment would save little (204 mergeable of 25 567).

Next: use `dynamicRenderingLocalRead` input attachments for the own-pixel reads (no layout move, no interruption), which is the tile-native path a Metal framebuffer fetch maps to.

### 17.1 Proof: local read against the feedback loop on this GPU (`window/test/fps/localread/`)

A standalone Vulkan program (`bench.c`, `build.sh`) renders 6 passes x 8 draws on one 2560x1470 RGBA16F image per command buffer; every draw after the first reads its own pixel. GPU time per command buffer, Apple M2 Pro (G14S B1), no other GPU work, three interleaved rounds, 200 frames each:

| way of reading | ms per frame | rounds |
|---|---|---|
| no read (floor) | 0.66 | 0.43 0.66 0.88 |
| feedback loop, rendering ended at the first reading draw and resumed (what metal2vulkan does now) | 48.1 | 48.7 48.1 47.6 |
| feedback loop, layout moved before the rendering begins (`.preempt`) | 46.2 | 47.3 45.1 46.2 |
| feedback loop, image kept in GENERAL | 46.2 | 48.9 40.7 48.9 |
| `VK_KHR_dynamic_rendering_local_read` input attachment, layout moved before and after each pass | 5.9 | 5.4 6.2 6.2 |
| local read input attachment, image kept in `RENDERING_LOCAL_READ` | 1.7 | 1.7 1.6 1.7 |

So the cost is the feedback loop itself, not the interruption: a sampled read of the attachment through the loop costs 46 ms here whether or not the rendering is interrupted, which is why `.preempt` gained little. A local read costs 6 ms (with the layout moves) down to 1.7 ms. The synthetic frame is an upper-bound shape (every pass reads, whole-image draws); the real page's heavy command buffers are 1/6 of this, so the real gain is smaller, but the order is the same.

### 17.2 Same session state, loop path against the render-pass (input attachment) path, and what comes next

The render pass object variant of the proof (`bench.c`, a GENERAL input attachment as `M2V_NO_FEEDBACK_LOOP=1` makes metal2vulkan do it) is as fast as local read with layout moves: 2.5 ms against 20 ms for the feedback loop at 600x400 (0.07 ms with no read at all). So the cost is the loop, and metal2vulkan already has an input attachment path (`render_pass.rs`, "own inputs"), which the loop device does not take.

Same state (one Safari window, full.html, 3024x1964 guest pixels, 3 plain legs of 15 s, untimed; `window/test/evidence/fps/ab-*-summary.txt`):

| path | presents/s | GPU ms per frame | heavy command buffer ms |
|---|---|---|---|
| loop (now), ab-loop-1 | 25.2 / 29.7 / 26.6 | 29.4 / 23.4 / 25.0 | 7.2 / 2.5 / 2.6 |
| input attachments (`M2V_NO_FEEDBACK_LOOP=1`), ab-noloop-1 | 40.3 / 29.9 / 30.0 | 19.3 / 12.9 / 13.8 | 4.9 / 1.5 / 1.6 |
| same, ab-noloop-2 (new VM start) | 55.6 / 30.1 / 29.9 | 14.1 / 13.5 / 13.8 | 4.9 / 1.6 / 1.7 |

(ab-loop-2 is void: the page was not running in its legs, 0 presents; a harness flake after a VM start.) The input attachment path halves the GPU time in this state, to 13-14 ms, which is within the skip probe's 15-19 ms. In the heavy two-window state it was worse (11.7 presents/s, 59 ms: whole-image shadow copies for the reads that are not own pixel).

The next cost is not the GPU: the legs after the first stay at exactly 30.0 presents/s (interval p50 33.3 ms) with the GPU 40% busy and 13.5 ms a frame; the first leg of a session reaches 55-59/s with the GPU 76-79% busy. So the frame cadence drops to half the display rate and stays there. That is pacing between the page (display link of the guest), the presents of Reims and the host, not the render cost.

### 17.3 The 30/s lock: a screenshot of the nested output (found 24 Dec night)

Method: one VM session, layers timed over the same seconds: the page's own `requestAnimationFrame` rate (pages report each second to `window/test/fps/repserver.py`, which stamps the host time: `/rep?...`), Reims presents and GPU time per frame (`pace-probe.sh`, the pacing line), the guest's own state (`pmset -g therm`: nominal; low power mode off; `NSScreen.maximumFramesPerSecond` 60, via `osascript -l JavaScript`), a light page (`pace.html`, 200x100 canvas), a full-size canvas with cheap drawing (`pace-big.html`) and `full.html`. Raw beacon logs: `window/test/evidence/fps/pace/`.

- A healthy session (input attachment path, `M2V_NO_FEEDBACK_LOOP=1`): page rAF 72/s, `pace.html` 70 presents/s at 9.6 ms GPU per frame, `full.html` 57 presents/s at 13.4 ms (77% busy).
- Then one `grim` (wlr-screencopy of the nested output) and the page's rAF is exactly 30.0 within 8 s, every page, GPU 40% busy; it stays 30 after the screenshot, through navigation, reload, pointer, focus, hide and show of Safari and a helper stop; only restarting Safari brings 60-72 back (pace-2). No effect from: QMP toggles of the pacing line, `hyprctl clients`, `hyprctl keyword monitor` (same mode and resized), pointer moves, clicks, typing, Escape (pace-4, in this order, one session).
- So the exactly-30 presents of every leg after the first one in the earlier runs (and of the "30/s" findings) came from the harness: `fps-expA.sh` took a screenshot at the end of each leg. It no longer does (`FPS_SHOT=1` brings it back). Not known yet: why a screencopy does this (guest vsync comes from the refresh thread of Reims' display; Hyprland's frame pacing of the hidden Reims window is the suspect) and whether a user's own screenshot of the real session does the same. Worth a note for Reims' author, not posted.

Runs without any screenshot (`ac-*-summary.txt`, 3 plain legs of 15 s per session, 3024x1964):
- Input attachments (`M2V_NO_FEEDBACK_LOOP=1`), 3 sessions: 29.0/28.8/28.9, 49.8/49.0/49.7 and 24.1/24.4/24.7 presents/s; GPU 18.6, 15.4-16.3, 24.8-25.2 ms per frame. Within a session the legs agree to 1-2%; between sessions it is 24 to 50: a state fixed at VM/page start (not found yet) decides, which is why legs of one session are not independent runs.
- Loop path (default), 3 sessions: void, 0 presents in every leg (`ring shows 0.5/s` while the page runs at 72 rAF in the guest; also ab-loop-2). 4 of the 5 loop sessions without grim and a held first minute were void; pace-1 (loop, with my probing) ran at 14-25/s. Cause unknown, so no loop number is reported from these runs; earlier same-state numbers are ab-loop-1 and pace-1.

### 17.4 Why a screenshot locked the guest at 30: Reims' window was put on a screen with no pixels (fixed in the fork)

Reims logs each present with the refresh count it was taken and answered at (`REIMS_VGPU_LOG=info,reims_vgpu::graphics::present_timing=debug`, `window/test/fps/present-timing.py`). Counting the refreshes per second in that log: a healthy session runs at 143.97 Hz (the nested output's rate), after one `grim` at exactly 60.000 Hz. The page's rAF is half of the refresh in both cases: 72 and 30. A log line added to `tell_screen` (reims-vgpu-window, `sdl/shell.rs`) shows what changed: before the screenshot SDL has the window on screen 1 (1200x700 at 144 Hz), after it on screen 2 with size (0, 0) at 60 Hz: one of the nested session's disabled outputs (eDP-1, HDMI-A-1: 0x0 at 60). A screen copy binds every output, SDL reports a change of screens, and the window was then said to be on a screen with no mode; Reims offers the guest its screen's rate, so the guest's display fell to 60 Hz and its Safari to 30 (half the refresh here) until the next display change.

Not the pacing of the hidden window's frame callbacks (hypothesis of the Desk): the refresh thread already runs on its own steady grid (`refresh_loop`), and the answers of the presents were prompt in the locked state (2 refreshes, 26 ms). The Reims window's answers were not the limit; the guest's own display rate was.

Fix (Reims fork, branch `fps-passes`, commit 6b0de5415): a screen with no pixels is never taken as the one the window is on; the last one is kept (the log says so). Regression test `window/test/fps/grim-lock-test.sh`: one grim, then the page's rAF 2-7 s later must be within 10% of before. Result with the fix: 71.8 before, 71.8 after, PASS; before the fix the same steps gave 72 then 30.0 (pace-7 and pace-8, and a dozen earlier sessions).

Open: the half-rate itself (a 60 Hz display gives a 30/s page, 144 Hz gives 72): on a Mac Safari follows the display's rate; here it takes half. It matters for the goal: the user's screen at 60 Hz would give a 30/s page whatever the GPU does, so 60/s needs a display of 120 Hz or more, or the cause of the halving found (guest vblank/answer timing: take-to-answer is 2 refreshes). Void sessions (0 presents while the page's rAF stops about 10 s after the load, `pace/rep-ad-noloop-1-void.log`) happen in both arms now (ad-noloop-1, ad-loop-2; before: ac-loop-1..3, ab-loop-2): not the loop path. Valid runs after the fix: loop 22.3/21.2/21.4 presents/s at 36-38 ms (ad-loop-1); input attachments 25.1/28.8/42.0 at 24.3/24.6/17.9 ms (ad-noloop-2), the last leg is not one of three equal legs: the state moves inside a session too.

### 17.5 Void sessions were the harness; first A/B with 3 valid sessions per arm

AGY's trace of the 7 void runs (all presents answered, VBLANK unbroken) pointed at the harness: the fallback that typed the address over a page that already ran (osascript is refused, -1743). `fps-expA.sh` now opens the page with `open -a Safari URL` over ssh (no keys; `FPS_OSASCRIPT=1` brings the old way back) and `repserver.py` logs each request (`rep.log.http`). Result: **6 sessions in a row valid, none void** (ae-*).

Same state, 1512x982 (3024x1964 at scale 2), full.html, two legs per session, window fix build (6b0de5415). Presents/s and GPU ms per frame:
- loop: s1 9.0/81.5 and 9.1/87.0 (slow session), s2 22.6/38.3 and 21.7/39.8, s3 19.8/38.4 and 19.5/41.0
- input attachments (M2V_NO_FEEDBACK_LOOP=1): s1 30.4/25.3 and 32.0/23.7, s2 34.3/21.0 and 39.2/20.5, s3 17.4/48.5 and 16.9/50.1
Medians: loop ~20/s, input attachments ~32/s, but one input-attachment session (s3) was as slow as loop with 48-50 ms GPU, and one loop session (s1) far slower: the spread between sessions (not within) is still there and not the reload. Not yet checked: image comparison, torn/stale.

REIMS_ANSWER_AT_SHOW=1 (answer each present at its show, hack ignoring in-flight reads, not safe): light page rAF 71.9 unchanged vs 72.0; full.html 58.5 vs 70.6 rAF. The page's rate did not depend on the answer time. A session with the nested output at 144 Hz gave a page rAF of 139.7 with 66.8 presents/s (hz60 run; the 60 Hz mode did not apply): the page can run at the full refresh, so the halving is not fixed.

### 17.6 Answering presents earlier (AGY's patch `REIMS_ANSWER_EARLY`, reviewed): no gain, stays off

The patch (reviewed line by line: `drain_ready` keeps the `reading` hold, so a present is never answered while a window draw may still read the surface it frees; `late` answers only when a refresh passed since the take; off by default) is in the Reims fork's working tree, not committed. 144 Hz nested, input attachments, full.html at 3024x1964, 3 sessions per arm (two legs each), presents/s and GPU ms per frame, page rAF median:
- off: 24.5/25.5 + 31.6/23.9 (rAF 69), 42.2/19.5 + 40.8/19.9 (72), 41.9/19.4 + 39.8/20.3 (72)
- late: 11.7/57 (rAF 37), 11.5/58 (36), 17.5/46 (47)
- show: 41.8/20.1 + 39.4/20.5 (72), 17.2/46 + 16.8/48 (48), 22.3/29 + 22.5/28 (56)
Torn check (`tear.html` whole page one pure color per frame, 40 `grim` shots per session, `tear-check.py`): 0 torn of 40 in all 9 sessions (two sessions' shots found no page color: window not in the shot). Weak: a cheap page, no GPU load; a stale-frame check is not done.
Result: the session-to-session spread (GPU ms per frame 19..59 in the same arm, same state) is larger than any effect of the answer time; `show` is no better than `off` (41, 17, 22 vs 24-31, 41, 41), `late` is worse. A wrong picture was not seen, but there is no speed to buy: the patch stays off. The cost that decides is the GPU ms per frame, and it varies by session with the same build and settings: next to look at (host GPU clock/power state per session).

### 17.7 The spread between sessions: Safari's tile size (512 vs 1024), not the host

Per second, read-only, beside 8 alternating sessions (`host-sampler.sh`, `host.csv`; sources on this kernel: hwmon macsmc power/fans/temperatures, cpufreq policies, power_supply, fdinfo; no GPU frequency or devfreq, debugfs denied): system power 13-23 W, fans 0, SoC 68-79 C, AC on, nothing else using the GPU, CPU 1.9/2.4-3.5 GHz. None of it goes with the slow sessions (fast and slow ones have the same range).

What does: **passes per present**. In-place sessions: fast 47-54 passes/present, 19-20 ms GPU; slow 110-123 passes/present, 46-48 ms (and 77-87 ms in ah-2/ah-4). Loop: fast 53, 37 ms; slow 120, 92 ms. Passes per second stay about the same (~2000 in place; GPU busy ~80% in all): the GPU does the same work per pass, the guest sends twice the passes per frame. Pass shapes (`spread/ah-*-shapes.txt`, timed legs): fast sessions run 512x512 and 512x74 tiles (0.12 ms each), slow ones 1024x1024 and 1024x148 tiles (0.36 ms each) plus 128x128 ones: WebKit's tile size is 512 in some Safari runs and 1024 in others, with the same window size. Page rAF follows: 72 fast, 37-49 slow.

A page reload (Cmd+R) in a slow session raised the page's rAF from 37 to 57 (reload-slow.sh, rl-1), so the tile size is decided when the page loads, not by the host. Open: what decides it (window size at load time, scale when Safari opens, a resize after the first load) and how the harness can open the page so that it is always 512; for the user, a page that comes up with 1024 tiles is slow until reloaded.

Loop vs input attachments, 4 sessions each (ag-*), presents/s (legs): loop 23.4/22.6, 14.6/16.4, 24.3/22.7, 8.3/8.1; input attachments 17.5/17.3, 17.6/17.1, 43.2/40.4, 37.1/37.1. Per pass the input attachments are about 1.6x faster (GPU ms per pass 0.38-0.42 vs 0.69-0.76 at the same tile size: 19 ms/48 passes vs 37 ms/53 passes); the session lottery (tile size) is a factor of 2 on top. Image comparison and stale check for input attachments: not yet done (the tear.html check on 9 sessions found nothing, weak).

### 17.8 What the tile size follows: the guest display's scale at the page's first layout

Page probes (full.html now sends `dpr`, `innerWidth/Height`, `screen.width/height` at load and every 500 ms) in 6 sessions (ai-*) and passes per present: the guest display is not at one mode while Safari opens. The helper starts at 1504x863 points @2 (3008x1726 px, the VM's default); the Reims window, floated at the screen's points (2560x1470 at the nested 4K at 1.5), leaves modes up to 2560x1470 px only (`winstream modes=1`: 2560x1470@1, 1280x735@2, ...), so the guest drops to one of them some 1-9 s after Safari opened: 2560x1470 at scale 1 or 1280x735 at scale 2 (the request 1512x982@2 = 3024x1964 px does not exist there). Final state and passes per present: dpr 1, screen 2560 (ai-1 59, ai-2 49, ai-4 56, ai-6 50: fast, 512 tiles) ; dpr 2, screen 1280x735 (ai-3 118: slow, 1024 tiles); dpr 1 but a first sample at 1504 (ai-5 115: slow, the layer was made at 2x first). Safari's window is 1176x586 points in both: at scale 2 the page is four times the pixels of scale 1.

So the "fast" sessions are mostly dpr 1, which the user never has (a laptop and its 120/144 Hz screens run at scale 2); the slow class is the real workload, and it is also the lottery's other side. The test must pick a mode that exists and wait for it: request 1280x735@2 (LEGS=1280x735), or settle the mode before the app opens. Opening the app after the helper's display line (aj-1..6) did not make it deterministic (2 of 6 slow: 61 59 59 61 | 118 47 118 passes) because the later drop is Reims' mode list changing, not the helper. An attempt at ordering in scripts/corona (helper first, app after: `CORONA_OPEN_LAST=1`) made the helper find no window (ak-1), so it is off by default.

### 17.9 Scale 2 with the mode fixed: still two classes (headline numbers are scale 2 from here)

With the guest display request at a mode that exists (1280x735 points at scale 2 = 2560x1470 px; the helper takes 1280x734@2) and a wait until the main screen is the same for 6 samples before the helper and the app start (`scripts/corona`, `CORONA_NO_SETTLE=1` skips), the page's first probe is dpr 2 on a 1280-wide screen in all 12 sessions (ak-1..6, al-1..6): the display-mode drift of 17.8 is gone. Still two classes, input attachments, full.html: **fast** 29.4-37.4 presents/s, 19-28 ms GPU, 49-55 passes/present, 512x512 + 512x74 tiles (8 of 12 sessions: ak-1..4, al-1, al-3..5); **slow** 11.2-15.9 presents/s, 53-74 ms, 116-120 passes/present, 1024x1024 + 1024x148 tiles (4 of 12: ak-5, ak-6, al-2, al-6). So the 512/1024 choice is not the display scale alone: at the same dpr, screen and window sizes WebKit picks either. The slow class costs a factor 2.5-3 in presents/s. Not yet known what decides it (AGY reads WebKit: Task C1).

### 17.10 Loop vs input attachments at scale 2 (1280x735 points), by tile class, full.html

6 sessions per arm, alternating, two legs each; presents/s / GPU ms per present / passes per present. The class (512 tiles: ~50 passes, 1024 tiles: ~118) is the session's lottery, so the arms are compared inside a class.
- 512 tiles: input attachments 43.2/19/47 + 40.8/20/48, 43.6/19/47 + 40.9/20/49, 40.8/20/49 + 41.1/20/48 (3 sessions); loop 21.9/37/55 + 22.6/40/54, 23.3/38/54 + 22.7/38/54, 22.4/37/55 + 22.5/39/54 (3 sessions). **Input attachments 41-44 presents/s against loop 22-23: 1.9 times.**
- 1024 tiles: input attachments 16.0/54/116 + 15.9/54/116, 16.0/53/117 + 16.0/53/116, 15.7/54/119 + 16.1/53/116 (3 sessions); loop 9.7/91/121 + 9.7/92/119, 9.5/93/122 + 9.8/92/118, 9.8/91/119 + 9.9/92/119 (3 sessions). **16 against 9.7: 1.65 times.**
Within a class the sessions agree to 5%: the spread is the class and nothing else. Neither arm reaches 60/s on this page (every pixel changes each frame, the heaviest page). Image comparison and stale-frame check for input attachments: still to do.

### 17.11 CORRECTION to 17.7–17.10: the harness shrank the screen, the "fast class" was scale 1

`fps-expA.sh` set the nested monitor to 1200x700@144 scale 1 after Reims had started. The Reims window shrank with it, the guest's mode list lost its scale-2 modes, and the guest fell to 2560x1470 at scale 1 (page dpr 1) a few seconds to 20 s after the page opened, at 144 Hz (which is also why a nested 60/120 Hz request never applied). Measured windows checked: am-noloop-1, ak-1, al-3, an-noloop-1 and an-loop-1 were at dpr 1, am-noloop-2 at dpr 2. So the 512-tile "fast" class of 17.7–17.10 was the scale-1 guest, the 1024 class was scale 2; the claim "mode fixed from the first probe" in 17.9 is wrong (only the first probe was looked at). What stays valid: the loop vs input-attachment ratios inside each scale. The an-* scroll numbers are scale 1.

Fix: `FPS_KEEP_MONITOR=1` leaves the nested monitor as the user's screen (`FPS_HL_MODE`, `FPS_HL_SCALE`), `LEGS=auto` sets no display override. A plain `corona open` at 3024x1964@120 scale 2 is stable (guest 1512x1012 points at 2x, 120 Hz, Safari window 1488x958).

### 17.12 Scale 2, 120 Hz (3024x1964), 3 sessions per arm: the real case

| page | loop | input attachments |
|---|---|---|
| full.html | 13.4–15.4 presents/s, 52–53 ms GPU/frame, ~60 passes, ~134 barriers | 20.5–21.7, 31–33 ms, ~58 passes, ~124 barriers |
| scroll.html (keys Down/Up) | 10.9–11.6, 59–61 ms, ~90 passes, ~200 barriers | 17.5–17.9, 32 ms, ~86 passes, ~172 barriers |

Sessions agree within a few percent (evidence/fps/tile/ao-*-summary.txt). Scrolling is slower than the heavy test page: more passes and barriers per present.

### 17.13 One scroll frame, input attachments (sf-1, timed)

- ~830 render passes/s; 260/s of them are full 3024x2024 (168 fmt 97, 79 fmt 44, load LOAD, 6–7 draws each); the rest are small (60% under 64k px: cursor, small layers). About 15–20 full-screen load+store passes per presented frame; all passes are separate encoders of the guest (resumed=0, cause=0), alternating over 4 full-size images.
- Pass GPU time from timestamps (start/end now written as `t0=`, `t1=`): inside the passes only ~5% of the wall (0.58 s of 12 s in the window), the gaps between passes ~60% (7.3 s) and ~35% idle. A full pass is ~0.17 ms inside, but ~1.8 ms gap before it, ~0.8 ms before the others. So the frame's time is not shading; it is what lies between passes. (The timestamps themselves cost: ~0.3 ms per pass, timed legs 61 ms/frame vs 32 untimed, so the gap figures are an upper bound.)
- Each pass starts and ends with a barrier ALL_COMMANDS -> ALL_COMMANDS (+ layout moves for the full-size images).
- Experiment `M2V_EXP_BARRIER` (record.rs, measuring only; `none` can give wrong pictures): narrowing (`narrow`) or removing (`none`) the memory barriers the passes owe changed nothing (scroll, input attachments, 2 sessions each): off 16.1/17.3 pres/s 32.7/32.3 ms, narrow 14.2/15.7 33.9/31.6 ms, none 15.3/11.6 33.2/35.6 ms. The memory barriers are not the lever. Layout barriers (image barriers with ALL_COMMANDS) were not changed by it, and are the next suspect, together with the per-pass cost of Metal-style encoders on the tile GPU (~0.37 ms per pass in total).
- Not yet answered: whether Safari or WindowServer's composite causes the repeated full-screen passes.

### 17.14 Layout barriers (ab18): no lever either

`M2V_EXP_LAYOUT=narrow|none` (pass.rs `layout_barrier`, measuring only) on scroll.html, input attachments, 2 sessions per arm: off 16.7/14.4 presents/s (33.8/34.1 ms GPU per frame), narrow 11.9/14.6 (38.1/31.9 ms), none 9.5/10.2 (33.8/34.9 ms). No gain (`none` is worse, probably a mix of noise and wrong ordering). Together with 17.13 (memory barriers: no gain) the stage masks of the barriers are not the cost of the gaps between passes. Open: the per-pass cost of the guest's ~86 encoders per frame, ~20 of them full-screen LOAD passes.

### 17.15 Idle ScreenCaptureKit stop (`sckidle=stop`) and dynamic-rendering local read (`M2V_LOCAL_READ=1`), scale 2 (`3024x1964@120`, 2 runs/arm)

Two levers built and tested at scale 2 (`3024x1964@120`, guest `1512x1012@2`, `FPS_KEEP_MONITOR=1`, `LEGS=auto`, `FPS_SHOT=1` on R1, screenshots visually verified crisp and pixel-identical across arms; runs `ar-{scroll,full}-{noloop-old,localread-old,localread-stop,noloop-stop}-{1,2}`):

1. **`winstream.c` `sckidle=old|skip|throttle|stop` (default `old`, commit `5f4fe08`)**: Under `nocopy=on`, `winstream` kept `top_stream` (ScreenCaptureKit) running at 60 fps 3024×2024 BGRA and copied every frame before discarding it, generating ~1:1 idle `RGFX_CMD_SURFACE_DOWNLOAD` (`op759`) calls and a second full-size `fmt=44` WindowServer composite (~35% of `sf-1` GPU time). `sckidle=stop` stops `top_stream` while `nocopy=on` is active (restarting immediately on fallback).
2. **`M2V_LOCAL_READ=1` (off by default, `m2v/0008`)**: Uses `VK_KHR_dynamic_rendering_local_read` set-3 input attachments inside dynamic rendering (`vkCmdBeginRendering`) for own-pixel attachment reads instead of `VkRenderPass2` objects (`M2V_NO_FEEDBACK_LOOP=1`), while keeping `feedback_loop` for beyond-own-pixel reads. Standalone Borealis microbenchmarks (`pass_bench`) showed `VkRenderPass2` with `pInputAttachments` costs ~420 µs/pass even on non-reading `CLEAR` passes (`54× 64×64 CLEAR`: 22.0–23.7 ms vs 0.58 ms in `vkCmdBeginRendering`). A real Borealis driver bug was found and worked around (`clear_unflushed` one-time flush on first in-place read of a `LOAD_OP_CLEAR` colour, matching RADV Mesa 26.3.2).

| Page | Arm | Pres/s (R1 / R2, mean) | Ring diff/s | GPU p50 (ms) | GPU p99 (ms) | Busy | Passes/pres | `in_place` / `loop` / `shadow` | `op759` | `ring-copy` GPU/frame |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `scroll.html` | `noloop-old` | `19.0 / 17.8` (18.4) | `21.5 / 19.0` | `29.3 / 31.5` (30.4) | `64.7 / 74.6` | 66% | `86.8 / 86.2` | `29.8k / 0 / 4.4k` | `393 / 359` | `0.86 ms` |
| `scroll.html` | `localread-old` | `15.8 / 17.1` (16.5) | `18.0 / 19.5` | `34.5 / 34.8` (34.6) | `78.2 / 74.1` | 63–67% | `88.8 / 87.3` | `24.8k / 2.4k / 0` | `351 / 342` | `~1.7 ms` |
| `scroll.html` | `localread-stop` | `20.1 / 21.0` (20.6) | `23.0 / 23.5` | `30.2 / 28.3` (29.2) | `38.2 / 35.7` | 56% | `59.7 / 59.6` | `30.8k / 2.2k / 0` | `27 / 31` | `1.73 ms` |
| `scroll.html` | **`noloop-stop`** | **`21.4 / 21.8` (21.6)** | **`23.0 / 25.0`** | **`28.3 / 26.5` (27.4)** | **`33.8 / 32.3`** | **53–58%** | `59.6 / 62.2` | `30–37k / 0 / 4.0–5.6k` | **`49 / 31`** | **`0.81–0.84 ms`** |
| `full.html` | `noloop-old` | `22.8 / 22.4` (22.6) | `22.5 / 24.0` | `29.3 / 29.4` (29.4) | `41.0 / 38.2` | 66–68% | `59.6 / 60.3` | `35.5–45.1k / 0 / 6.9–8.5k` | `726 / 898` | `0.87 ms` |
| `full.html` | `localread-old` | `20.3 / 19.9` (20.1) | `20.5 / 21.0` | `34.7 / 33.8` (34.2) | `41.5 / 41.1` | 68–70% | `60.0 / 59.7` | `39.0–39.6k / 4.6–4.7k / 0` | `782 / 810` | `~1.8 ms` |
| `full.html` | `localread-stop` | `24.3 / 24.3` (24.3) | `23.0 / 23.5` | `29.5 / 29.4` (29.4) | `41.7 / 41.8` | 72% | `55.6 / 55.8` | `43.3–44.5k / 5.2–5.3k / 0` | `45 / 42` | `1.86 ms` |
| `full.html` | **`noloop-stop`** | **`28.9 / 25.2` (27.1)** | **`27.5 / 25.5`** | **`24.5 / 28.1` (26.3)** | `37.1 / 39.5` | **72.3%** | **`52.8 / 55.9`** | `47.5–50.2k / 0 / 8.5–9.1k` | **`30 / 40`** | **`0.85–0.87 ms`** |

Findings:
- **`sckidle=stop` wins cleanly on both modes (+17–25% presents/s, −3 to −5 ms GPU p50)**: halves scroll GPU p99 (`65–78 -> 32–38 ms`), drops scroll passes/present by ~31% (`86–88 -> 60`), and eliminates steady-state `op759` (`350–900 -> 27–49`, startup only).
- **`localread` with `feedback_loop` enabled lost ~3–5 ms/frame to `noloop`**: keeping `VK_IMAGE_USAGE_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT` on render targets doubled `window-ring-copy-gpu-ns` (`0.81–0.87 ms -> 1.73–1.86 ms/frame`, consistent with Borealis disabling compression on feedback-loop images) AND `localread` still hit 2.2–5.3k `feedback_loop` reads vs `noloop`'s shadow copies. Combined mode (`M2V_NO_FEEDBACK_LOOP=1` + `M2V_LOCAL_READ=1`, `m2v/0009`: dynamic rendering + local-read + shadow fallback, zero `ATTACHMENT_FEEDBACK_LOOP_BIT_EXT`, zero `VkRenderPass` objects) is implemented and validated with `VK_LAYER_KHRONOS_validation` (0 validation errors); VM measurement follows next.
- **Sandbox telemetry note**: `host.csv` reports `qemu_gpu_ns == 0` and `other_gpu_ns == 0` (and `runtime_active_time` delta 0 µs) when `host-sampler.sh` runs inside the agent sandbox; run `host-sampler.sh` outside the sandbox if GPU fdinfo accounting is needed.

### 17.16 Frame timeline and where the GPU sits idle (`ar-*-noloop-stop-*`, exact 15.55 s measured legs)

Using `legs.tsv` + `rtcounts` wall-clock alignment against `cbdone` (`gs`, `ge`, `ke`, `done`) and `rtmetrics` (`d_sub`, `r0jobs`, `d_over`), every GPU idle interval between consecutive CB GPU windows `[prev.ge, cur.gs]` in the measured leg was classified:

1. **`full.html` (`ar-full-noloop-stop-1`, 15.55 s leg, `28.9 pres/s`, `3,147` CBs, `2,969` `vkQueueSubmit2` calls = `191.9 submits/s`)**:
   - **GPU busy = `11,243.6 ms` (`72.3%`), GPU idle = `4,302.9 ms` (`27.7%`)**, 0 overlapping GPU intervals.
   - **Guest starvation (Cat A) = `0.0%`**: 5–10 CBs are queued ahead at all times.
   - **Idle Cause 1 — Per-CB host serialization & submit gap (`<= 3 ms`, BIGGEST GAP on `full.html`): `2,772.5 ms` (`17.8%` of wall time, `n = 2,987` gaps, `p50 = 0.65 ms, p90 = 1.92 ms`)**.
     - `m2v` submits almost every CB in its own `vkQueueSubmit2` (`1.06 CBs/submit`, `rt-held-for-room = 4,445` over the session) because every WindowServer/WebContent CB ends with `evsignal`, triggering `submit.rs::waits_for_room()` once `fifo.in_flight` hits `room()` (`len < 2`, or `len < 3 && behind <= 16 ms`).
     - **85% of all gaps (`2,670 / 3,146`, `4,079.3 ms` = `26.2%` wall)** have `cur.gs >= prev.done`: the next CB does not start on the GPU until AFTER `m2v-complete` retires the previous CB on the host (`p50 = 0.77 ms, p90 = 2.16 ms`, vs `p50 = 0.41 ms` for the 476 overlapping pairs).
     - Standalone Borealis microbenchmark (`submit_gap_bench`, 40 CBs on M2 Pro, NOT a VM measurement): 1 submit of 40 CBs = `0.001 ms/gap`; 40 back-to-back submits (no wait) = `0.001 ms/gap`; 40 back-to-back submits chained by timeline semaphore wait→signal = **`0.195 ms/gap`**; 40 submits with host wait between each = **`0.225 ms/gap`** (plus host wakeup & `m2v-submit` lock/prep → `0.65–1.92 ms` in Reims).
   - **Idle Cause 2 — `11–14 ms` stalls adjacent to `window-ring-copy`: `1,437.1 ms` (`9.2%` of wall time on `noloop-stop`; `1,855.4 ms` = `11.9%` on `localread-stop`)**.
     - `124` gaps `> 3 ms` immediately **before** `ring_copy` (`1,285.3 ms` = `8.3%` wall, `p50 = 11.86 ms`, sharp histogram peak `11–12 ms: 41, 12–13 ms: 37, 13–14 ms: 13`) + `12` gaps immediately **after** `ring_copy` (`151.8 ms` = `1.0%` wall, `p50 = 14.74 ms`). Identical `11–14 ms` distribution on `localread-stop`.
     - Between any two non-`ring_copy` CBs (`> 3 ms`): only `23` gaps (`91.6 ms` = `0.6%` wall, max `5.53 ms`, zero `11–14 ms` stalls; down from `1,105.2 ms` = `7.1%` wall in `noloop-old`, quantifying SCK `op759` stall removal).
     - Verified real wall time (`CLOCK_MONOTONIC` `done` jumps `+13–19 ms`), zero hidden `m2v` submits (`d_sub == cbdone`), all `r0jobs < 0.5 ms`. Suspect: `ring_copy` exported dma-buf / `VK_QUEUE_FAMILY_FOREIGN_EXT` + `wait_until_completed()` or host ring-slot wait (~28% of presents on `full.html`, vs only `0.7%` on `scroll.html`).
   - **Representative single-frame timeline (`ar-full-noloop-stop-1`, `t = 57.63..94.30 ms`, `36.67 ms` total)**: `28.58 ms` GPU busy (`0.26 + 3.86 + 0.25 + 4.31` WebContent + `10.56 + 7.56` WindowServer + `1.05 + 0.73` display/ring-copy) + `8.06 ms` (`22%`) GPU idle across 8 inter-CB gaps (`0.73, 0.35, 0.63, 0.35, 3.09, 1.10, 1.18, 0.63 ms`), with `~12 ms` ring-copy stalls hitting ~28% of frames on top.

2. **`scroll.html` (`ar-scroll-noloop-stop-2`, 15.53 s leg, `21.8 pres/s`, `1,309` CBs, `1,122` submits = `75.4/s`)**:
   - **GPU busy = `9,003.6 ms` (`58.0%`), GPU idle = `6,525.0 ms` (`42.0%`)**.
   - **Idle Cause 1 (BIGGEST GAP on `scroll.html`) — Harness scroll-injector dead pauses (Cat A): `4,446.8 ms` (`28.6%` of wall time)**, including `28` dead pauses `> 30 ms` (`3,740.3 ms` = `24.1%` wall) firing **every ~640 ms (`130–180 ms` each)**.
     - Root cause: `fps-expA.sh:94` runs `while sleep 0.05; do inject key $k $k $k; done`, and `window/host/inject.c:33` calls `usleep(400000)` (400 ms) on every invocation after creating the virtual keyboard. So 450 ms of every ~630 ms cycle emits no keys and Safari decelerates to a stop. During active scroll bursts, `scroll.html` runs at `p50 interval = 31.5 ms` (~31.7 pres/s); `fps-expA.sh`/`inject.c` are kept unchanged for apples-to-apples A/B until Desk approves changing the harness.
   - **Idle Cause 2 — Per-CB serialization/submit gap (Cat C): `1,444.3 ms` (`9.3%` of wall time, `n = 1,180`, `p50 = 0.99 ms, p90 = 2.03 ms`)**: same serialization (`918/1,180` have `cur.gs >= prev.done`, `p50 = 1.50 ms` vs `0.38 ms` overlapping); `ring_copy > 3 ms` stalls are only `104.3 ms` (`0.7%`).

### 17.17 `ab21`: `noloop-stop` vs `lrshadow-stop` (`M2V_NO_FEEDBACK_LOOP=1 M2V_LOCAL_READ=1`), scale 2 (`3024x1964@120`), and Item 1 (`11–14 ms` stall) pre-probe findings

Interleaved A/B (`ab21-lrshadow-stop.sh`, build `20261225-100534-fps-6b0de5415`, `corona-m2v-fps` @ `7f29e7009`, patch `0009`), 2 runs/page at `3024x1964@120` scale 2 (`dpr=2` in 8/8 runs, `rc=0`, `FPS_SHOT=1` on R1, outputs `as-{scroll,full}-{noloop,lrshadow}-stop-{1,2}`):

| Page | Arm | Pres/s (R1 / R2, mean) | GPU p50 ms | GPU p99 ms | Busy % | Passes/s | Barriers/s | Ring different/s |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `scroll.html` | `noloop-stop` | `21.1 / 21.4` (**21.25**) | `28.3 / 27.5` | `34.3 / 33.9` | `54% / 54%` | `1280 / 1308` | `2575 / 2633` | `22.0 / 23.0` |
| `scroll.html` | `lrshadow-stop` | `22.2 / 21.1` (**21.65**) | `26.1 / 28.2` | `33.1 / 32.9` | `53% / 55%` | `1300 / 1282` | `2615 / 2580` | `25.0 / 24.0` |
| `full.html` | `noloop-stop` | `27.9 / 25.3` (**26.60**) | `25.4 / 29.0` | `36.3 / 40.6` | `72% / 73%` | `1507 / 1404` | `3156 / 2918` | `28.0 / 25.0` |
| `full.html` | `lrshadow-stop` | `25.4 / 26.3` (**25.85**) | `28.7 / 27.3` | `42.3 / 38.6` | `74% / 73%` | `1401 / 1430` | `2908 / 2973` | `24.5 / 26.0` |

- **Path proof**: All four `lrshadow-stop` runs ran with `VkRenderPass = 0`, `VkFramebuffer = 0`, `feedback_loop = 0`, `in_place = 25,517–50,959`, `shadow_copies = 3,776–9,268`, confirming dynamic rendering `local_read` + shadow copies ran cleanly without `VK_IMAGE_USAGE_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT` (`ring-copy` stayed at `0.80–0.85 ms`, matching `noloop-stop`).
- **Visual check**: All four R1 screenshots (`as-{scroll,full}-{noloop,lrshadow}-stop-1/leg-auto.png`) inspected and match with crisp rendering, translucent tab bar intact, and no corruption.
- **Verdict**: Dead heat within run-to-run noise (`scroll`: `+0.40 pres/s`, `full`: `-0.75 pres/s`). Dropping `VK_IMAGE_USAGE_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT` (restoring Borealis colour compression) accounts for the entire gain; `VkRenderPass` subpass input (`noloop-stop`) and dynamic rendering `local_read` (`lrshadow-stop`) perform identically on Borealis. `noloop-stop` stays the reference arm.

**Item 1 (`11–14 ms` stall before `ring_copy`) — pre-probe trace findings (`as-full-noloop-stop-1`, `ar-full-noloop-stop-1`, `as-scroll-noloop-stop-1`)**:
- The bimodal `11–14 ms` stall occurs **only on `full.html`** (`87` gaps `>10 ms` in the 15.5 s leg of `as-full-noloop-stop-1`, `98` `>5 ms` totaling `1,189.7 ms` in `ar-full-noloop-stop-1`) and **never on `scroll.html`** (`0` gaps in `11–15 ms` in `ar-scroll-noloop-stop-1`).
- In `rtcounts` over the 16 s leg: `full.html` triggers **`m.texture_clears = 1,402–1,439` (`5.13–5.29 GB`) across `281–283` `texture_clear_barriers`** (`~5` textures / `~18 MB` per batch), whereas `scroll.html` triggers only **`2` clears (`0.06 GB`) across `2` barriers**.
- Because `cbdone` only timestamps guest/ring command buffers and `kernel_end` marks staging (`CbInner::scheduled`) rather than `vkQueueSubmit2`, the existing trace cannot separate (a) `Upload::home` (`Zeroing::record`) GPU time, (b) exported-surface release sync_file waits (`crate::release::waits`), or (c) `submit.rs` host hold/submit time.
- Added opt-in `M2V_STALL_TRACE=<path>` (patch `0010`, default off) logging `S` (`submit()` timestamps around `last.home`, `release::waits` including non-blocking `poll(POLLIN, 0)` on sync_files, `core.queue` lock, and `vkQueueSubmit2`) plus `U`/`I`/`C`/`P` (calibrated GPU start/end and raw GPU span for every `Upload`, `CopyIn`, and `Command`). Also updated `fps-expA.sh` to archive `~/.cache/corona/win.log` (`CORONA_PROBE=1` input-to-picture latency) and support `FPS_SCROLL=cont` (`inject scroll`) as a separately named continuous-scroll leg without changing `FPS_SCROLL=1`.
