// SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
// GH-11: the socket between a frame producer (in the real thing: the Reims window process, at the place where its direct route
// imports the presented surface's dma-buf into the compositor) and nocopy-win (the Wayland client that shows crops of it).
// The shape follows reims-vgpu-window's `direct::DirectPlane` (import / show / released), read from its public source; no code is copied.
//
// SOCK_SEQPACKET unix socket, one message a datagram, fds travel with SCM_RIGHTS. The producer listens, the consumer connects
// (a consumer may die and come back). The producer never waits for the consumer: sends are MSG_DONTWAIT, and a consumer that
// does not release a buffer within a limit is cut off and its points are signalled by the producer.
#pragma once
#include <stdint.h>
#define NC_VERSION 1
#define NC_MAX_BUFS 4
#define NC_MAX_SLOTS 16   // one release timeline per slot; a window keeps its slot while it exists
enum { NC_HELLO = 1, NC_BUFFER = 2, NC_SHOW = 3,   // producer -> consumer
       NC_SIZE = 10, NC_CLOSED = 11 };             // consumer -> producer

struct nc_hello {            // fds: [0] the acquire timeline, [1..nslots] the release timelines (drm syncobj fds)
  uint32_t type, version, nbufs, nslots;
};
struct nc_buffer {           // fd: the dma-buf; all of it in one dma-buf, one memory plane
  uint32_t type, id, fourcc, width, height, offset, stride, pad; uint64_t modifier;
};
struct nc_crop {             // what one macOS window shows this frame: data, may change every frame with the picture
  uint32_t win, slot; uint64_t rel_point;
  int32_t sx, sy, sw, sh;    // source rectangle in buffer pixels
  int32_t title_len_unused;
};
struct nc_show {             // one frame: buffer, when it is ready (acquire point), and the crops. A window absent from the list is unmapped.
  uint32_t type, buf, seq, ncrops; uint64_t acq_point; struct nc_crop crops[NC_MAX_SLOTS];
};
struct nc_size { uint32_t type, win, w, h; };     // the toplevel's configured size in points: the producer may re-crop
struct nc_closed { uint32_t type, win; };         // the user closed the toplevel
