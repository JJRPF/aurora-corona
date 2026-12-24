#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""qmp.py SOCKET COMMAND [JSON-ARGS]: send one QMP command, print the reply."""
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); f = s.makefile("rw")
f.readline(); f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
cmd = {"execute": sys.argv[2]}
if len(sys.argv) > 3: cmd["arguments"] = json.loads(sys.argv[3])
f.write(json.dumps(cmd) + "\n"); f.flush()
while True:
    r = json.loads(f.readline())
    if "event" not in r: print(json.dumps(r)); break
