#!/bin/bash
# one pacing window of the Reims side (10.5 s) for the running macos-nocopy VM, printed with the beacon lines the test page sent meanwhile: pace-probe.sh REPLOG LABEL
Q=$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock
tog() { python3 - <<PY >/dev/null 2>&1
import socket,json
s=socket.socket(socket.AF_UNIX); s.connect("$Q"); f=s.makefile('rw'); f.readline()
def cmd(c):
    f.write(json.dumps(c)+"\n"); f.flush()
    while True:
        l=json.loads(f.readline())
        if 'return' in l or 'error' in l: return l
cmd({"execute":"qmp_capabilities"})
cmd({"execute":"qom-set","arguments":{"path":"/machine/peripheral/gfx","property":"x-write-counts","value":True}})
PY
}
tog; s=$(date +%s%N); sleep 10.5; tog; sleep 1.5; e=$(date +%s%N)
echo "== $2: $(grep -a 'pacing over' $HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log | tail -1 | sed 's/.*pacing over//' | cut -c1-230)"
awk -v s=$s -v e=$e '$1>=s && $1<=e {sub(/^[0-9]+ /,""); printf "   page %s\n",$0}' $1
