# GH-5: the macOS VM kernel changes on an M2 Pro (J414s, T6020)

Phase 1 (prepare, no reboot). Results are added after the test boot.

## What is tested
| | |
|---|---|
| omacom/linux-aurora#647 | head `85e02692b66c41ea04c5c6cd0088d42e343e7273` (6 commits) |
| omacom/linux-aurora#649 | head `06d9f471f17e2bbcd259fb28b8493ebf2292d0fb` (the same 6, plus 4) |
| Base | aurora-silicon/linux `ecade607cd56e743f4e6bb733fad46c7d9b37754`, the source of this Mac's 7.3.0-1-92 (alarm-aurora `ec46049`, pkgrel 92) |
| Test kernel | `7.3.0-1-92-gh5`: that base plus the ten commits of #649. No conflicts; `git range-diff` shows all ten unchanged (`=`) |
| Configuration | the installed kernel's `config`; only the release suffix and the Rust version strings differ |
| Compilers | clang/lld 23.1.7, rustc 1.100.1, bindgen 0.73.2: the versions the installed kernel was built with |
| omacom/omarchy-pkgs#5445 | head `b853a7ac0f38761166681af74bdae1bcb1e4cb14`. Not used: it builds Aurora 14 (`508e6329`) with older revisions of both PRs (`ad496cc2`, `a10bb954`) and #648 |
| QEMU | the sources and patches of omacom/omarchy-pkgs#5442 (head `6abab4a9`): qemu-reims-vgpu `1b41f5f5`, reims-vgpu `1fe0acb6`, metal2vulkan `219f0136`, omvm patches `93d34a06` |

Not in the test kernel: #648 (Secure Enclave attestation, not part of this test) and the package's `apfs.ko`.

## One boot only: how it returns to the current kernel
`arm-once.sh` writes `LoaderEntryOneShot` into U-Boot's variable store (`ubootefi.var` on the ESP) with Aurora's own
`aurora-ubootvar`. Read from the source of the versions running here (Limine 12.12.0; U-Boot `e03891d1`, the version string
in the installed `boot.bin`):
1. U-Boot loads the store at start (`efi_var_from_storage`).
2. Limine's `bli_get_oneshot_entry` (`common/lib/bli.c`) reads the variable and at once deletes it, before the menu is
   drawn and before the kernel image is loaded.
3. U-Boot's `efi_set_variable_int` writes the store back to the ESP on that delete (`efi_var_to_storage`), and again when
   Limine saves `LimineLastBootedEntry`, still before the kernel starts.
4. With no one-shot variable Limine uses `default_entry: 2`, the current kernel. `remember_last_entry` is not set, and the
   test entry is appended after the default one, so index 2 does not move.

So a hang, a panic or a forced power-off in the test kernel is followed by the current kernel. The one thing the source
can't show is that this Mac's store write succeeds; U-Boot ignores a failed write. Two things cover it: the store on the
ESP holds `LimineLastBootedEntry`, which only a boot can have written, and the rehearsal. `arm-once.sh rehearse` requests
`GH5-rehearsal`, an entry that starts the CURRENT kernel's image with `gh5.rehearsal=1` on its command line. After that
reboot `arm-once.sh check-rehearsal` must find the marker (the request was used) and no request in the store (it was
deleted). `arm-once.sh arm` refuses to request the test kernel before that has passed.

## What resets a hang
Nothing by default: the Apple watchdog (`apple,t6020-wdt`) is there, but systemd's `RuntimeWatchdogSec` is 0 and
`kernel.panic` is 0. The test entry adds `systemd.watchdog_sec=60 panic=20` to the default command line:
- PID 1 feeds the watchdog from the initramfs on (the driver is built in); if it stops for 60 s the Mac resets.
- A panic restarts after 20 s.
- `gh5-deadman.timer` restarts the Mac 15 minutes after boot unless the boot test finished.
- Not covered: a hang before PID 1 starts. Hold the power button; the next boot is the current kernel.

## Scripts (`scripts/kvm-test/`)
| | |
|---|---|
| `build-kernel.sh`, `build-qemu.sh` | the builds, in the home folder |
| `install.sh` | modules, unified image, backup, one Limine entry; `check` compares every earlier boot file |
| `install-boot-test.sh`, `boot-test.sh` | the test, run by a unit at boot of a `-gh5` kernel; results in `~/.local/share/gh5-results` |
| `arm-once.sh` | arm, rehearse, show, clear |
| `undo.sh` | removes all of it |

No pacman package: installing a kernel package runs the hooks that rebuild the current kernel's image and the Limine
configuration. For the same reason the modules directory has no `pkgbase` file and no device trees, and its name does not
end in `-ARCH`.

