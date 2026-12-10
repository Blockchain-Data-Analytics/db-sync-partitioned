#!/usr/bin/env python3
"""Summarise a benchmark run as markdown.

    ./compare.py results/<run-id>  [--baseline stock] [--same-hardware]

Tables (per workload and target, medians over parameter sets):
  1. Work done: logical pages accessed (shared hit+read), tuples processed, relations/partitions touched,
     planning pages.  Independent of CPU/disk speed; this is the primary comparison.
  2. Disk and cache: shared reads and dirtied pages of the FIRST execution per parameter set (live systems are never restarted or
     flushed, so this depends on what was cached; it is most meaningful for rarely used data), temp blocks (spills).
  3. Time: execution time. Only comparable on identical hardware and settings; ratios are printed only with --same-hardware.
"""
import argparse
import collections
import json
import os


def pct(values, q):
    s = sorted(values)
    if not s:
        return float("nan")
    k = (len(s) - 1) * q
    lo, hi = int(k), min(int(k) + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (k - lo)


def ratio(base, other):
    if base != base or other != other:
        return "-"
    if other == 0:
        return "inf" if base else "1.00x"
    return f"{base / other:.2f}x"


def fmt(v, digits=0):
    return "-" if v != v else f"{v:,.{digits}f}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("rundir")
    ap.add_argument("--baseline")
    ap.add_argument("--same-hardware", action="store_true", help="also print execution-time ratios")
    args = ap.parse_args()

    env = json.load(open(os.path.join(args.rundir, "env.json")))
    targets = list(env["targets"])
    baseline = args.baseline or targets[0]

    recs = collections.defaultdict(list)       # (workload, target) -> records
    errors = collections.Counter()
    for line in open(os.path.join(args.rundir, "results.jsonl")):
        r = json.loads(line)
        if "error" in r:
            errors[(r["workload"], r["target"])] += 1
            continue
        recs[(r["workload"], r["target"])].append(r)

    def med(w, t, key, phase=None):
        vals = [r[key] for r in recs.get((w, t), []) if key in r and (phase is None or r.get("phase") == phase)]
        return pct(vals, 0.5)

    infos = env["targets"]
    versions = {k: (v.get("version") or "").split(" on ")[0] for k, v in infos.items()}
    majors = {v.split(" ")[1].split(".")[0] for v in versions.values() if v.startswith("PostgreSQL")}
    notes = []
    if len(majors) > 1:
        notes.append("PostgreSQL major versions differ: " + ", ".join(f"{k}={v}" for k, v in versions.items()))
    schemas = {tuple(v["schema_version"]) if v.get("schema_version") else None for v in infos.values()}
    if len(schemas) > 1:
        notes.append("db-sync schema_version differs: " + ", ".join(
            f"{k}={'.'.join(v['schema_version']) if v.get('schema_version') else '?'}" for k, v in infos.items()))
    for key in ("shared_buffers", "work_mem", "effective_cache_size", "random_page_cost"):
        vals = {k: v.get(key) for k, v in infos.items()}
        if len(set(vals.values())) > 1:
            notes.append(f"{key} differs: " + ", ".join(f"{k}={v}" for k, v in vals.items()))

    workloads = sorted({w for w, _ in recs} | {w for w, _ in errors})
    print(f"Run `{os.path.basename(args.rundir.rstrip('/'))}`, baseline = `{baseline}`\n")
    for n in notes:
        print(f"> **Note:** {n}. Page counts depend on the schema/data layout; page *reads* also on cache size.\n")
    if not args.same_hardware:
        print("> Times are informational only (hardware differs); ratios are shown for pages, not for time.\n")

    print("### 1. Work done (median per execution; lower is better)\n")
    print("| workload | target | runs | pages (hit+read) | pages vs base | tuples | relations touched | partition objs | subplans pruned | planning pages |")
    print("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for w in workloads:
        base = med(w, baseline, "pages", "warm")
        for t in targets:
            n = len([r for r in recs.get((w, t), []) if r.get("phase") == "warm"])
            pages = med(w, t, "pages", "warm")
            print(f"| {w} | {t} | {n} | {fmt(pages)} | {'-' if t == baseline else ratio(base, pages)} "
                  f"| {fmt(med(w, t, 'tuples', 'warm'))} | {fmt(med(w, t, 'relations_touched', 'warm'))} "
                  f"| {fmt(med(w, t, 'partition_objects_touched', 'warm'))} | {fmt(med(w, t, 'subplans_removed', 'warm'))} "
                  f"| {fmt(med(w, t, 'plan_pages', 'warm'))} |")

    print("\n### 2. Disk and cache (first execution per parameter set)\n")
    print("Live servers are not restarted or flushed: first-run reads show only what was not already cached, and depend on "
          "`shared_buffers`, the OS cache and other load. Compare them as an indication, and rely on the page counts above.\n")
    print("| workload | target | disk reads (pages) | reads vs base | dirtied | temp read+written | I/O read ms |")
    print("|---|---|---:|---:|---:|---:|---:|")
    for w in workloads:
        base = med(w, baseline, "shared_read", "first")
        for t in targets:
            reads = med(w, t, "shared_read", "first")
            temp = med(w, t, "temp_read", "first") + med(w, t, "temp_written", "first")
            print(f"| {w} | {t} | {fmt(reads)} | {'-' if t == baseline else ratio(base, reads)} "
                  f"| {fmt(med(w, t, 'shared_dirtied', 'first'))} | {fmt(temp)} | {fmt(med(w, t, 'io_read_ms', 'first'), 1)} |")

    print("\n### 3. Execution time in ms (warm runs; informational)\n")
    head = "| workload | target | p50 | p95 | max |" + (" p50 ratio |" if args.same_hardware else "")
    print(head + " errors |")
    print("|---|---|---:|---:|---:|" + ("---:|" if args.same_hardware else "") + "---:|")
    for w in workloads:
        base = med(w, baseline, "exec_ms", "warm")
        for t in targets:
            v = [r["exec_ms"] for r in recs.get((w, t), []) if r.get("phase") == "warm"]
            extra = f" {'-' if t == baseline else ratio(base, pct(v, .5))} |" if args.same_hardware else ""
            print(f"| {w} | {t} | {fmt(pct(v, .5), 1)} | {fmt(pct(v, .95), 1)} | {fmt(max(v, default=float('nan')), 1)} |{extra} {errors.get((w, t), 0)} |")


if __name__ == "__main__":
    main()
