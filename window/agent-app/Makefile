# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Build, offline test, and macOS LaunchAgent install/uninstall rules for CoronaAgent.app.

CC     ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Werror -Wpedantic -std=c11
UNAME_S := $(shell uname -s)

# Configurable guest LaunchAgent settings (no hardcoded usernames)
LAUNCHAGENT_LABEL   := org.aurora-silicon.corona.agent
LAUNCHAGENT_TMPL    := $(LAUNCHAGENT_LABEL).plist.in
CORONA_APP_PATH     ?= /Applications/CoronaAgent.app
CORONA_AGENT_EXEC   ?= $(CORONA_APP_PATH)/Contents/MacOS/CoronaAgent
CORONA_HOST         ?= 127.0.0.1
CORONA_PORT         ?= 7077
CORONA_SHARED_MOUNT ?= /Volumes/CoronaHost
LAUNCH_AGENTS_DIR   ?= $(HOME)/Library/LaunchAgents
CORONA_LOG_PATH     ?= $(HOME)/Library/Logs/CoronaAgent.log
LAUNCHAGENT_OUT     ?= $(LAUNCH_AGENTS_DIR)/$(LAUNCHAGENT_LABEL).plist

.PHONY: all test check-proto check-plists check-linux-guard \
        render-launchagent install-launchagent uninstall-launchagent clean

all: test_packer test_handoff_proto

packer.o: packer.c packer.h
	$(CC) $(CFLAGS) -c packer.c -o $@

test_packer: test_packer.c packer.o packer.h
	$(CC) $(CFLAGS) test_packer.c packer.o -o $@

test_handoff_proto: test_handoff_proto.c handoff-proto.h ../proto.h
	$(CC) $(CFLAGS) test_handoff_proto.c -o $@

test: test_packer test_handoff_proto check-plists check-linux-guard
	./test_packer
	./test_handoff_proto

check-proto: test_handoff_proto
	./test_handoff_proto

check-plists: Info.plist.in $(LAUNCHAGENT_TMPL)
	python3 -c 'import plistlib, sys; \
		[plistlib.load(open(p, "rb")) for p in sys.argv[1:]]; \
		print("PASS plistlib syntax:", ", ".join(sys.argv[1:]))' \
		Info.plist.in $(LAUNCHAGENT_TMPL)
	@$(MAKE) --no-print-directory render-launchagent \
		OUT=.check_launchagent.plist \
		CORONA_AGENT_EXEC=/Applications/CoronaAgent.app/Contents/MacOS/CoronaAgent \
		CORONA_LOG_PATH=/Users/example/Library/Logs/CoronaAgent.log
	python3 -c 'import plistlib, sys; \
		d = plistlib.load(open(sys.argv[1], "rb")); \
		assert d["Label"] == "org.aurora-silicon.corona.agent"; \
		assert d["RunAtLoad"] is True; \
		assert d["LimitLoadToSessionType"] == "Aqua"; \
		assert all("@CORONA_" not in str(a) for a in d["ProgramArguments"]); \
		assert "@CORONA_" not in d["StandardOutPath"]; \
		assert "/Volumes/CoronaHost" in d["ProgramArguments"]; \
		print("PASS rendered LaunchAgent plist validated")' .check_launchagent.plist
	rm -f .check_launchagent.plist

check-linux-guard: handoff_apple.m handoff-proto.h ../proto.h
ifeq ($(UNAME_S),Darwin)
	clang -fobjc-arc -O2 -Wall -Wextra -Werror -framework Foundation -framework AppKit -framework CoreServices handoff_apple.m -o .check_handoff.tmp
	rm -f .check_handoff.tmp
else
	$(CC) $(CFLAGS) -x c handoff_apple.m -o .check_handoff.tmp
	rm -f .check_handoff.tmp
endif

# Render the LaunchAgent plist template to OUT (defaults to ./org.aurora-silicon.corona.agent.plist)
render-launchagent: $(LAUNCHAGENT_TMPL)
	@out=$${OUT:-$(LAUNCHAGENT_LABEL).plist}; \
	python3 -c 'import plistlib, sys; \
		src, dst, exe, host, port, mount, logp = sys.argv[1:8]; \
		text = open(src, "r", encoding="utf-8").read(); \
		reps = (("@CORONA_AGENT_EXEC@", exe), ("@CORONA_HOST@", host), ("@CORONA_PORT@", port), ("@CORONA_SHARED_MOUNT@", mount), ("@CORONA_LOG_PATH@", logp)); \
		[text := text.replace(k, v) for k, v in reps]; \
		plistlib.loads(text.encode("utf-8")); \
		open(dst, "w", encoding="utf-8").write(text)' \
		"$(LAUNCHAGENT_TMPL)" "$$out" \
		"$(CORONA_AGENT_EXEC)" "$(CORONA_HOST)" "$(CORONA_PORT)" \
		"$(CORONA_SHARED_MOUNT)" "$(CORONA_LOG_PATH)"

# Install LaunchAgent for the current macOS login user (SIP stays enabled, no hardcoded username)
install-launchagent: $(LAUNCHAGENT_TMPL)
	mkdir -p "$(LAUNCH_AGENTS_DIR)" "$$(dirname "$(CORONA_LOG_PATH)")"
	$(MAKE) --no-print-directory render-launchagent OUT="$(LAUNCHAGENT_OUT)"
	chmod 644 "$(LAUNCHAGENT_OUT)"
ifeq ($(UNAME_S),Darwin)
	-launchctl bootout gui/$$(id -u)/$(LAUNCHAGENT_LABEL) >/dev/null 2>&1
	launchctl bootstrap gui/$$(id -u) "$(LAUNCHAGENT_OUT)"
	@echo "Installed and loaded LaunchAgent: $(LAUNCHAGENT_OUT)"
else
	@echo "Rendered LaunchAgent plist to $(LAUNCHAGENT_OUT) (run on macOS to load via launchctl)"
endif

# Unload and remove the LaunchAgent for the current macOS login user
uninstall-launchagent:
ifeq ($(UNAME_S),Darwin)
	-launchctl bootout gui/$$(id -u)/$(LAUNCHAGENT_LABEL) >/dev/null 2>&1
endif
	rm -f "$(LAUNCHAGENT_OUT)"
	@echo "Removed LaunchAgent: $(LAUNCHAGENT_OUT)"

clean:
	rm -f packer.o test_packer test_handoff_proto \
	      .check_proto.tmp .check_handoff.tmp .check_launchagent.plist \
	      $(LAUNCHAGENT_LABEL).plist
