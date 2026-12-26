# Reims Fork Implementation Plan: VirtIO Platform & 4K/5K HiDPI 60+ fps

This document specifies concrete, code-grounded implementation plans for four tracks in the Reims (`reims-ctl`, `reims-vgpu`, `vendor/qemu`) and `metal2vulkan` forks supporting Aurora Corona on Apple Silicon Linux (`vmapple-arm64`) and x86-64 KVM (`q35-x86_64`):

1. **Shared Linux Storage (`virtiofs`)** — host-to-guest folder sharing via `vhost-user-fs-pci` + `virtiofsd` using macOS's built-in `AppleVirtIOFS` (SIP on).
2. **Dynamic RAM (`virtio-balloon-pci`)** — native macOS `AppleVirtIOMemoryBalloon` with `free-page-reporting=on`, balloon-safe `reims-vgpu` udmabuf handling, QMP control, and systemd cgroup + zram fallback.
3. **Fast Resume / Hibernation** — vGPU Vulkan lifecycle across display sleep, pause, and reset; why sub-second pause + cgroup zram reclaim beats S3/S4 on `vmapple`, plus minimal Reims hooks.
4. **4K/5K HiDPI 60+ fps GPU Track (`metal2vulkan` + Honeykrisp)** — root cause of the `+23.1 ms` `M2V_SCOPED_RENDER_AREA=1` scroll regression, how to scope partial-tile `renderArea` without hitting Honeykrisp's secondary-CB cliff, and the top 3 concrete `metal2vulkan`/`reims-vgpu` wins.

All source references below are verified against the active fork trees:
- Reims fork (`fps-passes` @ `29259cd19`, `~/.local/share/corona-reims-fps`)
- `metal2vulkan` fork (`fps-passes` @ `1031bdd3b`, `~/.local/share/corona-m2v-fps`)
- Benchmarks measured on Apple M2 Pro (Mesa 27.0.0-devel Honeykrisp) in `~/.local/share/corona-reims-fps-out/{ab-speed2-1,ab-speed2-bisect-2,ab-5k-zoom-1,ab-local-read-1,probe-b-1}.log`

---

## Shared Prerequisite (Tracks 1 & 2): Lifting `x-ascending-capabilities` in `vendor/qemu`

Before attaching **any** new VirtIO-PCI device (`vhost-user-fs-pci` or `virtio-balloon-pci`) to a macOS 27 `vmapple-arm64` guest, a shared QEMU PCI quirk must be fixed once.

### The macOS 27 `AppleVirtIOPCITransport` Quirk

In `vendor/qemu/hw/vmapple/vmapple.c:733-746`, `vmapple_compat_defaults[]` applies two macOS guest compatibility rules:
- `{ TYPE_VIRTIO_PCI, "disable-legacy", "on" }` — forces modern VirtIO 1.0 on every `virtio-pci` device.
- `{ "virtio-net-pci-base", "x-ascending-capabilities", "on" }` and `{ "virtio-sound-pci", "x-ascending-capabilities", "on" }`.

As documented in `docs/qemu.md:4164-4176`, `vendor/qemu/hw/virtio/virtio-net-pci.c:68-86`, and `vendor/qemu/hw/audio/virtio-snd-pci.c:48-66`, QEMU normally links PCI capabilities in **descending** config-space offset order. macOS 27's `AppleVirtIOPCITransport` walks the PCI capability list expecting ascending offsets and spins indefinitely in `IOConfigThread` (*"triggered fail-safe by spinning for at least 1000000us at fixed priority"*) re-reading `PCI_CFG` (`0x84`) and `NOTIFY` (`0x70`) when capabilities are descending.

Currently, **neither** `vendor/qemu/hw/virtio/vhost-user-fs-pci.c` **nor** `vendor/qemu/hw/virtio/virtio-balloon-pci.c` implements `x-ascending-capabilities`. Adding either device to `vmapple` without it will stall guest boot or kext attach.

### Clean Shared Fix (PR 0)

Instead of duplicating the 18-line capability-list relinker into every `*-pci.c` device:

1. **`vendor/qemu/include/hw/virtio/virtio-pci.h`**: Add `VIRTIO_PCI_FLAG_ASCENDING_CAPS_BIT` (or `bool ascending_caps`) to `VirtIOPCIProxy`.
2. **`vendor/qemu/hw/virtio/virtio-pci.c`**:
   - Add `DEFINE_PROP_BOOL("x-ascending-capabilities", VirtIOPCIProxy, ascending_caps, false)` to `virtio_pci_properties[]`.
   - Right after `k->realize(proxy, errp)` in `virtio_pci_realize()` (around line 2327), call a single helper `virtio_pci_sort_capabilities_ascending(pci_dev)` when `proxy->ascending_caps` is true (reusing the exact next-pointer sort from `virtio-net-pci.c:68-86`).
3. **`vendor/qemu/hw/virtio/virtio-net-pci.c` & `vendor/qemu/hw/audio/virtio-snd-pci.c`**: Remove the duplicate per-device property and relinker loops.
4. **`vendor/qemu/hw/vmapple/vmapple.c:733-746`**: Replace the two per-device `x-ascending-capabilities` entries in `vmapple_compat_defaults[]` with a single global default:
   ```c
   { TYPE_VIRTIO_PCI, "x-ascending-capabilities", "on" },
   ```

This automatically makes `vhost-user-fs-pci`, `virtio-balloon-pci`, `virtio-net-pci`, `virtio-sound-pci`, and any future VirtIO-PCI device boot cleanly under `AppleVirtIOPCITransport`.

---

## Track 1: Shared Linux Storage (`virtiofs`)

### 1.1 Current `reims-ctl` QEMU CLI & Device Layout

`crates/reims-ctl/src/qemu.rs` builds QEMU invocations in `invocation()` (line 368), dispatching to `q35()` (line 451) or `vmapple()` (line 750), then `common()` (line 950).

- **`vmapple-arm64` memory backend (`qemu.rs:768-785`)**:
  Already emits:
  ```text
  -machine vmapple,uuid=0x...,memory-backend=ram,dump-guest-core=off
  -m <M>M
  -object memory-backend-memfd,id=ram,size=<M>M,share=on
  ```
  `share=on` on `memory-backend-memfd` is **already present**, which satisfies `vhost-user-fs-pci`'s requirement for shared guest RAM file descriptors with `virtiofsd`.
- **`q35-x86_64` memory backend (`qemu.rs:514-540`)**:
  Uses `memory-backend-memfd,id=ram,size=<M>M,share=on` on Linux when `reims-graphics-pci` is active; when attaching `virtiofs` without `reims-graphics-pci`, `q35()` must also ensure `memory-backend-memfd,...,share=on` is selected.