## Control: the selftests on the current kernel (7.3.0-1-92-ARCH)
- `apple_pauth_regs`: 3 of 3 (capability not supported, registers hidden, enabling refused).
- `mmio_nisv_wb`: 4 of 6, then it aborts in the vCPU reset case (PC is 4, not 0): MMIO pending at a reset is completed
  afterwards. That is the bug #647's "Discard pending MMIO on vCPU reset" fixes, so the test does catch it.

## Installed (2026-12-24, before any reboot)
- Built kernel: commit `359e90da` (the base plus the ten commits); 2012 modules, as many as the installed kernel has.
- The unified image differs from the current kernel's only in the kernel, its modules, the release name and the two added
  command line options. The unlock code in the initramfs is byte-identical.
- SHA-256 of all 144 files in /boot and on the ESP, before and after: one file added (`EFI/gh5/linux.efi`), one changed
  (`limine.conf`, which begins with the old file byte for byte). The default image, Limine and `boot.bin` are identical.
- The test's units do nothing on the current kernel (`systemd-analyze condition` on `ConditionKernelVersion=*-gh5`: failed).
  They have not run yet: the test boot is their first run.
- `pacman -Qkk linux-aurora` lists 11 `modules.*` files with another modification time, from 2026-12-22, before this work.

## Rehearsal and guest boot (2026-12-24)
- Rehearsal reboot: all five lines of `arm-once.sh check-rehearsal` passed, so the one-time request is used once and deleted.
- `install.sh check` and `undo.sh` exempt what changes by itself: U-Boot's store, `loader/random-seed` (systemd, every boot)
  and `limine.conf.old`, which must equal the current or the backed-up `limine.conf` (limine-snapper-sync copies it hourly).
- `boot-guest.sh copy` makes a reflink copy of the VM; `boot-guest.sh run VARIANT` boots a fresh reflink of that copy.
  Variants: the released QEMU as control, and the new QEMU with Ambrosia, with and without the boot bundle and the GPU.
  Nobody has shown yet that Ambrosia starts under the new QEMU. Apple's boot ROM is not on this machine and is not fetched.
- QEMU is built. Its Python "tooling" group was skipped (tests and helper scripts only): this machine has no `setuptools`.
- Control on 7.3.0-1-92-ARCH: a copy of the VM (macOS 27.2.1) with the released QEMU answered SSH after 18 s and shut down
  cleanly. The new QEMU (`new`, `new-nogpu`) refuses to start there: the kernel lacks `KVM_CAP_ARM_NISV_LDST` (0x1000).
  It stops before it creates the devices, so the device options and Ambrosia are still untested with it.

## Finding: a hand-installed kernel loses its modules at the next normal boot
- `linux-modules-cleanup.service` runs at every boot and removes each folder in `/usr/lib/modules` that is neither the
  running kernel's nor a pacman package's; it first copies it to `/usr/lib/modules/.old`. The rehearsal boot removed the
  test kernel's folder this way, and `install.sh check` did not notice. The test boot itself keeps the folder.
- What the test kernel would do without them, worked out from the files, NOT tried: the disk, display, keyboard and Btrfs
  modules are in the initramfs, so it should still unlock and mount the disk, and KVM is built in (`CONFIG_KVM=y`), so the
  selftests could still run. Not in the initramfs, so missing: Wi-Fi (`brcmfmac`), Bluetooth, the GPU (`aurora`), sound,
  CPU frequency control (`apple_soc_cpufreq`), `macsmc_reboot`, `tun`, `zram` and the netfilter modules. The desktop would
  have no GPU or network, units would fail, and those failures would have been blamed on the kernel changes.
- Now `modules.sh` keeps a copy in `/var/lib/gh5-kvm-test/modules`; `arm-once.sh arm` puts it back and refuses to arm unless
  the module count, `modules.dep`, the vermagic, every signature (by the certificate inside the image on the ESP) and all
  164 modules this Mac uses are right. It rejected four damaged copies: a missing Wi-Fi module, one changed byte, a
  `vmlinuz` file, an empty `modules.dep`. The cleanup service is unchanged.
- The folder has no `vmlinuz`: update-aura takes every `*/vmlinuz` for an installed kernel. No pacman transaction may run
  until `undo.sh` has run.

## Test boot (2026-12-24, 01:19)
- One one-time boot; the boot test finished 12 s after the kernel started. Results and wording: `REPORT-649.md` (draft).
- Guest boots with the new QEMU: 8, none reached SSH. Sampled 7: CPU 0 stays at one address, the others are off. Fault
  address read in 5: the kernel's virtual base + 0x6010000 (2) or + 0x8010000 (3), so it moves with the random offset. `guest-stuck.py` reads this from a silent guest; its output holds
  guest code and stays out of the repo, like the serial logs, which hold the VM's identity.
- `QEMU_VMAPPLE_KVM_HVC` does not turn the capabilities off for the vmapple machine; it only turns them on for others. So
  there is no boot of this QEMU without them to compare with.
- Next lever: the same guest with AVPBooter, or Ambrosia's author's view of what is mapped there.
