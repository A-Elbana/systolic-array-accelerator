#!/usr/bin/env python3
"""mkosvec.py - test vectors for the output rule (output_stage.v), checked by tb/tb_os_vectors.v.

usage: python3 scripts/mkosvec.py <vectors_file> [--random R]
Every (M, s) pair (255 x 32), each with the sums just around the rounding and clamp
boundaries (outputs 0.5, 1.5, 127.5, 254, 254.5, 255, 255.5) plus 0, 1 and the largest legal
sum 16 x 16 x 255 x 255; then R random (acc, M, s). Expected values from model/gold.py.
Line format (hex): acc M s expected
"""
import os, random, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "model"))
import gold
AMAX = 16 * 16 * 255 * 255
out, R = sys.argv[1], int(sys.argv[3]) if len(sys.argv) > 3 else 1000000
rng = random.Random(7)
vec = set()
for M in range(1, 256):
    for s in range(32):
        vec.update({(0, M, s), (1, M, s), (AMAX, M, s), (AMAX - 1, M, s)})
        for half2 in (1, 3, 255, 508, 509, 510, 511):          # 2 x target output
            a0 = (half2 << s) // (2 * M)
            for a in range(a0 - 2, a0 + 3):
                if 0 <= a <= AMAX:
                    vec.add((a, M, s))
for _ in range(R):
    e = rng.randint(0, 24)
    vec.add((min(AMAX, rng.randrange(1 << e) if e else 0), rng.randint(1, 255), rng.randint(0, 31)))
with open(out, "w") as f:
    for a, M, s in sorted(vec):
        f.write(f"{a:06x} {M:02x} {s:02x} {gold.rescale(a, M, s):02x}\n")
print(len(vec), "vectors ->", out)