- **Existing PCI / VirtIO topology**:
  - **`vmapple-arm64`** (GPEX `pcie.0`, MMIO `0x50000000..0xffffffff`, auto-allocated slots):
    1. `qemu-xhci` + `usb-kbd` + `usb-vmapple-tablet` (`vendor/qemu/hw/vmapple/vmapple.c:468-478`)
    2. `vmapple-virtio-blk-pci` (`variant=aux`, `variant=root`, `qemu.rs:804-807`)
    3. `virtio-net-pci` (`net0`, `qemu.rs:866-879`; always kept because `IOTimeSyncClockManager` blocks WindowServer without an Ethernet NIC)
    4. `reims-graphics-pci` (`gfx`, `qemu.rs:810-820`, BAR0 4 KiB, BAR2 1 GiB, BAR4 4 MiB; Shared pool past RAM via `x-pool-room-base`/`x-pool-room-size`)
    5. `virtio-sound-pci` (`audio` and `audioin`, `qemu.rs:914-936`, KVM only)
  - **`q35-x86_64`** (explicit `addr=` map in `qemu.rs:451-717`):
    `0x1` pcie-root-port, `0x2` ich9-ahci, `0x3` virtio-net-pci, `0x4` reims-graphics-pci, `0x5` qemu-xhci, `0x6` virtio-blk-pci (optional), `0x7`/`0x8` virtio-sound-pci, `0x9`+ extra xhci, `0xa` nvme root, `0xb` nvme opencore, `0x1b` ich9-intel-hda. Slots `0x10..0x17` are free for `vhost-user-fs-pci` shares (and `0xe` for `virtio-balloon-pci`).
- **QEMU device availability**: Verified via `qemu-system-aarch64 -device help` that the built binary already compiles `vhost-user-fs-pci` and `vhost-user-fs-device`. Host prerequisite: install the Rust `virtiofsd` package (`pacman -S virtiofsd`, installs `/usr/lib/virtiofsd`; currently absent on this host).

### 1.2 Exact Changes in `reims-ctl`

1. **Config model (`crates/reims-ctl/src/vm.rs`)**:
   Add a `[[share]]` table array to `VmConfig`:
   ```rust
   #[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
   pub struct Share {
       pub tag: String,           // 1..=36 ASCII [A-Za-z0-9._-], unique per VM
       pub path: PathBuf,         // canonical host directory
       #[serde(default)]
       pub readonly: bool,
       #[serde(default)]
       pub cache: ShareCache,     // Auto (default) | Always | Never
   }
   ```
   Add socket path helpers on `Vm` (alongside `qmp_socket_made()` in `vm.rs`):
   - `share_socket(&self, tag: &str) -> PathBuf`: places `vfs-<tag>.sock` in the same short runtime directory as `qmp.sock` and checks `check_socket_path()` (`< 108` bytes `sun_path` limit).

2. **CLI (`crates/reims-ctl/src/cli.rs`)**:
   - Extend `set` and `create` with `--add-share <tag>:<host_dir>[:ro]` and `--remove-share <tag>` (repeatable).
   - Display configured shares in `reims-ctl show <vm>`.
   - Validate at `start` (`runtime.rs:prepare_run`) that `virtiofsd` binary exists (search `REIMS_VIRTIOFSD`, `/usr/lib/virtiofsd`, `/usr/libexec/virtiofsd`, `PATH`) and each `share.path` is an existing directory.

3. **`virtiofsd` daemon lifecycle (`crates/reims-ctl/src/runtime.rs`)**:
   - Spawn one `virtiofsd` process per configured `Share` inside `start_after()` **before** spawning QEMU:
     ```text
     /usr/lib/virtiofsd \
       --socket-path <vm_runtime_dir>/vfs-<tag>.sock \
       --shared-dir <host_dir> \
       --sandbox namespace \
       --cache <auto|always|never> \
       --xattr \
       --modcaps=-sys_admin \
       [--readonly]
     ```
     Note: `--sandbox namespace` runs rootless via user+mount namespaces without `CAP_SYS_ADMIN` on the host. If running inside an environment where unprivileged user namespaces are restricted, fall back to `--sandbox none` with a logged warning.
   - Launch `virtiofsd` inside the same systemd user scope (or as a sibling transient unit `reims-ctl-<name>-vfs-<tag>.scope` with `PartOf=` / PID file in `<vm>/run/vfs-<tag>.pid`) so `virtiofsd` terminates automatically if QEMU crashes and is explicitly reaped on `stop`.
   - Poll up to 2 s (20 ms interval) for `<sock>` to appear and accept connections before exec'ing QEMU; on QEMU startup failure, kill all spawned `virtiofsd` children and unlink stale sockets.

4. **QEMU arguments (`crates/reims-ctl/src/qemu.rs`)**:
   In `common()` (or in `vmapple()` + `q35()` so `q35` can assign deterministic PCI slots `0x10 + idx`):
   ```text
   -chardev socket,id=vfs0,path=<sock>
   -device vhost-user-fs-pci,id=vfs0,chardev=vfs0,tag=<tag>,queue-size=128[,addr=0x10]
   ```
   On `vmapple-arm64`, `vmapple_compat_defaults[]` supplies `disable-legacy=on` and `x-ascending-capabilities=on` (from PR 0). On `q35-x86_64`, explicitly pass `disable-legacy=on` as well so macOS uses VirtIO 1.0 modern transport.

### 1.3 macOS Guest Mounting (SIP On) & Filesystem Quirks

- **Zero kexts, SIP stays ON**: macOS 13+ ships Apple's signed `AppleVirtIOFS` driver and `/sbin/mount_virtiofs` in the sealed system volume. Once `vhost-user-fs-pci` enumerates on PCIe, the guest mounts each share directly:
  ```bash
  mkdir -p "$HOME/Linux"
  /sbin/mount_virtiofs host-home "$HOME/Linux"
  ```
  For automatic login mounting under Corona, add a user `LaunchAgent` (`~/Library/LaunchAgents/org.aurora.corona.virtiofs.plist`) that loops over configured tags (`host-home`, `host-apps`) and mounts them under `~/Linux` (or `/Linux` via `/etc/synthetic.conf` symlink).
- **macOS `virtiofs` quirks & caveats**:
  - **Case sensitivity**: Linux `ext4`/`btrfs` is case-sensitive; macOS defaults to case-insensitive APFS. Adobe/older macOS installers and some games break on case-sensitive volumes.
  - **Extended attributes (`com.apple.quarantine`, Finder info, resource forks)**: Pass `--xattr` to `virtiofsd`. Note that Linux ext4 limits total xattrs per inode to one 4 KiB block (btrfs: ~16 KiB), whereas macOS apps occasionally store larger resource forks.
  - **SQLite / CoreData / `F_FULLFSYNC` / advisory locks**: Photos.app libraries, Apple Mail, Xcode `DerivedData`, and Electron/Chromium profile databases use heavy mmap + `F_FULLFSYNC` + `flock`/`fcntl` semantics that can stall or corrupt across FUSE/virtiofs boundaries.
  - **UID mapping**: Rootless `virtiofsd --sandbox namespace` maps the host user UID to guest UID 0 inside the namespace; pass `--uid-map` / `--gid-map` (or `--translate-uid=squash-guest:0:<host_uid>:4294967295` in `virtiofsd >= 1.10`) so files created by the macOS user (`uid 501`) appear owned by the Linux host user (`uid 1000`) and vice versa without permission errors.
- **Thin sparse APFS image fallback for picky apps**:
  For workloads that reject virtiofs (Xcode `DerivedData`, Photos, macOS `.app` bundles that require case-insensitive APFS + unlimited xattrs + `clonefile`), provide a thin sparse raw disk image on Linux (`truncate -s 64G ~/.../apps-apfs.raw`, or `qcow2` with `discard=unmap,detect-zeroes=unmap`) attached as an extra `vmapple-virtio-blk-pci` (or a sparse APFS `.dmg` created with `hdiutil create -type SPARSE -fs APFS -size 64g` stored on the virtiofs share). On Linux btrfs/ext4, `discard=unmap` + APFS TRIM keeps actual host disk usage proportional to live files.

