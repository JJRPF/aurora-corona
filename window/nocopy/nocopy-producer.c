// SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
// GH-11 test producer: stands in for the macOS guest's presented surface as Reims' window process would export it.
// Makes `nbufs` dma-buf images with Vulkan (linear XRGB/BGRA8, exported with VK_EXT_external_memory_dma_buf), draws a screen of
// several "windows" into them, and shows them to nocopy-win over a unix socket with drm syncobj timelines for acquire and release.
// It never waits for the consumer. See nocopy-proto.h. The pixels are test patterns: this tests import, crops, sync, resizing and
// a dying or stalled consumer, not rendering.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <vulkan/vulkan.h>
#include <xf86drm.h>
#include "nocopy-proto.h"
#include "plane-proto.h"

#define DRM_FORMAT_XRGB8888 0x34325258u
#define CHK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) { fprintf(stderr, "%s:%d %s = %d\n", __FILE__, __LINE__, #x, r_); exit(2); } } while (0)

static uint64_t now_ns(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000000000ull + t.tv_nsec; }

// ---- options
static int W = 3024, H = 1964, NWIN = 4, FPS = 60, SECONDS = 10, ANIMATE, CHURN, STALL_MS = 500;
static int PLANE;   // --plane: speak Reims' socket_plane protocol (plane-proto.h): whole buffers, the peer crops
static const char *SOCK = "/tmp/nocopy.sock";
static int WW = 700, WH = 500;

// ---- vulkan
static VkInstance inst; static VkPhysicalDevice pd; static VkDevice dev; static VkQueue q; static uint32_t qfam;
static VkCommandPool pool; static VkBuffer stg; static VkDeviceMemory stgmem; static uint32_t *px;
struct buf { VkImage img; VkDeviceMemory mem; VkCommandBuffer cb; VkFence fence; int fd; uint64_t modifier; uint32_t offset, stride;
             int busy, ninuse; uint32_t use_slot[NC_MAX_SLOTS]; uint64_t use_point[NC_MAX_SLOTS]; uint64_t t_show; int first; } bufs[NC_MAX_BUFS];
static int NBUFS = 3;
static PFN_vkGetMemoryFdKHR pGetMemoryFd; static PFN_vkGetImageDrmFormatModifierPropertiesEXT pGetMod;

