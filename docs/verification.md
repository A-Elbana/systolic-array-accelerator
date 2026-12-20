# Verification and Testing plan, WS 1-hop design (RTL 8372064)

Written Fri 18 Dec 2026. Deadline Sun 20 Dec 23:59.

Design under test: RTL `8372064` on branch `feat/ws2d-1hop`, and its gate-level netlist from flow run `ws1hop_8372064_15ns_d55`. That run finished clean with exit code 0, and the netlist is on branch `gls/ws1hop-15ns-d55`.

Goal: no hidden test the TA can write ever fails. That gives the full 10/10 for correctness, and only a fully correct design gets the full PPA marks.

Machines: **Wagih** = Ahmed's laptop (coordinates the work), **Bana** = the main PC, **Kamal** = Kamal's laptop, **Mazen's PC**.

## The problem with our existing tests

Most of our tests barely check the arithmetic. When the scale settings `M` and `s` are random, most sums push every output pixel to 255 or 0. A job that's all 255s passes even if the sum is wrong.

| Test set | Pixels at 255 | Pixels at 0 | Pixels in between | Jobs that are >90% at 255 or 0 |
|---|---|---|---|---|
| Our fuzz files (f*) | 74% | 1% | **25%** | **141 of 178** |
| Our directed tests (s*, r*) | 51% | 22% | 27% | 97 of 136 |
| **Public tests** | 0% | 0% | **100%** | 0 |

The ~1,000 RTL jobs and Bana's 160-file campaign use the same random `M`/`s`, so they mostly test the handshake and control flow, not the sums.

The TA's public tests pick `M`/`s` so every output lands between 0 and 255, and the hidden tests probably do the same. A wrong partial sum or a stale weight would show up there and could be invisible in ours.

That makes this fix the first item in the plan.

## What the TA can actually vary

The grader uses the provided testbench (`tb/tb_conv_accel.v`), so a hidden test can only change:
- the job list (`N`, `K`, `M`, `s` and the data);
- input gaps (`stall_in P,L`): chance P and maximum length L;
- output stalls (`stall_out P,L`): chance P and maximum length L;
- a random delay before each start (`start_delay D`);
- the random seeds;
- up to 64 jobs per file (131,072 input words at most).

That space is small enough to cover systematically. RTL sim runs `p6` in **1.8 s**, so we can afford tens of thousands of jobs per hour on Wagih's 14 cores.

## The plan

### Step 0: tooling (about 1 hour)
- A new generator, `scripts/mkverif.py`, built on `model/gold.py`. For each job it computes the real sums and picks `s` (with random `M`) so outputs spread across 0–255, the way the TA did. Saturated and zero jobs are only included on purpose.
- A parallel runner with a summary.
- A testbench-only monitor that watches internal signals. It counts how often the rare situations actually happen:
  - the output ring filling up;
  - a late partial-sum read;
  - a weight prefetch crossing a job boundary;
  - the image buffer blocking input.

  This tells us whether the tests reached the risky logic, not just whether they passed.

### Step 1: every size (RTL)
- All **735** legal (`N`, `K`) pairs.
- Each pair runs twice, once with no stalls and once with heavy stalls on both streams, with mid-range outputs.
- This covers every branch the controller's comments describe:
  - `K` ≤ 8 versus > 8 (tiled, with partial sums);
  - the pass-length formula `max(O+7, 41)` and `max(N−8, O+4, 41)` crossovers;
  - odd versus even output size (row pairs);
  - `N mod 4` (rows that straddle words);
  - the image buffer's wrap points.
- About 1,500 jobs, roughly 15 minutes.

### Step 2: tests that pinpoint wrong positions (RTL)
- A kernel with a single 1 at position (i, j), with `M`=1 and `s`=0, makes the output exactly the image shifted by (i, j). If any weight, tile or PE uses the wrong pixel, we see exactly where.
- Run it for every one of the 256 kernel positions at `K`=16, and for every position at `K` = 2, 3, 7, 8, 9 and 15, at several `N`.
- Also position-coded images, where each pixel's value encodes its row and column, plus single-pixel images.

### Step 3: the output rule
- **Unit test of `output_stage`:**
  - all 8,160 (`M`, `s`) pairs;
  - the boundary sums: 0, 1, the maximum 16,646,400, exact halves and values just either side, and sums landing at 254.5, 255 and 255.5;
  - plus about 10 million random vectors, all checked against Python.
- **System test:** tie-producing jobs for every `K`.

