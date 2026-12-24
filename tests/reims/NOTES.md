# GH-4: macOS on Aurora with Reims (M2 Pro, J414s)

Running log. Host kernels: 7.3.0-1-83-ARCH (start), 7.3.0-1-92-ARCH (after the planned reboot).

## Setup
- reims-vgpu release 2026-12-22.6f5b0c8, linux-arm64 archive (168515371 bytes), checked against the release's
  SHA256SUMS: OK. Unpacked in ~/.local/opt/reims/pkg. `scripts/install-ctl.sh` not run.
- `reims-ctl doctor`: all ok except "checkout: no install record" (expected without install-ctl.sh).
- Restore image: macOS 27.2.1 (26B131), 25595954706 bytes, SHA-256 from ipsw.me checked after download.
- Host: Vulkan, /dev/kvm usable, no benchmark running, 14+ GB available at start.

## grove boot (first real test): findings
1. `grove boot arm` armed a resume; after the planned reboot it fired at 23:31:21 and gave up at 23:31:29 with
   `grove.HerdrError: pane wFH:p1 not found`, before herdr had restored the pane. `deliver()` in boot.py retries only
   errors matching NOT_SENT, and this error does not match. The resume was typed by hand instead.
2. The resume is a user systemd unit; with `Linger=no` it cannot run after an unattended unlock (linger was enabled
   later by the user).
3. `grove boot preflight` warned that the systemd runtime watchdog is off and `RebootWatchdogUSec` is not reported.

## Other findings
- Two curls resuming one file (-C -) were started by mistake once; the file is verified by SHA-256 before use.

## Boot 1 (23:45)
- First `reims-ctl start` failed: the prebuilt QEMU needs libspice-server.so.1, not packaged in the archive. Fixed
  with `sudo pacman -S spice` (extra repo, 287 KiB). Sudo use #1.
