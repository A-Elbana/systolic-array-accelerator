#!/usr/bin/env python3
"""mkhidden.py - guesses at the hidden tests: boundaries, extremes, job sequences, handshakes, public-like.

usage: python3 scripts/mkhidden.py <out_dir>      (run from the repository root; needs model/gold.py)
Writes <out_dir>/c1_*, c2_*, c3_*, c4_*, c5_* test files (.in/.exp). Category 6 (fuzz) is mkfuzz.py.
"""
import random, subprocess, sys, os

OUT = sys.argv[1]
os.makedirs(OUT, exist_ok=True)
count = {}


def make(name, jobs, si=(0, 1), so=(0, 1), delay=0, seed=1):
    cmd = ["python3", "model/gold.py", "make", f"{OUT}/{name}"]
    for j in jobs:
        cmd += ["--job", j]
    cmd += ["--stall-in", f"{si[0]},{si[1]}", "--stall-out", f"{so[0]},{so[1]}",
            "--start-delay", str(delay), "--seed", str(seed)]
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL)
    cat = name[:2]
    count[cat] = count.get(cat, 0) + 1


def job(n, k, m, s, data="random", seed=None):
    t = f"N={n},K={k},M={m},s={s}"
    if data != "random":
        t += f",data={data}"
    if seed is not None:
        t += f",seed={seed}"
    return t


r = random.Random(2026)
kinds = ["random", "random", "random", "small", "ones", "max", "ramp"]


def rj(n=None, k=None, kind=None):
    k = k or r.choice(list(range(2, 17)))
    n = n or r.randint(max(16, k), 64)
    return job(n, k, r.randint(1, 255), r.randint(0, 24), kind or r.choice(kinds), r.randint(1, 10**6))


# ---- 1. size boundaries -------------------------------------------------------------------
for n in (16, 64):
    for stall in ((0, 1), (30, 6)):
        make(f"c1_nk_N{n}_st{stall[0]}", [rj(n, k) for k in (2, 3, 8, 9, 15, 16)], so=stall, si=stall, seed=n)
for n in range(16, 21):
    ks = [k for k in range(9, 17) if k <= n]
    make(f"c1_ok_N{n}", [rj(n, k) for k in ks], so=(25, 5), seed=n)
make("c1_k_eq_n_minus", [rj(16, 16), rj(17, 16), rj(19, 16), rj(16, 15), rj(17, 15), rj(18, 15), rj(16, 14), rj(19, 14)], so=(20, 3))
for part, ns in enumerate((range(16, 33), range(33, 49), range(49, 65))):
    ks = list(range(2, 17))
    make(f"c1_everyN_{part}", [rj(n, ks[(n * 7) % 15]) for n in ns], seed=100 + part)
    make(f"c1_everyN_{part}s", [rj(n, ks[(n * 5 + 3) % 15]) for n in ns], si=(35, 8), so=(55, 12), seed=200 + part)
for variant in range(2):
    make(f"c1_everyK_N64_{variant}", [rj(64, k) for k in range(2, 17)],
         si=(0, 1) if variant == 0 else (30, 10), so=(0, 1) if variant == 0 else (60, 20), seed=300 + variant)

# ---- 2. arithmetic extremes ---------------------------------------------------------------
make("c2_max_k16", [job(64, 16, 255, 0, "max"), job(64, 16, 1, 31, "max"), job(64, 16, 255, 31, "max"),
                    job(64, 16, 128, 24, "max"), job(64, 16, 255, 8, "max"), job(64, 16, 127, 16, "max")])
make("c2_max_all_k", [job(64, k, 255, 0, "max") for k in range(2, 17)] + [job(16, k, 255, 8, "max") for k in range(2, 17)])
make("c2_clamp_zero", [job(20, 3, 255, 0, "random"), job(20, 3, 1, 31, "random"), job(20, 3, 255, 31, "random"),
                       job(30, 16, 255, 0, "ramp"), job(30, 16, 1, 31, "ramp"), job(17, 2, 255, 31, "max")])