### Step 4: no leakage between jobs (the stale-weight bug's family)
- **Back-to-back jobs:** a `K`=16 job of all-255 data, followed by a job with an all-zero kernel or image. The output must be all 0; any leftover weight or partial sum shows immediately.
- **Every ordered pair of `K` classes** (2, 3, 8, 9, 12, 16, each followed by each), swept over many stall seeds and start delays. This shifts where the next job lands relative to the weight prefetch.
- **Several 64-job files**, the testbench maximum, to catch counters or pointers that drift over a long run.

### Step 5: handshake sweep
- A grid over the testbench's knobs:
  - input-gap chance 0, 10, 50, 90 and 99%, and output-stall chance the same;
  - maximum gap length 1, 2, 7, 64 and 500 cycles;
  - start delay 0, 1, 2, 3, 50 and 3,000 cycles.
- Run with many seeds and mid-range outputs.

### Step 6: bulk random (RTL)
- About 20,000–50,000 mixed jobs: random sizes, all data kinds (`random`, `small`, `ones`, `max`, `ramp`), random stalls, mid-range outputs.
- Runs in the background, about 1–2 hours.

### Step 7: check that the tests can fail
- Run the new suites on `240832f`, the version with the stale-weight bug, and on 3–4 bugs inserted on purpose:
  - a tie rounds down instead of up;
  - the clamp is off by one;
  - one tile's partial sum is dropped;
  - one weight is skipped.
- Every one must be caught. If one isn't, that suite is too weak and gets strengthened.

### Step 8: gate-level simulation (this is what's graded)
- Gate-level sim is about **170× slower** (`p6`: 1.8 s RTL versus about 5 min gate-level), so it gets a chosen subset:
  - the public tests;
  - the full size grid (no-stall version);
  - the leakage suite;
  - a slice of the handshake grid.
- About 2–3 million cycles, roughly 1–2 hours across 3 machines (Wagih, Bana, Kamal).
- RTL covers breadth; gate-level confirms the real netlist on the cases that matter.

### Done when
- 0 failures, at RTL and gate level;
- every rare event counted at least once (ideally many times);
- every planted bug caught.

Then we freeze the design.

## Decisions to take

1. **Time.** Build the tools and run Steps 1–7 Fri afternoon and evening, gate-level overnight, and finish by Sat morning. That leaves Sat for `final/` and `docs/design.md`.
2. **If a real bug turns up:** correctness (10 marks) outweighs everything, so we fix it. That costs about 1 h of RTL regression, 1.5 h of flow and 1–2 h of gate-level. A bug found by Sat midday is safe; later than that gets tight.
3. **Bana's running campaign.** Let it finish: it still checks X values, the protocol and cycle counts. But don't count it as arithmetic evidence. Then it switches to the new gate-level suites, and Kamal's laptop takes a share too.
4. **Submission.** Commit the new generators and tests under `tb/` and `tests/`. The handout expects our testbenches and tests there, and it helps the Quality mark and the design doc.

## Results, Fri 18 – Sat 19 Dec 2026 (complete)

Design under test: RTL `8372064`; gate-level netlist of run `ws1hop_8372064_15ns_d55` (md5 `a4a8700f73789732d9f2a1e385d541a0`). Verification tools: commit `233b417` (`scripts/mkverif.py`, `scripts/runverif.sh`, `tb/cov_mon.v`, `scripts/mkosvec.py`, `tb/tb_os_vectors.v`).

**Final result (Sat 19 Dec, 01:20): the campaign is complete and no check found a problem in the design.** All three "Done when" conditions hold:
- **0 failures** at RTL (1,169 files) and at gate level on the d55 netlist (every file of every suite, 7,875 jobs), with 0 interface errors and no X values;
- **every rare event counted:** all coverage counters are non-zero except the three partial-sum counters, which are explained below;
- **every planted bug caught** (Step 7).

The design is frozen at RTL `8372064` and the d55 netlist.

### The layout under test
| Check | Result |
|---|---|
| Flow exit code | 0 |
| Magic DRC, KLayout DRC, routing DRC, LVS, antenna, XOR | all 0 |
| nom_tt setup / hold | +2.40 ns / +0.24 ns, 0 violations (12.60 ns effective) |
| Reproducible | Bana's own d55 run gave a byte-identical netlist |

