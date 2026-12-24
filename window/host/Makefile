# two small C programs and the generated protocol glue; no heavy build
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -std=gnu11
PROTO = /usr/share/wayland-protocols
all: corona-win fake-guest
xdg-shell-protocol.c: ; wayland-scanner private-code $(PROTO)/stable/xdg-shell/xdg-shell.xml $@
xdg-shell-client-protocol.h: ; wayland-scanner client-header $(PROTO)/stable/xdg-shell/xdg-shell.xml $@
viewporter-protocol.c: ; wayland-scanner private-code $(PROTO)/stable/viewporter/viewporter.xml $@
viewporter-client-protocol.h: ; wayland-scanner client-header $(PROTO)/stable/viewporter/viewporter.xml $@
corona-win: corona-win.c xdg-shell-protocol.c xdg-shell-client-protocol.h viewporter-protocol.c viewporter-client-protocol.h ../proto.h
	$(CC) $(CFLAGS) -o $@ corona-win.c xdg-shell-protocol.c viewporter-protocol.c $(shell pkg-config --cflags --libs wayland-client)
fake-guest: fake-guest.c ../proto.h
	$(CC) $(CFLAGS) -o $@ fake-guest.c -lm
clean: ; rm -f corona-win fake-guest *-protocol.c *-client-protocol.h
