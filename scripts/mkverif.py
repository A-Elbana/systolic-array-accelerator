#!/usr/bin/env python3
"""mkverif.py - verification suites for the accelerator (docs/Verification and Testing.md).

usage: python3 scripts/mkverif.py <suite> <out_dir> [--seed S] [--count C] [--jobs P]
Run from the repository root. Every test is written by model/gold.py (write_test), so the
expected outputs come from the course gold model.

Unlike mkfuzz.py / mkhidden.py, M and s are chosen from the job's own sums (like the public
tests and like software picks a layer's scale): the median output lands near 128, so the
outputs spread over 0..255 and any wrong sum shows. Saturated or all-zero jobs appear only
where a suite asks for them.

Suites:
  grid     every legal (N, K): N 16..64, K 2..16 (735 jobs), shuffled into files of 8 jobs,
           in two variants: no stalls, and heavy stalls on both streams (1470 jobs)
  onehot   kernel with a single 1 at (i, j), M = 1, s = 0: the output is the image shifted
           by (i, j); every position for K = 2, 3, 7, 8, 9, 15, 16, at several N
  posimg   position-coded images (pixel value from its row and column), single-pixel
           images and edge rows/columns, for every K at several N
  leak     isolation between jobs: a K = 16 (or other) job of all-255 data, then a job with
           an all-zero kernel or image (expected all 0), then a normal job
  kpairs   every ordered pair of K classes (2, 3, 8, 9, 12, 16), alternating, under several
           stall settings, start delays and seeds
  hs       handshake grid over stall_in, stall_out and start_delay
  long     files of 64 jobs (the testbench maximum)
  rand     bulk random: --count files of 1..12 jobs (default 500)
  ovl      job boundaries of the overlapped version (bonus): tiny jobs (one output word)
           back to back, large outputs (up to 993 words, 8 x the output ring) next to
           tiny ones under heavy output stalls (the reader falls behind, the ring fills
           and wraps across a job boundary), alternating K <= 8 / K > 8, start_delay 0
"""
import argparse
import math
import os
import random
import sys
from multiprocessing import Pool

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "model"))
import gold  # noqa: E402

KINDS = ["random", "random", "random", "small", "ones", "max", "ramp"]


# ------------------------------------------------------------------ data
def data(kind, count, rng, N=None):
    if kind in ("random", "small", "ones", "max", "ramp"):
        return gold.make_data(kind, count, rng)
    if kind == "zero":
        return [0] * count
    if kind == "pos":          # image: value from row and column (N given)
        return [(r * 29 + c * 7 + 3) & 255 for r in range(N) for c in range(N)]
    if kind == "hi":           # random in 200..255 (large sums)
        return [rng.randrange(200, 256) for _ in range(count)]
    if kind == "sparse":       # mostly 0, a few random values
        return [rng.randrange(1, 256) if rng.random() < 0.08 else 0 for _ in range(count)]
    raise ValueError(kind)


