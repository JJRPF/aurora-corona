// SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
// The socket protocol of Reims' `REIMS_VGPU_WINDOW_EXPORT` (our patch `reims-socket-plane.patch`, file
// `crates/reims-vgpu-window/src/native/linux/socket_plane.rs`, whose module doc is the reference). The window listens, the peer
// (nocopy-win --plane) connects. SOCK_SEQPACKET, little endian, fds in SCM_RIGHTS. One buffer at a time is shown, whole; which
// part of it each macOS window shows is the peer's business (crops come from the guest agent), and the peer gives the buffer back
// by signalling the buffer's release point once every window that shows it is done with it.
#pragma once
#include <stdint.h>
enum { PL_HELLO = 1, PL_TIMELINE = 10, PL_BUFFER = 11, PL_SHOW = 12, PL_DETACH = 13, PL_FORGET = 14 };
struct pl_hello_hdr { uint32_t tag, version, major, minor, n; };            // peer -> window; then n x pl_format, the first at byte 24 (8-aligned: 4 bytes of padding after the header)
struct pl_format { uint32_t fourcc, zero; uint64_t modifier; };
struct pl_buffer { uint32_t tag, id, fourcc, planes, width, height, pad; uint64_t modifier; uint32_t parts[8]; } __attribute__((packed)); // fds: dma-buf, release timeline
struct pl_show { uint32_t tag, id, width, height, pad; uint64_t acquire_point, release_point; } __attribute__((packed));
struct pl_forget { uint32_t tag, id; };
