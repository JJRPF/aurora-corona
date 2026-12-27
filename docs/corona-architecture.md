<!-- SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later -->
# Corona Architecture & Release Roadmap (Aurora Silicon)

**Corona** (`aurora-corona`) presents macOS applications running inside a KVM guest (via [reims-vgpu](https://github.com/steelbrain/reims-vgpu) on Apple Silicon Linux) as first-class Wayland windows tiled natively alongside Linux apps on Aurora (Hyprland / Omarchy).

Linux owns the hardware and compositor; macOS remains an unmodified guest with System Integrity Protection (SIP) enabled. Nothing of Apple's (code, SDK headers, firmware, or disk images) is stored or distributed in this repository.

---

## 1. High-Level System Architecture

```text
+-------------------------------------------------------------------------+
| macOS Guest VM (KVM + reims-vgpu, SIP enabled)                          |
|                                                                         |
|  +-------------------------+    +------------------------------------+  |
|  | macOS Apps (Safari,     |    | CoronaAgent.app (LSUIElement=true) |  |
|  | TextEdit, Notes, ...)   |<-->|  org.aurora-silicon.corona.agent   |  |
|  +-------------------------+    |  - Accessibility / window tracking |  |
|               |                 |  - Non-overlapping plane packer    |  |
|               v                 |  - App catalog scanner             |  |
|  +-------------------------+    |  - URL/file AppleEvent handoff     |  |
|  | WindowServer / Metal    |    |  - Multi-app launch & input bridge |  |
|  +-------------------------+    +-----------------+------------------+  |
|               |                                   |                     |
+---------------|-----------------------------------|---------------------+
                | VirtIO GPU / metal2vulkan         | Control TCP (proto.h
                v                                   | + handoff-proto.h)
+---------------|-----------------------------------|---------------------+
| Aurora Linux Host (Apple Silicon, Honeykrisp VK)  |                     |
|               v                                   v                     |
|  +-------------------------+    +------------------------------------+  |
|  | Reims GPU Process       |    | Corona Host Daemon (coronad /      |  |
|  |  - Honeykrisp Vulkan    |    |   persistent corona-win)           |  |
|  |  - Exported DMA-BUF     |===>|  - zwp_linux_dmabuf_v1 + syncobj   |  |
|  |    8-slot ring (plane-  |    |  - wp_viewporter per-window crop   |  |
|  |    proto.h, SCM_RIGHTS) |    |  - xdg_toplevel / xdg_popup        |  |
|  +-------------------------+    |  - XDG .desktop catalog generator  |  |
|                                 |  - xdg-open URL & file handoff     |  |
|                                 +-----------------+------------------+  |
|                                                   | Wayland             |
|                                                   v                     |
|                                 +------------------------------------+  |
|                                 | Hyprland / Aurora Desktop          |  |
|                                 +------------------------------------+  |
+-------------------------------------------------------------------------+
```

### Proven Baseline Today

Already working in this repository (see `window/DESIGN.md`, `window/NOCOPY.md`, and `README.md`):

- **Zero-copy DMA-BUF ring (`nocopy=on` / `nocopy=fast` / `speed2`)**: Reims renders the guest scanout into an 8-slot compressed tiled `XRGB8888` DMA-BUF ring (`0x0c00000000000002`, upgraded from the initial 5-slot linear ring) and hands fds + DRM syncobj timelines over a `SOCK_SEQPACKET` Unix socket (`window/nocopy/plane-proto.h`). `corona-win` imports each buffer once and crops each macOS window onto its own `xdg_toplevel` with `wp_viewporter`, eliminating CPU pixel readback and 22–57 MB TCP frame copies.
- **No-SDK guest toolchain**: Guest helpers build cleanly on Linux (`clang --target=arm64-apple-macos14`, `ld64.lld`, our own `libSystem.tbd` stub, runtime `dlopen`/`dlsym`) or on macOS against public frameworks only.
- **Input, menus, resizing, fullscreen, and clipboard**: Pointer, scroll, keyboard, macOS menus exposed in an Omarchy-themed top bar, Hyprland tiling resize loop, fullscreen interception, and opt-in text clipboard sharing.
- **Measured GPU progress (`window/NOCOPY.md` §14–§17 and `speed2`)**:
  - Copy baseline: ~130–140 ms typing/scroll latency, 7–10 fps full-window motion.
  - Early DMA-BUF ring (`M2V_NO_FEEDBACK_LOOP=1` + `sckidle=stop`, 5-slot linear, scale 2 `3024x1964@120`): ~60 fps small updates, 26–29 presents/s `full.html`, 21–22 presents/s `scroll.html`, 0.81–0.87 ms ring-copy GPU cost, 0 torn frames verified.
  - Current `speed2` baseline (8-slot compressed tiled ring `0x0c00000000000002`, `M2V_LOCAL_READ=1` + `M2V_SUBMIT_DEEP=1`, `sckidle=stop`): ~60 fps `full.html` and ~35 fps `scroll.html` at 3K@2x, 0.30–0.50 ms ring-copy GPU cost, and `1440p 1x` default on 4K/5K displays.

### Why a Release Architecture Redesign Is Needed

The prototype spawns one transient `/private/tmp/winstream` helper and one `corona-win` client per `corona open APP` invocation, relies on hardcoded developer paths, restarts the agent between apps, and keeps static 6–8 GB guest RAM allocated whenever the VM is running. Turning Corona into a release-quality Aurora component requires three incremental phases plus a parallel GPU performance track.

---

## 2. Three-Phase Release Roadmap

### Phase 1 — Guest Foundation (`CoronaAgent.app`)

**Goal**: Replace ad-hoc per-app helper binaries with a single, clean, always-on macOS agent bundle (`CoronaAgent.app`) and its core multi-app layout and handoff primitives.

| Component | Location | Responsibility |
|---|---|---|
| App Bundle Manifest | `window/agent-app/Info.plist.in` | `LSUIElement=true` background UI-less bundle (`org.aurora-silicon.corona.agent`), `http`/`https`/`mailto` URL handlers, and configurable `CFBundleDocumentTypes` handoff declarations. |
| Multi-App Plane Packer | `window/agent-app/packer.{h,c}` | Dependency-free C11 non-overlapping 2D window packer (`MaxRects` Best-Short-Side-Fit) across all open macOS apps below `menu_y=30`. Preserves parent-relative popup bounding boxes and guarantees zero overlap on the DMA-BUF crop plane; on overflow, keeps focused windows and their popups unobstructed while cleanly marking overflow unfocused windows as parked. |
| Handoff & Multi-App Wire Protocol | `window/agent-app/handoff-proto.h` | Backwards-compatible extensions to `window/proto.h` (`CW_OPEN_URL`, `CW_OPEN_FILE`, `CW_APP_CATALOG`, `CW_LAUNCH_APP`, `CW_CATALOG_REQ`, `CW_CAPS`, `CW_LAUNCH_STATUS`, `CW_HANDOFF_RESULT`) with C11 compile-time wire-layout `_Static_assert` checks. |
| macOS Handoff & Catalog Helper | `window/agent-app/handoff_apple.m` | Public-API Objective-C/CoreFoundation implementation: `kInternetEventClass`/`kAEGetURL` AppleEvent handler + `application:openURLs:`, `/Applications` + `/System/Applications` + optional Linux apps mount scanner, and LaunchServices default-handler CLI (`--register-defaults`, `--show-defaults`, `--scan-apps`). Cleanly guarded on Linux. |
| Offline Verification | `window/agent-app/test_packer.c`, `window/test/agent-app-offline.sh` | Zero-warning `-Wall -Wextra -Werror` C11 packer tests, XML/plist validation of `Info.plist.in`, and header/guard compilation checks runnable without booting a VM. |

**Key benefits of Phase 1**:
- **Single stable TCC identity**: One signed `CoronaAgent.app` bundle holds Screen Recording and Accessibility grants persistently across guest boots instead of re-staging `/private/tmp/winstream` and triggering repeated macOS background-item banners.
- **True multi-app non-overlapping crops**: Windows from Safari, TextEdit, Notes, Preview, etc. share one virtual plane without occluding each other, and overflow windows park cleanly instead of corrupting the focused tile's crop.

---

### Phase 2 — Multi-App Host Daemon, XDG Integration & Shared Storage

**Goal**: Make macOS applications discoverable, launchable, and integrated with the Linux desktop like native apps.

1. **Persistent Multi-App Host Daemon (`coronad` / persistent `corona-win`)**:
   - Single systemd user service managing the control connection to `CoronaAgent.app` and the single `REIMS_VGPU_WINDOW_EXPORT` DMA-BUF socket.
   - `corona open <app>` becomes a lightweight IPC client sending `CW_LAUNCH_APP` over the already-connected control channel (sub-second launch for a warm VM instead of spawning a new tunnel + helper + Wayland client).
   - Window lifecycle, tiling rules (`app_id = corona.<bundle-id>`), and monitor-scale changes are tracked continuously across all open macOS apps.

2. **XDG `.desktop` Launchers**:
   - Upon connect (and on `CW_CATALOG_REQ`), `CoronaAgent.app` sends `CW_APP_CATALOG` listing installed macOS apps (bundle ID, display name, path, icon).
   - The host daemon generates `~/.local/share/applications/corona-<bundle-id>.desktop` entries (with extracted icons and `StartupWMClass=corona.<bundle-id>`), automatically pruning removed apps so macOS apps appear directly in Aurora's app launcher.

3. **Shared Storage (`virtiofs` + Sparse APFS Fallback)**:
   - **Primary path (`virtiofs`)**: Mount selected host directories (e.g. `~/Downloads`, `~/Documents`, or a user-configured shared folder) into macOS at `/Volumes/CoronaHost` via QEMU `virtiofsd`, enabling zero-copy file exchange and direct `CW_OPEN_FILE` path translation (`CW_OPEN_FILE_VIRTIOFS_REL`).
   - **Sparse APFS fallback**: Where a macOS workload requires native APFS semantics (case-insensitivity, extended attributes, clones, or when `virtiofs` is unavailable/incompatible with a guest OS build), attach a dynamically growing sparse APFS volume image with explicit host-side sync/copy staging.

4. **`xdg-open` Linux Handoff**:
   - Registering `CoronaAgent.app` via `--register-defaults http https mailto` causes links clicked in macOS apps (Mail, Notes, Slack, etc.) to arrive as `CW_OPEN_URL`, which the host daemon validates against a strict scheme allowlist (`http`, `https`, `mailto`) and dispatches to `xdg-open` on Linux.
   - Optional document handoff (`CW_OPEN_FILE`) translates shared `virtiofs` paths back to host paths and invokes `xdg-open` (or reveals in the Linux file manager when `CW_OPEN_FILE_REVEAL` is set), while host-to-guest file opens dispatch via `CW_LAUNCH_APP` with `CW_LAUNCH_WITH_FILE`.

---

### Phase 3 — Resource Efficiency, VM Lifecycle & Aurora Onboarding

**Goal**: Eliminate the static RAM penalty and 40–50 s boot wait so Corona is practical to keep enabled every day on 16–32 GB Apple Silicon laptops.

1. **Dynamic RAM Reclamation (`virtio-balloon`)**:
   - Enable QEMU `virtio-balloon` with guest memory pressure integration so macOS starts with a modest baseline working set, expands smoothly up to its configured ceiling (e.g. 6–8 GB) when heavy apps run, and returns free pages to the Linux host once macOS apps close.
   - Pair balloon telemetry with the host daemon's memory guard so Corona never starves Linux workloads.

2. **Fast-Resume / Hibernate Lifecycle**:
   - **Idle auto-suspend**: After a configurable idle period with zero open macOS windows, the host daemon quiesces `CoronaAgent.app`, stops the display ring export, and suspends/hibernates VM state (QEMU snapshot/savevm or guest sleep-to-disk) so idle host CPU drops to 0% and host RAM is reclaimed.
   - **Fast resume**: Launching any macOS `.desktop` entry resumes the saved state in seconds rather than a 40–50 s cold boot, automatically re-establishing the control channel, display mode, and DMA-BUF ring.
   - **Host sleep/logout safety**: Hook systemd `logind` sleep/shutdown signals to cleanly pause or shut down the guest without disk corruption.

3. **Zero-Config Aurora Packaging & Onboarding**:
   - Replace hardcoded usernames, SSH ports, and `/private/tmp` paths with XDG config/state directories (`~/.config/corona/`, `~/.local/share/corona/`, `$XDG_RUNTIME_DIR/corona/`).
   - Provide a guided `corona setup` workflow: user supplies their own Apple macOS restore image (IPSW), Corona provisions the VM, installs signed `CoronaAgent.app`, walks the user through the one-time Screen Recording + Accessibility grant, and enables the user systemd unit.

---

## 3. Parallel Track — Speed & Quality (4K/5K HiDPI GPU Performance)

Running alongside Phases 1–3, the Speed & Quality track targets smooth 60+ fps responsiveness and crisp HiDPI rendering on 14"/16" Retina displays and external 4K/5K monitors (`3840x2160` at scale 1.5–2, `5120x2880` at scale 2):

1. **Honeykrisp Colour Compression & Feedback-Loop Removal**:
   - Measured in `window/NOCOPY.md` §17.15–§17.17: dropping `VK_IMAGE_USAGE_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT` (`M2V_NO_FEEDBACK_LOOP=1`) restores Honeykrisp hardware colour compression, halving `ring_copy` GPU time (`1.8 ms -> 0.84 ms`) and cutting full-frame GPU time by ~40% (`52 ms -> 26–32 ms` at `3024x1964@2x`); the compressed tiled ring (`0x0c00000000000002`) brings `ring_copy` down further to `0.30–0.50 ms`.
   - Stopping idle ScreenCaptureKit capture while on the DMA-BUF ring (`sckidle=stop`) removes ~31% of redundant WindowServer passes and eliminates `op759` CPU readbacks.

2. **Eliminating Inter-CB Host Serialization & `11–14 ms` Ring-Copy Stalls**:
   - Trace analysis (`window/NOCOPY.md` §17.16–§17.17) shows ~18% of `full.html` wall time is spent in per-command-buffer host submit gaps (`1.06 CBs/vkQueueSubmit2`, `waits_for_room`) and ~9% in `11–14 ms` stalls adjacent to `ring_copy` and bulk texture clears (`M2V_STALL_TRACE` instrumentation active).
   - Targets: batch/pipeline non-conflicting command buffers, decouple ring-copy presentation from synchronous `wait_until_completed()` via explicit Vulkan export sync_file fences, and reduce redundant texture-clear barriers.

3. **4K / 5K HiDPI Scaling & Virtual Display Management**:
   - Support dynamic virtual display sizing matching the active Linux monitor (and multi-monitor DPI transitions) with exact logical-point + backing-scale alignment so macOS renders natively at 2x without fractional-scale blur or bottom letterbox strips.
   - Explore adaptive virtual-plane sizing for multi-app 4K/5K sessions: size the guest plane to the union of active macOS window tiles rather than forcing a full `5120x2938` desktop surface when only one small macOS app is open (reducing per-megapixel WindowServer pass cost on 4K/5K displays).

4. **Desktop Polish**:
   - Audio routing (PipeWire), hardware video decode acceleration, rich clipboard (images/files), drag-and-drop across Linux and macOS tiles, and title-bar/subsurface layout improvements for `bar=always`.
