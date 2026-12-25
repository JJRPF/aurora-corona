#!/usr/bin/env python3
"""Parse Item B probes (desk-8.md): B1 scissor coverage (M2V_PASS_TIMES) + B2 pass deps (REIMS_PASS_DEPS_LOG).

Usage:
    python3 window/test/fps/parse-probe-b.py <passes.txt> <deps.log>
"""
import os
import re
import statistics
import sys

PASS_RE = re.compile(
    r"^(?P<w>\d+)x(?P<h>\d+)\s+fmt=(?P<fmt>\d+)\s+load=(?P<load>\S+)\s+store=(?P<store>\S+)"
    r".*?\bus=(?P<us>[\d.]+)"
    r".*?\bdraws=(?P<draws>\d+)"
    r"(?:.*?\bbbox=(?P<bbox>\S+)\s+tbox=(?P<tbox>\S+)\s+pct=(?P<pct>\d+)\s+full=(?P<full>\d+))?"
)

# Also support the actual M2V_PASS_TIMES line format:
#   <us> us <W>x<H> fmt=<f> load=<L> store=<S> ... draws=<d> ... bbox=... tbox=... pct=<p> full=<f>
KV_RE = re.compile(r"([a-z_]+)=([^\s]+)")
DIM_RE = re.compile(r"\b(\d+)x(\d+)\b")
US_RE = re.compile(r"\b(\d+(?:\.\d+)?)\s*us\b")


def parse_passes(path):
    if not path or not os.path.exists(path):
        return None
    big_ls = []
    all_rows = 0
    with_bbox = 0
    with open(path, "r", errors="replace") as f:
        for line in f:
            if "draws=" not in line or "load=" not in line:
                continue
            all_rows += 1
            kv = dict(KV_RE.findall(line))
            dm = DIM_RE.search(line)
            if not dm:
                continue
            w, h = int(dm.group(1)), int(dm.group(2))
            us_m = US_RE.search(line)
            if us_m:
                us = float(us_m.group(1))
            elif "us" in kv:
                us = float(kv["us"])
            else:
                parts = line.split()
                # pass_timing.rs format: `<elapsed> cb=... ... t0=<ns> t1=<ns> <ticks> <ns>`
                us = float(parts[-1]) / 1000.0 if parts and parts[-1].replace(".", "", 1).isdigit() else 0.0
            if "pct" in kv:
                with_bbox += 1
            load = kv.get("load", "")
            store = kv.get("store", "")
            if w * h >= 2_000_000 and load.startswith("L") and store.startswith("S"):
                big_ls.append({
                    "w": w,
                    "h": h,
                    "us": us,
                    "draws": int(kv.get("draws", 0)),
                    "pct": int(kv["pct"]) if "pct" in kv else None,
                    "full": int(kv["full"]) if "full" in kv else None,
                    "bbox": kv.get("bbox"),
                    "tbox": kv.get("tbox"),
                })
    return all_rows, with_bbox, big_ls


def parse_deps(path):
    if not path or not os.path.exists(path):
        return None
    cbs = []
    with open(path, "r", errors="replace") as f:
        for line in f:
            if not line.startswith("CB "):
                continue
            kv = dict(KV_RE.findall(line))
            cbs.append({k: int(v) for k, v in kv.items() if v.isdigit()})
    return cbs


def pctl(vals, q):
    if not vals:
        return 0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(round((len(s) - 1) * q))))
    return s[idx]


