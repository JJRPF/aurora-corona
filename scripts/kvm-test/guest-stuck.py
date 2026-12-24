#!/usr/bin/env python3
"""guest-stuck.py QMP-SOCKET: where a silent guest's first CPU stands: PC, the words around it and the exception registers.
Uses QEMU's own debug server on a local socket, then lets the guest go on. The output holds guest code: keep it private."""
import json, re, socket, sys, xml.etree.ElementTree as ET
q = socket.socket(socket.AF_UNIX); q.connect(sys.argv[1]); f = q.makefile("rw"); f.readline()
def qmp(cmd, **a):
    f.write(json.dumps({"execute": cmd, "arguments": a}) + "\n"); f.flush()
    while True:
        r = json.loads(f.readline())
        if "event" not in r: return r.get("return", r)
hmp = lambda c: qmp("human-monitor-command", **{"command-line": c})
qmp("qmp_capabilities")
pc = int(re.search(r"PC=([0-9a-f]+)", hmp("info registers")).group(1), 16)
print(f"PC {pc:#x}"); print(hmp(f"x/24wx {pc - 48:#x}"))
print(hmp("gdbserver tcp:127.0.0.1:12399").strip())
g = socket.create_connection(("127.0.0.1", 12399)); g.settimeout(5)
def rsp(m):
    g.sendall(f"${m}#{sum(m.encode()) % 256:02x}".encode()); b = b""
    while not re.search(rb"\$[^#]*#..", b, re.S): b += g.recv(65536)
    g.sendall(b"+"); return re.search(rb"\$([^#]*)#", b, re.S).group(1).decode("latin1")
rsp("qSupported:xmlRegisters=aarch64"); num = 0
def annex(n):
    out = ""
    while True:
        r = rsp(f"qXfer:features:read:{n}:{len(out):x},800"); out += r[1:]
        if r[0] != "m": return out
for inc in re.findall(r'href="([^"]+)"', annex("target.xml")):
    for r in ET.fromstring(re.sub(r"<!DOCTYPE[^>]*>", "", annex(inc))).iter("reg"):
        num = int(r.get("regnum", num)); name = r.get("name")
        if name in ("sp", "cpsr", "x30") or re.match(r"(ESR|ELR|FAR|SPSR|VBAR|SCTLR|TCR)_EL1", name):
            v = rsp(f"p{num:x}")
            if name == "ELR_EL1": elr = int.from_bytes(bytes.fromhex(v), "little")
            print(name, v if v.startswith("E") or not v else hex(int.from_bytes(bytes.fromhex(v), "little")))
        num += 1
print("at ELR", hmp(f"x/16wx {elr - 32:#x}")); print(hmp("info registers"))
# macOS keeps the panic's format string and arguments in a structure that X10 points to at the trap.
def mem(at, n):
    r = rsp(f"m{at:x},{n:x}"); return b"" if r.startswith("E") else bytes.fromhex(r)
u64 = lambda b: [int.from_bytes(b[i:i + 8], "little") for i in range(0, len(b), 8)]
x10 = int(re.search(r"X10=([0-9a-f]+)", hmp("info registers")).group(1), 16); st = u64(mem(x10, 80))
print("panic state", [hex(v) for v in st])
for v in st:
    t = mem(v, 400).split(b"\0")[0]
    if len(t) > 6 and all(31 < c < 127 or c in (9, 10) for c in t): print("string", hex(v), t.decode())
for v in st[2:5]:
    va = u64(mem(v, 64)); print("at", hex(v), [hex(w) for w in va])
    for w in va:
        t = mem(w, 200).split(b"\0")[0]
        if len(t) > 3 and all(31 < c < 127 or c in (9, 10) for c in t): print("  arg", hex(w), t.decode())
        else:
            for y in u64(mem(w, 64)):
                t = mem(y, 200).split(b"\0")[0]
                if len(t) > 3 and all(31 < c < 127 or c in (9, 10) for c in t): print("    arg*", hex(y), t.decode())
args = u64(mem(u64(mem(st[4], 8))[0], 8 * 44))
names = ["reason", "pc", "lr", "state", "s"] + [f"x{i}" for i in range(29)] + ["fp", "sp", "cpsr", "esr", "far"]
for n, v in zip(names, args): print(f"first fault {n} {v:#x}")
for n in (1, 2): print("code at", names[n], hmp(f"x/12wx {(args[n] | 0xffff << 48) - 32:#x}"))
rsp("D"); hmp("gdbserver none"); qmp("cont")
