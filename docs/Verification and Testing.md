# Verification and Testing plan, WS 1-hop design (RTL 8372064)

Written Fri 18 Dec 2026. Deadline Sun 20 Dec 23:59.

Design under test: RTL `8372064` on branch `feat/ws2d-1hop`, and its gate-level netlist from flow run `ws1hop_8372064_15ns_d55`. That run finished clean with exit code 0, and the netlist is on branch `gls/ws1hop-15ns-d55`.

Goal: no hidden test the TA can write ever fails. That gives the full 10/10 for correctness, and only a fully correct design gets the full PPA marks.

## The problem with our existing tests

Most of our tests barely check the arithmetic. When the scale settings `M` and `s` are random, most sums push every output pixel to 255 or 0. A job that's all 255s passes even if the sum is wrong.

| Test set | Pixels at 255 | Pixels at 0 | Pixels in between | Jobs that are >90% at 255 or 0 |
|---|---|---|---|---|
| Our fuzz files (f*) | 74% | 1% | **25%** | **141 of 178** |
| Our directed tests (s*, r*) | 51% | 22% | 27% | 97 of 136 |
| **Public tests** | 0% | 0% | **100%** | 0 |

The ~1,000 RTL jobs and the main PC's 160-file campaign use the same random `M`/`s`, so they mostly test the handshake and control flow, not the sums.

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

That space is small enough to cover systematically. RTL sim runs `p6` in **1.8 s**, so we can afford tens of thousands of jobs per hour on the laptop's 14 cores.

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
- About 2–3 million cycles, roughly 1–2 hours across 3 machines (laptop, main PC, Kamal).
- RTL covers breadth; gate-level confirms the real netlist on the cases that matter.

### Done when
- 0 failures, at RTL and gate level;
- every rare event counted at least once (ideally many times);
- every planted bug caught.

Then we freeze the design.

## Decisions to take

1. **Time.** Build the tools and run Steps 1–7 Fri afternoon and evening, gate-level overnight, and finish by Sat morning. That leaves Sat for `final/` and `docs/design.md`.
2. **If a real bug turns up:** correctness (10 marks) outweighs everything, so we fix it. That costs about 1 h of RTL regression, 1.5 h of flow and 1–2 h of gate-level. A bug found by Sat midday is safe; later than that gets tight.
3. **Main PC's running campaign.** Let it finish: it still checks X values, the protocol and cycle counts. But don't count it as arithmetic evidence. Then it switches to the new gate-level suites, and Kamal's laptop takes a share too.
4. **Submission.** Commit the new generators and tests under `tb/` and `tests/`. The handout expects our testbenches and tests there, and it helps the Quality mark and the design doc.
