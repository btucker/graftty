"""Medians of several trial runs as a Markdown table: table.py FILE..."""
import json, re, statistics, sys
runs = {}
for name in sys.argv[1:]:
    for line in open(name):
        m = re.search(r"RESULT (\S+ \S+) (\{.*\})", line)
        if m:
            r = json.loads(m[2]); runs.setdefault(r["phase"], {}).setdefault(m[1], []).append(r)
keys = sorted({k for p in runs.values() for k in p})
print("| phase | " + " | ".join(keys) + " |\n|---|" + "---|" * len(keys))
for phase, by in runs.items():
    cells = []
    for k in keys:
        rs = by.get(k, [])
        if not rs: cells.append("-"); continue
        cell = f'{statistics.median(r["stallCPU"] for r in rs):.0f} ({max(r["stallCPU"] for r in rs):.0f}) ms, {max(r["rowsKept"] for r in rs)} rows'
        for field, label in (("movement", "moved"), ("endGap", "gap"), ("redrawsPerUpdate", "redraws")):
            v = [r[field] for r in rs if r.get(field) is not None]
            if v: cell += f", {label} {max(v):.1f}"
        v = [r["stepsSeen"] for r in rs if r.get("stepsSeen") is not None]
        if v: cell += f" of {min(v)} steps"
        cells.append(cell)
    print(f"| {phase} | " + " | ".join(cells) + " |")