### 1.4 Step-by-Step PR Plan (Track 1)

| PR | Repo | Scope & Acceptance Criteria |
|---|---|---|
| **PR 1.0 (Shared)** | `reims` (`vendor/qemu`) | Lift `x-ascending-capabilities` into `VirtIOPCIProxy` (`virtio-pci.c`/`.h`), deduplicate `virtio-net-pci.c` & `virtio-snd-pci.c`, set global default in `vmapple_compat_defaults[]` (`vmapple.c:733-746`). Verify existing `vmapple` boot + net + audio unchanged. |
| **PR 1.1** | `reims` (`crates/reims-ctl`) | Add `Share` config in `vm.rs`, `--add-share`/`--remove-share` in `cli.rs`, `virtiofsd` spawn/readiness/reap in `runtime.rs`, and `-chardev`/`-device vhost-user-fs-pci` emission in `qemu.rs`. Unit-test CLI parsing, `qemu::invocation()` args for both `vmapple` and `q35`, and socket-length checks. |
| **PR 1.2** | `aurora-corona` (guest/docs) | Add guest `LaunchAgent` auto-mounter + UID mapping config + helper script to create a thin sparse APFS secondary disk for picky apps. Smoke-test file read/write/xattr/symlink round-trip with SIP enabled. |

---

## Track 2: Dynamic RAM (`virtio-balloon-pci`)

### 2.1 Current Memory Architecture & Critical `reims-vgpu` Interaction

- **Current `reims-ctl` memory setup**:
  - `crates/reims-ctl/src/vm.rs`: static `memory_mib: u32` only.
  - `crates/reims-ctl/src/qemu.rs:768-785`: `vmapple` uses `-object memory-backend-memfd,id=ram,size=<M>M,share=on` **without** `prealloc=on` — pages are faulted lazily on guest first touch.
  - `crates/reims-ctl/src/runtime.rs:1619-1653`: Linux QEMU already runs in a dedicated systemd user scope `reims-ctl-<name>.scope` with `--property=CPUWeight=100`.
  - `crates/reims-ctl/src/qmp.rs:5-9`: QEMU's `-qmp` Unix socket handles **one client at a time** (`chardev/char-socket.c`).
- **Built QEMU support**: `qemu-system-aarch64 -device help` confirms `virtio-balloon-pci` is already compiled in. In `vendor/qemu/hw/virtio/virtio-balloon.c`:
  - Supports `free-page-reporting=on` (`VIRTIO_BALLOON_F_REPORTING`), `deflate-on-oom=on`, `page-poison` (default `true`), and QOM stats `guest-stats` / `guest-stats-polling-interval` (`virtio-balloon-pci.c:74-78`).
  - **16 KiB Apple Silicon host page alignment (`virtio-balloon.c:96-145, 363`)**: VirtIO balloon's wire unit is 4 KiB (`BALLOON_PAGE_SIZE`), while Apple Silicon Linux uses 16 KiB host pages (`rb_page_size = 16384`). QEMU's `virtio-balloon.c` already handles this via `PartiallyBalloonedPage` (accumulating 4 contiguous 4 KiB pages before calling `ram_block_discard_range()`), and `free-page-reporting` skips ranges not aligned to `qemu_ram_pagesize(rb)` (16 KiB). Because arm64 macOS uses 16 KiB pages natively, `AppleVirtIOMemoryBalloon` page reports naturally align to 16 KiB boundaries.
  - **memfd sealing compatibility**: QEMU's `memory-backend-memfd` sets `F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_SEAL` (no `F_SEAL_WRITE`). On Linux, `fallocate(FALLOC_FL_PUNCH_HOLE)` — which `ram_block_discard_range()` uses to return memfd pages to the host kernel — **is permitted** under `F_SEAL_SHRINK`.

### 2.2 CRITICAL Safety Hazard: `reims-vgpu` `udmabuf` Page Cache vs. Balloon Discard

Code inspection uncovered an explicit, critical invariant in `vendor/qemu/hw/display/reims-graphics-pci.c:3291-3293`:

> *"The library keeps views of the map's pages while the device lives, so they must stay the guest's RAM: no balloon or hot-unplug may discard them."*

And in `crates/reims-vgpu-vulkan/src/os/linux/dma_buf.rs:31-32`:

> *"a udmabuf pins every page it takes, allocating those never touched ... and keeps showing a page the file later drops."*

**Why naive ballooning corrupts guest GPU buffers:**
1. When the guest registers IOSurface or pages-block guest physical addresses (`SURFACE_PAGES` / `BUFFER_OVER_SURFACE_PAGES`), `crates/reims-vgpu/src/graphics/decode/surface_pages.rs` maps those memfd pages via `/dev/udmabuf` (`dma_buf.rs`).
2. Even after the guest issues `BLOCK_RELEASE` and frees the underlying RAM pages back to macOS's VM allocator, `surface_pages.rs:14-89` **keeps unheld views cached** by GPA run hash (`CACHED_BYTES = 1 GiB`, `KEPT_IMPORTS = 96`, idle TTL `CACHED_IDLE_FOR` ~10 s).
3. If `virtio-balloon-pci` calls `FALLOC_FL_PUNCH_HOLE` on a freed guest page while an unheld cached `udmabuf` still references that GPA:
   - The hole punch removes the old folio from the memfd page cache, while the cached `udmabuf` keeps pinning the **orphaned old folio**.
   - When macOS later allocates a new buffer at the same GPA, KVM faults a **brand-new zeroed folio** into the memfd.
   - If the guest sends a new `SURFACE_PAGES` block matching the old GPA run hash, `surface_pages.rs` hits its cache and binds the GPU to the **orphaned old folio**, silently diverging CPU and GPU views of memory!

**Concrete Fix (Required Before Enabling Balloon on `reims-graphics-pci`):**
- **Option A (Simplest, zero QEMU core churn — `reims-vgpu` flag)**: When a VM has ballooning enabled (signaled via a new `reims-graphics-pci` property `x-balloon-safe=on` -> `GraphicsConfig::cache_unheld_views = false`), disable unheld view retention in `crates/reims-vgpu/src/graphics/decode/surface_pages.rs`: release a pages-block view and drop its `udmabuf` fd immediately when `BLOCK_RELEASE` completes (once all in-flight command buffers drain). Note (`surface_pages.rs:18-20`): on `metal2vulkan-runtime` (per-shape `surface_cache`), IOSurface texture views are *already* not held in the `surface_pages` cache; only pages-block buffers use it, so steady-state desktop compositing impact is minimal, and every live block's pages are wired by the macOS kext (never reported free by `AppleVirtIOMemoryBalloon`).
- **Option B (Exact GPA invalidation — higher performance for compute workloads)**: Register a QEMU `RamDiscardListener` / balloon-discard callback on `reims-graphics-pci` that calls `rvg_graphics_device_invalidate_gpa_range(dev, gpa, len)` before `ram_block_discard_range()` punches the hole, evicting only unheld cached `surface_pages` views overlapping `[gpa, gpa + len)`. (Also reject/skip discard if an actively held view overlaps `[gpa, gpa + len)` as a defense-in-depth assertion.)

### 2.3 Exact Changes in `reims-ctl` & Host Balloon Governor