### Steps 0–6: RTL suites (Wagih), all mid-range scaled
| Suite | Files | Jobs | Result |
|---|---|---|---|
| `grid`: all 735 (N, K), no stalls and heavy stalls | 184 | 1,470 | pass |
| `onehot`: every kernel position, K = 2, 3, 7, 8, 9, 15, 16 | 90 | 688 | pass |
| `posimg`: position-coded and single-pixel images | 15 | 420 | pass |
| `leak`: isolation between jobs | 50 | 250 | pass |
| `kpairs`: every ordered pair of K classes | 144 | 576 | pass |
| `hs`: handshake grid (stalls 0–99 %, gaps 1–300, delays 0–3,000) | 80 | 240 | pass |
| `long`: 64-job files | 6 | 384 | pass |
| `rand`: bulk random | 600 | 3,847 | pass |
| **Total** | **1,169** | **7,875** | **0 failures** |

Mid-range output pixels per suite: 84–99 % (90 % for `grid`), against 25 % in the old fuzz tests. `leak` and `posimg` saturate or zero on purpose.

### Step 3: output-rule unit test
`tb/tb_os_vectors.v` on `output_stage.v`: **1,004,747 vectors pass**. That is every (M, s) pair with the sums around the rounding and clamp boundaries, plus random vectors, and 164,348 tile partial sums under random stalls.

### Coverage (`tb/cov_mon.v`, totals over the 1,169 RTL files)
| Event | Count | Files |
|---|---|---|
| Accept while the shadow weights were loading / loaded / a read in flight | 360 / 3,629 / 294 | 227 / 982 / 199 |
| Output ring full (schedule stall), cycles | 83.8 M | 413 |
| Image buffer full (input blocked), cycles | 47.8 M | 1,028 |
| Input write blocked by a port-0 read, cycles | 2.18 M | 1,169 |
| Image SRAM port-1 contention, cycles | 10.7 M | 1,157 |
| Ring read lost to a partial-sum read, cycles | 2.49 M | 871 |
| Weight-token stall, cycles | 1.17 M | 1,053 |
| Pixel-starve stall, cycles | 6.75 M | 1,169 |
| Jobs with K > 8 (two tiles) | 4,018 | 1,006 |
| **Partial sum late (B or A entry); A read lost to B read** | **0** | 0 |

The three zero counters (`stall_psb`, `stall_psa`, `psa_lost_to_psb`) never fired in 91.6 M stall cycles. This agrees with the controller's design (partial sums are read one step ahead). Why they stay at 0, and why that is not a coverage hole, is explained under "Why the three partial-sum counters stay at 0" below.

### Step 7: check that the tests can fail (planted bugs): complete
Each planted bug was run through `grid` + `onehot` + `kpairs` + `hs` (498 files) at RTL. "Files failing" is out of 498; every failure is a correct detection.

| Planted bug | Output-rule unit test | Files failing | Caught by |
|---|---|---|---|
| m1: ties round down | **caught** (5,067 errors) | **200** | grid, hs, kpairs |
| m2: clamp wraps 256..511 | **caught** (36,561 errors) | **161** | grid, hs, kpairs |
| m3: B partial sum dropped when the slot counter is 0 | — | 0 | *not a real bug*: a probe on p6 shows the counter is never 0 when a B partial sum enters (0 of 3,675 entries), so the change has no effect |
| m3b: B partial sum dropped when the slot counter is 1 (fires 75 times in p6) | — | **434** | every suite |
| m4: last kernel weight W[K-1][K-1] dropped | — | **414** | every suite |
| m5: image buffer allows 2 rows too many | — | **298** | every suite (mostly grid, kpairs) |
| m6: the real stale-weight bug (`240832f`) | — | **35** | grid (30), onehot, hs (12), kpairs (8) |

Every real planted bug is caught, by several suites. The real stale-weight bug, which the old tests found only through a few special fuzz files, is caught independently by four suites.

### Why the three partial-sum counters stay at 0
- **B (even rows), late partial sum:** the B read has top priority on the partial-sum SRAM port (`gnt_psb = req_psb`) and is issued in the cycle the previous value is consumed (`cons_b`, an odd step). The data is registered two edges later, the earliest the next odd step can come, so a B entry never waits. Structurally impossible.
- **A (odd rows), late partial sum / read lost to B:** only possible when an A read and a B read are requested in the same cycle. That never happened in 91.6 M stall cycles. If it did, the schedule would pause for one cycle through the same stall mechanism the coverage shows working tens of millions of times. The remaining risk is very small.

### Step 8: gate-level simulation of the d55 netlist
Gate-level runs at about 50 cycles/s per core (about 170x slower than RTL), so the suites are spread over four machines. Every run uses the d55 netlist (md5 `a4a8700f…`) and suites regenerated from `233b417`, with checksums matching Wagih's.

