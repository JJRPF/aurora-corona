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
