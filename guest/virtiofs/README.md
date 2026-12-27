<!-- SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later -->
# Corona Guest VirtIOFS Auto-Mounter (SIP On)

macOS 13+ ships Apple's signed `AppleVirtIOFS` driver and `/sbin/mount_virtiofs` in the sealed system volume. Corona mounts Linux host folders inside the guest with **System Integrity Protection (SIP) enabled** and zero third-party kexts.

## Guest Setup

1. Copy the mount script into `~/.corona/` inside the macOS guest:
   ```bash
   mkdir -p ~/.corona ~/Library/LaunchAgents
   cp corona-mount-virtiofs.sh ~/.corona/corona-mount-virtiofs.sh
   chmod 755 ~/.corona/corona-mount-virtiofs.sh
   ```
2. Optional: list one VirtIOFS tag per line in `~/.corona/virtiofs-tags` (if omitted, defaults to `host-home`):
   ```text
   # Lines starting with # are comments
   host-home
   host-projects
   ```
3. Install and bootstrap the user LaunchAgent:
   ```bash
   cp org.aurora.corona.virtiofs.plist ~/Library/LaunchAgents/
   launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/org.aurora.corona.virtiofs.plist
   ```

Each attached tag is mounted at `$HOME/Linux/<tag>` (or `--mount-root /Volumes` with tag `CoronaHost` to mount directly at Corona's default shared path `/Volumes/CoronaHost`). Already-mounted tags are skipped, and tags not currently attached to the VM are logged non-fatally so login never blocks. If mounting under `$HOME/Linux/<tag>`, set `CORONA_SHARED_MOUNT` / `CORONA_GUEST_ROOT` (or `guest_root` in `~/.config/corona/config.json`) to match that guest path; otherwise Corona defaults to `/Volumes/CoronaHost` across the guest agent, Linux handoff tools, and GUI.

## Host `virtiofsd` UID Mapping

When running `virtiofsd` rootless (`--sandbox namespace`) on Linux, the host user UID (commonly `1000`) is mapped to UID `0` inside the namespace while the macOS guest user is typically UID `501`. Configure `virtiofsd` (`>= 1.10`) with `--translate-uid` / `--translate-gid` (or `--uid-map` / `--gid-map`) so files created in macOS are owned by your Linux user without permission mismatches:

```bash
virtiofsd \
  --socket-path <vm-runtime-dir>/vfs-host-home.sock \
  --shared-dir "$HOME" \
  --sandbox namespace \
  --cache auto \
  --xattr \
  --translate-uid "squash-guest:0:$(id -u):4294967295" \
  --translate-gid "squash-guest:0:$(id -g):4294967295"
```

## When to Use the Sparse APFS Disk Fallback Instead

VirtIOFS is ideal for normal documents, code checkouts, media, and downloads, but Linux filesystems (`ext4`/`btrfs`) are case-sensitive and have tighter extended-attribute and locking semantics than native APFS. Use a thin sparse APFS secondary disk (`corona apfs-disk create <path> --size 64G`) instead for:

- macOS `.app` bundles or older installers that assume case-insensitive APFS
- Xcode `DerivedData`, SwiftPM caches, or Photos libraries
- Workloads relying on large resource forks/xattrs, `clonefile`, or heavy SQLite `F_FULLFSYNC` + mmap locking
