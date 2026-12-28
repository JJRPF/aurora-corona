#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline unit & integration tests for Desktop clipboard sync (scripts/corona-desktop-clip),
# cmd_desktop clipboard config/env/CLI precedence, teardown in stop_session & cmd_stop,
# and REIMS_VGPU_WINDOW_GRAB_KEYBOARD propagation in scripts/corona.
# Never starts any VM or touches ~/.cache/corona or ~/.config/corona.
set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
CORONA="$root/scripts/corona"
MODE_SH="$root/scripts/corona-mode.sh"
CLIP_HELPER="$root/scripts/corona-desktop-clip"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/corona-desktop-clip-test.XXXXXX")
pass=0
fail=0

cleanup() {
  for pf in "$tmp"/state/*.pid "$tmp"/e2e/state/*.pid "$tmp"/clip.pid; do
    if [ -f "$pf" ]; then
      p=$(cat "$pf" 2>/dev/null || true)
      if [ -n "$p" ]; then
        kill -- -"$p" 2>/dev/null || kill "$p" 2>/dev/null || true
      fi
    fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

check() {
  local name=$1; shift
  if eval "$@"; then
    echo "PASS: $name"
    pass=$((pass + 1))
  else
    echo "FAIL: $name" >&2
    fail=$((fail + 1))
  fi
}

pid_alive() {
  local p=$1 st
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null || return 1
  st=$(awk '/^State:/{print $2; exit}' "/proc/$p/status" 2>/dev/null)
  [ -n "$st" ] && [ "$st" != "Z" ] && [ "$st" != "X" ]
}

wait_pid_dead() {
  local p=$1 i
  for i in $(seq 60); do pid_alive "$p" || return 0; sleep 0.05; done
  return 1
}

echo "=== 1. Syntax, executability, and SPDX checks ==="
check "scripts/corona-desktop-clip is executable and has SPDX header" '
  [ -x "$CLIP_HELPER" ] &&
  grep -q "SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later" "$CLIP_HELPER"
'
check "python3 -m py_compile scripts/corona-desktop-clip" 'python3 -m py_compile "$CLIP_HELPER"'
check "bash -n scripts/corona and scripts/corona-mode.sh" 'bash -n "$CORONA" && bash -n "$MODE_SH"'
check "corona desktop --help advertises --clipboard and --no-clipboard" '
  out=$("$CORONA" desktop --help 2>&1) &&
  echo "$out" | grep -q -- "--clipboard" &&
  echo "$out" | grep -q -- "--no-clipboard"
'

echo "=== 2. Python unit tests: SHA-256 echo dedup, 1 MiB UTF-8 cap, guest script ==="
check "ClipboardSyncState dedup, cap, UTF-8 validation, and guest loop script" '
python3 - "$CLIP_HELPER" <<'\''PY'\''
import base64
import importlib.machinery
import importlib.util
import sys

helper_path = sys.argv[1]
loader = importlib.machinery.SourceFileLoader("corona_desktop_clip", helper_path)
spec = importlib.util.spec_from_loader("corona_desktop_clip", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

# 1. Exact 1 MiB cap and rejection of 1 MiB + 1, empty, and invalid UTF-8
assert mod.MAX_CLIP_BYTES == 1024 * 1024
exact_1m = b"a" * mod.MAX_CLIP_BYTES
over_1m = b"a" * (mod.MAX_CLIP_BYTES + 1)
assert mod.validate_clipboard_bytes(exact_1m) == exact_1m
assert mod.validate_clipboard_bytes(over_1m) is None
assert mod.validate_clipboard_bytes(b"") is None
assert mod.validate_clipboard_bytes(None) is None
assert mod.validate_clipboard_bytes(b"\xff\xfe\xfd") is None

# Protocol line encoding/decoding + cap
line_ok = b"GUEST " + base64.b64encode(exact_1m) + b"\n"
assert mod.decode_guest_clip_line(line_ok) == exact_1m
line_over = b"GUEST " + base64.b64encode(over_1m) + b"\n"
assert mod.decode_guest_clip_line(line_over) is None
line_bad_utf8 = b"GUEST " + base64.b64encode(b"\x80\x81") + b"\n"
assert mod.decode_guest_clip_line(line_bad_utf8) is None
line_bad_b64 = b"GUEST !!!not-base64!!!\n"
assert mod.decode_guest_clip_line(line_bad_b64) is None
assert mod.decode_guest_clip_line(b"READY\n") is None
assert mod.encode_set_clip_line(b"hello") == b"SET aGVsbG8=\n"

# 2. SHA-256 echo deduplication state machine
st = mod.ClipboardSyncState()
st.seed_host(b"initial-host")
# Initial seeded value must not push on first poll
assert st.on_host_clipboard(b"initial-host") is None

# Host -> Guest sync
assert st.on_host_clipboard(b"token-A") == b"token-A"
# Repeated host poll -> suppressed
assert st.on_host_clipboard(b"token-A") is None
# Guest echo of token-A -> suppressed
assert st.on_guest_clipboard(b"token-A") is None

# Guest -> Host sync (including multi-byte UTF-8 + newlines)
utf8_tok = "café 🚀\nline2".encode("utf-8")
assert st.on_guest_clipboard(utf8_tok) == utf8_tok
# Repeated guest poll -> suppressed
assert st.on_guest_clipboard(utf8_tok) is None
# Host echo of utf8_tok -> suppressed
assert st.on_host_clipboard(utf8_tok) is None

# Re-copying an earlier value after another value MUST sync again
assert st.on_host_clipboard(b"token-A") == b"token-A"
assert st.on_guest_clipboard(b"token-A") is None

# Over-cap payload must be rejected WITHOUT mutating dedup hashes
assert st.on_host_clipboard(over_1m) is None
assert st.on_guest_clipboard(over_1m) is None
assert st.on_host_clipboard(b"token-A") is None  # still deduped against token-A
assert st.on_guest_clipboard(utf8_tok) == utf8_tok

# 3. Guest persistent SSH loop script sanity
script = mod.build_guest_loop_script(poll_interval=0.25)
assert "NSPasteboard.generalPasteboard" in script
assert "changeCount" in script
assert "pbpaste" in script
assert "pbcopy" in script
assert "b64d() { base64 -D; }" in script
assert "b64d() { base64 -d; }" in script
assert "| b64d " in script
assert "$B64D" not in script
assert "B64D=" not in script
assert "head -c 1048579" in script
assert "/tmp/" not in script
PY
'

check "generated guest script executes SET cleanly without SH_WORD_SPLIT (bash IFS='' and zsh if installed)" '
mkdir -p "$tmp/guest-script/bin-bsd" "$tmp/guest-script/bin-gnu"
python3 - "$CLIP_HELPER" "$tmp/guest-script/loop.sh" <<'\''PY'\''
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("corona_desktop_clip", sys.argv[1])
spec = importlib.util.spec_from_loader("corona_desktop_clip", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
open(sys.argv[2], "w", encoding="utf-8").write(mod.build_guest_loop_script(poll_interval=0.2))
PY

for variant in bsd gnu; do
  vbin="$tmp/guest-script/bin-$variant"
  cat > "$vbin/pbcopy" <<'\''EOF'\''
#!/usr/bin/env bash
cat > "$GUEST_PBCOPY_OUT"
EOF
  cat > "$vbin/pbpaste" <<'\''EOF'\''
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$vbin/pbcopy" "$vbin/pbpaste"
done

# Emulate macOS BSD base64 (accepts -D, rejects -d) to exercise the primary b64d() branch
REAL_BASE64=$(command -v base64)
cat > "$tmp/guest-script/bin-bsd/base64" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-D" ]; then
  shift
  exec "$REAL_BASE64" -d "\$@"
fi
if [ "\${1:-}" = "-d" ]; then
  exit 1
fi
exec "$REAL_BASE64" "\$@"
EOF
chmod +x "$tmp/guest-script/bin-bsd/base64"

PAYLOAD=$(printf "zsh-no-word-split café 🚀\nsecond-line")
PAYLOAD_B64=$(printf "%s" "$PAYLOAD" | base64 | tr -d "\r\n")

run_guest_set_check() {
  local sh_kind=$1 variant=$2
  local out_file="$tmp/guest-script/out-${sh_kind}-${variant}"
  local stdout_file="$tmp/guest-script/stdout-${sh_kind}-${variant}"
  rm -f "$out_file" "$stdout_file"
  if [ "$sh_kind" = "zsh" ]; then
    printf "SET %s\nQUIT\n" "$PAYLOAD_B64" | \
      PATH="$tmp/guest-script/bin-$variant:$PATH" \
      GUEST_PBCOPY_OUT="$out_file" \
      zsh -f "$tmp/guest-script/loop.sh" >"$stdout_file" 2>/dev/null
  else
    # Setting IFS="" inside bash disables word splitting on unquoted $VAR, matching zsh default NO_SH_WORD_SPLIT.
    printf "SET %s\nQUIT\n" "$PAYLOAD_B64" | \
      PATH="$tmp/guest-script/bin-$variant:$PATH" \
      GUEST_PBCOPY_OUT="$out_file" \
      bash -c '\''IFS=""; . "$1"'\'' _ "$tmp/guest-script/loop.sh" >"$stdout_file" 2>/dev/null
  fi
  grep -qx "READY" "$stdout_file" && [ "$(cat "$out_file" 2>/dev/null)" = "$PAYLOAD" ]
}

run_guest_set_check bash bsd &&
run_guest_set_check bash gnu &&
if command -v zsh >/dev/null 2>&1; then
  run_guest_set_check zsh bsd && run_guest_set_check zsh gnu
else
  true
fi
'

echo "=== 3. Live subprocess test of scripts/corona-desktop-clip (bidirectional, dedup, cap, privacy, SIGTERM) ==="
mkdir -p "$tmp/live/bin" "$tmp/live/io" "$tmp/live/workdir"
printf 'initial-seeded-value' > "$tmp/live/io/host_clip"
printf 'text/plain;charset=utf-8\n' > "$tmp/live/io/host_mimes"
: > "$tmp/live/io/wl_copy_count"
: > "$tmp/live/io/guest_set_count"
: > "$tmp/live/io/guest_events"

cat > "$tmp/live/bin/mock-wl-paste" <<'EOF'
#!/usr/bin/env bash
IO="$CLIP_TEST_IO"
for a in "$@"; do
  if [ "$a" = "--list-types" ]; then
    cat "$IO/host_mimes"
    exit 0
  fi
done
echo "wl_paste_read" >> "$IO/wl_paste_reads"
cat "$IO/host_clip"
EOF
chmod +x "$tmp/live/bin/mock-wl-paste"

cat > "$tmp/live/bin/mock-wl-copy" <<'EOF'
#!/usr/bin/env bash
IO="$CLIP_TEST_IO"
cat > "$IO/host_clip"
printf 'text/plain;charset=utf-8\n' > "$IO/host_mimes"
echo 1 >> "$IO/wl_copy_count"
EOF
chmod +x "$tmp/live/bin/mock-wl-copy"

# Mock guest.sh simulating ONE persistent SSH session:
# - Prints READY
# - Accepts SET <b64>, stores in mock guest_clip, increments guest_set_count, and ECHOES GUEST <b64> back!
# - Watches $IO/guest_trigger file: when written, emits GUEST <b64> from $IO/guest_push_raw
cat > "$tmp/live/bin/mock-guest.sh" <<'EOF'
#!/usr/bin/env bash
IO="$CLIP_TEST_IO"
echo "ssh_start:port=${CORONA_SSH_PORT:-unset}" >> "$IO/guest_events"
printf 'READY\n'
(
  last_seq=""
  while true; do
    if [ -f "$IO/guest_trigger" ]; then
      seq=$(cat "$IO/guest_trigger" 2>/dev/null || true)
      if [ -n "$seq" ] && [ "$seq" != "$last_seq" ]; then
        last_seq="$seq"
        b64=$(base64 < "$IO/guest_push_raw" | tr -d '\r\n')
        printf 'GUEST %s\n' "$b64"
      fi
    fi
    sleep 0.05
  done
) &
wpid=$!
trap 'kill "$wpid" 2>/dev/null || true; echo "ssh_exit" >> "$IO/guest_events"' EXIT INT TERM
while IFS= read -r line; do
  case "$line" in
    SET\ *)
      b64=${line#SET }
      printf '%s' "$b64" | base64 -d > "$IO/guest_clip"
      echo 1 >> "$IO/guest_set_count"
      # Immediately echo back to test host SHA-256 echo suppression
      printf 'GUEST %s\n' "$b64"
      ;;
    QUIT)
      echo "ssh_quit" >> "$IO/guest_events"
      break
      ;;
  esac
done
EOF
chmod +x "$tmp/live/bin/mock-guest.sh"

SECRET_H2G="CORONA_SECRET_H2G_TOKEN_98765"
SECRET_G2H="CORONA_SECRET_G2H_UTF8_π_54321"

(
  cd "$tmp/live/workdir"
  CLIP_TEST_IO="$tmp/live/io" \
  "$CLIP_HELPER" \
    --guest-sh "$tmp/live/bin/mock-guest.sh" \
    --ssh-port 2223 \
    --pid-file "$tmp/clip.pid" \
    --poll-interval 0.06 \
    --wl-paste "$tmp/live/bin/mock-wl-paste" \
    --wl-copy "$tmp/live/bin/mock-wl-copy" \
    --no-reconnect
) >"$tmp/live/clip.out" 2>"$tmp/live/clip.log" </dev/null &
clip_bg=$!

for _ in $(seq 50); do
  [ -s "$tmp/clip.pid" ] && grep -q "guest clipboard loop ready" "$tmp/live/clip.log" 2>/dev/null && break
  sleep 0.05
done

check "corona-desktop-clip wrote live PID file and opened single persistent SSH session" '
  [ -s "$tmp/clip.pid" ] &&
  [ "$(cat "$tmp/clip.pid")" = "$clip_bg" ] &&
  pid_alive "$clip_bg" &&
  [ "$(grep -c "^ssh_start:port=2223$" "$tmp/live/io/guest_events")" = "1" ]
'

# Initial seeded host clip must NOT have pushed to guest
sleep 0.2
check "initial host clipboard seed was NOT pushed to guest" '
  [ "$(wc -l < "$tmp/live/io/guest_set_count")" = "0" ]
'

# Host -> Guest transfer + echo suppression
printf '%s' "$SECRET_H2G" > "$tmp/live/io/host_clip"
for _ in $(seq 40); do
  [ -f "$tmp/live/io/guest_clip" ] && [ "$(cat "$tmp/live/io/guest_clip")" = "$SECRET_H2G" ] && break
  sleep 0.05
done
sleep 0.2
check "host -> guest synced marker and suppressed guest echo without redundant wl-copy" '
  [ "$(cat "$tmp/live/io/guest_clip" 2>/dev/null)" = "$SECRET_H2G" ] &&
  [ "$(wc -l < "$tmp/live/io/guest_set_count")" = "1" ] &&
  [ "$(wc -l < "$tmp/live/io/wl_copy_count")" = "0" ]
'

# Guest -> Host transfer + echo suppression
printf '%s' "$SECRET_G2H" > "$tmp/live/io/guest_push_raw"
echo "1" > "$tmp/live/io/guest_trigger"
for _ in $(seq 40); do
  [ "$(cat "$tmp/live/io/host_clip" 2>/dev/null)" = "$SECRET_G2H" ] && break
  sleep 0.05
done
sleep 0.2
check "guest -> host synced UTF-8 marker and suppressed host echo without redundant SET" '
  [ "$(cat "$tmp/live/io/host_clip" 2>/dev/null)" = "$SECRET_G2H" ] &&
  [ "$(wc -l < "$tmp/live/io/wl_copy_count")" = "1" ] &&
  [ "$(wc -l < "$tmp/live/io/guest_set_count")" = "1" ]
'

# Over-cap (> 1 MiB) host payload must be ignored
python3 -c 'import sys; open(sys.argv[1], "wb").write(b"X" * (1024 * 1024 + 17))' "$tmp/live/io/host_clip"
sleep 0.25
check "over-cap (> 1 MiB) host clipboard rejected without sending to guest" '
  [ "$(wc -l < "$tmp/live/io/guest_set_count")" = "1" ] &&
  [ "$(cat "$tmp/live/io/guest_clip")" = "$SECRET_H2G" ]
'

# Over-cap (> 1 MiB) guest payload must be ignored
printf '%s' "$SECRET_G2H" > "$tmp/live/io/host_clip"
sleep 0.15
python3 -c 'import sys; open(sys.argv[1], "wb").write(b"Y" * (1024 * 1024 + 19))' "$tmp/live/io/guest_push_raw"
echo "2" > "$tmp/live/io/guest_trigger"
sleep 0.25
check "over-cap (> 1 MiB) guest clipboard rejected without overwriting host" '
  [ "$(wc -l < "$tmp/live/io/wl_copy_count")" = "1" ] &&
  [ "$(cat "$tmp/live/io/host_clip")" = "$SECRET_G2H" ]
'

# Non-text MIME (image/png only) must be skipped without calling wl-paste data read
reads_before=$(wc -l < "$tmp/live/io/wl_paste_reads" 2>/dev/null || echo 0)
printf 'image/png\n' > "$tmp/live/io/host_mimes"
sleep 0.25
reads_after=$(wc -l < "$tmp/live/io/wl_paste_reads" 2>/dev/null || echo 0)
check "non-text MIME (image/png) skipped without invoking wl-paste data read" '
  [ "$reads_after" = "$reads_before" ]
'

# Privacy checks: NEVER log clipboard text and NEVER write files in workdir
check "clipboard text NEVER appears in stdout/stderr logs and no files created in workdir" '
  ! grep -q "$SECRET_H2G" "$tmp/live/clip.log" "$tmp/live/clip.out" &&
  ! grep -q "$SECRET_G2H" "$tmp/live/clip.log" "$tmp/live/clip.out" &&
  [ -z "$(ls -A "$tmp/live/workdir")" ]
'

# Clean SIGTERM teardown
kill -TERM "$clip_bg" 2>/dev/null || true
check "SIGTERM cleanly exits corona-desktop-clip, sends QUIT to guest SSH, and removes PID file" '
  wait_pid_dead "$clip_bg" &&
  [ ! -f "$tmp/clip.pid" ] &&
  grep -q "^ssh_quit$" "$tmp/live/io/guest_events"
'

echo "=== 4. End-to-end cmd_desktop precedence, teardown (stop_session & cmd_stop), and GRAB_KEYBOARD ==="
mkdir -p "$tmp/e2e/bin" "$tmp/e2e/state" "$tmp/e2e/guest/.corona" "$tmp/e2e/guestbin" "$tmp/e2e/vm"
printf '#!/bin/sh\nexit 0\n' > "$tmp/e2e/mock-qemu"
chmod +x "$tmp/e2e/mock-qemu"
printf '#!/bin/sh\nexit 0\n' > "$tmp/e2e/mock-winstream"
chmod +x "$tmp/e2e/mock-winstream"
md5sum < "$tmp/e2e/mock-winstream" | cut -d' ' -f1 > "$tmp/e2e/guest/.corona/build.md5"
cp "$tmp/e2e/mock-winstream" "$tmp/e2e/guest/.corona/winstream.signed"
echo "dummy" > "$tmp/e2e/pw"

# Mock Sway compositor so we need no nested Hyprland here
cat > "$tmp/e2e/bin/swaymsg" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-t" ] && [ "$2" = "get_outputs" ]; then
  echo '[{"name":"eDP-1","active":true,"focused":true,"scale":1.0,"current_mode":{"width":1920,"height":1080}}]'
  exit 0
fi
exit 0
EOF
chmod +x "$tmp/e2e/bin/swaymsg"

cat > "$tmp/e2e/bin/mock-reims-ctl" <<'EOF'
#!/usr/bin/env bash
TMP="$E2E_TMP"
cmd=$1; shift
case "$cmd" in
  list)
    [ -f "$TMP/vm.running" ] && echo "$(cat "$TMP/vm.running")   running   pid=99999"
    ;;
  start)
    vm=$1; shift
    echo "$vm" > "$TMP/vm.running"
    echo "start:$vm:$*" >> "$TMP/reims.log"
    env | grep -E '^(M2V_|REIMS_)' | sort > "$TMP/vm.env"
    ;;
  stop)
    rm -f "$TMP/vm.running"
    echo "stop:$1" >> "$TMP/reims.log"
    ;;
esac
EOF
chmod +x "$tmp/e2e/bin/mock-reims-ctl"

cat > "$tmp/e2e/bin/mock-guest.sh" <<'EOF'
#!/usr/bin/env bash
TMP="$E2E_TMP"
m=$1; shift
if [ "$m" = tunnel ]; then
  while true; do sleep 1; done
elif [ "$m" = ssh ]; then
  PATH="$TMP/guestbin:$PATH" HOME="$TMP/guest" E2E_TMP="$TMP" bash -c "$*"
fi
EOF
chmod +x "$tmp/e2e/bin/mock-guest.sh"

cat > "$tmp/e2e/guestbin/who" <<'EOF'
#!/bin/sh
echo "testtesttest console Dec 28 00:00"
EOF
cat > "$tmp/e2e/guestbin/pgrep" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/e2e/guestbin/codesign" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/e2e/guestbin/cmp" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/e2e/guestbin/defaults" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/e2e/guestbin/killall" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/e2e/guestbin/sudo" <<'EOF'
#!/bin/sh
rm -f "$E2E_TMP/vm.running"
exit 0
EOF
cat > "$tmp/e2e/guestbin/open" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/e2e/guestbin/netstat" <<'EOF'
#!/bin/sh
echo "tcp4 0 0 127.0.0.1.7098 *.* LISTEN"
EOF
cat > "$tmp/e2e/guestbin/launchctl" <<'EOF'
#!/bin/bash
G="$E2E_TMP/guest"
case "$1" in
  print)
    if [ -f "$G/agent.up" ]; then echo "state = running"; else echo "state = not running"; fi ;;
  kill)
    rm -f "$G/agent.up" ;;
  kickstart)
    touch "$G/agent.up"
    echo "window 1 (slot 0): mock" >> "$G/.corona/agent.log" ;;
esac
EOF
chmod +x "$tmp/e2e/guestbin/"*

# Lightweight mock corona-win + mock corona-desktop-clip for fast deterministic E2E lifecycle tests
cat > "$tmp/e2e/bin/mock-corona-win" <<'EOF'
#!/usr/bin/env python3
import signal, socket, sys, time
port = int(sys.argv[1])
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(1)
stop = False
def on_sig(*_):
    global stop
    stop = True
signal.signal(signal.SIGTERM, on_sig)
signal.signal(signal.SIGINT, on_sig)
while not stop:
    time.sleep(0.1)
s.close()
EOF
chmod +x "$tmp/e2e/bin/mock-corona-win"

cat > "$tmp/e2e/bin/mock-desktop-clip" <<'EOF'
#!/usr/bin/env bash
pidf=""
port=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pid-file) shift; pidf=$1 ;;
    --ssh-port) shift; port=$1 ;;
  esac
  shift
done
[ -n "$pidf" ] && echo "$$" > "$pidf"
echo "clip_start:pid=$$:port=$port" >> "$E2E_TMP/clip.events"
trap 'echo "clip_stop:pid=$$" >> "$E2E_TMP/clip.events"; [ -n "$pidf" ] && rm -f "$pidf"; exit 0' TERM INT
while true; do sleep 1; done
EOF
chmod +x "$tmp/e2e/bin/mock-desktop-clip"

cat > "$tmp/e2e/cfg-clip-on.json" <<'EOF'
{"clipboard_sync": true, "nocopy": "fast"}
EOF
cat > "$tmp/e2e/cfg-clip-off.json" <<'EOF'
{"clipboard_sync": false, "nocopy": "fast"}
EOF

run_corona_e2e() {
  local cfg=$1; shift
  E2E_TMP="$tmp/e2e" \
  PATH="$tmp/e2e/bin:$PATH" \
  WAYLAND_DISPLAY="wayland-mock-0" \
  HYPRLAND_INSTANCE_SIGNATURE="" \
  SWAYSOCK="/tmp/mock-sway.sock" \
  CORONA_COMPOSITOR="sway" \
  CORONA_CONFIG_FILE="$cfg" \
  REIMS_CTL="$tmp/e2e/bin/mock-reims-ctl" \
  CORONA_GUEST_SH="$tmp/e2e/bin/mock-guest.sh" \
  CORONA_DESKTOP_CLIP_BIN="$tmp/e2e/bin/mock-desktop-clip" \
  CORONA_CLIP_WL_PASTE="$tmp/live/bin/mock-wl-paste" \
  CORONA_CLIP_WL_COPY="$tmp/live/bin/mock-wl-copy" \
  CORONA_WIN_BIN="$tmp/e2e/bin/mock-corona-win" \
  CORONA_STATE_DIR="$tmp/e2e/state" \
  CORONA_QMP="$tmp/e2e/vm/qmp.sock" \
  CORONA_PORT=7098 \
  CORONA_NOCOPY_QEMU="$tmp/e2e/mock-qemu" \
  CORONA_AGENT_BIN="$tmp/e2e/mock-winstream" \
  CORONA_MIN_MB=1 \
  CORONA_NO_SETTLE=1 \
  REIMS_PW_FILE="$tmp/e2e/pw" \
  "$CORONA" "$@"
}

# 4a. Default (no config, no env, no flag) -> clipboard OFF, GRAB_KEYBOARD=never
run_corona_e2e "$tmp/e2e/missing.json" desktop nocopy=fast >/dev/null 2>&1
rc=$?
check "4a: default desktop has clipboard OFF and REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never" '
  [ "$rc" = "0" ] &&
  [ ! -f "$tmp/e2e/state/desktop-clip.pid" ] &&
  grep -qx "REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never" "$tmp/e2e/vm.env"
'

# 4b. config.json clipboard_sync=true -> starts desktop-clip.pid
run_corona_e2e "$tmp/e2e/cfg-clip-on.json" desktop >/dev/null 2>&1
rc=$?
cpid1=$(cat "$tmp/e2e/state/desktop-clip.pid" 2>/dev/null || true)
check "4b: config.json clipboard_sync=true starts desktop-clip.pid" '
  [ "$rc" = "0" ] && [ -n "$cpid1" ] && pid_alive "$cpid1"
'

# 4c. CORONA_CLIPBOARD=0 overrides config.json clipboard_sync=true AND stops prior helper
CORONA_CLIPBOARD=0 run_corona_e2e "$tmp/e2e/cfg-clip-on.json" desktop >/dev/null 2>&1
rc=$?
check "4c: CORONA_CLIPBOARD=0 overrides config.json and tears down previous desktop-clip" '
  [ "$rc" = "0" ] &&
  wait_pid_dead "$cpid1" &&
  [ ! -f "$tmp/e2e/state/desktop-clip.pid" ]
'

# 4d. CORONA_CLIPBOARD=1 overrides config.json clipboard_sync=false
CORONA_CLIPBOARD=1 run_corona_e2e "$tmp/e2e/cfg-clip-off.json" desktop >/dev/null 2>&1
rc=$?
cpid2=$(cat "$tmp/e2e/state/desktop-clip.pid" 2>/dev/null || true)
check "4d: CORONA_CLIPBOARD=1 overrides config.json clipboard_sync=false" '
  [ "$rc" = "0" ] && [ -n "$cpid2" ] && pid_alive "$cpid2"
'

# 4e. CLI --no-clipboard overrides CORONA_CLIPBOARD=1 and config.json clipboard_sync=true
CORONA_CLIPBOARD=1 run_corona_e2e "$tmp/e2e/cfg-clip-on.json" desktop --no-clipboard >/dev/null 2>&1
rc=$?
check "4e: CLI --no-clipboard overrides env + config and stops previous desktop-clip" '
  [ "$rc" = "0" ] &&
  wait_pid_dead "$cpid2" &&
  [ ! -f "$tmp/e2e/state/desktop-clip.pid" ]
'

# 4f. CLI --clipboard overrides CORONA_CLIPBOARD=0 and config.json clipboard_sync=false
CORONA_CLIPBOARD=0 run_corona_e2e "$tmp/e2e/cfg-clip-off.json" desktop --clipboard >/dev/null 2>&1
rc=$?
cpid3=$(cat "$tmp/e2e/state/desktop-clip.pid" 2>/dev/null || true)
check "4f: CLI --clipboard overrides CORONA_CLIPBOARD=0 + config false" '
  [ "$rc" = "0" ] && [ -n "$cpid3" ] && pid_alive "$cpid3"
'

# 4g. Switching Desktop -> App mode (`corona open`) tears down desktop-clip via stop_session
run_corona_e2e "$tmp/e2e/missing.json" open Safari >/dev/null 2>&1
rc=$?
check "4g: switching from Desktop to App mode tears down desktop-clip via stop_session" '
  [ "$rc" = "0" ] &&
  wait_pid_dead "$cpid3" &&
  [ ! -f "$tmp/e2e/state/desktop-clip.pid" ]
'

# 4h. Desktop --clipboard followed by `corona stop` tears down desktop-clip cleanly
run_corona_e2e "$tmp/e2e/missing.json" desktop --clipboard >/dev/null 2>&1
cpid4=$(cat "$tmp/e2e/state/desktop-clip.pid" 2>/dev/null || true)
run_corona_e2e "$tmp/e2e/missing.json" stop >/dev/null 2>&1
rc=$?
check "4h: corona stop tears down desktop-clip.pid cleanly" '
  [ "$rc" = "0" ] &&
  [ -n "$cpid4" ] &&
  wait_pid_dead "$cpid4" &&
  [ ! -f "$tmp/e2e/state/desktop-clip.pid" ]
'

# 4i. GRAB_KEYBOARD propagation across nocopy=on, nocopy=off desktop, headless, and explicit override
rm -f "$tmp/e2e/vm.env"
run_corona_e2e "$tmp/e2e/missing.json" desktop nocopy=on >/dev/null 2>&1
check "4i-1: nocopy=on defaults REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never" '
  grep -qx "REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never" "$tmp/e2e/vm.env"
'
run_corona_e2e "$tmp/e2e/missing.json" stop >/dev/null 2>&1

rm -f "$tmp/e2e/vm.env"
run_corona_e2e "$tmp/e2e/missing.json" desktop nocopy=off >/dev/null 2>&1
check "4i-2: nocopy=off desktop window defaults REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never" '
  grep -qx "REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never" "$tmp/e2e/vm.env"
'
run_corona_e2e "$tmp/e2e/missing.json" stop >/dev/null 2>&1

rm -f "$tmp/e2e/vm.env"
REIMS_VGPU_WINDOW_GRAB_KEYBOARD=always run_corona_e2e "$tmp/e2e/missing.json" desktop nocopy=fast >/dev/null 2>&1
check "4i-3: explicit REIMS_VGPU_WINDOW_GRAB_KEYBOARD=always override is preserved" '
  grep -qx "REIMS_VGPU_WINDOW_GRAB_KEYBOARD=always" "$tmp/e2e/vm.env"
'
run_corona_e2e "$tmp/e2e/missing.json" stop >/dev/null 2>&1

echo ""
echo "SUMMARY: $pass passed, $fail failed"
[ "$fail" = 0 ]
