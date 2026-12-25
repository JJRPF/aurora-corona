#!/bin/bash
# type an address into the focused Safari of the nested session: goto.sh PAGE (letters, digits . / - and ':' only); needs the env of the nested session and INJECT_W/H
INJ=$(dirname "$0")/../../host/inject
keys() { python3 - "$1" <<'PY'
import sys
m={**{c:n for c,n in zip("qwertyuiop",range(16,26))},**{c:n for c,n in zip("asdfghjkl",range(30,39))},**{c:n for c,n in zip("zxcvbnm",range(44,51))},**{c:n for c,n in zip("1234567890",range(2,12))},'.':52,'/':53,'-':12}
t=[]
for c in sys.argv[1]:
    t+=['+42','39','-42'] if c==':' else [str(m[c])]
print(' '.join(t))
PY
}
"$INJ" click $((INJECT_W / 2)) 38 >/dev/null 2>&1; sleep 0.8; "$INJ" key +125 38 -125 >/dev/null 2>&1; sleep 0.5
"$INJ" key $(keys "http://10.0.2.2:8099/$1") 28 >/dev/null 2>&1; sleep 4
