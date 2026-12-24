# One macOS window as one Wayland window: design (GH-7)

Status: design written before any guest code runs. What is proven is marked **proven**, what is a bet is marked
**to prove**, and the first thing to prove in the VM is listed at the end.

## The short answers

1. **Can the guest helper be built without Xcode and without a new licence? Yes, and cleanly.** With clang and
   `ld64.lld` on Linux, our own declarations instead of Apple's headers, and a stub `libSystem.tbd` we wrote
   ourselves (a text file naming the three or four libSystem symbols we import). Every framework is reached at run time
   with `dlopen` and `dlsym`. No Apple SDK file is shipped, fetched or read, and neither Xcode nor the Command Line Tools
   (and their licence) are involved. **Proven so far:** `window/agent/build.sh hello` makes an arm64 Mach-O
   (`LC_LOAD_DYLIB /usr/lib/libSystem.B.dylib`, `LC_CODE_SIGNATURE` ad-hoc, added by the linker) in seconds. **To prove:**
   that macOS 27 runs it (dyld accepts the stub-linked, ad-hoc signed binary) and lets it dlopen CoreGraphics. That is
   the first test after the reboot, a ten-second one.
2. **The things that need Apple's SDK, and the way around them.** Header-only conveniences (struct layouts, enum values,
   Objective-C class and method declarations) must be written by hand from the public documentation, and a mistake
   there is a crash, not a compile error. Objective-C blocks (ScreenCaptureKit's completion handlers) are built by
   hand from Clang's published Block ABI document. An Objective-C delegate class is created at run time with the
   public runtime calls (`objc_allocateClassPair`, `class_addMethod`). It is more verbose than Swift, and it is the
   price of no SDK. The Swift route (Swift for Linux cross-compiling) is **not** clean: linking against the system
   frameworks needs Apple's SDK (`.tbd` stubs and swiftmodules), which we may not ship or fetch.
3. **Step zero needs no compiler at all** (see "Rungs"): JXA plus the system's own `screencapture -l` and
   `osascript`, to prove the window list, the permissions and the host side before the C agent exists.

## Architecture

```
 macOS guest (headless desktop)                          Linux host (Aurora, Hyprland)
 ┌──────────────────────────────┐   TCP 10.0.2.2:PORT   ┌───────────────────────────────────┐
 │ corona-agent (our binary)    │ ───────────────────►  │ corona-win (our Wayland client)   │
 │  window list + events        │   one connection,     │  one xdg_toplevel per window      │
 │  per-window pixels           │   binary framing      │  xdg_popup for menus and sheets   │
 │  AX resize / focus / close   │ ◄───────────────────  │  scales the last frame while the  │
 │  input injection             │   configure, input    │  app catches up                   │
 └──────────────────────────────┘                       └───────────────────────────────────┘
```

### Transport (v1: TCP to the host's loopback; v2: shared memory for pixels)
- **Why TCP:** it needs no new QEMU device and no kernel driver in the guest, and it is **proven** to work today: the guest
  reached a host web server at `10.0.2.2:8099` in GH-4. macOS has no vsock driver for QEMU, so vsock is out.
- The host listens on `127.0.0.1` only (QEMU's user network connects from the host's loopback). A token read from a
  mode-600 file and sent first by the agent keeps other local processes from connecting; the token is delivered to the
  guest over the SSH channel that already exists. (A Unix socket behind `guestfwd` would be tidier, but `reims-ctl`
  does not expose the `-netdev` line, so it is left for later.)
- **Why a copy first:** the measure of "is it zero-copy" (the open question in the Endgame comment) needs a working
  copy version to compare with. v2 puts the pixel data in a shared-memory region the guest and host both map (the
  reims-vgpu pool or an `ivshmem` device) and keeps the same messages, with the frame message carrying an offset
  instead of the bytes.
- Framing: `u32 length, u32 type`, little endian, then the body. All messages are fixed binary structs plus
  length-prefixed strings, so the C agent and the C host need no JSON library. Defined in `window/proto.h`.

### What the guest sends (public APIs only)
| Need | API | Notes |
|---|---|---|
| Window list, owner, title, layer, on-screen, frame | `SCShareableContent` (ScreenCaptureKit): `SCWindow.windowID, title, frame, owningApplication, windowLayer, isOnScreen`; also `CGWindowListCopyWindowInfo` | Titles need Screen Recording permission. Granted in the test VM only. |
| Pixels of one window | `SCStream` with `SCContentFilter(desktopIndependentWindow:)` per window | Works for covered and off-screen windows. BGRA, `queueDepth` 3, no cursor. Each frame has `SCStreamFrameInfo` dirty rects and a status (idle when nothing changed): damage tracking for free. |
| Why not `CGWindowListCreateImage` | | Obsoleted in recent macOS releases, and it screenshots, it does not stream. |
| Window events (created, destroyed, moved, resized, title, focus) | Accessibility: `AXObserver` on each app (`kAXWindowCreatedNotification`, `kAXUIElementDestroyedNotification`, `kAXResizedNotification`, `kAXTitleChangedNotification`, `kAXFocusedWindowChangedNotification`) | Needs Accessibility permission (test VM only). Runs on a CFRunLoop thread. |
| Matching an AX window to an SCWindow | pid + title + frame | The shortcut (`_AXUIElementGetWindow`) is private: not used. |
| Set size and position | `AXUIElementSetAttributeValue(kAXSizeAttribute / kAXPositionAttribute)`, then read back | There is no public min/max-size attribute: **the agent reports the size the app actually took** (the Endgame comment's point), and the host turns repeated refusals into `xdg_toplevel` min/max hints. |
| Focus, raise, close, minimize, fullscreen | `kAXRaiseAction`, `kAXFocusedAttribute`, the close button's `kAXPressAction`, `kAXMinimizedAttribute`, `AXFullScreen` | |
| Input | `CGEventCreateMouseEvent` / `CGEventCreateKeyboardEvent` + `CGEventPostToPid` (public), window-relative coordinates turned into screen coordinates | Needs Accessibility. Text and IME later through the pasteboard path. |
| Menu bar | AX tree of `kAXMenuBarAttribute` | Later (step 5). |

### Popups, menus, sheets
- A popup is a separate window. SCK lists it with a high `windowLayer` (menus 101, popovers and tooltips between),
  same owner pid as its parent. The agent names its parent: the toplevel of the same pid that is focused or that
  contains the popup's anchor, and sends the popup's frame **relative to the parent**.
- Host: `xdg_popup` with an `xdg_positioner` (anchor rect and offset from the message, `constraint_adjustment` none:
  the guest already placed it). Dismissal: when the guest removes the window, the host destroys the popup; when the
  compositor sends `popup_done`, the host tells the guest to close it (Escape or `AXCancel`). Sheets are children that
  move with the parent: shown as modal toplevels or as popups with a parent (decide in step 4 from what apps do).

### The host as a Wayland client (`window/host/corona-win.c`)
- One `xdg_toplevel` per window. `app_id` is `corona.<bundle id>` so Hyprland rules can match; the title follows the
  guest's; min and max size from the guest's report.
- **Buffers:** v1 `wl_shm` (ARGB8888, premultiplied: the Wayland default, which is also what macOS composes), double
  buffered, released by `wl_buffer.release`. v2 `linux-dmabuf` (zero-copy from the shared GPU pool).
- **Scaling and the resize loop:** the surface's logical size follows the compositor's configure, set through
  `wp_viewport.set_destination`, so the last frame is scaled while the app redraws at the new size (no black flash).
  `wp_fractional_scale_v1` gives the output scale; the agent captures at `scale x points`.
- **Resize back to the guest:** the compositor's `xdg_toplevel.configure(w, h)` → `ack_configure` → a `CONFIGURE` message.
  At most one in flight per window; while the guest has not answered, newer configures overwrite the pending one (an
  interactive tile resize sends dozens a second, only the latest matters). The guest's `GEOM` answer (the size
  it really took) makes the host drop the viewport scaling once a frame of that size is committed.
- **Tiling:** nothing special in the client. Hyprland tiles any `xdg_toplevel`; the user's dwindle layout, gaps and
  borders apply. Window rules (`corona.*`: no blur, no animations if it looks better) are test-only for now.
- **Focus and input (step 2):** `wl_seat` pointer and keyboard on the surface, translated to window coordinates and
  macOS key codes (Linux Ctrl mapped to Command is a user setting, off by default here).

### Messages (summary; the exact structs are in `window/proto.h`)
Guest to host: `HELLO(token, version, caps)`, `WIN_ADD(id, kind toplevel|popup, parent, app, bundle, title, w, h, scale, min/max)`,
`WIN_TITLE`, `WIN_GEOM(id, x, y, w, h)` (what the app really has), `WIN_FRAME(id, w, h, stride, format, nrects, rects, pixels)`,
`WIN_REMOVE`, `WIN_FOCUS`.
Host to guest: `CONFIGURE(id, w, h)`, `CLOSE(id)`, `FOCUS(id)`, `POINTER(id, x, y, buttons)`, `KEY(id, code, down)`.

## Rungs (what runs when)
0. **No compiler.** JXA lists windows (`CGWindowListCopyWindowInfo` through the ObjC bridge), `screencapture -l <id>` makes
   a PNG of one window (a system tool: public, but a process per frame, a few frames a second), `osascript` moves and
   resizes through System Events. Proves permissions, the transport and the host side on real windows. Expected slow.
1. **C agent, built as above**, with SCStream and AX observers. First proof: the hello binary runs.
2. Pixels over the TCP copy with dirty rects and LZ4 (`libcompression`'s `COMPRESSION_LZ4` is in the system; liblz4 on
   the host decodes). Measure fps, latency, CPU on both sides.
3. Input and focus. 4. Resize loop with Hyprland's tiling. 5. Popups. 6. Zero-copy.

## What can be tested with no guest (this branch)
`window/host/corona-win` plus `window/host/fake-guest` (a C program that speaks the same protocol, draws animated
windows, honours `CONFIGURE` and has a minimum size to test the "app took another size" case), run in a headless
Hyprland with Omarchy's own look-and-feel and window rules, no autostart and no bindings (`window/test/`).

## Risks, in order
1. dyld or the kernel refusing the hand-linked binary (to prove first; the fallback is Zig's cross-compiler, which brings
   its own libSystem stubs, or JXA only).
2. Hand-declared Objective-C and block ABI mistakes in the agent (a crash, found by running; small test programs first).
3. Per-window SCK streams may not stay cheap with many windows; the copy path may be the bottleneck over slirp (measure).
4. AX cannot move some windows (sheets, panels, apps that refuse) and gives no min/max size: handled by reading back.
