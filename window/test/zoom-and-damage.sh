#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline verification for:
#   1. Hyprland 0.57.2 top-30pt / left-strip stale-band workaround (nc_dmg synced subsurface)
#      driving REAL corona-win in no-copy mode (CORONA_NOCOPY_SOCK) under debug:log_damage = true
#      for both (sx=0, sy=62) and (sx=600, sy=62).
#   2. CORONA_GUEST_ZOOM=0.625 host scaling (configure sizing, pointer mapping, popup sizing,
#      and raw host coordinate top-edge bar reveal).
set -euo pipefail
OUTDIR=${1:?usage: $0 OUTDIR}
HERE=$(cd "$(dirname "$0")" && pwd)
HOST=$(cd "$HERE/../host" && pwd)
NOCOPY=$(cd "$HERE/../nocopy" && pwd)
PORT=${CORONA_TEST_PORT:-17087}

rm -rf "$OUTDIR" && mkdir -p "$OUTDIR"

make -C "$HOST" -s corona-win fake-guest inject

# Build tiny GBM + DRM syncobj plane-proto mock inside $OUTDIR (no Vulkan headers needed)
cat >"$OUTDIR/plane-mock.c" <<'EOF'
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <gbm.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <xf86drm.h>
#include "plane-proto.h"

#define DRM_FORMAT_XRGB8888 0x34325258u
#define NBUFS 3

static volatile sig_atomic_t stop;
static void onsig(int s) { (void)s; stop = 1; }
static uint64_t now_ns(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec; }

static int send_msg(int fd, const void *m, size_t len, const int *fds, int nfds) {
	char cb[CMSG_SPACE(sizeof(int) * 4)]; memset(cb, 0, sizeof cb);
	struct iovec iov = { (void *)m, len };
	struct msghdr mh = { .msg_iov = &iov, .msg_iovlen = 1 };
	if (nfds) {
		mh.msg_control = cb; mh.msg_controllen = CMSG_SPACE(sizeof(int) * nfds);
		struct cmsghdr *c = CMSG_FIRSTHDR(&mh);
		c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS;
		c->cmsg_len = CMSG_LEN(sizeof(int) * nfds);
		memcpy(CMSG_DATA(c), fds, sizeof(int) * nfds);
	}
	return sendmsg(fd, &mh, MSG_DONTWAIT | MSG_NOSIGNAL) < 0 ? -1 : 0;
}

