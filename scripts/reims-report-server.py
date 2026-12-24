#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Serves tests/reims/web on 127.0.0.1:8099 (the guest reaches it as 10.0.2.2:8099) and appends the page's POST /report lines to a log (argv[1])."""
import functools, http.server, sys
log = open(sys.argv[1], "a", buffering=1)
class H(http.server.SimpleHTTPRequestHandler):
    def do_POST(self):
        log.write(self.rfile.read(int(self.headers.get("content-length", 0))).decode() + "\n"); self.send_response(204); self.end_headers()
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", 8099), functools.partial(H, directory=sys.argv[2])).serve_forever()