# ties: data=ones gives acc = K*K; choose (M, s) with acc * M = 2^(s-1) (mod 2^s)
ties = []
for k in range(2, 17):
    acc = k * k
    found = []
    for s in range(1, 25):
        for m in range(1, 256):
            if (acc * m) % (1 << s) == (1 << (s - 1)):
                found.append((m, s))
    for m, s in (found[0], found[len(found) // 2], found[-1]):
        ties.append(job(max(16, k), k, m, s, "ones", 1))
make("c2_ties_ones", ties)
make("c2_ties_ones_st", ties[::-1], si=(40, 6), so=(40, 6), seed=5)
make("c2_small_ones", [rj(n, k, kd) for n, k, kd in
                       [(64, 16, "small"), (64, 16, "ones"), (33, 7, "small"), (40, 8, "ones"), (16, 2, "small"),
                        (50, 11, "ones"), (64, 3, "small"), (21, 5, "ones"), (64, 9, "small"), (45, 12, "ones")]])
make("c2_ramp", [rj(n, k, "ramp") for n, k in [(64, 16), (16, 16), (40, 9), (30, 5), (64, 2), (24, 13)]])

# ---- 3. job sequences ---------------------------------------------------------------------
for i in range(3):
    make(f"c3_long{i}", [rj() for _ in range(r.randint(40, 60))], si=(20 * i, 4), so=(25 * i, 6), seed=400 + i)
make("c3_repeat", [job(64, 16, 138, 22, "random", 7)] * 4 + [job(16, 2, 9, 1, "ones", 3)] * 6 + [job(40, 9, 77, 18, "random", 9)] * 4,
     so=(30, 5))
make("c3_extreme_order", [job(64, 16, 138, 22, "random", 1), job(16, 2, 9, 1, "small", 2)] * 3
     + [job(16, 2, 9, 1, "small", 2), job(64, 16, 138, 22, "random", 1)] * 3, so=(20, 4))
make("c3_alt_k", [rj(r.randint(20, 64), (8, 9, 2, 16, 7, 10, 3, 13)[i % 8]) for i in range(40)], si=(15, 4), so=(35, 7), seed=21)
make("c3_keqn_after_16", [job(64, 16, 100, 20), job(16, 16, 60, 18), job(64, 16, 100, 20), job(16, 15, 60, 18),
                          job(17, 16, 11, 14), job(64, 16, 200, 22), job(16, 16, 255, 0, "max")] * 2, so=(30, 6))

# ---- 4. handshake grid --------------------------------------------------------------------
for pi in (0, 50, 90, 98):
    for pl in (1, 10, 60):
        for po, ol in ((0, 1), (50, 10), (98, 60)):
            if pi == 0 and po == 0:
                continue
            make(f"c4_in{pi}_{pl}_out{po}_{ol}", [rj(24, 5), rj(40, 16), rj(16, 9), rj(32, 3)],
                 si=(pi, pl), so=(po, ol), delay=(pi + po) % 7, seed=pi + pl + po + ol)
for d in (0, 1, 50, 500, 2000):
    make(f"c4_delay{d}", [rj(20, 4), rj(18, 16), rj(16, 2)], so=(40, 12), delay=d, seed=d)
make("c4_out_stall_end", [rj(64, 3), rj(64, 16), rj(30, 5)], so=(99, 60), seed=77)

# ---- 5. public-test style: same parameters, new data and stall seeds ---------------------------
pub = {"p1": [(16, 3, 1, 0)], "p2": [(20, 4, 139, 18)], "p3": [(32, 13, 193, 22)],
       "p4": [(16, 2, 176, 16), (40, 7, 155, 20), (16, 3, 1, 0)], "p5": [(24, 5, 172, 19)],
       "p6": [(64, 3, 129, 17), (64, 16, 138, 22)]}
pst = {"p5": ((30, 4), (50, 8))}
for name, js in pub.items():
    for v in range(10):
        si, so = pst.get(name, ((0, 1), (0, 1)))
        make(f"c5_{name}_v{v}", [job(n, k, m, s, "random", 1000 * v + 17 * i + 1) for i, (n, k, m, s) in enumerate(js)],
             si=si, so=so, seed=v + 2)
print("written:", count)
