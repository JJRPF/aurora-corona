# GH-11: the VM test, step by step (not started: waiting for the VM and the memory)

Written 2026-12-24 from the sources and the rig; every command below is **unrun** unless marked. It is the plan, to be corrected as it runs.
Nothing here is done until the launcher says the VM and the memory are free. Stop and say so at each "ASK".

## 0. Before anything
- Ask the launcher: VM free (wFH done), memory free. Check `free -g`: **available >= 12 GB** for the QEMU build alone (guess; the VM and its
  helper use about 10 GB, so the build waits until the VM is stopped), and never less than 5 GB. Build with `-j6` at most, one heavy build at a time.
- No `sudo`, no reboot, no change to `~/.local/opt/reims/pkg` (the installed release), nothing in the user's real Hyprland session.

## 1. Build the changed QEMU beside the release (ASK before the download)
Why a QEMU build: Reims' GPU device is `libreims_vgpu_c` linked **statically into QEMU** (the release archive holds `qemu/bin/qemu-system-aarch64`
and the library's static libs), so a changed window crate means a relinked QEMU. `vendor/qemu` is empty in the clone: its source is fetched
(a download of unknown size, **guess** a few hundred MB, plus about 10 GB of build tree in `~/.cache`).
1. `cd ~/.local/share/corona-reims-work` (branch `nocopy-plane`, patch on `6f5b0c81`). Check `git log -1` and `git status` are clean.
2. Prefer `scripts/install-ctl.sh --skip-qemu`-style pieces over the whole script, because the whole script also runs `cargo install`
   into `~/.cargo/bin` and `reims-util`/Ambrosia steps that would replace installed things. What is needed is only: `cargo xtask dist` (the library),
   then QEMU's build on it. Read `scripts/install-ctl.sh` step 3 for the exact calls and run **those** with:
   `RUSTUP_HOME=~/.local/share/corona-rust/rustup CARGO_HOME=~/.local/share/corona-rust/cargo PATH=$CARGO_HOME/bin:$PATH`,
   `cargo +nightly-2026-11-03 ...` (explicit toolchain, so `rust-toolchain.toml`'s four targets are not installed), `-j6`.
   The install prefix is a new directory: `~/.local/share/corona-reims-nocopy/qemu/<build>` (the script's own layout, `qemu/<build>`, but outside
   `~/.local/share/reims-ctl`, so `reims-ctl`'s `current` link is never touched).
3. Check: `<prefix>/bin/qemu-system-aarch64 -device help | grep reims-graphics` lists the device; `strings` finds `REIMS_VGPU_WINDOW_EXPORT`
   in the binary (the string is in our module). If it does not, stop: the build did not take the patch.
4. Unit tests of the window crate (already green, 252) stay the only Rust tests run; do not run the lab's QEMU tests.

## 2. A place to run it that touches nothing of the user's
Use **GH-11's own nested Hyprland** (`window/test/nocopy-hl.sh`), never `hl.sh`'s (wFH's) and never the real session.
1. `HL_MODE=3024x1964@120 HL_SCALE=2 window/test/nocopy-hl.sh start`; `eval "$(cat ~/.cache/corona-nocopy/env)"`.
2. A **second headless output** for Reims' own window, so it stays visible (the direct route draws only while the window is visible) and is
   not tiled with the macOS windows: `hyprctl output create headless` and a monitor rule for `HEADLESS-2` at 3024x1964, scale 1,
   position beside the first; a window rule that puts the Reims window (app id `reims-vgpu`, per the install script's desktop entry; check with `hyprctl clients`) on that output,
   floating, at its exact size. Why exact: the route needs frame size = drawable size (`window-direct-path-size` otherwise).
   The guest's mode must be offered as that size: reims-ctl's `resolution` (see `features.md`, Switches) set to the output's pixels.
3. Put the rule files in the nested session only (`hyprctl keyword`/`eval` on its own instance signature).

## 3. Start the VM with the export on (ASK: the VM is wFH's and the user's)
Environment for **this one start** only (reims-ctl passes its environment to QEMU; **to verify** with `reims-ctl start --help` and the first log lines):
```
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE   # the nested session's, from nocopy-hl.sh env
export REIMS_VGPU_WINDOW_EXPORT=/tmp/corona-export.sock
export REIMS_CTL_QEMU=~/.local/share/corona-reims-nocopy/qemu/<build>/bin/qemu-system-aarch64
reims-ctl start macos            # NOT --headless: the window is what exports
```
Note: today's tests used `start macos --headless`, where **no window exists, so no export**; with a window the macOS display is drawn by Reims as before.
Wait for the first of these lines in `logs/qemu.log`: `reims-vgpu: window shown: display 0`. If it never comes the window did not map
(Wayland maps it only at the first frame presented): stop here and read the line that says why.
Then, in the nested session: `window/nocopy/nocopy-win --plane --sock /tmp/corona-export.sock --windows 4` (the model agent, 4 cells).
For real windows the agent's rectangles must reach `nocopy-win`; for this first test the crops are the model's, which shows whether macOS's frames
travel the route at all. Real rectangles come after that works.

## 4. How we find out whether macOS's frames take the direct route
Three independent signals; all three must agree.
1. **The peer's own count (the proof).** `nocopy-win` counts `PL_SHOW` messages: each is one frame Reims took the plane for. Its RESULT line
   (`frames=N`) vs the display's present rate. N near zero while the guest animates = the route is not taken. (`n_frames` in `nocopy-win.c`; add a
   once-a-second print if needed.)
2. **The refusals (the reason).** Reims counts each frame that **could** have taken the plane and did not, by reason
   (`window-direct-path-<reason>`: no-globals, other-device, no-format, pending, import-refused, scanout, late-release, size, colour, cursor, overlay,
   cpu-written, format; list in `docs/degradation-codes.md`). Read them with `reims-ctl report` on the running VM, which sets the device's
   `x-write-counts` over QMP and zips QEMU's log (it calls the writer twice, 10 s apart), or read `x-write-counts`'s lines in `logs/qemu.log` (also written
   every minute and at exit). Frames whose surface is **not on exported memory** are not counted at all ("not a choice"): that case shows as signal 1 low
   and signal 2 empty.
3. **The window itself.** While the route holds, the Reims window shows nothing of its own (the plane is a subsurface; with the peer attached the
   frames go to the peer). `grim` of the second output shows what the window last drew itself.
Decision table:
| peer frames | refusal counts | meaning | next |
|---|---|---|---|
| ~ present rate | none | route taken | measure (section 5) |
| low | `size` | frame != drawable | fix the window's size / the guest's mode |
| low | `cursor` or `overlay` | window draws the guest cursor / an overlay | find the switch that stops it, else a Reims change (the cursor is composited by the host window) |
| low | `cpu-written` | macOS writes the surface with the CPU | blocker as described: record it, count how often |
| low | `format` / `colour` | not BGRA8 / not identity colour | record; colour may be a display setting |
| low | `pending` / `no-globals` / ours `ready` Pending | peer not up, or its hello was wrong | check the peer log, the hello's device (226:128 expected) and formats |
| low | none | the surface is not on exported memory | blocker for this approach: record what Reims allocates the scanout in |
| low | `late-release` | the peer gives buffers back too slowly | check `nocopy-win`'s give-back p95; fix the peer |

## 5. Measure (only if the route is taken)
Same three numbers as GH-7's `window/test/evidence/latency-before-after.txt`, so they compare:
- typing in Safari's address bar and scrolling a text page (every pixel changes): input timestamp to the frame that shows it, **the same harness**
  (`window/test/corona-e2e.sh`, corona-win's `input->frame` line), here with `nocopy-win` showing the frame; avg/p50/p95 and frames per second;
- CPU of QEMU (`pidstat`/`/proc`), of `nocopy-win`, of the agent in the guest if reachable;
- the readback is gone, so also the guest-side time before the frame is available (SCK's delivery) is not in the path: say which parts of the 140 ms remain.
Baseline to beat (measured, GH-7): typing avg 138-144 ms, scroll avg 132-147 ms at 7.5-9 frames/s.
Say what is measured and what is a guess in the write-up, as in `NOCOPY.md`.

## 6. Go back to the installed release (always, also after a failure)
1. `reims-ctl stop macos` (graceful guest shutdown first if the guest was left in a state that needs it: `sudo -S shutdown -h now` over SSH, as in `RESUME.md`;
   `reims-ctl stop` is the user's tool and is run only by us for the VM we started).
2. `unset REIMS_VGPU_WINDOW_EXPORT REIMS_CTL_QEMU` in the shell, kill **by pid** the `nocopy-win` and the nested Hyprland we started (`nocopy-hl.sh stop`), `rm -f /tmp/corona-export.sock`.
3. Check the installed release is unchanged: `sha256sum ~/.local/opt/reims/pkg/*/qemu/bin/qemu-system-aarch64` equals the value taken **before** step 1 (write it down in step 0), and `reims-ctl` still resolves its own QEMU (`reims-ctl start` of the user is their own).
4. Delete the build tree in `~/.cache` and the nocopy prefix only if the user says so (they are the way to rerun).

## 7. What the write-up must contain
The three signals, the decision-table row that applied, the numbers with the baseline beside them, CPU, what was guessed, and the exact blocker if the
route was not taken (reason code, count, what Reims would have to change), as the issue's "done when" asks.

## Update 2026-12-24 (later): the build is done; plan for the disk
- **Built** (3 jobs, nice 19, a guard that pauses at <3 GB available; it never had to): the changed QEMU is at
  `~/.local/share/corona-reims-nocopy/qemu/<date>-nocopy-97156b3ca/bin/qemu-system-aarch64` (path in `built-qemu-path.txt`), with `reims-vgpu-compile` beside it.
  Checked: it lists `reims-graphics-pci`, holds the string `REIMS_VGPU_WINDOW_EXPORT`, links all its libraries. **Not yet run.**
  The installed release's QEMU still has the sha256 taken before (`release-sha256.txt`). Build files: `build.sh`, `guard.sh` there; build tree in `~/.cache/corona-reims-nocopy`.
- **Disk:** the VM's folder is on btrfs, so a reflink copy is cheap and instant: `cp --reflink=always` of `disk.img` (80 GiB sparse), `aux.img`, `config.cpio`,
  `machine-identifier.bin` into a new VM folder, registered under another name, so the user's `macos` VM is never started with the new QEMU. The copy only
  while the original is **stopped** (a copy of a running disk is not consistent). To be checked: that a copied machine identifier/serial boots (macOS may want a new one;
  the copy has the same identity, so the two must never run at once).
