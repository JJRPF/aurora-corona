# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# two small C programs and the generated protocol glue; no heavy build
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -std=gnu11
PROTO = /usr/share/wayland-protocols
all: corona-win fake-guest inject
xdg-shell-protocol.c: ; wayland-scanner private-code $(PROTO)/stable/xdg-shell/xdg-shell.xml $@
xdg-shell-client-protocol.h: ; wayland-scanner client-header $(PROTO)/stable/xdg-shell/xdg-shell.xml $@
viewporter-protocol.c: ; wayland-scanner private-code $(PROTO)/stable/viewporter/viewporter.xml $@
viewporter-client-protocol.h: ; wayland-scanner client-header $(PROTO)/stable/viewporter/viewporter.xml $@
linux-dmabuf-protocol.c: ; wayland-scanner private-code $(PROTO)/stable/linux-dmabuf/linux-dmabuf-v1.xml $@
linux-dmabuf-client-protocol.h: ; wayland-scanner client-header $(PROTO)/stable/linux-dmabuf/linux-dmabuf-v1.xml $@
syncobj-protocol.c: ; wayland-scanner private-code $(PROTO)/staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml $@
syncobj-client-protocol.h: ; wayland-scanner client-header $(PROTO)/staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml $@
tablet-v2-protocol.c: ; wayland-scanner private-code $(PROTO)/unstable/tablet/tablet-unstable-v2.xml $@
tablet-v2-client-protocol.h: ; wayland-scanner client-header $(PROTO)/unstable/tablet/tablet-unstable-v2.xml $@
cursor-shape-protocol.c: ; wayland-scanner private-code $(PROTO)/staging/cursor-shape/cursor-shape-v1.xml $@
cursor-shape-client-protocol.h: ; wayland-scanner client-header $(PROTO)/staging/cursor-shape/cursor-shape-v1.xml $@
# plane-client.inc is the no-copy route (GH-11); it is inert unless CORONA_NOCOPY_SOCK is set
corona-win: corona-win.c win_policy.h plane-client.inc stats.inc ctl.inc hypr.inc ../proto.h ../agent-app/handoff-proto.h bar.inc menu.inc ../nocopy/plane-proto.h xdg-shell-protocol.c xdg-shell-client-protocol.h viewporter-protocol.c viewporter-client-protocol.h linux-dmabuf-protocol.c linux-dmabuf-client-protocol.h syncobj-protocol.c syncobj-client-protocol.h tablet-v2-protocol.c tablet-v2-client-protocol.h cursor-shape-protocol.c cursor-shape-client-protocol.h
	$(CC) $(CFLAGS) -o $@ corona-win.c xdg-shell-protocol.c viewporter-protocol.c linux-dmabuf-protocol.c syncobj-protocol.c tablet-v2-protocol.c cursor-shape-protocol.c $(shell pkg-config --cflags --libs wayland-client wayland-cursor libdrm cairo pangocairo)
virtual-pointer-protocol.c: ../test/virtual-pointer.xml ; wayland-scanner private-code $< $@
virtual-pointer-client-protocol.h: ../test/virtual-pointer.xml ; wayland-scanner client-header $< $@
virtual-keyboard-protocol.c: ../test/virtual-keyboard.xml ; wayland-scanner private-code $< $@
virtual-keyboard-client-protocol.h: ../test/virtual-keyboard.xml ; wayland-scanner client-header $< $@
inject: inject.c virtual-pointer-protocol.c virtual-pointer-client-protocol.h virtual-keyboard-protocol.c virtual-keyboard-client-protocol.h
	$(CC) $(CFLAGS) -o $@ inject.c virtual-pointer-protocol.c virtual-keyboard-protocol.c $(shell pkg-config --cflags --libs wayland-client xkbcommon)
fake-guest: fake-guest.c ../proto.h ../agent-app/handoff-proto.h
	$(CC) $(CFLAGS) -o $@ fake-guest.c -lm
clean: ; rm -f corona-win fake-guest inject *-protocol.c *-client-protocol.h
