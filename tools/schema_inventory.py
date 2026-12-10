#!/usr/bin/env python3
"""Summarise the partitioning in a `pg_dump --schema-only` file as markdown.

    tools/schema_inventory.py schema-export/<dump>.sql > docs/partition-scheme.generated.md

Reports per partitioned table: key, partition count, width, covered range, default partition,
primary key / unique constraints on the parent, indexes on the parent, plus triggers and
non-public objects.  Works on the text of the dump only (no database needed).
"""
import collections
import re
import sys


def main(path):
    text = open(path, encoding="utf-8").read()
    lines = text.split("\n")

    parents = {}
    for i, line in enumerate(lines):
        m = re.match(r"PARTITION BY (\w+) \((.*)\);", line)
        if m:
            j = i
            while not lines[j].startswith("CREATE TABLE"):
                j -= 1
            parents[lines[j].split()[2]] = (m.group(1).lower(), m.group(2))

    attached = collections.defaultdict(list)
    default = {}
    for m in re.finditer(r"ALTER TABLE ONLY (\S+) ATTACH PARTITION (\S+) "
                         r"(DEFAULT|FOR VALUES FROM \('?(\d+)'?\) TO \('?(\d+)'?\));", text):
        parent, child, _, lo, hi = m.groups()
        if lo is None:
            default[parent] = child
        else:
            attached[parent].append((int(lo), int(hi)))

    constraints = collections.defaultdict(list)
    for m in re.finditer(r"ALTER TABLE ONLY (\S+)\n\s+ADD CONSTRAINT (\S+) (PRIMARY KEY|UNIQUE) \((.*?)\);", text):
        if m.group(1) in parents:
            constraints[m.group(1)].append(f"{m.group(3).lower()} ({m.group(4)})")

    indexes = collections.defaultdict(list)
    for m in re.finditer(r"^CREATE (UNIQUE )?INDEX (\S+) ON ONLY (\S+) USING (\w+) \((.*?)\)(.*);$", text, re.M):
        indexes[m.group(3)].append(f"{m.group(2)} {m.group(4)}({m.group(5)}){m.group(6)}")

    print("| table | partition key | partitions | width | covered range | default part. | parent constraints |")
    print("|---|---|---:|---|---|---|---|")
    for name in sorted(parents):
        rng = sorted(attached.get(name, []))
        widths = collections.Counter(hi - lo for lo, hi in rng)
        w = ", ".join(f"{k}x{v}" for k, v in widths.most_common(3))
        cover = f"[{rng[0][0]}, {rng[-1][1]})" if rng else "-"
        contiguous = all(rng[i][1] == rng[i + 1][0] for i in range(len(rng) - 1))
        print(f"| {name} | {parents[name][0]} ({parents[name][1]}) | {len(rng)} | {w} | {cover}"
              f"{'' if contiguous else ' GAPS'} | {'yes' if name in default else 'NO'} | "
              f"{'; '.join(constraints.get(name, [])) or '-'} |")

    print("\n## Indexes on partitioned parents\n")
    for name in sorted(parents):
        print(f"**{name}**\n")
        for ix in sorted(indexes.get(name, [])):
            print(f"- `{ix}`")
        print()

    print("## Triggers on partitioned tables\n")
    for m in re.finditer(r"^CREATE TRIGGER (\S+) (.*?) ON (\S+) FOR EACH (ROW|STATEMENT) EXECUTE FUNCTION (\S+);", text, re.M):
        if m.group(3) not in parents:
            continue
        print(f"- `{m.group(1)}` {m.group(2)} on `{m.group(3)}` -> `{m.group(5)}`")

    print("\n## Other objects\n")
    print("- analytics range tables: " + ", ".join(sorted(set(re.findall(r"^CREATE TABLE (analytics\.\w+_ranges)", text, re.M)))))


if __name__ == "__main__":
    main(sys.argv[1])
