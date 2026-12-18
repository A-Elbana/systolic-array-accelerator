#!/usr/bin/env python3
"""mkfuzz.py - random job sequences (stalls, back-to-back jobs, mixed K) for the accelerator.

usage: scripts/mkfuzz.py <out_dir> <n_files> <seed0> [index,index,...]
Writes <out_dir>/f<NNN>.in/.exp with model/gold.py (file i uses seed0 + i). With an index list only
those files are written (same names, so they are reproducible). Each file has 6..12 jobs,
K in {2,3,5,8,9..16} (K > 8 weighted), N from K to 64, input stalls 0..95 %, output stalls 0..98 %,
a start delay of 0..6. Run from the repository root. The committed .in/.exp are the tests;
this script only documents how they were made.
"""
import random, subprocess, sys
out, n_files, seed0 = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
only = {int(x) for x in sys.argv[4].split(",")} if len(sys.argv) > 4 else None
for i in range(n_files):
    r = random.Random(seed0 + i)
    jobs = []
    for j in range(r.randint(6, 12)):
        k = r.choice([9, 10, 11, 12, 13, 14, 15, 16, 16, 16, 2, 3, 5, 8])
        hi = max(16, min(64, k + r.choice([0, 1, 3, 8, 20, 48])))
        n = r.randint(max(16, k), hi)
        jobs += ["--job", f"N={n},K={k},M={r.randint(1,255)},s={r.randint(0,24)},seed={r.randint(1,10**6)}"]
    si = f"{r.choice([0,0,10,40,80,95])},{r.choice([1,3,9,30])}"
    so = f"{r.choice([0,10,40,80,95,98])},{r.choice([1,3,9,30,60])}"
    start_delay, seed = str(r.randint(0, 6)), str(r.randint(1, 10**6))
    if only is not None and i not in only:
        continue
    subprocess.run(["python3", "model/gold.py", "make", f"{out}/f{i:03d}", *jobs, "--stall-in", si,
                    "--stall-out", so, "--start-delay", start_delay, "--seed", seed],
                   check=True, stdout=subprocess.DEVNULL)