- `reims-ctl create macos --ipsw <27.2.1> --cpus 4 --memory 8G --disk-size 80G` restored the VM (it asks Apple to
  sign the VM's tickets: a network call to Apple during create). First boot made the Data volume and reset; second
  start reached Setup Assistant (GPU-composited, screenshot in evidence/) within about 60 s of the start command.
- Host memory at baseline: Shmem 1.85 GB, dma-buf total 278 MB; 60 s into boot 1: Shmem 11.6 GB (8 GB guest RAM memfd),
  dma-buf 338 MB. dma-buf total read with `sudo -n cat /sys/kernel/debug/dma_buf/bufinfo` (sudo use #2, read-only).
- Screenshots: QMP `screendump` on the VM's qmp.sock (scripts/qmp.py).

## Result (host kernel 7.3.0-1-92-ARCH, Aurora, Borealis; macOS 27.2.1 (26B131) guest, 4 vCPUs, 8 GB)
**macOS reaches a GPU-drawn desktop** (evidence/boot1-desktop.png: Finder, Dock, widgets, Liquid Glass pages in
Setup Assistant). Setup Assistant was driven over QMP input (scripts/vmin.py) with a local test account only
(account name came out as `testtesttest`; no Apple Account; Location, Analytics off; FileVault off). Apple's macOS
licence was accepted for this VM at the user's explicit say-so. Remote Login on; "full disk access for remote users"
off. The test password lives outside the repository in a mode-600 file.

| | |
|---|---|
| Vulkan device the guest draws on | the host's only one: `Apple M2 Pro (G14S B1)`, driver Borealis, Mesa 27.0.0-devel (git-2ab6c2b129) |
| QEMU start to Setup Assistant (boot 1, first start incl. Data volume creation and reset) | about 60 s |
| Time to SSH, start command to `sw_vers` answering, boots 2 / 3 / 4 | 13.1 s / 12.8 s / 12.8 s |
| Host kernel errors/warnings while the VM ran | none new (the boot-time apple-ave firmware size and apple-dcp "idle status" lines are not VM related) |
| reims-vgpu `fatal` lines in qemu.log | 0 |

### Memory (scripts/reims-mem.sh; dma-buf total from debugfs with sudo, read-only)
Baseline before any VM: dma-buf 278.1 MB, Shmem 1.85 GB (desktop in use, so it drifts by a few hundred MB).

| boot | before | running (+10 s) | running (+30 s) | 10 s after a clean stop |
|---|---|---|---|---|
| 1 | dma-buf 278.1 MB | 287.5 MB, Shmem 11.2 GB | | 278.9 MB, Shmem 2.11 GB |
| 2 | 278.9 MB, Shmem 2.11 GB | 283.2 MB, Shmem 9.2 GB | 281.7 MB, Shmem 10.9 GB | 278.9 MB, Shmem 2.11 GB |
| 3 | 278.9 MB, Shmem 2.11 GB | 283.0 MB | 281.6 MB | 278.9 MB, Shmem 2.12 GB |
| 4 | 278.9 MB, Shmem 2.12 GB | 283.0 MB | 281.6 MB | 278.9 MB, Shmem 2.13 GB |

**No pinned GPU memory remained after any of four boots**: the dma-buf total returned to 278.9 MB every time (0.8 MB
above the pre-VM baseline, once) and Shmem returned to 2.1 GB. The experiment reports 1.7 to 2.9 GB pinned on Asahi;
that is not seen here. Caveat: these boots sat at the login window or Setup Assistant and ran 30 s of the desktop's
drawing only, with no heavy GPU load, so a leak that needs real Metal work would not show. The guest's RAM is a shared
memfd of 8 GB (Shmem rises by about 8 to 9 GB while it runs).

### Not tested
- The experiment's boot check as a whole (`check-boot.sh -k`): its guest probes build with Xcode. Skipped.
- Frames from a Metal app of our own (no Xcode in the guest). Only the system's own Metal drawing (WindowServer,
  Liquid Glass, Dock) was seen, in screenshots.
- Video (VideoToolbox) and the Neural Engine paths: the log shows VA-API refusing some HEVC profiles the host
  driver lacks; not tested further.
- A heavy GPU load for the memory measurement; sleep, deep sleep or reboot with the VM running (never done).
- The stock-kernel-vs-Asahi differences beyond: the prebuilt QEMU needed the `spice` package (libspice-server.so.1),
  and `cacheable pfnmap` is handled by the host-memory pool form the docs describe (not checked which form ran).

### Other findings
- `reims-ctl stop` at the login window waits its 90 s and powers the VM off (boot 2: "powered off"); halting the
  guest from inside over SSH (`sudo shutdown -h now`) is clean ("not running"). scripts/reims-boot-test.sh does so.
- Sudo uses (all): `pacman -S spice`; `cat /sys/kernel/debug/dma_buf/bufinfo` (read-only, many times);
  `dmesg` (read-only).
- Downloads: reims-vgpu linux-arm64 archive (168515371 bytes, SHA256SUMS ok); IPSW 27.2.1 (25595954706 bytes, SHA-256
  from ipsw.me ok; one resume after the reboot); Ambrosia 0.1.3, fetched by reims-ctl at the first start.

## Round 2: real GPU load, video, sound, network, windows (no Xcode, no Command Line Tools)
Host kernel 7.3.0-1-92-ARCH throughout. **Another agent was building a kernel at low priority on this host during
these runs** (host load average 3.5 to 10 at the start of the loaded boots, 0.7 at the end), so timings are not clean.
The guest has only `/usr/bin` shims for swift, clang and so on (no Command Line Tools installed), so everything ran
through `osascript` and Safari. Nothing needing a new licence was used.

### GPU compute under load (tests/reims/guest/mps-load.js, JXA + Metal Performance Shaders)
Matrix multiply of two 6144x6144 float matrices of ones (3 buffers of 144 MiB), 180 s per boot; every checked element
of the result must equal 6144. The guest sees `Apple M2 Pro (G14S B1)`.

| load boot | passes | GFLOPS | checked / mismatches | stop | host kernel warnings/errors | qemu.log fatal |
|---|---|---|---|---|---|---|
| 1 | 230 | 591 | 8 / 0 | clean (guest shutdown) | none | 0 |
| 2 | 229 | 589 | 8 / 0 | clean | none | 0 |
| 3 | 230 | 590 | 8 / 0 | clean | none | 0 |
| 4 | 230 | 591 | 8 / 0 | clean | none | 0 |
| 5 | 231 | 593 | 8 / 0 | clean | none | 0 |
| 6 | (killed at 120 s) | | | **QEMU SIGKILLed under load** | none | 0 |

Pass times were steady (230 passes in 180 s every time), so no slowdown from boot to boot.
Boot 6 was killed 120 s into the load. Within 5 s the dma-buf total and Shmem were back at the pre-start values
(303.6 MB, 3.65 GB), nothing was pinned, the host logged nothing, and a normal boot afterwards (boot 8 in
`mem.log`) reached SSH in 12.8 s and shut down clean.

### Memory under load (scripts/reims-load-test.sh, mem-load.log)
- Guest RAM memfd: Shmem rises by about 9.5 to 10 GB while the load runs (13.3 GB against 3.1 to 3.7 before).
- dma-buf total under load: 281 to 315 MB (about 3 to 35 MB above the idle total), i.e. the 3 x 144 MiB of matrices live in
  guest-visible memory the library backs with host memory, not in dma-bufs.
- After a clean stop: Shmem back to 3.1 to 3.7 GB (desktop drift) and the dma-buf total back to the idle value.
- **One step to report:** the idle dma-buf total was 278.9 MB through boot 8 of the first round and load boots 1 and 2,
  and 303.6 MB (+24.6 MB) from the end of load boot 3 onward; it then stayed at 303.6 MB through load boots 4 to 6 and
  boot 8 (also after the SIGKILL). It did not grow per boot, so this is not the 1.7 to 2.9 GB per boot leak of the
  Asahi report; whether those 24.6 MB belong to the VM or to something else on the host desktop (the user was working on
  it) is not known.
- The host had 3.6 to 4.9 GB available at the lowest point of load boot 3 (guest 8 GB + the other agent's kernel
  build). The 10 GB check is made before the start only.

### WebGL (tests/reims/web/gl.html in Safari): partly worked, one bad result
- Alone (manual run, 1 tab, size 4096, 6 render targets of 64 MB): **steady 60 fps** (vsync) with `gl.finish()` per
  frame, glError 0, 49 of 49 checked pixels exact; renderer string `Apple GPU`, WebGL 2.0.
- Bad result 1: with a much heavier shader (150 loop iterations, no per-frame finish) Safari reported **context lost**
  about 20 s in, and the checks read back zeros. Not investigated (it may be Safari's own GPU watchdog).
- **Bad result 2: running the same page together with the 180 s compute job, in all four loaded boots (3 to 6), the page
  sent its start report and then nothing: no frame reports, a black canvas (evidence/load4-30s.png).** The compute
  job itself ran at its usual speed. So under a full-rate compute job the WebGL page starved or hung; alone it is fine.
  Not diagnosed yet. A sustained WebGL-only run of minutes was not done either: "WebGL under load for minutes" is
  **not tested**.
- The first loaded boots (1 and 2) had no WebGL page (Safari failed to launch from SSH before the login finished; then
  a restored background tab got no animation frames): script bugs, fixed in scripts/reims-load-test.sh.

### JXA Metal compute with a shader compiled at run time (tests/reims/guest/metal-load.js): compiles, dispatch not done
`newLibraryWithSource` and `newComputePipelineState` work (the guest compiles MSL from source and the host makes the
pipeline; the host log notes precision degradations "metal2vulkan-degrade-..."). **The dispatch could not be run from
JXA**: `MTLSize` arguments reach the framework as {0,0,0} (reims-vgpu's log: "refused it (a threadgroup of [0,0,0]
threads...)", counted in `rt-refused-metal`), whatever form is passed (object, array, `$.MTLSizeMake`); `setBuffer:
offset:atIndex:` is shadowed by a shorter selector in JXA; `setBuffers:offsets:withRange:` with JS arrays crashes
osascript. So no runtime-compiled shader was verified end to end; the matrix multiply above is the verified compute.
This is a JXA bridge limit as far as seen, not shown to be a reims-vgpu fault.

### Video, sound, network, windows (all in the guest, evidence/ screenshots)
| | result |
|---|---|
| Video playback | Safari, 1920x1080 H.264 (30 fps test pattern, generated on the host, served over the guest's user network): **plays in real time**, `getVideoPlaybackQuality` dropped frames 0 over 30 s (its total-frame counter was irregular). evidence/safari-video-1080p.png. Hardware decode was not confirmed; HEVC variants the host driver lacks are refused with a warning in qemu.log. |
| Sound | Present: "Apple Virtual Sound Device", 2 output channels and a 2-channel input, 48 kHz, default output. **Nothing was played**, on purpose (the host speakers are protected hardware). Not tested. |
| Network | Works: guest 10.0.2.x behind QEMU user networking, DNS 10.0.2.3, HTTPS to the internet returned 200 in 0.11 s, the guest reached the host at 10.0.2.2, SSH in through the forwarded port. |
| Window move | Works: dragging a Safari window by its title bar moved it and the video kept playing (evidence/safari-window-moved-resized.png). The first press only focuses an inactive window. |
| Window resize | Works: dragging the bottom-right corner resized the window, the video re-scaled live. |

### Other
- Input over QMP (scripts/vmin.py, abs pointer and keys) is reliable enough to drive Setup Assistant, Spotlight,
  System Settings, drags and a password prompt (typed from the 600 file).
- Safari's session restore and background-tab throttling cost me two failed loaded runs; the load script now closes the
  restored tabs first.
- Sudo uses in round 2: read-only `dmesg` and `cat /sys/kernel/debug/dma_buf/bufinfo` only, plus the guest's own
  `sudo shutdown` (inside the VM).
- Still NOT tested: WebGL alone for minutes under load; why it starves beside a compute job; WebGPU; Metal render
  work other than Safari/WindowServer; Neural Engine; video decode on hardware; sleep with the VM running; a reboot with
  the VM running (never done: the user reboots later for GH-5 with the VM shut down).