static uint32_t memtype(VkMemoryRequirements r, VkMemoryPropertyFlags want) {
  VkPhysicalDeviceMemoryProperties p; vkGetPhysicalDeviceMemoryProperties(pd, &p);
  for (uint32_t i = 0; i < p.memoryTypeCount; i++) if ((r.memoryTypeBits >> i & 1) && (p.memoryTypes[i].propertyFlags & want) == want) return i;
  fprintf(stderr, "no memory type\n"); exit(2);
}
static void vk_init(void) {
  VkApplicationInfo ai = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1};
  VkInstanceCreateInfo ic = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &ai};
  CHK(vkCreateInstance(&ic, 0, &inst));
  uint32_t n = 8; VkPhysicalDevice pds[8]; vkEnumeratePhysicalDevices(inst, &n, pds);
  pd = 0;
  for (uint32_t i = 0; i < n; i++) { VkPhysicalDeviceProperties p; vkGetPhysicalDeviceProperties(pds[i], &p);
    if (p.deviceType != VK_PHYSICAL_DEVICE_TYPE_CPU && !pd) { pd = pds[i]; fprintf(stderr, "gpu: %s\n", p.deviceName); } }
  if (!pd) { fprintf(stderr, "no gpu\n"); exit(2); }
  uint32_t nq = 8; VkQueueFamilyProperties qp[8]; vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, qp);
  for (qfam = 0; qfam < nq; qfam++) if (qp[qfam].queueFlags & (VK_QUEUE_TRANSFER_BIT | VK_QUEUE_GRAPHICS_BIT)) break;
  float pr = 1; VkDeviceQueueCreateInfo qc = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = qfam, .queueCount = 1, .pQueuePriorities = &pr};
  const char *ex[] = {"VK_KHR_external_memory_fd", "VK_EXT_external_memory_dma_buf", "VK_EXT_image_drm_format_modifier", "VK_KHR_image_format_list"};
  VkDeviceCreateInfo dc = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qc, .enabledExtensionCount = 4, .ppEnabledExtensionNames = ex};
  CHK(vkCreateDevice(pd, &dc, 0, &dev));
  vkGetDeviceQueue(dev, qfam, 0, &q);
  pGetMemoryFd = (PFN_vkGetMemoryFdKHR)vkGetDeviceProcAddr(dev, "vkGetMemoryFdKHR");
  pGetMod = (PFN_vkGetImageDrmFormatModifierPropertiesEXT)vkGetDeviceProcAddr(dev, "vkGetImageDrmFormatModifierPropertiesEXT");
  VkCommandPoolCreateInfo cp = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, .queueFamilyIndex = qfam};
  CHK(vkCreateCommandPool(dev, &cp, 0, &pool));
  // what the driver offers for the format, for the record
  VkDrmFormatModifierPropertiesEXT mp[32]; VkDrmFormatModifierPropertiesListEXT ml = {.sType = VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT, .drmFormatModifierCount = 32, .pDrmFormatModifierProperties = mp};
  VkFormatProperties2 fp = {.sType = VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext = &ml};
  vkGetPhysicalDeviceFormatProperties2(pd, VK_FORMAT_B8G8R8A8_UNORM, &fp);
  for (uint32_t i = 0; i < ml.drmFormatModifierCount; i++) fprintf(stderr, "driver modifier 0x%llx planes %u features 0x%x\n", (unsigned long long)mp[i].drmFormatModifier, mp[i].drmFormatModifierPlaneCount, mp[i].drmFormatModifierTilingFeatures);
  // staging
  size_t sz = (size_t)W * H * 4;
  VkBufferCreateInfo bc = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = sz, .usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT};
  CHK(vkCreateBuffer(dev, &bc, 0, &stg)); VkMemoryRequirements r; vkGetBufferMemoryRequirements(dev, stg, &r);
  VkMemoryAllocateInfo ma = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = r.size, .memoryTypeIndex = memtype(r, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)};
  CHK(vkAllocateMemory(dev, &ma, 0, &stgmem)); CHK(vkBindBufferMemory(dev, stg, stgmem, 0)); CHK(vkMapMemory(dev, stgmem, 0, sz, 0, (void **)&px));
}
static void buf_make(struct buf *b) {
  uint64_t mod = 0; // DRM_FORMAT_MOD_LINEAR: what the compositor lists for XR24 and what a CPU-written or video surface uses
  VkExternalMemoryImageCreateInfo emi = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO, .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
  VkImageDrmFormatModifierListCreateInfoEXT mli = {.sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT, .pNext = &emi, .drmFormatModifierCount = 1, .pDrmFormatModifiers = &mod};
  VkImageCreateInfo ic = {.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .pNext = &mli, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_B8G8R8A8_UNORM,
    .extent = {W, H, 1}, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
    .usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT, .sharingMode = VK_SHARING_MODE_EXCLUSIVE, .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED};
  CHK(vkCreateImage(dev, &ic, 0, &b->img));
  VkMemoryRequirements r; vkGetImageMemoryRequirements(dev, b->img, &r);
  VkMemoryDedicatedAllocateInfo da = {.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO, .image = b->img};
  VkExportMemoryAllocateInfo ea = {.sType = VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO, .pNext = &da, .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
  VkMemoryAllocateInfo ma = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .pNext = &ea, .allocationSize = r.size, .memoryTypeIndex = memtype(r, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)};
  CHK(vkAllocateMemory(dev, &ma, 0, &b->mem)); CHK(vkBindImageMemory(dev, b->img, b->mem, 0));
  VkImageDrmFormatModifierPropertiesEXT mp = {.sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_PROPERTIES_EXT}; CHK(pGetMod(dev, b->img, &mp)); b->modifier = mp.drmFormatModifier;
  VkImageSubresource sr = {.aspectMask = VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT}; VkSubresourceLayout sl; vkGetImageSubresourceLayout(dev, b->img, &sr, &sl);
  b->offset = sl.offset; b->stride = sl.rowPitch;
  VkMemoryGetFdInfoKHR gi = {.sType = VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR, .memory = b->mem, .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
  CHK(pGetMemoryFd(dev, &gi, &b->fd));
  VkCommandBufferAllocateInfo ca = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1};
  CHK(vkAllocateCommandBuffers(dev, &ca, &b->cb));
  VkFenceCreateInfo fc = {.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, .flags = VK_FENCE_CREATE_SIGNALED_BIT}; CHK(vkCreateFence(dev, &fc, 0, &b->fence));
  b->first = 1;
  fprintf(stderr, "buffer: %dx%d modifier 0x%llx offset %u stride %u (%.1f MB)\n", W, H, (unsigned long long)b->modifier, b->offset, b->stride, r.size / 1e6);
}
// copy the staging pattern into the buffer's image and hand it to the "external" queue family (what a dma-buf consumer needs)
static void buf_render(struct buf *b) {
  CHK(vkWaitForFences(dev, 1, &b->fence, VK_TRUE, UINT64_MAX)); CHK(vkResetFences(dev, 1, &b->fence));
  vkResetCommandBuffer(b->cb, 0);
  VkCommandBufferBeginInfo bi = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
  vkBeginCommandBuffer(b->cb, &bi);
  VkImageSubresourceRange rg = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
  VkImageMemoryBarrier to = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .oldLayout = b->first ? VK_IMAGE_LAYOUT_UNDEFINED : VK_IMAGE_LAYOUT_GENERAL,
    .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, .srcQueueFamilyIndex = b->first ? VK_QUEUE_FAMILY_IGNORED : VK_QUEUE_FAMILY_EXTERNAL, .dstQueueFamilyIndex = b->first ? VK_QUEUE_FAMILY_IGNORED : qfam, .image = b->img, .subresourceRange = rg};
  vkCmdPipelineBarrier(b->cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, 0, 0, 0, 1, &to);
  VkBufferImageCopy cr = {.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1}, .imageExtent = {W, H, 1}};
  vkCmdCopyBufferToImage(b->cb, stg, b->img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &cr);
  VkImageMemoryBarrier from = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
    .newLayout = VK_IMAGE_LAYOUT_GENERAL, .srcQueueFamilyIndex = qfam, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_EXTERNAL, .image = b->img, .subresourceRange = rg};
  vkCmdPipelineBarrier(b->cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, 0, 0, 0, 1, &from);
  vkEndCommandBuffer(b->cb);
  VkSubmitInfo si = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &b->cb};
  CHK(vkQueueSubmit(q, 1, &si, b->fence)); b->first = 0;
  CHK(vkWaitForFences(dev, 1, &b->fence, VK_TRUE, UINT64_MAX)); // test only: the acquire point is signalled once the GPU is done
}