int main(int argc, char **argv) {
	const char *sock = argc > 1 ? argv[1] : "/tmp/plane-mock.sock";
	int W = argc > 2 ? atoi(argv[2]) : 3024;
	int H = argc > 3 ? atoi(argv[3]) : 1964;
	int fps = argc > 4 ? atoi(argv[4]) : 20;
	int secs = argc > 5 ? atoi(argv[5]) : 15;
	signal(SIGINT, onsig); signal(SIGTERM, onsig); signal(SIGPIPE, SIG_IGN);

	int drmfd = open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
	if (drmfd < 0) { perror("renderD128"); return 2; }
	struct gbm_device *gbm = gbm_create_device(drmfd);
	if (!gbm) { fprintf(stderr, "gbm_create_device failed\n"); return 2; }

	uint32_t acq_h = 0, brel_h[NBUFS] = {0};
	int acq_fd = -1, brel_fd[NBUFS] = {-1, -1, -1};
	uint64_t bpoint[NBUFS] = {0};
	int busy[NBUFS] = {0};
	if (drmSyncobjCreate(drmfd, 0, &acq_h) || drmSyncobjHandleToFD(drmfd, acq_h, &acq_fd)) { perror("acq syncobj"); return 2; }

	struct gbm_bo *bos[NBUFS];
	int bo_fd[NBUFS];
	uint32_t bo_off[NBUFS], bo_str[NBUFS];
	uint64_t bo_mod[NBUFS];
	for (int i = 0; i < NBUFS; i++) {
		bos[i] = gbm_bo_create(gbm, (uint32_t)W, (uint32_t)H, GBM_FORMAT_XRGB8888, GBM_BO_USE_LINEAR | GBM_BO_USE_RENDERING);
		if (!bos[i]) bos[i] = gbm_bo_create(gbm, (uint32_t)W, (uint32_t)H, GBM_FORMAT_XRGB8888, GBM_BO_USE_LINEAR);
		if (!bos[i]) { fprintf(stderr, "gbm_bo_create failed\n"); return 2; }
		bo_fd[i] = gbm_bo_get_fd(bos[i]);
		bo_off[i] = gbm_bo_get_offset(bos[i], 0);
		bo_str[i] = gbm_bo_get_stride(bos[i]);
		bo_mod[i] = gbm_bo_get_modifier(bos[i]);
		if (drmSyncobjCreate(drmfd, 0, &brel_h[i]) || drmSyncobjHandleToFD(drmfd, brel_h[i], &brel_fd[i])) { perror("rel syncobj"); return 2; }
	}

	unlink(sock);
	int lfd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	struct sockaddr_un sa = { .sun_family = AF_UNIX };
	strncpy(sa.sun_path, sock, sizeof sa.sun_path - 1);
	if (bind(lfd, (void *)&sa, sizeof sa) || listen(lfd, 1)) { perror("bind"); return 2; }
	fprintf(stderr, "plane-mock: listening on %s (%dx%d mod=0x%llx)\n", sock, W, H, (unsigned long long)bo_mod[0]);

	int cfd = -1, hello_done = 0;
	uint64_t t0 = now_ns(), next = t0, seq = 0, shown = 0, released = 0;
	while (!stop && now_ns() < t0 + (uint64_t)secs * 1000000000ull) {
		if (cfd < 0) {
			int c = accept4(lfd, 0, 0, SOCK_NONBLOCK | SOCK_CLOEXEC);
			if (c >= 0) { cfd = c; hello_done = 0; fprintf(stderr, "plane-mock: peer connected\n"); }
		}
		if (cfd >= 0) {
			for (;;) {
				char m[512]; ssize_t n = recv(cfd, m, sizeof m, MSG_DONTWAIT);
				if (n == 0 || (n < 0 && errno != EAGAIN)) { close(cfd); cfd = -1; hello_done = 0; memset(busy, 0, sizeof busy); break; }
				if (n < 0) break;
				uint32_t tag = 0; if (n >= 4) memcpy(&tag, m, 4);
				if (tag == PL_HELLO && !hello_done) {
					struct { uint32_t tag; } t = { PL_TIMELINE };
					send_msg(cfd, &t, sizeof t, &acq_fd, 1);
					for (int i = 0; i < NBUFS; i++) {
						struct pl_buffer bm = { PL_BUFFER, (uint32_t)i, DRM_FORMAT_XRGB8888, 1, (uint32_t)W, (uint32_t)H, 0, bo_mod[i], { bo_off[i], bo_str[i], 0, 0, 0, 0, 0, 0 } };
						int fds[2] = { bo_fd[i], brel_fd[i] };
						send_msg(cfd, &bm, sizeof bm, fds, 2);
					}
					hello_done = 1;
					fprintf(stderr, "plane-mock: sent timeline + %d buffers\n", NBUFS);
				}
			}
			for (int i = 0; i < NBUFS; i++) if (busy[i]) {
				uint64_t v = 0;
				if (drmSyncobjQuery(drmfd, &brel_h[i], &v, 1) == 0 && v >= bpoint[i]) { busy[i] = 0; released++; }
			}
		}
		uint64_t t = now_ns();
		if (t < next) { usleep(2000); continue; }
		next += 1000000000ull / (uint64_t)fps;
		if (next < t) next = t;
		if (cfd < 0 || !hello_done) continue;
		int bi = -1;
		for (int i = 0; i < NBUFS; i++) if (!busy[i]) { bi = i; break; }
		if (bi < 0) continue;
		seq++;
		drmSyncobjTimelineSignal(drmfd, &acq_h, &seq, 1);
		struct pl_show sh = { PL_SHOW, (uint32_t)bi, (uint32_t)W, (uint32_t)H, 0, seq, ++bpoint[bi] };
		if (send_msg(cfd, &sh, sizeof sh, NULL, 0) == 0) { busy[bi] = 1; shown++; }
	}
	fprintf(stderr, "plane-mock: done shown=%llu released=%llu\n", (unsigned long long)shown, (unsigned long long)released);
	unlink(sock);
	return 0;
}
EOF

cc -O2 -Wall -Wextra -std=gnu11 -I"$NOCOPY" $(pkg-config --cflags libdrm gbm) -o "$OUTDIR/plane-mock" "$OUTDIR/plane-mock.c" $(pkg-config --libs libdrm gbm)

