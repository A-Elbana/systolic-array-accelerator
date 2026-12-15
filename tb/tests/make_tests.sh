#!/usr/bin/env bash
# make_tests.sh - writes our own tests (tb/tests/t_*.in / .exp) with the gold model.
# Run from anywhere; then: scripts/run_tests.sh tb/tests
set -euo pipefail
cd "$(dirname "$0")/../.."
g() { python3 model/gold.py make "$@"; }
T=tb/tests

# Every K at N = 64, M and s varied.
args=(); for k in $(seq 2 16); do args+=(--job "N=64,K=$k,M=$((16 * k - 1)),s=$((k + 4)),seed=$k"); done
g $T/t_sweep_k "${args[@]}"

# Every third N at K = 3, plus N = 63, 64.
args=(); for n in $(seq 16 3 61) 63 64; do args+=(--job "N=$n,K=3,M=$((n * 3 % 255 + 1)),s=$((n % 12)),seed=$n"); done
g $T/t_sweep_n "${args[@]}"

# Odd K*K and N*N (padding bytes in the last kernel / image word).
g $T/t_odd --job N=17,K=3,M=200,s=12 --job N=19,K=5,M=99,s=14 --job N=31,K=7,M=250,s=17 \
    --job N=23,K=16,M=180,s=22 --job N=45,K=13,M=77,s=21 --job N=63,K=2,M=255,s=9 \
    --job N=16,K=15,M=31,s=20 --job N=33,K=4,M=140,s=15

# Extreme values: clamp to 255, round to 0/1, exact halves.
g $T/t_extremes --job N=64,K=16,M=255,s=0,data=max --job N=64,K=16,M=1,s=31,data=max \
    --job N=16,K=2,M=255,s=0,data=max --job N=20,K=4,M=128,s=1,data=ones \
    --job N=16,K=16,M=1,s=0,data=ones --job N=18,K=3,M=1,s=1,data=ones

# Heavy stalls on both streams and a start delay.
g $T/t_stall_heavy --job N=24,K=5,M=172,s=19 --job N=64,K=16,M=138,s=22 --job N=17,K=3,M=90,s=11 \
    --stall-in 50,20 --stall-out 90,50 --start-delay 5 --seed 3

# Back-to-back jobs alternating large and small K (rows left in the accumulators by a
# large-K job must not leak into the next job).
g $T/t_b2b --job N=64,K=16,M=100,s=20 --job N=16,K=2,M=60,s=10 --job N=40,K=13,M=210,s=21 \
    --job N=18,K=3,M=33,s=9 --job N=64,K=15,M=160,s=22 --job N=20,K=2,M=8,s=6 \
    --job N=37,K=9,M=120,s=18 --job N=16,K=16,M=250,s=24 --job N=21,K=4,M=45,s=13 \
    --job N=64,K=2,M=200,s=10 --stall-out 30,8 --seed 5

# Every last-group size and every packer remainder at the end of a job.
g $T/t_last_flush --job N=16,K=2,M=50,s=8 --job N=17,K=2,M=50,s=8 --job N=18,K=2,M=50,s=8 \
    --job N=19,K=2,M=50,s=8 --job N=20,K=2,M=50,s=8 --job N=21,K=2,M=50,s=8 \
    --job N=22,K=2,M=50,s=8 --job N=23,K=2,M=50,s=8 --stall-out 40,3 --seed 9

# Thinned N x K cross product: every K with three N each (a small N = max(16, K + 14),
# a middle N and a large N), so no (N, K) region is covered only by the K = 3 / N = 64 sweeps.
args=()
for k in $(seq 2 16); do
    for n in $((k + 14 > 16 ? k + 14 : 16)) $((16 + (k * 11) % 49)) $((64 - (k * 5) % 30)); do
        args+=(--job "N=$n,K=$k,M=$(((n * k * 7) % 255 + 1)),s=$(((n + k) % 24)),seed=$((n * 17 + k))")
    done
done
g $T/t_cross "${args[@]}" --stall-out 20,4 --seed 11