// ---- drm syncobj timelines
static int drmfd; static uint32_t acq_h, rel_h[NC_MAX_SLOTS]; static int acq_fd, rel_fd[NC_MAX_SLOTS]; static uint64_t rel_next[NC_MAX_SLOTS];
static uint32_t brel_h[NC_MAX_BUFS]; static int brel_fd[NC_MAX_BUFS]; static uint64_t bpoint[NC_MAX_BUFS]; static int hello_done;
static void sync_init(void) {
  drmfd = open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC); if (drmfd < 0) { perror("renderD128"); exit(2); }
  if (drmSyncobjCreate(drmfd, 0, &acq_h) || drmSyncobjHandleToFD(drmfd, acq_h, &acq_fd)) { perror("syncobj"); exit(2); }
  for (int i = 0; i < NC_MAX_SLOTS; i++) if (drmSyncobjCreate(drmfd, 0, &rel_h[i]) || drmSyncobjHandleToFD(drmfd, rel_h[i], &rel_fd[i])) { perror("syncobj"); exit(2); }
  for (int i = 0; i < NC_MAX_BUFS; i++) if (drmSyncobjCreate(drmfd, 0, &brel_h[i]) || drmSyncobjHandleToFD(drmfd, brel_h[i], &brel_fd[i])) { perror("syncobj"); exit(2); }
}
static uint32_t *relh(int slot) { return PLANE ? &brel_h[slot] : &rel_h[slot]; }   // in plane mode a slot is a buffer
static uint64_t rel_value(int slot) { uint64_t v = 0; if (drmSyncobjQuery(drmfd, relh(slot), &v, 1)) return 0; return v; }
static void rel_force(int slot, uint64_t point) { if (rel_value(slot) < point) drmSyncobjTimelineSignal(drmfd, relh(slot), &point, 1); }

