#!/bin/bash
# The test kernel's modules. Run as root: modules.sh keep | restore | verify [DIR]
#   keep     take the tree that linux-modules-cleanup.service moved to /usr/lib/modules/.old into STATE
#   restore  put the kept tree back in /usr/lib/modules if it is missing, then verify it
#   verify   DIR (default: the installed tree) is complete and belongs to the test image on the ESP
# linux-modules-cleanup.service removes, at every boot, each modules folder that is neither the running kernel's nor a
# package's. So every boot of the normal kernel removes this one, and arm-once.sh puts it back.
# The tree has no vmlinuz: update-aura takes every */vmlinuz for an installed kernel.
set -euo pipefail
rel=7.3.0-1-92-gh5; STATE=/var/lib/gh5-kvm-test; kept=$STATE/modules/$rel; live=/usr/lib/modules/$rel
[[ $EUID == 0 ]] || { echo 'run as root' >&2; exit 1; }
verify() { python3 -I - "$1" "$rel" "$STATE" <<'P'
import os, re, struct, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
tree, rel, state = sys.argv[1:]
def need(ok, what):
    if not ok: sys.exit(f"modules: FAIL: {what} ({tree})")
need(os.path.isdir(tree), "the tree is missing")
need(not os.path.exists(tree + "/vmlinuz"), "there is a vmlinuz file")
mods = sorted(os.path.join(d, f) for d, _, fs in os.walk(tree + "/kernel") for f in fs if f.endswith(".ko"))
want = int(open(state + "/modules.count").read())
need(len(mods) == want, f"{len(mods)} modules, not {want}")
dep = [l.split(":")[0] for l in open(tree + "/modules.dep")]
need(sorted(tree + "/" + p for p in dep) == mods, "modules.dep does not list exactly the modules that are there")
names = {os.path.basename(m)[:-3].replace("-", "_") for m in mods}
used = open(state + "/modules.used").read().split()
need({"brcmfmac", "aurora", "appledrm"} <= names, "a Wi-Fi, GPU or display module is missing")
need(set(used) <= names, f"missing: {sorted(set(used) - names)}")
# The image on the ESP: its kernel's release, and the build's own signing certificate inside it.
image = open("/boot/efi/EFI/gh5/linux.efi", "rb").read(); cert = state + "/signing_key.x509"
need(b"Linux version " + rel.encode() + b" " in image, "the image is another release")
need(open(cert, "rb").read() in image, "the image does not hold the certificate")
magic = b"~Module signature appended~\n"
def check(path):
    data = open(path, "rb").read()
    if not data.endswith(magic): return f"{path}: not signed"
    end = len(data) - len(magic) - 12; n = struct.unpack(">I", data[end + 8:end + 12])[0]
    if f"vermagic={rel} ".encode() not in data: return f"{path}: another vermagic"
    with tempfile.TemporaryDirectory() as t:
        open(t + "/m", "wb").write(data[:end - n]); open(t + "/s", "wb").write(data[end - n:end])
        r = subprocess.run(["openssl", "cms", "-verify", "-binary", "-inform", "DER", "-in", t + "/s", "-content", t + "/m",
                            "-certfile", cert, "-certsout", "/dev/null", "-nointern", "-noverify", "-out", "/dev/null"], capture_output=True, text=True)
    return "" if r.returncode == 0 else f"{path}: bad signature: {r.stderr[-200:]}"
with ThreadPoolExecutor(4) as ex: bad = [b for b in ex.map(check, mods) if b]
need(not bad, f"{len(bad)} modules do not belong to the image, first: {bad[:1]}")
print(f"modules: {len(mods)} present, modules.dep complete, all {len(used)} modules this Mac uses are there, every signature "
      f"is by the key inside the image on the ESP ({tree})")
P
}
case ${1:-} in
  keep)
    old=/usr/lib/modules/.old/$rel; [[ ! -e $kept && -d $old ]] || { echo "modules: $kept exists, or $old does not" >&2; exit 1; }
    mkdir -p $STATE/modules; cp -a --reflink=auto $old $kept.new; rm -f $kept.new/vmlinuz; mv $kept.new $kept ;;
  restore)
    if [[ ! -e $live ]]; then cp -a --reflink=auto $kept $live.new; mv $live.new $live; sync -f $live; echo "modules: put back $live"; fi
    verify $live ;;
  verify) verify "${2:-$live}" ;;
  *) sed -n '2,8p' "$0"; exit 2 ;;
esac
