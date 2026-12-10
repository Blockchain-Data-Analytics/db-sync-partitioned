#!/usr/bin/env python3
"""A/B benchmark of read (and optionally write) workloads against two or more db-sync databases.

    ./run_bench.py --target stock=postgresql://.../stock --target part=postgresql://.../part \
                   --params params.json --repeats 5

For every parameter set the targets are run back to back (interleaved) to spread cache and
background-load drift evenly.  Each run is EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON); results
go to results/<run-id>/results.jsonl plus env.json (versions, settings, table sizes).

Primary metrics are hardware-independent: logical pages accessed (shared hit+read), disk reads of the
first run (cache state is whatever the live server had; nothing is restarted or flushed), tuples processed, relations and
partitions touched, planning buffers.  Times are recorded too, but are comparable only on identical hardware.
"""
import argparse
import datetime
import json
import os
import random
import re
import time

from pgutil import PsqlError, query_rows, run_psql

HERE = os.path.dirname(os.path.abspath(__file__))
ENV_SETTINGS = ["shared_buffers", "work_mem", "effective_cache_size", "random_page_cost",
                "max_parallel_workers_per_gather", "jit", "default_statistics_target"]


def load_workloads(selected, include_write):
    out = []
    wdir = os.path.join(HERE, "workloads")
    for fn in sorted(os.listdir(wdir)):
        if not fn.endswith(".sql"):
            continue
        name = fn[:-4]
        if selected and name not in selected:
            continue
        text = open(os.path.join(wdir, fn)).read()
        meta = dict(re.findall(r"^--\s*(workload|kind|params):\s*(.+)$", text, re.M))
        kind = meta.get("kind", "read").strip()
        if kind == "write" and not include_write:
            continue
        out.append({"name": name, "kind": kind, "params": meta.get("params", "").split(), "sql": text})
    return out


def param_sets(workload, params, count):
    names = workload["params"]
    if not names:
        return [{}]
    longest = max(len(params[p]) for p in names)
    total = min(count, longest) if count else longest
    return [{p: params[p][i % len(params[p])] for p in names} for i in range(total)]


PART_RE = re.compile(r"_part_(\d+|default)$")
BUFFER_KEYS = {"shared_hit": "Shared Hit Blocks", "shared_read": "Shared Read Blocks",
               "shared_dirtied": "Shared Dirtied Blocks", "temp_read": "Temp Read Blocks",
               "temp_written": "Temp Written Blocks"}


def summarize_plan(doc):
    """Hardware-independent work metrics from one EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) document."""
    top = doc["Plan"]
    out = {k: top.get(v, 0) or 0 for k, v in BUFFER_KEYS.items()}       # cumulative over the whole tree
    out["io_read_ms"] = top.get("I/O Read Time", 0) or 0                # only with track_io_timing
    planning = doc.get("Planning", {})                                    # buffers touched while planning
    out["plan_pages"] = (planning.get("Shared Hit Blocks", 0) or 0) + (planning.get("Shared Read Blocks", 0) or 0)
    out["pages"] = out["shared_hit"] + out["shared_read"]                # logical page accesses (executor)
    acc = {"tuples": 0, "removed": 0, "heap_fetches": 0, "subplans_removed": 0}
    relations, partitions = set(), set()

    def walk(node):
        loops = node.get("Actual Loops", 1) or 1
        acc["tuples"] += (node.get("Actual Rows", 0) or 0) * loops
        acc["removed"] += (node.get("Rows Removed by Filter", 0) or 0) * loops
        acc["heap_fetches"] += node.get("Heap Fetches", 0) or 0
        acc["subplans_removed"] += node.get("Subplans Removed", 0) or 0
        for key in ("Relation Name", "Index Name"):
            name = node.get(key)
            if name:
                relations.add(name)
                if PART_RE.search(name):
                    partitions.add(name)
        for child in node.get("Plans", []):
            walk(child)

    walk(top)
    out.update(acc)
    out["relations_touched"] = len(relations)
    out["partition_objects_touched"] = len(partitions)
    return out


def explain(dsn, workload, variables, timeout_ms):
    script = (f"SET statement_timeout = {int(timeout_ms)};\n"
              + ("BEGIN;\n" if workload["kind"] == "write" else "SET default_transaction_read_only = on;\n")
              + "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)\n" + workload["sql"].rstrip().rstrip(";") + ";\n"
              + ("ROLLBACK;\n" if workload["kind"] == "write" else ""))
    started = time.perf_counter()
    out = run_psql(dsn, script, variables)
    wall_ms = (time.perf_counter() - started) * 1000
    doc = json.loads(out[out.index("["):out.rindex("]") + 1])[0]
    stats = {"exec_ms": doc["Execution Time"], "plan_ms": doc["Planning Time"], "wall_ms": wall_ms,
             "rows": doc["Plan"].get("Actual Rows"), **summarize_plan(doc)}
    return stats, doc