// ---- socket
static int lfd = -1, cfd = -1;
static int send_msg(const void *m, size_t len, const int *fds, int nfds) {
  char cb[CMSG_SPACE(sizeof(int) * (NC_MAX_SLOTS + 1))]; memset(cb, 0, sizeof cb);
  struct iovec iov = {(void *)m, len}; struct msghdr mh = {.msg_iov = &iov, .msg_iovlen = 1};
  if (nfds) { mh.msg_control = cb; mh.msg_controllen = CMSG_SPACE(sizeof(int) * nfds); struct cmsghdr *c = CMSG_FIRSTHDR(&mh);
    c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int) * nfds); memcpy(CMSG_DATA(c), fds, sizeof(int) * nfds); }
  return sendmsg(cfd, &mh, MSG_DONTWAIT | MSG_NOSIGNAL) < 0 ? -1 : 0;
}

// ---- stats
static uint64_t n_shown, n_noBuf, n_dropped, n_cuts, n_conn, n_released; static double lat[200000]; static size_t nlat;
static int cmpd(const void *a, const void *b) { double x = *(double *)a, y = *(double *)b; return (x > y) - (x < y); }

// ---- the screen: windows
struct win { int on, vis, x, y, w, h; uint32_t color; };
static struct win wins[NC_MAX_SLOTS];
static void paint_rect(int x, int y, int w, int h, uint32_t c) {
  if (x < 0) { w += x; x = 0; } if (y < 0) { h += y; y = 0; } if (x + w > W) w = W - x; if (y + h > H) h = H - y;
  for (int j = 0; j < h; j++) { uint32_t *p = px + (size_t)(y + j) * W + x; for (int i = 0; i < w; i++) p[i] = c; }
}
static void windows_init(void) {
  static const uint32_t pal[] = {0xff2060c0, 0xffc04020, 0xff20a050, 0xffb0a020, 0xff8030b0, 0xff20a0a0, 0xffd06090, 0xff606060};
  for (int i = 0; i < NWIN; i++) { wins[i].on = 1; wins[i].w = WW; wins[i].h = WH; wins[i].x = 20 + (i % 3) * (WW + 20); wins[i].y = 20 + (i / 3) * (WH + 20); wins[i].color = pal[i % 8]; }
  paint_rect(0, 0, W, H, 0xff101010);
}
static void relayout(int seq) {   // like the guest agent moving windows so none overlaps: shelf packing in window order
  int x = 10, y = 10, rowh = 0;
  for (int i = 0; i < NWIN; i++) { struct win *w = &wins[i]; if (!w->on) continue;
    if (x + w->w + 10 > W) { x = 10; y += rowh + 10; rowh = 0; }
    w->x = x; w->y = y; x += w->w + 10; if (w->h > rowh) rowh = w->h; w->vis = (w->y + w->h + 10 <= H && w->x + w->w + 10 <= W); }
  paint_rect(0, 0, W, H, 0xff101010); for (int i = 0; i < NWIN; i++) { extern void draw_window(int, int, int); draw_window(i, seq, 1); }
}
void draw_window(int i, int seq, int full) {
  struct win *w = &wins[i]; if (!w->on || !w->vis) return;
  if (full) { paint_rect(w->x, w->y, w->w, w->h, (w->color & 0xfefefe) >> 1 | 0xff000000); }
  else { int old = ((seq - 1) * 7) % w->w; paint_rect(w->x + old, w->y, 8, w->h, (w->color & 0xfefefe) >> 1 | 0xff000000); }
  paint_rect(w->x + (seq * 7) % w->w, w->y, 8, w->h, 0xffffffff);     // the moving bar says which frame this is
  paint_rect(w->x, w->y, 24, 24, w->color);                           // a fixed corner patch in the window's own colour
}

static volatile sig_atomic_t stop;
static void onsig(int s) { (void)s; stop = 1; }

