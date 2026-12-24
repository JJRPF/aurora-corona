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
