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