static void drop_consumer(const char *why) {
  if (cfd < 0) return;
  fprintf(stderr, "consumer gone: %s\n", why); close(cfd); cfd = -1;
  for (int i = 0; i < NBUFS; i++) { for (int k = 0; k < bufs[i].ninuse; k++) rel_force(bufs[i].use_slot[k], bufs[i].use_point[k]); bufs[i].busy = 0; bufs[i].ninuse = 0; }
}
static void accept_consumer(void) {
  int c = accept4(lfd, 0, 0, SOCK_NONBLOCK | SOCK_CLOEXEC); if (c < 0) return;
  if (cfd >= 0) { close(c); return; }   // one consumer at a time
  cfd = c; n_conn++;
  if (PLANE) { hello_done = 0; fprintf(stderr, "peer connected, waiting for its hello\n"); return; }
  struct nc_hello h = {NC_HELLO, NC_VERSION, NBUFS, NC_MAX_SLOTS}; int fds[NC_MAX_SLOTS + 1]; fds[0] = acq_fd; for (int i = 0; i < NC_MAX_SLOTS; i++) fds[1 + i] = rel_fd[i];
  if (send_msg(&h, sizeof h, fds, NC_MAX_SLOTS + 1)) { drop_consumer("hello"); return; }
  for (int i = 0; i < NBUFS; i++) { struct nc_buffer m = {NC_BUFFER, i, DRM_FORMAT_XRGB8888, W, H, bufs[i].offset, bufs[i].stride, 0, bufs[i].modifier};
    if (send_msg(&m, sizeof m, &bufs[i].fd, 1)) { drop_consumer("buffer"); return; } }
  fprintf(stderr, "consumer connected\n");
}
static void plane_hello(void) {   // the peer's hello arrived: the acquire timeline, then every buffer with its release timeline
  struct { uint32_t tag; } t = {PL_TIMELINE};
  if (send_msg(&t, sizeof t, &acq_fd, 1)) { drop_consumer("timeline"); return; }
  for (int i = 0; i < NBUFS; i++) { struct pl_buffer m = {PL_BUFFER, i, DRM_FORMAT_XRGB8888, 1, W, H, 0, bufs[i].modifier, {bufs[i].offset, bufs[i].stride, 0, 0, 0, 0, 0, 0}};
    int fds[2] = {bufs[i].fd, brel_fd[i]}; if (send_msg(&m, sizeof m, fds, 2)) { drop_consumer("buffer"); return; } }
  hello_done = 1; fprintf(stderr, "peer hello: timeline and %d buffers sent\n", NBUFS);
}
static void read_consumer(void) {
  if (PLANE) { for (;;) { char m[512]; ssize_t n = recv(cfd, m, sizeof m, MSG_DONTWAIT); if (n == 0) { drop_consumer("closed"); return; }
      if (n < 0) { if (errno != EAGAIN) drop_consumer("recv"); return; }
      uint32_t tag; memcpy(&tag, m, 4); if (tag == PL_HELLO && !hello_done) { struct pl_hello_hdr h; memcpy(&h, m, sizeof h); fprintf(stderr, "hello: device %u:%u, %u formats\n", h.major, h.minor, h.n); plane_hello(); if (cfd < 0) return; } } }
  for (;;) { char m[64]; ssize_t n = recv(cfd, m, sizeof m, MSG_DONTWAIT); if (n == 0) { drop_consumer("closed"); return; }
    if (n < 0) { if (errno != EAGAIN) drop_consumer("recv"); return; }
    uint32_t type; memcpy(&type, m, 4);
    if (type == NC_SIZE && n >= (ssize_t)sizeof(struct nc_size)) { struct nc_size s; memcpy(&s, m, sizeof s);
      if (s.win < NWIN && s.w > 0 && s.h > 0 && s.w <= 100000 && s.h <= 100000) {
        // a test guest: every window is clamped to a quarter of the screen (4 windows always fit), as a guest's own limits would
        uint32_t mw = (W - 30) / 2, mh = (H - 30) / 2; if (s.w > mw) s.w = mw; if (s.h > mh) s.h = mh; struct win *w = &wins[s.win]; if (w->w != (int)s.w || w->h != (int)s.h) { w->w = s.w; w->h = s.h; relayout(0); } } }
    else if (type == NC_CLOSED) { struct nc_closed c; memcpy(&c, m, sizeof c); if (c.win < NWIN) wins[c.win].on = 0; } }
}
static void poll_releases(uint64_t t) {
  for (int i = 0; i < NBUFS; i++) { struct buf *b = &bufs[i]; if (!b->busy) continue; int all = 1;
    for (int k = 0; k < b->ninuse; k++) if (rel_value(b->use_slot[k]) < b->use_point[k]) { all = 0; break; }
    if (all) { b->busy = 0; b->ninuse = 0; n_released++; if (nlat < 200000) lat[nlat++] = (t - b->t_show) / 1e6; }
    else if (t - b->t_show > (uint64_t)STALL_MS * 1000000ull) { n_cuts++; drop_consumer("no release in time: cut off"); return; } }
}
int main(int argc, char **argv) {
  for (int i = 1; i < argc; i++) { char *a = argv[i];
    if (!strcmp(a, "--sock") && i + 1 < argc) SOCK = argv[++i]; else if (!strcmp(a, "--size") && i + 1 < argc) sscanf(argv[++i], "%dx%d", &W, &H);
    else if (!strcmp(a, "--win") && i + 1 < argc) sscanf(argv[++i], "%dx%d", &WW, &WH); else if (!strcmp(a, "--windows") && i + 1 < argc) NWIN = atoi(argv[++i]);
    else if (!strcmp(a, "--fps") && i + 1 < argc) FPS = atoi(argv[++i]); else if (!strcmp(a, "--seconds") && i + 1 < argc) SECONDS = atoi(argv[++i]);
    else if (!strcmp(a, "--bufs") && i + 1 < argc) NBUFS = atoi(argv[++i]); else if (!strcmp(a, "--stall-ms") && i + 1 < argc) STALL_MS = atoi(argv[++i]);
    else if (!strcmp(a, "--plane")) PLANE = 1; else if (!strcmp(a, "--animate")) ANIMATE = 1; else if (!strcmp(a, "--churn")) CHURN = 1;
    else { fprintf(stderr, "usage: %s [--sock P] [--size WxH] [--win WxH] [--windows N] [--fps N] [--seconds N] [--bufs 2..4] [--stall-ms N] [--animate] [--churn]\n", argv[0]); return 1; } }
  if (NWIN > NC_MAX_SLOTS) NWIN = NC_MAX_SLOTS; if (NBUFS < 2) NBUFS = 2; if (NBUFS > NC_MAX_BUFS) NBUFS = NC_MAX_BUFS;
  signal(SIGINT, onsig); signal(SIGTERM, onsig); signal(SIGPIPE, SIG_IGN);
  vk_init(); sync_init(); for (int i = 0; i < NBUFS; i++) buf_make(&bufs[i]);
  windows_init();
  if (PLANE) { int cw = (W - 45) / 2, ch = (H - 45) / 2; for (int i = 0; i < NWIN && i < 4; i++) { wins[i].w = cw; wins[i].h = ch; wins[i].x = 15 + (i % 2) * (cw + 15); wins[i].y = 15 + (i / 2) * (ch + 15); wins[i].vis = 1; }
    paint_rect(0, 0, W, H, 0xff101010); for (int i = 0; i < NWIN; i++) draw_window(i, 0, 1); } else relayout(0);
  unlink(SOCK); lfd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  struct sockaddr_un sa = {.sun_family = AF_UNIX}; strncpy(sa.sun_path, SOCK, sizeof sa.sun_path - 1);
  if (bind(lfd, (void *)&sa, sizeof sa) || listen(lfd, 1)) { perror("bind"); return 1; }
  fprintf(stderr, "listening on %s, %dx%d, %d windows, %d fps\n", SOCK, W, H, NWIN, FPS);
  struct rusage ru0; getrusage(RUSAGE_SELF, &ru0); uint64_t t0 = now_ns(), next = t0; uint32_t seq = 0; uint64_t last_stat = t0, shown_at_stat = 0;
  while (!stop && now_ns() < t0 + (uint64_t)SECONDS * 1000000000ull) {
    uint64_t t = now_ns();
    if (cfd < 0) accept_consumer();
    if (cfd >= 0) read_consumer();
    if (cfd >= 0) poll_releases(t);
    if (t < next) { usleep(next - t > 1500000 ? 1000 : (next - t) / 1000 + 1); continue; }
    next += 1000000000ull / FPS; if (next < t) next = t;
    if (cfd < 0 || (PLANE && !hello_done)) continue;            // nobody to show to: draw nothing
    struct buf *b = 0; for (int i = 0; i < NBUFS; i++) if (!bufs[i].busy) { b = &bufs[i]; break; }
    if (!b) { n_noBuf++; continue; }                            // never wait: skip the frame
    seq++;
    if (ANIMATE) { struct win *w = &wins[0]; int nw = WW + (int)(150 * sin(seq / 20.0)), nh = WH + (int)(100 * sin(seq / 33.0));
      if (nw != w->w || nh != w->h) { w->w = nw; w->h = nh; relayout(seq); } }
    if (CHURN && NWIN > 1) { int on = (seq / (FPS * 2)) % 2 == 0; if (on != wins[NWIN - 1].on) { wins[NWIN - 1].on = on; relayout(seq); } }
    for (int i = 0; i < NWIN; i++) draw_window(i, seq, 0);
    buf_render(b);
    if (PLANE) { uint64_t ap = seq; drmSyncobjTimelineSignal(drmfd, &acq_h, &ap, 1);
      struct pl_show sh = {PL_SHOW, (uint32_t)(b - bufs), (uint32_t)W, (uint32_t)H, 0, ap, ++bpoint[b - bufs]};
      b->ninuse = 1; b->use_slot[0] = b - bufs; b->use_point[0] = sh.release_point;
      if (send_msg(&sh, sizeof sh, 0, 0)) { n_dropped++; if (errno != EAGAIN) drop_consumer("send"); else { rel_force(b - bufs, sh.release_point); b->ninuse = 0; } continue; }
      b->busy = 1; b->t_show = now_ns(); n_shown++; continue; }
    struct nc_show s; memset(&s, 0, sizeof s); s.type = NC_SHOW; s.buf = b - bufs; s.seq = seq; s.acq_point = seq;
    drmSyncobjTimelineSignal(drmfd, &acq_h, &s.acq_point, 1);
    b->ninuse = 0;
    for (int i = 0; i < NWIN; i++) if (wins[i].on && wins[i].vis) { struct nc_crop *c = &s.crops[s.ncrops++]; c->win = i; c->slot = i; c->rel_point = ++rel_next[i];
      c->sx = wins[i].x; c->sy = wins[i].y; c->sw = wins[i].w; c->sh = wins[i].h; b->use_slot[b->ninuse] = i; b->use_point[b->ninuse++] = c->rel_point; }
    if (send_msg(&s, offsetof(struct nc_show, crops) + s.ncrops * sizeof(struct nc_crop), 0, 0)) { n_dropped++; if (errno != EAGAIN) drop_consumer("send"); else { /* queue full: the consumer is not reading; these points will never be used */ for (int k = 0; k < b->ninuse; k++) rel_force(b->use_slot[k], b->use_point[k]); b->ninuse = 0; } continue; }
    b->busy = 1; b->t_show = now_ns(); n_shown++;
    if (t - last_stat >= 1000000000ull) { printf("t=%.0fs shown/s=%llu skipped(no free buffer)=%llu dropped(socket full)=%llu cuts=%llu\n", (t - t0) / 1e9, (unsigned long long)(n_shown - shown_at_stat), (unsigned long long)n_noBuf, (unsigned long long)n_dropped, (unsigned long long)n_cuts); fflush(stdout); last_stat = t; shown_at_stat = n_shown; }
  }
  struct rusage ru; getrusage(RUSAGE_SELF, &ru); double cpu = (ru.ru_utime.tv_sec - ru0.ru_utime.tv_sec + ru.ru_stime.tv_sec - ru0.ru_stime.tv_sec) + (ru.ru_utime.tv_usec - ru0.ru_utime.tv_usec + ru.ru_stime.tv_usec - ru0.ru_stime.tv_usec) / 1e6;
  double el = (now_ns() - t0) / 1e9; qsort(lat, nlat, sizeof *lat, cmpd);
  printf("RESULT shown=%llu (%.1f/s) released=%llu skipped=%llu dropped=%llu cuts=%llu connections=%llu producer_cpu=%.1f%% show_to_release_ms p50=%.1f p95=%.1f max=%.1f\n",
    (unsigned long long)n_shown, n_shown / el, (unsigned long long)n_released, (unsigned long long)n_noBuf, (unsigned long long)n_dropped, (unsigned long long)n_cuts, (unsigned long long)n_conn, 100 * cpu / el,
    nlat ? lat[nlat / 2] : -1, nlat ? lat[(size_t)(nlat * 0.95)] : -1, nlat ? lat[nlat - 1] : -1);
  unlink(SOCK); return 0;
}
