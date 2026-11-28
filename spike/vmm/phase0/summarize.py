#!/usr/bin/env python3
"""Summarise a phase 0 result file: summarize.py phase0-*.jsonl  (min / median / max over the repetitions)."""
import json, statistics, sys
from collections import defaultdict

rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
def mmm(xs, nd=2):
    xs = [x for x in xs if x is not None]
    if not xs: return "-"
    if len(xs) == 1: return f"{xs[0]:.{nd}f}"
    return f"{statistics.median(xs):.{nd}f} ({min(xs):.{nd}f}–{max(xs):.{nd}f})"
def g(d, *ks):
    for k in ks:
        d = d.get(k) if isinstance(d, dict) else None
        if d is None: return None
    return d

groups = defaultdict(list)
for r in rows:
    if "vm_stat" in r or "error" in r: continue
    groups[(r["label"], r["case"], r.get("gib"), r.get("touch_mb"), r.get("rw"))].append(r)

def table(title, pred, cols):
    keys = [k for k in groups if pred(k)]
    if not keys: return
    print(f"\n### {title}\n")
    print("| case | GiB | touch MB | rw | n | " + " | ".join(c[0] for c in cols) + " |")
    print("|---|---|---|---|---|" + "---|" * len(cols))
    for k in keys:
        rs = groups[k]
        print(f"| {k[0] if k[0].startswith(("reclaim","forkn")) else ""} {k[1]} | {k[2]} | {k[3]} | {k[4]} | {len(rs)} | " + " | ".join(mmm([c[1](r) for r in rs], c[2] if len(c) > 2 else 2) for c in cols) + " |")

T = lambda *ks: (lambda r: g(r, *ks))
table("Map cost and first touch (matrix)", lambda k: k[0] == "matrix", [
    ("mmap ms", T("mmap_ms"), 3), ("hv_vm_map ms", T("hv_vm_map_ms"), 3), ("clone ms", T("t_clone_ms"), 2),
    ("in cache % before", T("incore_before_pct"), 0),
    ("touch1 ms", T("touch1", "ms"), 1), ("touch1 µs/page", T("touch1", "us_per_page"), 2),
    ("touch2 µs/page", T("touch2", "us_per_page"), 3), ("touch3 µs/page", T("touch2b", "us_per_page"), 3),
    ("footprint MB", T("fp_touch1", "footprint_mb"), 0), ("resident MB", T("fp_touch1", "resident_mb"), 0)])
table("A clone nobody has read (page cache is per file, not per extent)", lambda k: k[0] == "coldclone", [
    ("in cache % before", T("incore_before_pct"), 0), ("touch1 ms", T("touch1", "ms"), 1), ("touch1 µs/page", T("touch1", "us_per_page"), 2)])
table("Write-protect dirty tracking (hv_vm_protect + fault exits)", lambda k: k[0] == "wp", [
    ("protect all ms", T("wp_protect_all_ms"), 3), ("touch1 ms", T("touch1", "ms"), 1), ("touch1 µs/page", T("touch1", "us_per_page"), 2),
    ("exits", T("touch1", "exits"), 0), ("re-arm ms", T("wp_rearm_ms"), 3),
    ("re-armed write µs/page", T("touch3_rearmed_write", "us_per_page"), 2),
    ("dirty MB", T("dirty_write", "mb"), 0), ("write dirty ms", T("dirty_write", "write_ms"), 1), ("fsync ms", T("dirty_write", "fsync_ms"), 1)])
table("Persist: msync on MAP_SHARED of a clone", lambda k: k[0] == "msync", [
    ("touch1 µs/page", T("touch1", "us_per_page"), 2), ("msync ms", T("msync", "ms"), 1), ("fsync ms", T("msync", "fsync_ms"), 1)])
table("Persist: write all RAM (anonymous, 512 MB dirtied)", lambda k: k[0] == "writeall", [
    ("write ms", T("writeall", "write_ms"), 1), ("fsync ms", T("writeall", "fsync_ms"), 1),
    ("footprint after MB", T("fp_after_writeall", "footprint_mb"), 0)])
table("Giving memory back (512 MB written first)", lambda k: k[0].startswith("reclaim"), [
    ("how", lambda r: None), ("call ms", T("reclaim", "ms"), 2),
    ("footprint before MB", T("fp_touch1", "footprint_mb"), 0), ("footprint after MB", T("fp_after_reclaim", "footprint_mb"), 0),
    ("resident after MB", T("fp_after_reclaim", "resident_mb"), 0), ("reusable MB", T("fp_after_reclaim", "reusable_mb"), 0),
    ("sum read back", T("touch_after_reclaim_read", "sum"), 0),
    ("re-read µs/page", T("touch_after_reclaim_read", "us_per_page"), 2),
    ("re-write µs/page", T("touch_after_reclaim_write", "us_per_page"), 2),
    ("footprint after re-write MB", T("fp_after_rewrite", "footprint_mb"), 0)])
table("Host prefault, then guest touch (stage-2 only)", lambda k: k[0] == "prefault", [
    ("host prefault µs/page", T("host_prefault_us_per_page"), 2), ("guest touch1 µs/page", T("touch1", "us_per_page"), 2),
    ("guest touch2 µs/page", T("touch2", "us_per_page"), 3)])
table("One memory file, 4 processes at once (512 MB read each)", lambda k: k[0].startswith("forkn"), [
    ("in cache % before", T("incore_before_pct"), 0), ("touch1 ms", T("touch1", "ms"), 1), ("touch1 µs/page", T("touch1", "us_per_page"), 2),
    ("footprint MB", T("fp_after_hold", "footprint_mb"), 1), ("resident MB", T("fp_after_hold", "resident_mb"), 0)])