# Isolated headless Hyprland config with 3024x1964@120 scale 2 and debug:log_damage = true
cat >"$OUTDIR/hyprland-zd.lua" <<'EOF'
local home = os.getenv("HOME")
local omarchy = os.getenv("OMARCHY_PATH") or "/usr/share/omarchy"
package.path = home .. "/.local/state/?.lua;" .. home .. "/.config/?.lua;" .. omarchy .. "/?.lua;" .. package.path

require("default.hypr.helpers")
hl.monitor({ output = "HEADLESS-1", mode = "3024x1964@120", position = "0x0", scale = 2 })
require("default.hypr.looknfeel")
require("default.hypr.windows")
pcall(require, "hypr.looknfeel")
hl.config({
  debug = {
    disable_logs = false,
    log_damage = true,
  },
})
hl.bind("SUPER", "M", "hl.dsp.exit()")
EOF

rt=$(mktemp -d /tmp/corona-zd.XXXXXX)
chmod 700 "$rt"
export XDG_RUNTIME_DIR="$rt"
export AQ_BACKENDS=headless
export LIBSEAT_BACKEND=noop
unset HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY

PIDS=()
cleanup() {
  for p in "${PIDS[@]}"; do kill -KILL "$p" 2>/dev/null || true; done
  sleep 0.2
  rm -rf "$rt"
}
trap cleanup EXIT

Hyprland --config "$OUTDIR/hyprland-zd.lua" >"$OUTDIR/hypr.out" 2>&1 &
PIDS+=($!)
for _ in $(seq 100); do ls "$rt" 2>/dev/null | grep -q '^wayland-[0-9]*$' && break; sleep 0.1; done
export WAYLAND_DISPLAY=$(ls "$rt" | grep '^wayland-[0-9]*$' | head -1)
export HYPRLAND_INSTANCE_SIGNATURE=$(ls "$rt/hypr" | head -1)
for _ in $(seq 100); do [ -S "$rt/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock" ] && break; sleep 0.1; done
hyprctl output create headless >/dev/null 2>&1
sleep 0.6
hyprctl dismissnotify -1 >/dev/null 2>&1 || true
sleep 0.2

export INJECT_W=1512 INJECT_H=982
"$HOST/inject" pointer hold 0 >/dev/null 2>&1 &
PIDS+=($!)
"$HOST/inject" key hold >/dev/null 2>&1 &
PIDS+=($!)
sleep 0.3

HLOG="$rt/hypr/$HYPRLAND_INSTANCE_SIGNATURE/hyprland.log"
FAIL=0
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }
pass() { echo "PASS: $*"; }

# =========================================================================
# PART A: Verify nc_dmg synced subsurface under debug:log_damage = true
# =========================================================================
SOCK="$OUTDIR/plane.sock"
"$OUTDIR/plane-mock" "$SOCK" 3024 1964 20 20 >"$OUTDIR/plane.log" 2>&1 &
pm_pid=$!; PIDS+=($pm_pid)
for _ in $(seq 50); do [ -S "$SOCK" ] && break; sleep 0.1; done