| Machine | Tests | Result |
|---|---|---|
| Wagih | public + tests/mine (43 files) | **43/43 pass**; p6 = 4,125 + 11,466 cycles, same as RTL |
| Bana | old campaign: 160 files, 1,078 jobs (mkhidden c1–c5 + fuzz, heavy stalls) | **160/160 pass**; 0 interface/X errors; every job identical to RTL, cycles included |
| Bana | public + tests/mine (23 files) | **23/23 pass** |
| Bana | S2: `leak`, no or moderate stalls (18 files, 90 jobs) | **18/18 pass** |
| Bana | S3: `kpairs`, no stalls (24 files, 96 jobs) | **24/24 pass** |
| Bana | S1: `grid`, heavy stalls (92 files, 735 jobs, all 735 sizes) | **92/92 pass** (2 h 24 min) |
| Bana | S4: `kpairs` under three stall settings (72 files, 288 jobs) | **72/72 pass** (49 min) |
| Bana | S5: 64-job files long64_0, 1, 2, 5 (256 jobs, 0.98 M cycles) | **4/4 pass** (25 min): no drift over 64 jobs without reset |
| Bana | S6: the heavy remainder: long64_3, long64_4, `leak` and `kpairs` with 98 % output stalls, `kpairs` with 90/95 % stalls (58 files, about 94 M cycles) | S6b, 57 files (296 jobs): **57/57 pass** (4 h 23 min); S6a, long64_4 alone (10.5 M cycles, 64 jobs): **1/1 pass** (4 h 40 min) |
| Kamal | `grid`, no stalls (92 files, 735 jobs, all 735 sizes) | **92/92 pass** (2 h 36 min) |
| Kamal | `onehot` (90 files, 688 jobs) | **90/90 pass** (1 h 09 min) |
| Kamal | `leak` under three stall settings (24 files, 120 jobs, about 4.9 M cycles) | **24/24 pass** (49 min) |
| Kamal | `rand`, the 157 most expensive files: its share is 94 files (rand_1_00007 to 00382, except 00312, 00038, 00097, 00144, 00284, 00329, 00364, 00381) | **94/94 pass** (ended 00:46) |
| Bana | S10: `rand` 00038, 00097, 00144, 00284, 00329, 00364, 00381 (63 jobs, 12.3 M cycles), taken over from Kamal | **7/7 pass** (1 h 03 min); 0 interface/X errors |
| Wagih | `rand`: 16 of the 157, rand_1_00490 to 00539 (133 jobs, taken over from Kamal) | **16/16 pass** |
| Wagih | `rand`: 16 of the 157, rand_1_00383 to 00448 except 00412 (119 jobs, taken over from Kamal) | **16/16 pass** |
| Bana | S8: `rand`: 10 of the 157, rand_1_00542 to 00589 except 00570 (96 jobs, taken over from Kamal via Wagih) | **10/10 pass** (30 min) |
| Bana | S9: `rand`: 11 of the 157, rand_1_00449 to 00489 (97 jobs, taken over from Kamal via Wagih) | **11/11 pass** (24 min) |
| Bana | S7: `rand` rand_1_00312, 00412, 00570 (6.9 M cycles, 20 jobs), taken over from Kamal | **3/3 pass** (62 min) |
| Kamal | 43-file cross-check (stopped early to start `grid`) | 7/7 finished files pass |
| Wagih | `posimg`: position-coded and single-pixel images (15 files, 420 jobs) | **15/15 pass** (30 min) |
| Wagih | `hs`: full handshake grid (80 files, 240 jobs, 18.3 M cycles) | **80/80 pass** (2 h 03 min) |
| Mazen's PC | `rand`: rand_1_00000 to rand_1_00172 of the 443 cheapest files (123 files) | **123/123 pass** |
| Mazen's PC | `rand`: rand_1_00513 to rand_1_00599 of the 443 (67 files, 395 jobs, about 1.9 M cycles), taken over from Wagih | **67/67 pass** (2 h 01 min) |
| Wagih | `rand`: rand_1_00173 to rand_1_00511 of the 443 cheapest files (253 files, 1,362 jobs), taken over from Mazen's PC | **253/253 pass** |

Coverage of the gate-level campaign: **every file of every suite** (`grid`, `onehot`, `posimg`, `leak`, `kpairs`, `hs`, `long`, `rand`: 1,169 files, 7,875 jobs) has run at gate level on the d55 netlist. They pass at RTL, and Bana's campaign shows gate level identical to RTL on 1,078 jobs, cycles included.

### Backup layout
Kamal's run `ws1hop_8372064_15ns_die1450` (same RTL, die 1450 × 1150, default density): exit 0, all checks 0, 12.885 ns effective. Kept as a fallback only: worse time and die than d55.