def pick_scale(N, K, kernel, image, rng):
    """M and s so that the median output is near 128 (outputs spread over 0..255)."""
    sums = sorted(gold.conv_sums(N, K, kernel, image))
    med = sums[len(sums) // 2] or sums[-1]
    M = rng.randint(1, 255)
    if med == 0:
        return M, rng.randint(0, 31)
    s = round(math.log2(med * M / 128.0))
    if s < 0:                  # small sums: no shift, scale M up instead
        return max(1, min(255, round(128.0 / med))), 0
    return M, min(s, 31)


def mkjob(N, K, rng, kind_k=None, kind_i=None, M=None, s=None, kernel=None, image=None):
    kk = kind_k or rng.choice(KINDS)
    ki = kind_i or kk
    kernel = kernel if kernel is not None else data(kk, K * K, rng)
    image = image if image is not None else data(ki, N * N, rng, N)
    if M is None or s is None:
        M2, s2 = pick_scale(N, K, kernel, image, rng)
        M = M if M is not None else M2
        s = s if s is not None else s2
    return dict(N=N, K=K, M=M, s=s, kernel=kernel, image=image)


def rand_n(K, rng):
    return rng.randint(max(16, K), 64)


# ------------------------------------------------------------------ stall settings
HEAVY = dict(stall_in=(50, 7), stall_out=(60, 9), start_delay=3)
STALLS = [dict(), dict(stall_in=(30, 4), stall_out=(50, 8)), HEAVY,
          dict(stall_in=(90, 30), stall_out=(95, 40), start_delay=7),
          dict(stall_out=(98, 60)), dict(stall_in=(95, 60), start_delay=50)]


# ------------------------------------------------------------------ suites (lists of tasks)
def suite_grid(seed):
    pairs = [(n, k) for n in range(16, 65) for k in range(2, 17)]
    tasks = []
    for variant, st in (("ns", dict()), ("st", HEAVY)):
        rng = random.Random(seed * 10 + len(variant) + (variant == "st"))
        order = pairs[:]
        rng.shuffle(order)
        for f in range(0, len(order), 8):
            tasks.append((f"grid_{variant}_{f // 8:03d}", order[f:f + 8], st,
                          rng.randint(1, 10**6), "grid"))
    return tasks


def build_grid(chunk, rng):
    jobs = []
    for i, (n, k) in enumerate(chunk):
        kind = ["random", "random", "ramp", "small", "pos", "hi", "sparse", "random"][i % 8]
        if kind == "pos":
            jobs.append(mkjob(n, k, rng, "random", "pos"))
        else:
            jobs.append(mkjob(n, k, rng, kind))
    return jobs


def suite_onehot(seed):
    tasks = []
    ns = [16, 17, 18, 19, 23, 31, 40, 45, 63, 64]
    for K in (2, 3, 7, 8, 9, 15, 16):
        pos = [(i, j) for i in range(K) for j in range(K)]
        for f in range(0, len(pos), 8):
            st = STALLS[(f // 8) % 3]
            tasks.append((f"onehot_K{K}_{f // 8:02d}", (K, pos[f:f + 8], ns), st,
                          seed + K * 100 + f, "onehot"))
    return tasks


def build_onehot(arg, rng):
    K, pos, ns = arg
    jobs = []
    for (i, j) in pos:
        N = max(K, rng.choice(ns))
        kernel = [0] * (K * K)
        kernel[i * K + j] = 1
        jobs.append(mkjob(N, K, rng, kernel=kernel, image=data("random", N * N, rng), M=1, s=0))
    return jobs


def suite_posimg(seed):
    tasks = []
    for K in range(2, 17):
        st = STALLS[K % 3]
        tasks.append((f"posimg_K{K:02d}", K, st, seed + K, "posimg"))
    return tasks


def build_posimg(K, rng):
    jobs = []
    for N in sorted({max(16, K), K + 15, 33, 64}):
        jobs.append(mkjob(N, K, rng, "random", "pos"))
        # single bright pixel at a corner / edge / middle, random kernel
        for (r, c) in ((0, 0), (N - 1, N - 1), (0, N - 1), (N // 2, 0), (N // 2, N // 2)):
            img = [0] * (N * N)
            img[r * N + c] = 255
            jobs.append(mkjob(N, K, rng, kernel=data("random", K * K, rng), image=img,
                              M=1, s=8))           # out = round(255 * w / 256): about w
        # first and last row / column bright
        img = [255 if (r in (0, N - 1) or c in (0, N - 1)) else 0
               for r in range(N) for c in range(N)]
        jobs.append(mkjob(N, K, rng, "random", image=img))
    return jobs


def suite_leak(seed):
    tasks = []
    i = 0
    for K1 in (16, 12, 9, 8, 3):
        for K2 in (2, 3, 8, 9, 16):
            for zero in ("kernel", "image"):
                st = STALLS[i % len(STALLS)]
                tasks.append((f"leak_{K1}_{K2}_{zero[0]}", (K1, K2, zero), st, seed + i, "leak"))
                i += 1
    return tasks


def build_leak(arg, rng):
    K1, K2, zero = arg
    N1, N2 = rand_n(K1, rng), rand_n(K2, rng)
    big = mkjob(N1, K1, rng, "max", M=255, s=0)                       # all 255
    if zero == "kernel":
        z = mkjob(N2, K2, rng, kernel=[0] * (K2 * K2), image=data("max", N2 * N2, rng),
                  M=255, s=0)
    else:
        z = mkjob(N2, K2, rng, kernel=data("max", K2 * K2, rng), image=[0] * (N2 * N2),
                  M=255, s=0)
    tail = mkjob(rand_n(K2, rng), K2, rng, "random")
    big2 = mkjob(N1, K1, rng, "hi")
    z2 = mkjob(N2, K2, rng, kernel=[0] * (K2 * K2), image=data("hi", N2 * N2, rng),
               M=255, s=0)
    return [big, z, tail, big2, z2]


def suite_kpairs(seed):
    ks = (2, 3, 8, 9, 12, 16)
    tasks = []
    i = 0
    for K1 in ks:
        for K2 in ks:
            for v in range(4):
                tasks.append((f"kp_{K1:02d}_{K2:02d}_{v}", (K1, K2), STALLS[(i + v) % len(STALLS)],
                              seed + 13 * i + v, "kpairs"))
            i += 1
    return tasks


def build_kpairs(arg, rng):
    K1, K2 = arg
    return [mkjob(rand_n(K, rng), K, rng) for K in (K1, K2, K1, K2)]


def suite_hs(seed):
    ins = [(0, 1), (10, 1), (10, 64), (50, 2), (50, 7), (90, 1), (90, 64), (99, 7), (99, 300)]
    outs = [(0, 1), (10, 1), (10, 64), (50, 2), (50, 7), (90, 1), (90, 64), (99, 7), (99, 300)]
    delays = [0, 1, 2, 3, 50, 3000]
    tasks = []
    i = 0
    for si in ins:
        for so in outs:
            if si == (0, 1) and so == (0, 1):
                continue
            st = dict(stall_in=si, stall_out=so, start_delay=delays[i % len(delays)])
            tasks.append((f"hs_{si[0]}_{si[1]}__{so[0]}_{so[1]}", None, st, seed + i, "hs"))
            i += 1
    return tasks


def build_hs(arg, rng):
    # small enough that 99 % stalls stay short in cycles; one K > 8 and one K <= 8
    return [mkjob(rng.randint(16, 28), rng.choice((9, 12, 16)), rng),
            mkjob(rng.randint(16, 28), rng.choice((2, 3, 5, 8)), rng),
            mkjob(rng.randint(16, 24), 16, rng)]


def suite_long(seed):
    return [(f"long64_{v}", None, STALLS[v % len(STALLS)], seed + v, "long") for v in range(6)]


def build_long(arg, rng):
    jobs = []
    for _ in range(64):
        K = rng.choice(list(range(2, 17)))
        jobs.append(mkjob(rng.randint(max(16, K), 40), K, rng))
    return jobs


def suite_rand(seed, count):
    tasks = []
    for i in range(count):
        r = random.Random(seed * 1000003 + i)
        st = dict(stall_in=(r.choice([0, 0, 10, 30, 60, 90, 99]), r.choice([1, 2, 4, 9, 30])),
                  stall_out=(r.choice([0, 0, 10, 30, 60, 90, 98]), r.choice([1, 2, 5, 12, 40])),
                  start_delay=r.choice([0, 0, 1, 2, 5, 40]))
        tasks.append((f"rand_{seed}_{i:05d}", None, st, seed * 1000003 + i, "rand"))
    return tasks


def build_rand(arg, rng):
    jobs = []
    for _ in range(rng.randint(1, 12)):
        K = rng.choice(list(range(2, 17)) + [9, 12, 16, 16])
        N = rand_n(K, rng)
        kind = rng.choice(KINDS + ["pos", "hi", "sparse"])
        if kind == "pos":
            j = mkjob(N, K, rng, "random", "pos")
        else:
            j = mkjob(N, K, rng, kind)
        if rng.random() < 0.12:          # some raw random scales (saturating), as the TA may
            j["M"], j["s"] = rng.randint(1, 255), rng.randint(0, 31)
        jobs.append(j)
    return jobs


# Job shapes of the ovl suite: (N, K)
OVL_TINY  = [(16, 16), (16, 15), (17, 16), (16, 14)]          # O = 1..3: one or two words
OVL_BIG   = [(64, 2), (64, 3), (63, 8), (64, 9), (60, 16)]    # 993 .. 507 words
OVL_MID   = [(24, 5), (30, 12), (40, 3), (33, 9)]
OVL_STALL = [dict(), dict(stall_out=(95, 40)), dict(stall_out=(98, 60)),
             dict(stall_in=(50, 7), stall_out=(60, 9)), dict(stall_in=(95, 60)),
             dict(stall_in=(30, 4), stall_out=(90, 30))]


def suite_ovl(seed):
    tasks = []
    pats = ["tiny64", "big_tiny", "tiny_big", "alt", "mix"]
    i = 0
    for pat in pats:
        for v, st in enumerate(OVL_STALL):
            if pat == "tiny64" and v >= 3:
                continue                    # 64 tiny jobs under three settings is enough
            st = dict(st, start_delay=0 if v % 2 == 0 else 1)
            tasks.append((f"ovl_{pat}_{v}", pat, st, seed + 31 * i, "ovl"))
            i += 1
    return tasks


def build_ovl(pat, rng):
    def job(shape):
        N, K = shape
        return mkjob(N, K, rng)
    if pat == "tiny64":
        return [job(rng.choice(OVL_TINY)) for _ in range(64)]
    if pat == "big_tiny":
        return [job(x) for b in rng.sample(OVL_BIG, 3) for x in (b, rng.choice(OVL_TINY),
                                                             rng.choice(OVL_TINY))]
    if pat == "tiny_big":
        return [job(x) for b in rng.sample(OVL_BIG, 3) for x in (rng.choice(OVL_TINY), b)]
    if pat == "alt":
        return [job(rng.choice(OVL_BIG + OVL_MID) if n % 2 else rng.choice(OVL_TINY + OVL_MID))
                for n in range(12)]
    return [job(rng.choice(OVL_TINY + OVL_BIG + OVL_MID)) for _ in range(16)]


BUILD = dict(grid=build_grid, onehot=build_onehot, posimg=build_posimg, leak=build_leak,
             kpairs=build_kpairs, hs=build_hs, long=build_long, rand=build_rand, ovl=build_ovl)

OUT = None


def run_task(t):
    name, arg, st, seed, kind = t
    rng = random.Random(seed)
    jobs = BUILD[kind](arg, rng)
    gold.write_test(os.path.join(OUT, name), jobs,
                    stall_in=st.get("stall_in", (0, 1)), stall_out=st.get("stall_out", (0, 1)),
                    start_delay=st.get("start_delay", 0), seed=seed % 100000 + 1)
    return len(jobs)


def main():
    global OUT
    ap = argparse.ArgumentParser()
    ap.add_argument("suite", choices=sorted(BUILD))
    ap.add_argument("out")
    ap.add_argument("--seed", type=int, default=2026)
    ap.add_argument("--count", type=int, default=500)
    ap.add_argument("--jobs", type=int, default=12)
    a = ap.parse_args()
    OUT = a.out
    os.makedirs(OUT, exist_ok=True)
    if a.suite == "rand":
        tasks = suite_rand(a.seed, a.count)
    else:
        tasks = dict(grid=suite_grid, onehot=suite_onehot, posimg=suite_posimg, leak=suite_leak,
                     kpairs=suite_kpairs, hs=suite_hs, long=suite_long,
                     ovl=suite_ovl)[a.suite](a.seed)
    with Pool(a.jobs) as p:
        n = sum(p.map(run_task, tasks, chunksize=1))
    print(f"{a.suite}: {len(tasks)} files, {n} jobs -> {OUT}")


if __name__ == "__main__":
    main()
