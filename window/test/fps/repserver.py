#!/usr/bin/env python3
"""Static server for window/test/web that logs every /rep?... beacon of a test page with the host's time (ns): repserver.py PORT LOGFILE"""
import http.server, sys, time, os
port, log = int(sys.argv[1]), sys.argv[2]
class H(http.server.SimpleHTTPRequestHandler):
    def log_message(self, fmt, *a):
        with open(log + '.http', 'a') as f: f.write(f"{time.time_ns()} {fmt % a}\n")
    def do_GET(self):
        if self.path.startswith('/rep?'):
            with open(log, 'a') as f: f.write(f"{time.time_ns()} {self.path[5:]}\n")
            self.send_response(204); self.end_headers(); return
        super().do_GET()
os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'web'))
http.server.ThreadingHTTPServer(('127.0.0.1', port), H).serve_forever()
