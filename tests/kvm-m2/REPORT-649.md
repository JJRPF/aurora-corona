**Hardware row: M2 Pro (T6020 / J414s, MacBook Pro 14"): both selftests pass, no regressions seen. A macOS guest under the vmapple QEMU stops early in boot with the boot ROM I have; cause not known.**

**What ran**
- #649 at `06d9f471f17e` (contains #647 at `85e02692b66c`): its ten commits cherry-picked without conflicts onto aurora-silicon/linux `ecade607cd56`, the base of the installed 7.3.0-1-92. Same config as the installed kernel, own release name, clang 23.1.7.
- Default command line plus `systemd.watchdog_sec=60 panic=20` (only to reset a hang).

**Results**

| | stock 7.3.0-1-92 | with #647 + #649 |
|---|---|---|
| `mmio_nisv_wb` | 4 ok, then aborts at line 702 (PC is 4 after a vCPU reset, not 0) | 17/17 |
| `apple_pauth_regs` | 3/3 (capability absent, shorter plan) | 10/10 |
| failed units | 0 | 0 |
| kernel messages, err or worse | 7 | the same 7 |
| new kernel warnings or errors | | 0, also after the selftests and the guest boots |

- Both selftests passed 11 out of 11 runs: once during boot, ten times after the guest boots.
- Boot log: `CPU features: detected: PAuth virtualization (IMPDEF, Apple)`, `kvm [1]: Apple PAuth virtualization state enabled`.
- The stock abort in `mmio_nisv_wb` is the case "Discard pending MMIO on vCPU reset" fixes.

**Guests**
- Existing VM path, which uses neither capability (Reims release QEMU, macOS 27.2.1, 4 vCPUs, 8 GB): boots to SSH in 18 s on both kernels, one boot each. No regression seen.
- vmapple QEMU from omacom/omarchy-pkgs#5442 (qemu `1b41f5f5`, built locally): refuses the stock kernel with a clear message (`KVM_CAP_ARM_NISV_LDST` missing). On the test kernel it enables both capabilities and starts.
- That guest never reached SSH in 8 boots (20 to 75 s each; the working path needs 18 s), with and without the GPU and the boot bundle. The boot ROM, Ambrosia 0.1.3, runs and enters the macOS kernel each time. In the 7 boots I sampled, CPU 0 stays at one address and the other CPUs never start.
- In the 5 of those where I read the registers, the fault address is the kernel's virtual base + 0x6010000 (2 boots) or + 0x8010000 (3 boots). Where I read the panic data (3 boots) it shows macOS's own panic, "Invalid kernel stack pointer"; in the 2 where I read the first fault, the kernel was zeroing 0x1fc000 bytes at that address. The host kernel logged nothing.
- I can't say whether that is the boot ROM, this QEMU or the kernel. Ambrosia is made for a different QEMU, and I don't have Apple's boot ROM (AVPBooter), which this QEMU is normally used with. So please don't count this as a pass or a failure of #649.

**Not tested:** a macOS guest running with both capabilities, AVPBooter, suspend/resume, live migration, other Macs, the older commits that omarchy-pkgs#5445 packages.