run_damage_case() {
  local tag="$1" ncx="$2" ncy="$3"
  CORONA_NOCOPY_SOCK="$SOCK" "$HOST/corona-win" "$PORT" >"$OUTDIR/host-$tag.log" 2>&1 &
  local hpid=$!; PIDS+=($hpid)
  sleep 0.6
  "$HOST/fake-guest" port="$PORT" secs=4 n=1 size=1400x900 scale=2 ncrect="$ncx,$ncy" disp=3024x1964 >"$OUTDIR/guest-$tag.log" 2>&1 &
  local gpid=$!; PIDS+=($gpid)
  sleep 1.0

  local geo
  geo=$(hyprctl clients -j | python3 -c 'import json,sys; cs=[c for c in json.load(sys.stdin) if c.get("mapped")]; print("%d %d %d %d" % (cs[0]["at"][0], cs[0]["at"][1], cs[0]["size"][0], cs[0]["size"][1])) if cs else print("0 0 0 0")')
  read -r tx ty tw th <<<"$geo"
  local mark_ln
  mark_ln=$(wc -l <"$HLOG")
  sleep 1.2

  kill -TERM "$gpid" "$hpid" 2>/dev/null || true
  wait "$gpid" 2>/dev/null || true
  wait "$hpid" 2>/dev/null || true
  sleep 0.2

  local dmg_lines
  dmg_lines=$(tail -n +$((mark_ln + 1)) "$HLOG" | grep "Damage: Surface" || true)
  printf "%s\n" "$dmg_lines" >"$OUTDIR/dmg-$tag.log"

  echo "=== $tag (nc_xy=$ncx,$ncy tile=$tx,$ty ${tw}x${th}) ==="
  head -n 6 "$OUTDIR/dmg-$tag.log"

  if ! grep -q "takes its pixels from the ring: $ncx,$ncy" "$OUTDIR/host-$tag.log"; then
    fail "$tag: corona-win did not enter no-copy ring mode at $ncx,$ncy"
    cat "$OUTDIR/host-$tag.log" >&2
    return
  fi
  if grep -q "forced [1-9]" "$OUTDIR/host-$tag.log"; then
    fail "$tag: corona-win reported forced buffer releases"
  fi

  # Verify at least 3 Damage: Surface extents start at EXACT (tx, ty) with width >= 600 and height >= 600
  local hits
  hits=$(python3 - "$OUTDIR/dmg-$tag.log" "$tx" "$ty" <<'PY'
import re, sys
log_p, tx, ty = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
pat = re.compile(r'xy:\s*(-?\d+),\s*(-?\d+)\s+wh:\s*(\d+),\s*(\d+)')
exact = 0
for line in open(log_p):
    m = pat.search(line)
    if not m: continue
    x, y, w, h = map(int, m.groups())
    if x == tx and y == ty and w >= 600 and h >= 600:
        exact += 1
print(exact)
PY
)
  if [ "$hits" -ge 3 ]; then
    pass "$tag: $hits full-tile Damage: Surface extents start at exact ($tx, $ty) (0 missed top/left pixels)"
  else
    fail "$tag: expected >=3 full-tile Damage: Surface hits at ($tx,$ty), got $hits"
  fi
}

run_damage_case "sy62" 0 62
run_damage_case "sx600-sy62" 600 62

kill -TERM "$pm_pid" 2>/dev/null || true
wait "$pm_pid" 2>/dev/null || true
if grep -q "released=0" "$OUTDIR/plane.log"; then
  fail "plane-mock saw 0 buffer releases from corona-win"
else
  pass "plane-mock received syncobj buffer releases ($(grep 'done ' "$OUTDIR/plane.log"))"
fi

# =========================================================================
# PART B: Verify CORONA_GUEST_ZOOM=0.625 (configure, pointer, popup, top-edge bar)
# =========================================================================
ZOOM="0.625"
CORONA_GUEST_ZOOM="$ZOOM" "$HOST/corona-win" "$PORT" >"$OUTDIR/host-zoom.log" 2>&1 &
hpid=$!; PIDS+=($hpid)
sleep 0.5
"$HOST/fake-guest" port="$PORT" secs=8 n=1 size=640x400 menus=host >"$OUTDIR/guest-zoom.log" 2>&1 &
gpid=$!; PIDS+=($gpid)
sleep 1.2

geo=$(hyprctl clients -j | python3 -c 'import json,sys; cs=[c for c in json.load(sys.stdin) if c.get("mapped")]; print("%d %d %d %d" % (cs[0]["at"][0], cs[0]["at"][1], cs[0]["size"][0], cs[0]["size"][1])) if cs else print("0 0 0 0")')
read -r ztx zty ztw zth <<<"$geo"
echo "=== zoom=$ZOOM tile=$ztx,$zty ${ztw}x${zth} ==="

if grep -q "guest zoom 0.6250" "$OUTDIR/host-zoom.log"; then
  pass "zoom: corona-win enabled CORONA_GUEST_ZOOM=0.6250"
else
  fail "zoom: corona-win did not log guest zoom 0.6250"
fi

# 1. Check configure scaling: guest should receive lround(ztw * 0.625) x lround(zth * 0.625)
python3 - "$OUTDIR/guest-zoom.log" "$ztw" "$zth" "$ZOOM" <<'PY' || fail "zoom: configure scaling mismatch"
import re, sys
log = open(sys.argv[1]).read()
tw, th, z = int(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4])
exp_w, exp_h = round(tw * z), round(th * z)
ms = re.findall(r'fake-guest: configure id=1 (\d+)x(\d+)', log)
assert ms, "no configure logged"
gw, gh = map(int, ms[-1])
assert abs(gw - exp_w) <= 1 and abs(gh - exp_h) <= 1, f"got {gw}x{gh}, expected {exp_w}x{exp_h} (tile {tw}x{th} * {z})"
print(f"PASS: zoom configure scaled tile {tw}x{th} -> guest {gw}x{gh} (expected {exp_w}x{exp_h})")
PY

