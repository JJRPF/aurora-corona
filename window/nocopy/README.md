# GH-11 test rig: crops of one dma-buf as macOS windows, no copy

No macOS and no VM involved. See `../NOCOPY.md` for the reading and the plan.

- `nocopy-producer.c`: stands in for the guest's presented surface as Reims' window process would export it. Vulkan, linear
  `B8G8R8A8` image(s) exported as dma-buf, drm syncobj timelines for acquire and release, test patterns for several windows.
  Never waits for the consumer (non-blocking sends, a buffer in use too long cuts the consumer off and signals its points).
- `nocopy-win.c`: Wayland client. One `xdg_toplevel` per window, the same `wl_buffer` for all, `wp_viewport.set_source` = the crop,
  `set_destination` = the tile, explicit sync points per commit. Reconnects when the producer comes back. Sends the tile size back
  (`NC_SIZE`) so the producer can re-crop.
- `nocopy-proto.h`: the socket messages. Crops are data in every `NC_SHOW`, so they can change with every picture.
- `dmabuf-probe.c`: read-only: lists globals and the compositor's default dma-buf feedback (what formats and modifiers it takes).
- `run-test.sh basic|resize|animate|churn|die|stall OUTDIR` with `check-shot.py`: needs `../test/nocopy-hl.sh start` (its own nested
  Hyprland and state dir, separate from `hl.sh`). Build: `make` (needs Khronos headers: `VKINC=dir` holding `vulkan/vulkan.h`; the
  system here has none, the default points at a copy in another checkout; `pacman -S vulkan-headers` also works).
