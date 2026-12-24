# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -std=gnu11
PROTO = /usr/share/wayland-protocols
all: dmabuf-probe
linux-dmabuf-protocol.c: ; wayland-scanner private-code $(PROTO)/stable/linux-dmabuf/linux-dmabuf-v1.xml $@
linux-dmabuf-client-protocol.h: ; wayland-scanner client-header $(PROTO)/stable/linux-dmabuf/linux-dmabuf-v1.xml $@
dmabuf-probe: dmabuf-probe.c linux-dmabuf-protocol.c linux-dmabuf-client-protocol.h
	$(CC) $(CFLAGS) -o $@ dmabuf-probe.c linux-dmabuf-protocol.c $(shell pkg-config --cflags --libs wayland-client)
clean: ; rm -f nocopy-producer nocopy-win dmabuf-probe *-protocol.c *-client-protocol.h
# Khronos headers: the system has none (vulkan-headers is not installed); VKINC names a directory that holds vulkan/vulkan.h
VKINC ?= /home/jjr/dev/gpubench/main/rt/third_party
all: nocopy-producer
nocopy-producer: nocopy-producer.c nocopy-proto.h
	$(CC) $(CFLAGS) -I$(VKINC) -o $@ nocopy-producer.c -lvulkan -ldrm -lm $(shell pkg-config --cflags libdrm)
xdg-shell-protocol.c: ; wayland-scanner private-code $(PROTO)/stable/xdg-shell/xdg-shell.xml $@
xdg-shell-client-protocol.h: ; wayland-scanner client-header $(PROTO)/stable/xdg-shell/xdg-shell.xml $@
viewporter-protocol.c: ; wayland-scanner private-code $(PROTO)/stable/viewporter/viewporter.xml $@
viewporter-client-protocol.h: ; wayland-scanner client-header $(PROTO)/stable/viewporter/viewporter.xml $@
syncobj-protocol.c: ; wayland-scanner private-code $(PROTO)/staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml $@
syncobj-client-protocol.h: ; wayland-scanner client-header $(PROTO)/staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml $@
PROTOS = linux-dmabuf-protocol.c xdg-shell-protocol.c viewporter-protocol.c syncobj-protocol.c
all: nocopy-win
nocopy-win: nocopy-win.c nocopy-proto.h $(PROTOS) xdg-shell-client-protocol.h viewporter-client-protocol.h syncobj-client-protocol.h linux-dmabuf-client-protocol.h
	$(CC) $(CFLAGS) -o $@ nocopy-win.c $(PROTOS) $(shell pkg-config --cflags --libs wayland-client libdrm)