1. **Config (`crates/reims-ctl/src/vm.rs`)**:
   Add an optional `[memory]` / balloon block to `VmConfig`:
   ```rust
   #[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
   pub struct MemoryPolicy {
       pub balloon: bool,                 // attach virtio-balloon-pci + free-page-reporting
       pub min_mib: Option<u32>,          // floor for active ballooning (e.g. 4096)
       pub headroom_mib: Option<u32>,     // target = active + headroom (e.g. 2048)
       pub cgroup_high_mib: Option<u32>,  // systemd MemoryHigh= guardrail
       pub cgroup_max_mib: Option<u32>,   // systemd MemoryMax= hard cap
   }
   ```
   `-m <memory_mib>M` remains the guest's hard ceiling (e.g., 16384 MiB on a 32 GiB host).

2. **QEMU arguments (`crates/reims-ctl/src/qemu.rs`)**:
   - When `balloon` is enabled:
     - Pass `x-balloon-safe=on` on `reims-graphics-pci` (`qemu.rs:810-820` / `570-590`).
     - Attach:
       ```text
       -device virtio-balloon-pci,id=balloon0,free-page-reporting=on,deflate-on-oom=on,guest-stats-polling-interval=5[,addr=0xe]
       ```
       (`disable-legacy=on` and `x-ascending-capabilities=on` come from PR 0's `vmapple_compat_defaults[]`; add `disable-legacy=on` explicitly on `q35`).
     - Add a **second QMP socket** (`balloon-qmp.sock`, mirroring `first_boot::socket` in `qemu.rs:969-978`) so the balloon controller never starves `reims-ctl stop`/`report`/`displays` on the single-client primary QMP socket (`qmp.rs:5-9`).

3. **QMP Balloon Control Policy**:
   - **Passive mode (zero QMP daemon needed!)**: With `free-page-reporting=on` alone, macOS's `AppleVirtIOMemoryBalloon` proactively reports unused free pages back to QEMU, which punches holes in the memfd automatically. Measure passive RSS drop first — if macOS's own unified buffer cache still hoards clean file-cache pages, enable active QMP targeting below.
   - **Active target governor** (lightweight sidecar or `reims-ctl` background thread on `balloon-qmp.sock`, polling every 5 s):
     - Query `{"execute":"qom-get","arguments":{"path":"/machine/peripheral/balloon0","property":"guest-stats"}}`.
     - Compute `active = stat-total-memory - stat-available-memory` (falling back to `stat-free-memory + stat-disk-caches` if `stat-available-memory` is absent on `AppleVirtIOMemoryBalloon`).
     - Desired guest RAM: `target = clamp(active + headroom, min_mib, max_mib)`.
     - **Hysteresis & rate-limiting**: Only issue `{"execute":"balloon","arguments":{"value": target_bytes}}` if `|target - current| > 512 MiB`. Cap inflate steps to `512 MiB / 5 s` so macOS compresses/evicts clean cache smoothly; allow immediate full deflate (up to `max_mib`) whenever `stat-available-memory < 1024 MiB` or `stat-swap-in` / `stat-major-faults` delta spikes.

4. **Systemd cgroup v2 + zram Fallback (`crates/reims-ctl/src/runtime.rs:1619-1653`)**:
   In `launched()`, append systemd scope properties whenever `cgroup_high_mib` / `cgroup_max_mib` are set:
   ```rust
   if let Some(high) = vm.config.memory_policy.cgroup_high_mib {
       args.push(format!("--property=MemoryHigh={high}M"));
   }
   if let Some(max) = vm.config.memory_policy.cgroup_max_mib {
       args.push(format!("--property=MemoryMax={max}M"));
   }
   ```
   **Why this fallback is rock-solid**:
   - Works even if a macOS update breaks `AppleVirtIOMemoryBalloon` or ignores balloon targets.
   - Requires **zero** guest changes and has **zero** `udmabuf` coherence risk: the Linux kernel never swaps pages pinned by an active `udmabuf`, while cold unpinned guest memfd pages compress cleanly into `/dev/zram0` (`zstd`, typically 2.5–3.5× compression ratio) with sub-millisecond page-in latency.
   - Can be combined with `virtio-balloon-pci`: balloon returns truly free pages (`free-page-reporting=on`), while `MemoryHigh` acts as a hard host safety net under Linux memory pressure.

### 2.4 Step-by-Step PR Plan (Track 2)

| PR | Repo | Scope & Acceptance Criteria |
|---|---|---|
| **PR 2.1** | `reims` (`reims-vgpu`, `vendor/qemu`) | Add `x-balloon-safe` property on `reims-graphics-pci` (or `RamDiscardListener` GPA invalidation) to prevent stale cached `udmabuf` views in `surface_pages.rs` after `FALLOC_FL_PUNCH_HOLE`. Add unit test verifying hole-punch + re-fault at same GPA sees fresh bytes. |
| **PR 2.2** | `reims` (`crates/reims-ctl`) | Add `MemoryPolicy` in `vm.rs`, `--balloon` / `--memory-high` / `--memory-max` in `cli.rs`, `virtio-balloon-pci` + `balloon-qmp.sock` in `qemu.rs`, and `MemoryHigh=`/`MemoryMax=` properties in `runtime.rs:launched()`. |
| **PR 2.3** | `reims` (`crates/reims-ctl` or `aurora-corona`) | Verify `AppleVirtIOMemoryBalloon` attaches cleanly on macOS 27 `vmapple` (`ioreg -l | grep -i balloon`) and measure RSS reduction with `free-page-reporting=on` alone; if needed, add the active QMP target governor on `balloon-qmp.sock`. |

---

## Track 3: Fast Resume / Hibernation

### 3.1 Reims vGPU Vulkan Lifecycle Across Power States

Inspecting `crates/reims-vgpu/src/graphics.rs`, `crates/reims-vgpu-graphics/src/control.rs`, and `vendor/qemu/hw/display/reims-graphics-pci.c` reveals three distinct lifecycle paths:

1. **Guest Display Sleep (`RGFX_CMD_SET_DISPLAY_POWER`, `on = 0`)**:
   - Handled in `crates/reims-vgpu-graphics/src/control.rs:752-783` -> `display.screen.power(!asleep)` -> `crates/reims-vgpu/src/graphics.rs:7653, 7713, 8186-8193`.
   - Sets `shown.asleep.store(true, Ordering::Release)`, hides the host cursor, and draws a single black frame.
   - **Vulkan state**: Completely preserved. As `control.rs:750-751` notes, *"The display's scanout, presents and VBLANKs go on either way."* No Vulkan device, pipeline, surface cache, or Shared pool piece is destroyed.
   - **Gotcha**: VBLANK timer threads still tick while asleep if QEMU remains `RUN_STATE_RUNNING`, consuming minor host CPU wakeups.

2. **PCI Bus Reset (`reims_graphics_pci_reset`)**:
   - Triggered on guest reboot or ACPI S3 wake (`vendor/qemu/hw/display/reims-graphics-pci.c:3433-3450`).
   - Disables MSI-X irqfd and calls `rvg_graphics_device_reset()` (`graphics.rs:2066`), which resets all rings, lanes, Shared/Private pool blocks (`pool/takes.rs:694`, `pool/private_blocks.rs:657`), decoder tables (`decode/mod.rs:5150`), surface caches (`surface_cache.rs:9409, 11881`), and `Presented::reset()` (`graphics.rs:3572-3608`).
   - Every GPU object is destroyed; the guest kext cannot resume running Metal apps without full driver teardown and re-probe.

3. **Existing VM Quiesce & Snapshot Hooks (`RVGSNAP1`)**:
   - `reims-graphics-pci.c:3085-3220` already wires `migration_add_notifier` (`reims_graphics_pci_mig_notify`) and `vmstate_reims_graphics_pci` to `rvg_graphics_device_quiesce()` (`graphics.rs:2117`), `snapshot_check()` (`graphics.rs:2260`), `snapshot_save()` (`graphics.rs:2159`), `snapshot_load()` (`graphics.rs:2315`), and `unquiesce()` (`graphics.rs:2129`).
   - **Quiesce works right now**: `quiesce_device()` (`graphics.rs:2087-2104`) pauses VBLANK and ring service threads, waits for the Shared pool and ICB worker, flushes decoder workers and dirty device-cached IOSurfaces back to guest RAM, and calls `control.device.wait_idle()`. `unquiesce()` resumes VBLANK and ring threads cleanly with every Vulkan object intact.
   - **Live `snapshot_save` is currently gated off**: `refuse_held()` (`graphics.rs:2284-2305`) intentionally refuses any migration/snapshot while the guest holds *any* live GPU object or registered IOSurface pages (`objects > 0 || pages || owed > 0`), because `VgpuSnapshot::live_records` (`graphics.rs:2218-2222`) is not yet populated on save. Likewise, `crates/reims-ctl/src/snapshot.rs:4-16` currently snapshots only disks/NVRAM of a **stopped** VM.

### 3.2 S3 Sleep vs. S4 Hibernation vs. Display-Sleep + QMP Pause + Zram Reclaim

| Mechanism | Behavior on `vmapple-arm64` & `q35-x86_64` | Resume Latency | Host RAM While Parked | Verdict |
|---|---|---|---|---|
| **Guest S3 (`pmset sleepnow`)** | **x86-64 (`q35`)**: Explicitly disabled (`-global ICH9-LPC.disable_s3=1`, `qemu.rs:53-60, 560`; `docs/qemu.md:2576-2598`) because QEMU S3 wake ignores USB and fires `RESET_TYPE_WAKEUP` (wiping `reims-graphics-pci`). **arm64 (`vmapple`)**: No ACPI S3 exists (DeviceTree + PSCI + GPIO powerdown only); `pmset sleepnow` only triggers macOS display sleep / DarkWake (`SET_DISPLAY_POWER(0)`), leaving QEMU running with active timers/VBLANKs. | ~0.3–1 s (arm64 display wake); broken on q35 | Unchanged unless balloon/reclaim runs | **Useful only as display-sleep trigger on arm64**, not true suspend |
| **Guest S4 (`hibernatemode 25`)** | Writes full guest RAM to `/var/vm/sleepimage` and powers off. On `vmapple-arm64`, virtualized iBoot/AVPBooter does **not** implement hardware Mac sleepimage restore; on `q35`, OpenCore S4 resume is fragile and forces a cold PCI/vGPU re-init + 8–16 GiB disk I/O. | 10–25 s (and unsupported on `vmapple`) | 0 MiB (process exited) | **Do not pursue on `vmapple`** |
| **Recommended: Display Sleep + QMP `stop` + Reims Pause-Quiesce + cgroup `memory.reclaim` -> zram** | 1. Trigger guest display sleep (`pmset displaysleepnow` -> `SET_DISPLAY_POWER(0)`).<br>2. QMP `stop` pauses vCPUs (`RUN_STATE_PAUSED`).<br>3. Minimal Reims hook quiesces VBLANK/rings, drains GPU idle, drops unheld `udmabuf` views & idle Vulkan command pools.<br>4. Host writes to cgroup v2 `memory.reclaim` to compress idle guest memfd pages into `/dev/zram0`.<br>5. On wake: QMP `cont` -> Reims unquiesces -> synthetic input / `caffeinate -u -t 2`. | **< 200 ms** (warm zram decompression on demand, hot Metal/Vulkan state) | **~2–3 GiB compressed in zram** (from 12–16 GiB guest RAM); **0% host CPU** | **Best daily-driver suspend/resume** (both `vmapple` and `q35`) |
| **Future Tier 2: Full Disk Suspend (`RVGSNAP1` live objects)** | Extend `VgpuSnapshot` (`graphics.rs:2218`) to serialize live GPU object records + QEMU `migrate file:` compressed with `zstd`. Survives full host reboot. | ~2–5 s | 0 MiB (process exited) | **Optional future milestone** |

### 3.3 Minimal Reims Hook Needed for Clean Pause / Resume

Right now, `reims_graphics_pci_vm_state_change()` (`vendor/qemu/hw/display/reims-graphics-pci.c:2920-2933`) **ignores** `RUN_STATE_PAUSED` and `RUN_STATE_RUNNING` — it only handles `RUN_STATE_SHUTDOWN`. As a result, QMP `stop` leaves VBLANK threads ticking, keeps idle `udmabuf` views pinned, and retains idle Vulkan command pools (`metal2vulkan-runtime/src/record.rs`).

**Minimal hook (~50 LOC in `reims-graphics-pci.c` + ~40 LOC in `reims-vgpu`):**

1. **`vendor/qemu/hw/display/reims-graphics-pci.c:2920`**:
   - Add `bool paused_quiesced;` to `ReimsGraphicsPCIState`.
   - In `reims_graphics_pci_vm_state_change(opaque, running, state)`:
     - On `!running && state == RUN_STATE_PAUSED && !s->mig_quiesced && !s->paused_quiesced`:
       call `rvg_graphics_device_quiesce(s->device)` (which pauses VBLANK/rings, flushes dirty caches, waits GPU idle) and a new `rvg_graphics_device_trim_idle(s->device)` (evicts unheld `surface_pages` udmabuf views and trims idle Vulkan command pools to 0), then set `s->paused_quiesced = true`.
     - On `running && s->paused_quiesced`:
       call `rvg_graphics_device_unquiesce(s->device)` and set `s->paused_quiesced = false`.
2. **`crates/reims-ctl/src/runtime.rs` & `cli.rs`**:
   - Add `reims-ctl pause <vm>` and `reims-ctl resume <vm>`:
     - `pause`: optional guest display sleep (or direct QMP `stop`), wait for `query-status` -> `paused`, then if QEMU runs in `reims-ctl-<name>.scope`, proactively reclaim cold guest pages by writing e.g. `4G` / target bytes to `/sys/fs/cgroup/<scope_path>/memory.reclaim` (non-fatal if cgroup v2 `memory.reclaim` is unavailable).
     - `resume`: QMP `cont`, send a benign input wake (or guest `caffeinate -u -t 2` / NTP clock nudge if paused > 5 min so macOS monotonic/wall clock catches up smoothly).
3. **Corona integration note**: `scripts/corona` can auto-pause the VM after N minutes with zero mapped macOS windows, and auto-resume transparently on `corona open <App>` in < 200 ms.

### 3.4 Step-by-Step PR Plan (Track 3)

| PR | Repo | Scope & Acceptance Criteria |
|---|---|---|
| **PR 3.1** | `reims` (`reims-vgpu`, `vendor/qemu`) | Hook `RUN_STATE_PAUSED` / `RUN_STATE_RUNNING` in `reims_graphics_pci_vm_state_change()` (`reims-graphics-pci.c:2920`) to call `rvg_graphics_device_quiesce` + `trim_idle` / `unquiesce`. Verify 0% host CPU while paused, zero Vulkan validation errors, and clean resume across 20 consecutive pause/resume cycles during active Safari scrolling. |
| **PR 3.2** | `reims` (`crates/reims-ctl`) | Add `reims-ctl pause` / `reims-ctl resume` commands (`cli.rs`, `runtime.rs`, `qmp.rs`) with systemd cgroup v2 `memory.reclaim` support. Measure RSS before/after reclaim and wall-clock wake latency to first presented frame. |
| **PR 3.3 (Future)** | `reims` (`reims-vgpu`, `reims-ctl`) | Populate `VgpuSnapshot::live_records` / `surface_pages` / `standalone_textures` (`graphics.rs:2218-2222`) to lift `refuse_held()` for across-reboot disk hibernation via QEMU `migrate file:`. |

---

## Track 4: 4K/5K HiDPI 60+ fps GPU Track (`metal2vulkan` + Honeykrisp)

### 4.1 Measured Baseline & Scaling Bottleneck

From `ab-speed2-bisect-2.log`, `ab-speed2-1.log`, and `ab-5k-zoom-1.log` (M2 Pro, Mesa 27.0.0-devel Honeykrisp, P-core pinned `4-9`, `M2V_NO_FEEDBACK_LOOP=1`, `M2V_SUBMIT_DEEP=1`, `M2V_LOCAL_READ=1`, `REIMS_RING_ASYNC_FENCE=1`, `REIMS_RING_TILED_MOD=1` modifier `0xc00000000000002`, `REIMS_ANSWER_EARLY=late`, `REIMS_RING_SLOTS=8`, Reduce Transparency ON):

| Mode & Arm | `scroll.html` pres/s | `scroll` `gpu_p50` | `scroll` busy | `full.html` pres/s | `full` `gpu_p50` | `scroll` `rt_bar` / `rt_rcp` (12 s) |
|---|---:|---:|---:|---:|---:|---:|
| **3K (`3024×1964@120` s2) — `rt_off` (baseline)** | **35.0** | **22.6 ms** | 74% | **59.8** | **6.9 ms** | `17,386` (~41/f) / `2,894` (~6.9/f) |
| **3K — `scoped_only` (`M2V_SCOPED_RENDER_AREA=1`, `LR=1`)** | **19.6** | **45.7 ms (+23.1 ms)** | 84% | **59.9** | **8.0 ms (+1.1 ms)** | `10,046` (~43/f) / `1,713` (~7.3/f) |
| **3K — `defer_inputs` (`SCOPED=1`, `LR=0`, `VkRenderPass2`)** | **30.0** | **26.6 ms (+4.0 ms)** | 75% | **59.4** | **7.4 ms (+0.5 ms)** | `12,654` (~35/f) / `2,415` (~6.7/f) |
| **5K (`5120×2880@120` s2) — `native_5k`** | **26.5** | **25.6 ms** | — | **24.3** | **25.7 ms** | — |
| **5K — `zoom_3200` (`CORONA_GUEST_ZOOM=0.625`)** | **29.5** | **22.4 ms** | — | **52.8** | **9.0 ms** | — |

At 3K, `full.html` already hits **59.8 pres/s** (`6.9 ms` GPU), while `scroll.html` is bottlenecked at **35.0 pres/s** (`22.6 ms` GPU) because WindowServer issues **~50–62 render passes/frame** (including **15–17 full-screen `RGBA16F` `LOAD+STORE` passes**, ~1.7 GB/frame of uncompressed tile traffic at 3K and ~4.1 GB/frame at 5K, per `research/passes.md` & `probe-b-1.log`). At native 5K (2.86× more pixels than 3K), even `full.html` scales linearly to `25.7 ms` (`24.3 pres/s`).

### 4.2 Exact Root Cause of the `M2V_SCOPED_RENDER_AREA=1` `+23.1 ms` Scroll Regression

In commit `1031bdd3b` (`~/.local/share/corona-m2v-fps`), `M2V_SCOPED_RENDER_AREA=1` was implemented inside `metal2vulkan-runtime` alone:

1. **Why it forced secondary command buffers**: Because Metal streams `setScissorRect` and draw calls *after* `renderCommandEncoderWithDescriptor:`, `render_encoder.rs` does not know the bounding box of drawn scissors when the encoder opens.
2. **Exact code path triggered**:
   - `crates/metal2vulkan-runtime/src/render_encoder.rs:1434-1438`: marks every single-layer, non-resolving `LOAD+STORE` pass (`pure_load_store`, lines 289–339) as `self.scoped.eligible = true`.
   - `render_encoder.rs:5033-5068`: on the first draw, allocates a `VK_COMMAND_BUFFER_LEVEL_SECONDARY` buffer via `building.secondary(&inheritance)` (`command.rs:1730-1742` -> `record.rs:50-60` with `ONE_TIME_SUBMIT | RENDER_PASS_CONTINUE`), chaining `VkCommandBufferInheritanceRenderingInfo` when `M2V_LOCAL_READ=1` (`self.pass.objects` is `None`).
   - `render_encoder.rs:5070-5076`: unions `self.drawn_over(self.viewport_count)` into `self.scoped`.
   - `render_encoder.rs:6775-6826` (`execute_secondary`): ends the secondary CB at `end()` (line 6925) or `interrupt()` (line 6866), computes `tile_aligned_render_area` (32×32 tiles), and calls `pass.execute_dynamic_in_area()` (`crates/metal2vulkan-runtime/src/pass.rs:1209-1228`), which calls `vkCmdBeginRendering` with **`VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT`** followed by `vkCmdExecuteCommands(primary, &[secondary])`.
3. **Why `scroll` regressed by `+23.1 ms` under `LR=1` (`22.6 -> 45.7 ms`), versus only `+4.0 ms` under `LR=0` (`VkRenderPass2`) and `+1.1 ms` on `full`**:
   - **Honeykrisp's dynamic-rendering secondary-CB + in-pass barrier cliff**: Look at the `rt_bar` (`rt-in-pass-barriers`) contrast between workloads: `scroll` fires **~41–43 `vkCmdPipelineBarrier2(BY_REGION)` in-pass barriers per frame** (`render_encoder.rs:3573`, for `[[color(n)]]` framebuffer fetches under `M2V_LOCAL_READ=1`), whereas `full.html` fires only **~2/frame**. Under `LR=0` (`VkRenderPass2` with static subpass self-dependencies), `SCOPED=1` added only `+4.0 ms` (`defer_inputs`: `26.6 ms`). Under `LR=1` (`VK_KHR_dynamic_rendering_local_read`), recording `vkCmdPipelineBarrier2(BY_REGION)` inside a `VK_COMMAND_BUFFER_LEVEL_SECONDARY` replayed via `VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT` hits Mesa Honeykrisp's software command-queue replay (`vk_cmd_queue`) and conservative dynamic-rendering secondary-CB render-pass splitting on Apple AGX (a tile-based deferred renderer), forcing full `RGBA16F` tile store+reload flushes across the in-pass barriers instead of keeping color pixels resident in on-chip tile memory!
   - **Paid on 100% of `LOAD+STORE` passes even when `renderArea` cannot shrink**: `probe-b-1.log` measured that **59%** of big `LOAD+STORE` passes on `scroll` (`2,589/4,404`; time-weighted coverage `77.2%`) and **80%** on `full` (`2,184/2,742`; time-weighted `98.5%`) draw to `>=99%` of the screen anyway; only **35%** of scroll passes (`1,545/4,404`) have tight scissors (`<=15%` coverage). Thus `M2V_SCOPED_RENDER_AREA=1` paid the secondary-CB penalty on every pass (including full-screen ones).
   - **State churn & `interrupt()` defeat**: `command.rs:1737, 1753` calls `forget_bindings()` on both entry and exit of every secondary CB (forcing redundant pipeline/descriptor/viewport/scissor re-emission), and every shadow read copy (~6.9/frame on `scroll`) calls `interrupt()` (`render_encoder.rs:6866`), which executes the secondary CB early, ends the pass, copies the shadow, and resumes **inline at full `pass.reach`** (`3024×2024`).

### 4.3 Scoping Partial-Tile `renderArea` WITHOUT Secondary CBs (and the Honeykrisp Patch)

#### Path A (Immediate, Zero Secondary CBs): Pre-Scan in `reims-vgpu`, Record Inline in `metal2vulkan-runtime`

Unlike a standalone Metal app, **`reims-vgpu` already holds the entire command buffer wire op stream `&[u8]` in memory before walking it** (`crates/reims-vgpu/src/graphics/decode/cmdbuf.rs:4537`), and `crates/reims-vgpu/src/graphics/decode/pass_deps.rs:321-380` already has a zero-allocation scanner for `RGFX_OP_RENDER_SET_SCISSOR_RECT`, `RGFX_OP_RENDER_SET_SCISSOR_RECTS`, draw ops, and indirect commands!

1. **In `crates/reims-vgpu/src/graphics/decode/cmdbuf.rs:4537` (`RGFX_OP_ENCODER_BEGIN_RENDER`)**:
   - When the pass descriptor is a single-layer, non-resolving pure `LOAD+STORE` pass with `w * h >= 2_000_000` (or `> 32×32`), scan forward in `rest: &[u8]` until `RGFX_OP_ENCODER_END` (~1–2 µs, zero heap allocations):
     - Track the active scissor rect(s) and union them at every draw op.
     - Abort to `None` (full `reach`) if: any draw occurs before an explicit scissor is set; any `RGFX_OP_RENDER_EXECUTE_COMMANDS_*` (ICB) or `RGFX_OP_RENDER_SET_COLOR_STORE_ACTION` / visibility query is seen; or the 32×32-aligned union covers `> 75%` of total tiles (avoiding unnecessary work on full-screen passes).
2. **In `crates/reims-vgpu-vulkan/src/core/platform/descriptor.rs` & `crates/metal2vulkan-runtime/src/pass.rs:413`**:
   - Add an optional `pub render_area_hint: Option<[u32; 4]>` (`[x, y, width, height]`, 32×32-aligned, clamped to `pass.reach`) on `RenderPassDescriptor`.
3. **In `crates/metal2vulkan-runtime/src/pass.rs:1182` (`Pass::begin`) & `render_pass.rs:804`**:
   - Pass `render_area_hint.unwrap_or(full_rect(self.reach))` directly into **inline** `vkCmdBeginRendering(..., vk::RenderingFlags::empty())` and inline `vkCmdBeginRenderPass2(..., vk::SubpassContents::INLINE)`.
   - Remove the secondary-CB path for `M2V_SCOPED_RENDER_AREA` in `render_encoder.rs:5033-5068` (or keep it strictly behind an opt-in fallback).
   - **Result**: Zero secondary command buffers, zero `CONTENTS_SECONDARY_COMMAND_BUFFERS`, zero `forget_bindings()`, and safe inline `renderArea` clamping even across `interrupt()` (since the pre-scanned union covers *all* draws in the encoder, including post-interrupt draws!).

#### Path B (Upstream Mesa Honeykrisp Patch)

To eliminate the driver cliff for any Vulkan app using secondary CBs on Apple Silicon, patch Mesa's Honeykrisp driver (`src/asahi/vulkan/`):
1. **Inline secondary-CB replay without render-pass flush**: When `vkCmdExecuteCommands` replays a `RENDER_PASS_CONTINUE` secondary CB inside `VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT`, avoid unconditionally ending/splitting the active AGX tile render pass when `VkCommandBufferInheritanceRenderingInfo` matches the active dynamic rendering formats and sample count.
2. **Tile-coherent `BY_REGION` barriers in replayed secondaries**: Ensure `vkCmdPipelineBarrier2` with `VK_DEPENDENCY_BY_REGION_BIT` (`COLOR_ATTACHMENT_WRITE -> FRAGMENT_SHADER / INPUT_ATTACHMENT_READ`) replayed from a secondary CB emits the same AGX in-tile pixel dependency as an inline dynamic-rendering pass rather than flushing tiles to RAM.
3. **Expose `VK_EXT_shader_tile_image` (`shaderTileImageColorReadAccess` + `shaderTileImageCoherentReadAccelerated`)**: Verified via `vulkaninfo` that Honeykrisp (Mesa 27.0.0-devel) currently exposes `VK_KHR_dynamic_rendering_local_read` and `VK_KHR_unified_image_layouts`, but **not** `VK_EXT_shader_tile_image` or `VK_EXT_rasterization_order_attachment_access`. Apple AGX hardware natively supports coherent pixel-ordered tile reads; exposing `VK_EXT_shader_tile_image` in Honeykrisp unlocks `metal2vulkan-runtime`'s existing zero-barrier tile-read path (`render_encoder.rs:6028-6031, 6315-6318`)!

---

### 4.4 Top 3 Ranked Concrete Wins Toward 4K/5K HiDPI 60+ fps

#### Rank 1: Eliminate Shadow-Copy `interrupt()`s (~6.9/frame) & In-Pass Barriers (~41/frame) — **Est. 6–11 ms/frame saved on scroll**

- **Target bottleneck**: On `scroll`, `ab-speed2-bisect-2.log` records `rt_rcp = 2,894` (**~6.9 whole-texture shadow copies/frame**, each calling `interrupt()` to end a render pass, run `vkCmdCopyImage`, and reopen a full-screen `LOAD` pass) and `rt_bar = 17,386` (**~41 `BY_REGION` barriers/frame**).
- **Concrete changes**:
  1. **Per-mip / disjoint-subresource hazard tracking & views (`crates/metal2vulkan-runtime/src/render_encoder.rs:778-784, 5980-6110`, `texture.rs`)**:
     WindowServer's blur mip-pyramids render into mip `k` while sampling mip `k-1` of the same texture. Today, `attachment_reads()` checks conflict by whole-image `texture.hazard_id()`, forcing a shadow copy (`ShadowRead::pyramid`) and render-pass `interrupt()`. Tracking attachment conflicts by `(hazard_id, mip_level, array_layer)` and binding a disjoint per-mip `VkImageView` (valid Vulkan without feedback loop!) eliminates blur-pyramid shadow copies and their pass interrupts outright, while preserving AGX lossless compression.
  2. **Decouple `VK_EXT_shader_tile_image` from `feedback_loop` (`crates/metal2vulkan-runtime/src/floor.rs:1988`)**:
     Currently `tile_image_color_read` requires `feedback_loop` (`floor.rs:1988`), so `M2V_NO_FEEDBACK_LOOP=1` (required on Honeykrisp to keep AGX compression) disables it. Allow `tile_image_color_read` independently of `feedback_loop` (falling back to `local_read` only if unavailable); paired with Honeykrisp exposing `VK_EXT_shader_tile_image` (or `VK_EXT_rasterization_order_attachment_access` in `floor.rs:2015`, currently gated on `!local_read`), this removes all ~41/frame in-pass barriers on scroll.

#### Rank 2: Inline Pre-Scanned `renderArea` Scoping + DAG Pass Hoisting with Scratch Renaming — **Est. 4–9 ms/frame saved on 3K/5K scroll**

- **Target bottleneck**: `probe-b-1.log` shows WindowServer executes **15 full-screen `RGBA16F` `LOAD+STORE` passes per scroll CB** (~98 MB/pass at 3K, **~236 MB/pass at 5K**):
  - **35% (`1,545/4,404`)** of big `LOAD+STORE` passes have `<= 15%` scissor tile coverage.
  - **25% (scroll) / 29% (full)** of `Big -> small(s) -> Big` gaps (`adj + hoist_clean + hoist_war`, `1,625/6,565` on scroll, `756/2,572` on full) have **zero** RAW dependency on the big target (16–18% are blocked only by WAR reuse of small scratch textures).
- **Concrete changes**:
  1. **Inline `render_area_hint` pre-scan (`crates/reims-vgpu/src/graphics/decode/cmdbuf.rs:4537` -> `metal2vulkan-runtime/src/pass.rs:1182`)**: As detailed in §4.3 Path A, shrinks the 35% tightly-scissored big `LOAD+STORE` passes inline with zero secondary CBs, cutting ~500 MB/frame of tile traffic at 3K and **~1.2 GB/frame at 5K**.
  2. **Scratch-renaming pass hoister (`crates/reims-vgpu/src/graphics/decode/cmdbuf.rs` + `pass_deps.rs`)**: Promote `pass_deps.rs`'s exact `(target, sampled_textures, indirect, sync)` DAG analyzer into a pre-walk pass reorderer for `ren >= 20` CBs: hoist `hoist_clean` small `CLEAR`/`DONT_CARE` passes ahead of the preceding big `LOAD` pass, rename small `hoist_war` scratch textures from a per-queue transient pool (same format/extent), and merge consecutive `LOAD+STORE` passes targeting the same big `RGBA16F` image into a single render pass (eliminating 3–4 full-screen `RGBA16F` store+load cycles per frame = ~300–400 MB/frame at 3K, ~700–950 MB/frame at 5K).

#### Rank 3: Clean-Room `air2spv` / `metal2vulkan` Shader & Pipeline Fast-Paths + Direct 16F Compressed Presentation — **Est. 3–6 ms/frame saved on 5K (`full` & `scroll`)**

- **Target bottleneck**: At native 5K (`5120×2880`, 14.7 Mpx), `ab-5k-zoom-1.log` shows `full.html` jumping from `6.9 ms` (3K) to `25.7 ms` (5K), and `scroll.html` sitting at `25.6 ms`. Fragment shader ALU/register pressure across 14.7 Mpx plus the extra 5K `RGBA16F -> BGRA8` ring-copy pass dominate frame time.
- **Concrete changes** (strictly clean-room design in `metal2vulkan` / `metal2vulkan-air` and `reims-vgpu`; no proprietary or APSL code):
  1. **Extend native FP16 retention in `crates/metal2vulkan/src/spirv/half_hold.rs` and `crates/metal2vulkan/src/lower/texture/`**:
     Currently `half_hold.rs` keeps 16-bit floats primarily across `OpFConvert`-bordered arithmetic (`+ - * / sqrt`, `min/max/clamp/mix/dot`), while texture samples, subpass/tile loads, and many compositing/color-space shuffles widen to `f32` and narrow back. Extending clean-room AIR-to-SPIR-V lowering (`crates/metal2vulkan/src/lower/`) to keep `half4` native in `OpTypeFloat 16` end-to-end across sampled blur taps, `OpImageRead` (`SubpassData` / tile-image reads), and linear/sRGB compositing halves fragment register footprint and doubles AGX 16-bit ALU throughput on 4K/5K full-screen passes.
  2. **Fast-path `Direct` framebuffer-fetch lowering (`crates/metal2vulkan/src/lower/fragment/{fetch,color,input}.rs`) & redundant push-constant elision (`render_encoder.rs`)**:
     For `FormatEmulation::Direct` targets (`RGBA16F`, `BGRA8`), emit a direct `OpImageRead` (`SubpassData` / `OpColorAttachmentReadEXT`) without format-emulation swizzle/unpack helpers, and avoid invalidating/re-uploading `push_filled` when consecutive draws in a pass share the same `InPlace` binding state.
  3. **Direct `AB4H`/`XB4H` (`RGBA16F`) compressed scanout export (`crates/reims-vgpu/src/graphics/plane_ring.rs`, `sink.rs`, `window/host/`)**:
     `REIMS_RING_TILED_MOD=1` (`0xc00000000000002`) already cut `ring_gpu` from `0.91 ms` to `0.47 ms` at 3K. Adding negotiated `AB4H`/`XB4H` (`DRM_FORMAT_ABGR16161616F`) + Wayland `wp_color_management_v1` allows Hyprland to scan out WindowServer's `RGBA16F` surface directly, eliminating the extra 5K `ring_copy` pass entirely (~1.2–1.5 ms saved at 5K + one full 5K tiled image read/write).

### 4.5 Step-by-Step PR Plan (Track 4)

| PR | Repo | Scope & Acceptance Criteria |
|---|---|---|
| **PR 4.1** | `metal2vulkan` + `reims` | Replace secondary-CB `M2V_SCOPED_RENDER_AREA` with pre-scanned inline `render_area_hint` (`cmdbuf.rs:4537` -> `RenderPassDescriptor` -> `pass.rs:1182`). Gate on `<= 75%` tile coverage. Verify `ab-speed2.sh` eliminates the `+23.1 ms` regression and improves 3K/5K scroll `gpu_p50` with `visual=PASS`. |
| **PR 4.2** | `metal2vulkan` | Implement per-mip disjoint `VkImageView` & subresource `(hazard_id, level, layer)` tracking in `render_encoder.rs` / `texture.rs` to eliminate blur-pyramid shadow copies (`rt_rcp -> ~0`), and decouple `tile_image_color_read` from `feedback_loop` in `floor.rs:1988`. |
| **PR 4.3** | `reims` (`reims-vgpu`) | Promote `pass_deps.rs` DAG analysis into an opt-in (`REIMS_PASS_HOIST=1`) pre-walk hoister + scratch-texture renamer + adjacent same-target `LOAD+STORE` merger in `cmdbuf.rs`. Verify visual identity (`grim` diff check) and measure `gpu_p50` delta on 3K & 5K `scroll.html`. |
| **PR 4.4** | `metal2vulkan` | Extend clean-room `half_hold.rs` and `lower/{texture,fragment}/` to keep `half4` native across texture sampling and `Direct` framebuffer-fetch paths; benchmark 5K `full.html` and `scroll.html` fragment GPU time. |
| **PR 4.5** | `mesa` (Honeykrisp) | Upstream/fork patch to preserve AGX tile pass across `VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT` + `BY_REGION` barriers, and expose `VK_EXT_shader_tile_image` coherent color reads (`shaderTileImageCoherentReadAccelerated = VK_TRUE`). |
| **PR 4.6** | `reims` + `aurora-corona` | Negotiate `AB4H`/`XB4H` (`RGBA16F`) tiled dmabufs with `wp_color_management_v1` in `plane_ring.rs` / `corona-win` to bypass `ring_copy` on 5K HiDPI. |