def main():
    passes_path = sys.argv[1] if len(sys.argv) > 1 else ""
    deps_path = sys.argv[2] if len(sys.argv) > 2 else ""

    p_res = parse_passes(passes_path)
    d_res = parse_deps(deps_path)

    print("=== B1: Scissor coverage on big (>=2M px) LOAD+STORE passes ===")
    c1_pct_mean = None
    if p_res is None:
        print(f"  missing: {passes_path}")
    else:
        all_rows, with_bbox, big_ls = p_res
        print(f"  total timed passes={all_rows}, with bbox fields={with_bbox}, big LOAD+STORE={len(big_ls)}")
        pcts = [r["pct"] for r in big_ls if r["pct"] is not None]
        if pcts:
            c1_pct_mean = statistics.mean(pcts)
            total_us = sum(r["us"] for r in big_ls)
            weighted_pct = (
                sum(r["us"] * r["pct"] for r in big_ls if r["pct"] is not None) / total_us
                if total_us > 0
                else c1_pct_mean
            )
            n = len(pcts)
            le15 = sum(1 for x in pcts if x <= 15)
            le25 = sum(1 for x in pcts if x <= 25)
            le50 = sum(1 for x in pcts if x <= 50)
            eq100 = sum(1 for x in pcts if x >= 99)
            nofull = sum(1 for r in big_ls if r["full"] == 0)
            print(
                f"  tile pct: mean={c1_pct_mean:.1f}%  time-weighted={weighted_pct:.1f}%  "
                f"p50={pctl(pcts, 0.50)}%  p90={pctl(pcts, 0.90)}%"
            )
            print(
                f"  buckets: <=15%:{le15}/{n} ({100*le15/n:.0f}%)  "
                f"<=25%:{le25}/{n} ({100*le25/n:.0f}%)  "
                f"<=50%:{le50}/{n} ({100*le50/n:.0f}%)  "
                f"full(>=99%):{eq100}/{n} ({100*eq100/n:.0f}%)  "
                f"zero-full-draws:{nofull}/{n} ({100*nofull/n:.0f}%)"
            )
            print(f"  big LOAD+STORE GPU total={total_us/1000:.1f} ms across {n} passes")
        elif big_ls:
            print("  NOTE: big LOAD+STORE passes found, but no bbox=/pct= fields (probe B1 not in build?)")

    print("\n=== B2: Big -> small(s) -> Big pass dependencies ===")
    hoist_frac = None
    if d_res is None:
        print(f"  missing: {deps_path}")
    elif not d_res:
        print(f"  no heavy CBs (>=20 render passes) logged in {deps_path}")
    else:
        keys = [
            "pairs", "adj", "hoist_clean", "hoist_war", "raw_big",
            "ind_sync", "non_ren", "small_n", "small_raw", "small_war", "small_ind",
        ]
        tot = {k: sum(cb.get(k, 0) for cb in d_res) for k in keys}
        med_ren = statistics.median(cb.get("ren", 0) for cb in d_res)
        med_big = statistics.median(cb.get("big_n", 0) for cb in d_res)
        pairs = max(1, tot["pairs"])
        hoist_clean_pct = 100.0 * (tot["adj"] + tot["hoist_clean"]) / pairs
        hoist_war_pct = 100.0 * (tot["adj"] + tot["hoist_clean"] + tot["hoist_war"]) / pairs
        raw_pct = 100.0 * tot["raw_big"] / pairs
        hoist_frac = hoist_clean_pct
        print(f"  heavy CBs={len(d_res)}  median ren/CB={med_ren:.0f}  median big/CB={med_big:.0f}")
        print(
            f"  Big->Big gaps ({tot['pairs']} total): "
            f"adj={tot['adj']} ({100*tot['adj']/pairs:.0f}%)  "
            f"hoist_clean={tot['hoist_clean']} ({100*tot['hoist_clean']/pairs:.0f}%)  "
            f"hoist_war={tot['hoist_war']} ({100*tot['hoist_war']/pairs:.0f}%)  "
            f"raw_big={tot['raw_big']} ({raw_pct:.0f}%)  "
            f"ind_sync={tot['ind_sync']}  non_ren={tot['non_ren']}"
        )
        print(
            f"  intervening small passes ({tot['small_n']} total): "
            f"reads_big={tot['small_raw']}  war_scratch={tot['small_war']}  indirect_or_sync={tot['small_ind']}"
        )
        print(
            f"  mergeable ceiling: clean(adj+hoist_clean)={hoist_clean_pct:.0f}%  "
            f"with_scratch_rename(+hoist_war)={hoist_war_pct:.0f}%"
        )

    print("\n=== Decision hint (desk-8.md C1 vs C2) ===")
    if c1_pct_mean is not None and c1_pct_mean <= 35.0:
        print(f"  -> C1 STRONG (mean scissor tile coverage {c1_pct_mean:.1f}% <= 35%): shrink renderArea first!")
    elif c1_pct_mean is not None:
        print(f"  -> C1 modest/weak (mean scissor tile coverage {c1_pct_mean:.1f}%)")
    if hoist_frac is not None and hoist_frac >= 50.0:
        print(f"  -> C2 STRONG ({hoist_frac:.0f}% of Big->Big gaps cleanly hoistable/mergeable)!")
    elif hoist_frac is not None:
        print(f"  -> C2 limited ({hoist_frac:.0f}% cleanly hoistable; check hoist_war and raw_big)")


if __name__ == "__main__":
    main()
