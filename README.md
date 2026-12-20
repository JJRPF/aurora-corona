# aurora-corona

Real macOS apps (Chrome, Gemini, anything native) on an Apple Silicon Mac running
[Aurora Silicon](https://github.com/aurora-silicon) Linux, next to Linux apps, on the same desktop.

**The goal is one window per macOS window.** Each macOS window is its own window on the Linux desktop: tiled,
resized, moved, focused and closed by the Linux compositor (Hyprland) like any Linux window, with the app redrawing
at the new size. The full macOS desktop is optional: there when wanted, never required.

**Linux keeps the hardware.** Its drivers, its firmware and its scheduling stay in charge. macOS runs as a guest and
reaches the real components through Linux, with paravirtual devices that pass the hardware's own formats (GPU command
buffers, video bitstreams, Neural Engine programs) instead of emulating hardware.

The design is [#1](https://github.com/JJRPF/aurora-corona/issues/1). The plan and its steps are in the comments there.

## Why a Mac running Aurora

- **Same chip:** what macOS's frameworks produce is already in the format this hardware reads, so Linux checks and
  schedules it rather than translating it.
- **Same page size:** macOS on Apple Silicon and Aurora both use 16 KiB pages.
- **Shared memory and IOMMU:** buffers pass by reference, so a macOS window reaches the Linux compositor with no copy.
- **Your own macOS:** it is already installed on the same Mac. The system disk and Apple's kexts come from your
  installation, never from this repository.

## Where it starts

[xnulinux](https://github.com/AFK-surf/xnulinux) runs XNU as a Linux kernel module and boots macOS 27 to its desktop.
Its host needs 4 KiB pages, and Aurora's kernel uses 16 KiB, so step 1
([#2](https://github.com/JJRPF/aurora-corona/issues/2)) runs it unchanged in a 4 KiB Linux VM under Aurora's KVM. The
target after that is XNU as a 16 KiB KVM guest, so stage-2 page tables and the IOMMU enforce what macOS can reach.

## What macOS gets

| Component | Linux keeps | macOS gets |
|---|---|---|
| GPU | Aurora's GPU driver and firmware scheduling | Metal through Vulkan first; Apple's own GPU driver on the shared GPU as the goal |
| Neural Engine | Aurora's ANE driver | CoreML on the real ANE |
| Video | Aurora's decode and encode drivers | VideoToolbox hardware codecs |
| Display | The display controller and the compositor | Each macOS window as its own Wayland window, tiled and resized by the compositor |
| Audio | PipeWire, with speaker protection in charge | A CoreAudio driver into PipeWire |
| Touch ID | The Secure Enclave, never handed over | "User confirmed", yes or no |

## Rules

- **Clean room.** The macOS-side drivers are our own code, written from interface facts. This repository holds no
  Apple code, decompiled listings, firmware, kernelcaches or disk images.
- **Hardware safety** follows Aurora Silicon's rules wherever Apple's drivers reach real registers.
- **Opt-in.** Nothing changes on a Mac that doesn't install this.
- **Your own Mac and your own macOS only.** This is not a way to run macOS on other hardware.

Not affiliated with or endorsed by Apple. macOS, Metal and XNU are trademarks of Apple Inc.