def capture_env(targets):
    env = {"started": datetime.datetime.now(datetime.timezone.utc).isoformat(), "targets": {}}
    for label, dsn in targets.items():
        info = {"version": query_rows(dsn, "SELECT version();")[0][0]}
        for s in ENV_SETTINGS:
            info[s] = query_rows(dsn, f"SHOW {s};")[0][0]
        try:
            info["schema_version"] = query_rows(
                dsn, "SELECT stage_one, stage_two, stage_three FROM public.schema_version ORDER BY id DESC LIMIT 1;")[0]
        except (PsqlError, IndexError):
            info["schema_version"] = None
        info["table_sizes"] = {r[0]: r[1] for r in query_rows(
            dsn, "SELECT c.relname, pg_total_relation_size(c.oid) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
                 "WHERE n.nspname='public' AND c.relkind IN ('r','p') AND c.relname IN "
                 "('block','tx','tx_in','tx_out','ma_tx_out','tx_metadata','datum','redeemer','reward','epoch_stake') "
                 "AND NOT c.relispartition;")}
        env["targets"][label] = info
    return env


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--target", action="append", required=True, metavar="LABEL=DSN",
                    help="repeat for each database; the first is the baseline")
    ap.add_argument("--params", default=os.path.join(HERE, "params.json"))
    ap.add_argument("--workload", action="append", help="restrict to named workload(s)")
    ap.add_argument("--samples", type=int, default=0, help="max parameter sets per workload (0 = all)")
    ap.add_argument("--repeats", type=int, default=5, help="further runs per parameter set after the first one")
    ap.add_argument("--timeout-ms", type=int, default=300_000)
    ap.add_argument("--write-target", action="append", default=[], metavar="LABEL",
                    help="allow write workloads (rolled back) on this target label only. ONLY a disposable copy, never a live database")
    ap.add_argument("--pause-ms", type=int, default=200,
                    help="pause between runs to limit load on shared/live databases (default 200)")
    ap.add_argument("--run-id", default=datetime.datetime.now().strftime("%Y%m%d-%H%M%S"))
    ap.add_argument("--keep-plans", action="store_true", help="store each EXPLAIN plan (large)")
    ap.add_argument("--seed", type=int, default=1)
    args = ap.parse_args()

    targets = dict(t.split("=", 1) for t in args.target)
    params = json.load(open(args.params))
    workloads = load_workloads(set(args.workload or []), bool(args.write_target))
    outdir = os.path.join(HERE, "results", args.run_id)
    os.makedirs(os.path.join(outdir, "plans"), exist_ok=True)
    random.seed(args.seed)

    json.dump(capture_env(targets), open(os.path.join(outdir, "env.json"), "w"), indent=1)
    with open(os.path.join(outdir, "results.jsonl"), "w") as results:
        for w in workloads:
            for idx, variables in enumerate(param_sets(w, params, args.samples)):
                for label, dsn in targets.items():     # interleaved A/B per parameter set
                    if w["kind"] == "write" and label not in args.write_target:
                        continue
                    try:
                        # The first execution after a parameter change is kept separately: on live systems (no restarts,
                        # no cache drops) it only shows what was NOT cached, which is meaningful for rarely used data.
                        for rep in range(args.repeats + 1):
                            if rep:
                                time.sleep(args.pause_ms / 1000)
                            stats, plan = explain(dsn, w, variables, args.timeout_ms)
                            rec = {"workload": w["name"], "target": label, "param_idx": idx, "rep": rep,
                                   "phase": "first" if rep == 0 else "warm",
                                   "params": variables, **stats}
                            results.write(json.dumps(rec) + "\n")
                            if args.keep_plans and rep == 0:
                                with open(os.path.join(outdir, "plans", f"{w['name']}-{idx}-{label}.json"), "w") as fh:
                                    json.dump(plan, fh)
                    except (PsqlError, ValueError) as exc:
                        results.write(json.dumps({"workload": w["name"], "target": label, "param_idx": idx,
                                                  "params": variables, "error": str(exc)[:300]}) + "\n")
                    results.flush()
                print(f"{w['name']} [{idx + 1}] done", flush=True)
    print(f"results: {outdir}")


if __name__ == "__main__":
    main()
