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
corona-win: corona-win.c xdg-shell-protocol.c xdg-shell-client-protocol.h viewporter-protocol.c viewporter-client-protocol.h ../proto.h bar.inc
	$(CC) $(CFLAGS) -o $@ corona-win.c xdg-shell-protocol.c viewporter-protocol.c $(shell pkg-config --cflags --libs wayland-client cairo pangocairo)
virtual-pointer-protocol.c: ../test/virtual-pointer.xml ; wayland-scanner private-code $< $@
virtual-pointer-client-protocol.h: ../test/virtual-pointer.xml ; wayland-scanner client-header $< $@
virtual-keyboard-protocol.c: ../test/virtual-keyboard.xml ; wayland-scanner private-code $< $@
virtual-keyboard-client-protocol.h: ../test/virtual-keyboard.xml ; wayland-scanner client-header $< $@
inject: inject.c virtual-pointer-protocol.c virtual-pointer-client-protocol.h virtual-keyboard-protocol.c virtual-keyboard-client-protocol.h
	$(CC) $(CFLAGS) -o $@ inject.c virtual-pointer-protocol.c virtual-keyboard-protocol.c $(shell pkg-config --cflags --libs wayland-client xkbcommon)
fake-guest: fake-guest.c ../proto.h
	$(CC) $(CFLAGS) -o $@ fake-guest.c -lm
clean: ; rm -f corona-win fake-guest inject *-protocol.c *-client-protocol.h
