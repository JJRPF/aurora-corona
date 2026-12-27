#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Parse M2V_STALL_TRACE output (stall.log) to explain >3 ms GPU idle gaps."""
import collections, os, re, sys

def parse_kv(parts):
    d = {}
    for p in parts:
        if "=" in p:
            k, v = p.split("=", 1)
            d[k] = v
    return d

def span_ms(rng):
    a, b = rng.split("..")
    return (int(b) - int(a)) / 1e6

def main():
    if len(sys.argv) < 2:
        print("usage: parse-stall-trace.py <stall.log> [gap_ms=3.0]", file=sys.stderr)
        sys.exit(2)
    path = sys.argv[1]
    thresh = float(sys.argv[2]) if len(sys.argv) > 2 else 3.0

    if not os.path.exists(path):
        print(f"missing: {path}")
        return
    subs = {}
    events = []
    with open(path) as f:
        for line in f:
            p = line.split()
            if not p:
                continue
            tag = p[0]
            kv = parse_kv(p[1:])
            if tag == "S":
                subs[int(kv["val"])] = kv
            elif tag in ("C", "U", "I"):
                gs = int(kv.get("gs", 0))
                ge = int(kv.get("ge", 0))
                if gs > 0 and ge >= gs:
                    events.append((gs, ge, tag, int(kv["val"]), kv))

    events.sort(key=lambda x: x[0])
    print(f"Loaded {len(subs)} S lines, {len(events)} timed GPU spans (C/U/I)")
    if len(events) < 2:
        return

    gaps = []
    causes = collections.Counter()
    for i in range(1, len(events)):
        pgs, pge, ptag, pval, pkv = events[i - 1]
        gs, ge, tag, val, kv = events[i]
        gap = (gs - pge) / 1e6
        if gap < thresh:
            continue
        s = subs.get(val)
        ks = int(kv.get("ks", 0))
        pseen = int(pkv.get("seen", 0))
        info = {
            "gap": gap, "ptag": ptag, "pval": pval, "tag": tag, "val": val,
            "q": kv.get("q", "-"), "run": (ge - gs) / 1e6, "prun": (pge - pgs) / 1e6,
            "pseen_minus_pge": (pseen - pge) / 1e6 if pseen else 0.0,
            "ks_minus_pge": (ks - pge) / 1e6 if ks else 0.0,
            "gs_minus_ks": (gs - ks) / 1e6 if ks else 0.0,
            "held": kv.get("held", "0"),
        }
        if s:
            enter = int(s["enter"])
            call0, call1 = (int(x) for x in s["call"].split(".."))
            info["enter_minus_pge"] = (enter - pge) / 1e6
            info["home"] = span_ms(s["home"])
            info["pts"] = span_ms(s["pts"])
            info["lock"] = span_ms(s["lock"])
            info["call"] = (call1 - call0) / 1e6
            info["rpts"] = s.get("rpts", "0/0")
            info["waits"] = s.get("waits", "0")
            info["up"] = s.get("up", "0")
            info["ci"] = s.get("ci", "0")
            info["hand"] = s.get("hand", "0")
            info["s_held"] = s.get("held", "0")
            info["gs_minus_call1"] = (gs - call1) / 1e6
            # Classify primary cause of the gap
            if info["pts"] > gap * 0.4:
                cause = "release_pts_wait"
            elif info["home"] > gap * 0.4:
                cause = "home_layout_work"
            elif info["lock"] > gap * 0.4:
                cause = "work_lock_wait"
            elif info["call"] > gap * 0.4:
                cause = "vkQueueSubmit_call"
            elif info["enter_minus_pge"] > gap * 0.5:
                cause = "late_submit_arrival_or_held"
            elif info["gs_minus_call1"] > gap * 0.5:
                cause = "gpu_wait_after_submit"
            else:
                cause = "mixed"
        else:
            cause = "no_S_record"
        causes[cause] += 1
        info["cause"] = cause
        gaps.append(info)

    tot_gap = sum(g["gap"] for g in gaps)
    print(f"Gaps >= {thresh:.1f} ms: n={len(gaps)}, sum={tot_gap:.1f} ms")
    print("By primary cause:", dict(causes.most_common()))
    gaps.sort(key=lambda g: -g["gap"])
    print("\nTop 20 gaps:")
    for g in gaps[:20]:
        print(
            f"  gap={g['gap']:6.2f}ms [{g['cause']:<27}] "
            f"{g['ptag']}:{g['pval']}({g['prun']:.2f}ms)->{g['tag']}:{g['val']}(q={g['q']} {g['run']:.2f}ms) "
            f"ent-pge={g.get('enter_minus_pge',0):6.2f} home={g.get('home',0):5.2f} "
            f"pts={g.get('pts',0):5.2f}(r={g.get('rpts','-')}) lock={g.get('lock',0):5.2f} "
            f"call={g.get('call',0):5.2f} gs-c1={g.get('gs_minus_call1',0):5.2f} "
            f"held={g['held']}/{g.get('s_held','-')} waits={g.get('waits','-')} hand={g.get('hand','-')}"
        )

if __name__ == "__main__":
    main()