# 2. Check pointer mapping: move & click at tile offset (+400, +320) -> guest should get ~ (250, 200)
#    Wait: fake-guest menus=host doesn't open popup on click, so test pointer click coords directly first,
#    then also check top-edge hover bar at raw host y=1.
click_hx=400
click_hy=320
"$HOST/inject" click $((ztx + click_hx)) $((zty + click_hy))
sleep 0.3

python3 - "$OUTDIR/guest-zoom.log" "$click_hx" "$click_hy" "$ZOOM" <<'PY' || fail "zoom: pointer mapping mismatch"
import re, sys
log = open(sys.argv[1]).read()
hx, hy, z = int(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4])
exp_x, exp_y = round(hx * z), round(hy * z)
ms = re.findall(r'fake-guest: click id=1 at (-?\d+),(-?\d+) button 272', log)
assert ms, "no click logged by fake-guest"
gx, gy = map(int, ms[-1])
assert abs(gx - exp_x) <= 2 and abs(gy - exp_y) <= 2, f"click got ({gx},{gy}), expected ({exp_x},{exp_y}) for host ({hx},{hy}) * {z}"
print(f"PASS: zoom pointer mapped host ({hx},{hy}) -> guest ({gx},{gy}) (expected {exp_x},{exp_y})")
PY

# 3. Check raw host top-edge hover reveals bar at y=1
"$HOST/inject" move $((ztx + 200)) $((zty + 1))
sleep 0.45
if grep -q "bar of id=1 shown" "$OUTDIR/host-zoom.log"; then
  pass "zoom: top-edge bar hover still triggers at raw host y=1"
else
  fail "zoom: top-edge bar did not show on raw host y=1 hover"
fi

kill -TERM "$gpid" "$hpid" 2>/dev/null || true
wait "$gpid" 2>/dev/null || true
wait "$hpid" 2>/dev/null || true

# 4. Check popup placement scaling under CORONA_GUEST_ZOOM=0.625 (fake-guest without menus=host opens 160x120 popup on click)
CORONA_GUEST_ZOOM="$ZOOM" "$HOST/corona-win" "$PORT" >"$OUTDIR/host-zpop.log" 2>&1 &
hpid=$!; PIDS+=($hpid)
sleep 0.5
"$HOST/fake-guest" port="$PORT" secs=5 n=1 size=640x400 >"$OUTDIR/guest-zpop.log" 2>&1 &
gpid=$!; PIDS+=($gpid)
sleep 1.0
"$HOST/inject" click $((ztx + click_hx)) $((zty + click_hy))
sleep 0.4
kill -TERM "$gpid" "$hpid" 2>/dev/null || true
wait "$gpid" 2>/dev/null || true
wait "$hpid" 2>/dev/null || true

python3 - "$OUTDIR/host-zpop.log" "$click_hx" "$click_hy" "$ZOOM" <<'PY' || fail "zoom: popup placement/size scaling mismatch"
import re, sys
log = open(sys.argv[1]).read()
hx, hy, z = int(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4])
exp_pw, exp_ph = round(160 / z), round(120 / z)
m = re.search(r'popup placed at (-?\d+),(-?\d+) (\d+)x(\d+)', log)
assert m, f"no popup placed line in log:\n{log}"
px, py, pw, ph = map(int, m.groups())
assert abs(px - hx) <= 4 and abs(py - hy) <= 4, f"popup pos ({px},{py}) != host click ({hx},{hy})"
assert abs(pw - exp_pw) <= 2 and abs(ph - exp_ph) <= 2, f"popup size {pw}x{ph} != expected {exp_pw}x{exp_ph}"
print(f"PASS: zoom popup scaled to host pos ({px},{py}) size {pw}x{ph} (expected ~{hx},{hy} {exp_pw}x{exp_ph})")
PY

cp "$HLOG" "$OUTDIR/hyprland.log"

if [ "$FAIL" -ne 0 ]; then
  echo "ZOOM-AND-DAMAGE FAILED ($FAIL failures)" >&2
  exit 1
fi
echo "ALL ZOOM-AND-DAMAGE CHECKS PASSED"
