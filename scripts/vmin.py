#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""vmin.py SOCKET ACTION...: drive a VM's keyboard and pointer over QMP.
  click X Y [double]    drag X1 Y1 X2 Y2   (pixels of the 1920x1080 screen)    key NAME[+NAME]    type TEXT    shot FILE.png
  type reads TEXT, or @FILE to read it from a file (so a password never shows in a command line)."""
import json, socket, subprocess, sys, time
W, H = 1920, 1080
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); f = s.makefile("rw")
def q(cmd, args=None):
    m = {"execute": cmd}
    if args: m["arguments"] = args
    f.write(json.dumps(m) + "\n"); f.flush()
    while True:
        r = json.loads(f.readline())
        if "event" not in r: return r
f.readline(); q("qmp_capabilities")
def ev(events): q("input-send-event", {"events": events})
def key(names, hold=0.03):
    ks = [{"type": "qcode", "data": n} for n in names.split("+")]
    ev([{"type": "key", "data": {"down": True, "key": k}} for k in ks]); time.sleep(hold)
    ev([{"type": "key", "data": {"down": False, "key": k}} for k in reversed(ks)]); time.sleep(0.03)
SHIFT = {c: c.lower() for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZ"}
SYM = {" ": "spc", "\n": "ret", ".": "dot", ",": "comma", "-": "minus", "/": "slash", "=": "equal", ";": "semicolon", "'": "apostrophe", "\t": "tab",
       "_": "shift+minus", ":": "shift+semicolon", "@": "shift+2", "!": "shift+1", "#": "shift+3", "(": "shift+9", ")": "shift+0", "?": "shift+slash", "+": "shift+equal", "*": "shift+8", "&": "shift+7", "%": "shift+5", "$": "shift+4", "\"": "shift+apostrophe", "|": "shift+backslash", "\\": "backslash", "<": "shift+comma", ">": "shift+dot", "~": "shift+grave", "`": "grave", "[": "bracket_left", "]": "bracket_right", "^": "shift+6", "{": "shift+bracket_left", "}": "shift+bracket_right"}
def typ(t):
    for c in t:
        if c in SHIFT: key("shift+" + SHIFT[c])
        elif c in SYM: key(SYM[c])
        else: key(c)
def move(x, y):
    ev([{"type": "abs", "data": {"axis": "x", "value": int(x * 32767 / (W - 1))}}, {"type": "abs", "data": {"axis": "y", "value": int(y * 32767 / (H - 1))}}])
def click(x, y, n=1):
    move(x, y); time.sleep(0.15)
    for _ in range(n):
        ev([{"type": "btn", "data": {"down": True, "button": "left"}}]); time.sleep(0.05)
        ev([{"type": "btn", "data": {"down": False, "button": "left"}}]); time.sleep(0.08)
a = sys.argv[2:]
if a[0] == "click": click(float(a[1]), float(a[2]), 2 if a[3:] == ["double"] else 1)
elif a[0] == "drag":
    x1, y1, x2, y2 = map(float, a[1:5]); move(x1, y1); time.sleep(0.2)
    ev([{"type": "btn", "data": {"down": True, "button": "left"}}]); time.sleep(0.2)
    for k in range(1, 21): move(x1 + (x2 - x1) * k / 20, y1 + (y2 - y1) * k / 20); time.sleep(0.05)
    ev([{"type": "btn", "data": {"down": False, "button": "left"}}])
elif a[0] == "move":
    for p in a[1:]:
        x, y = map(float, p.split(",")); move(x, y); time.sleep(0.8)
elif a[0] == "key": key(a[1])
elif a[0] == "type":
    t = a[1]
    if t.startswith("@"): t = open(t[1:]).read().rstrip("\n")
    typ(t)
elif a[0] == "shot":
    q("screendump", {"filename": a[1] + ".ppm"}); time.sleep(0.4)
    subprocess.run(["magick", a[1] + ".ppm", "-resize", "50%", a[1]], check=True)
