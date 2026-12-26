# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Build and host-side offline test rules for CoronaAgent.app components.

CC     ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Werror -Wpedantic -std=c11
UNAME_S := $(shell uname -s)

.PHONY: all test check-proto check-linux-guard clean

all: test_packer

packer.o: packer.c packer.h
	$(CC) $(CFLAGS) -c packer.c -o $@

test_packer: test_packer.c packer.o packer.h
	$(CC) $(CFLAGS) test_packer.c packer.o -o $@

test: test_packer
	./test_packer

check-proto: handoff-proto.h ../proto.h
	printf '#include "handoff-proto.h"\nint main(void){return (CW_OPEN_URL&&CW_OPEN_FILE&&CW_APP_CATALOG&&CW_LAUNCH_APP)?0:1;}\n' \
		| $(CC) $(CFLAGS) -I. -x c - -o .check_proto.tmp
	./.check_proto.tmp
	rm -f .check_proto.tmp

check-linux-guard: handoff_apple.m handoff-proto.h ../proto.h
ifeq ($(UNAME_S),Darwin)
	clang -fobjc-arc -O2 -Wall -Wextra -Werror -framework Foundation -framework AppKit -framework CoreServices handoff_apple.m -o .check_handoff.tmp
	rm -f .check_handoff.tmp
else
	$(CC) $(CFLAGS) -x c handoff_apple.m -o .check_handoff.tmp
	rm -f .check_handoff.tmp
endif

clean:
	rm -f packer.o test_packer .check_proto.tmp .check_handoff.tmp
