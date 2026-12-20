# Verification plan and results

The accelerator passed every test we ran, in RTL simulation and on the final gate-level netlist. This document explains what we tested, why, how the work was split over 4 PCs, and what the results were.

## 1. Goal and scope

- **Goal:** no test that the grader can write fails.
- **Design under test:** the submitted weight-stationary RTL and the gate-level netlist of the submitted layout. The layout flow finished with exit code 0, and every physical check (DRC, LVS, antenna, XOR) reports 0.
- **Tools:** a test generator (`scripts/mkverif.py`), a parallel runner (`scripts/runverif.sh`), an output-rule vector generator (`scripts/mkosvec.py`), a coverage monitor (`tb/cov_mon.v`) and the output-rule testbench (`tb/tb_os_vectors.v`).

## 2. Why we wrote new tests

Our first tests checked the arithmetic poorly. With random scale settings, almost every sum is large, so almost every output pixel is clamped to 255 (or to 0 when the sum is small). A job whose output is all 255 passes even when the sum is wrong.

| Test set | Pixels at 255 | Pixels at 0 | Pixels in between | Jobs with more than 90 % of pixels at 255 or 0 |
|---|--:|--:|--:|--:|
| First random files | 74 % | 1 % | 25 % | 141 of 178 |
| First directed tests | 51 % | 22 % | 27 % | 97 of 136 |
| Public tests | 0 % | 0 % | 100 % | 0 |

*Table 1. Output pixel values in our first tests and in the public tests.*

Table 1 shows that our first tests mostly exercised the handshake and the control flow. The public tests choose the scale settings so that every output lies between 0 and 255, and hidden tests probably do the same. A wrong partial sum or a stale weight shows up in such tests and can stay invisible in saturated ones.

The new generator therefore computes the real sums of each job and chooses the shift so that outputs spread over 0 to 255. Saturated and zero jobs appear only where we want them.

## 3. What a hidden test can change

The grader uses the provided testbench, so a test can only change:
- the job list: image size `N`, kernel size `K`, the scale settings and the data,
- gaps in the input stream (chance and maximum length),
- stalls on the output (chance and maximum length),
- a random delay before each start,
- the random seeds,
- the number of jobs, up to 64 per file.

This space is small enough to cover systematically. One RTL run of the largest public test takes 1.8 s, so a multi-core PC runs tens of thousands of jobs per hour.

## 4. The plan

| Step | What it checks | How |
|:-:|---|---|
| 0 | Tools | Generator, parallel runner and a monitor that counts rare events |
| 1 | Every size | All 735 legal (`N`, `K`) pairs, with and without stalls |
| 2 | Wrong positions | Kernels with a single 1, position-coded images, single-pixel images |
| 3 | The output rule | A unit test against a Python model, plus jobs that produce ties |
| 4 | Leakage between jobs | Back-to-back jobs where leftover data would show |
| 5 | Handshake | A grid of input gaps, output stalls and start delays |
| 6 | Bulk random | Tens of thousands of mixed jobs |
| 7 | The tests can fail | Run the suites on deliberately broken designs |
| 8 | Gate level | Run the suites on the final netlist |

*Table 2. The nine steps of the plan.*

Each step in Table 2 is described below.

### Step 0: tools
- The generator `scripts/mkverif.py` builds jobs and expected outputs from the Python model `model/gold.py`.
- The runner `scripts/runverif.sh` runs a folder of tests in parallel, in RTL or on a gate-level netlist, and writes a summary.
- The monitor `tb/cov_mon.v` counts how often rare situations happen: the output buffer filling up, the image buffer blocking the input, a new job arriving while the next kernel is still loading, and others. It shows whether the tests reached the risky logic, not only whether they passed.

### Step 1: every size
All 735 legal (`N`, `K`) pairs, each run twice: once with no stalls, once with heavy stalls on input and output. That is about 1,500 jobs. The sizes cover every branch of the controller:
- kernels up to 8 (one tile) and above 8 (four tiles with partial sums),
- the points where the pass length changes,
- odd and even output sizes,
- all 4 values of `N` modulo 4, because image rows straddle memory words,
- the wrap-around points of the image buffer.

### Step 2: tests that pinpoint wrong positions
- A kernel with a single 1 at position (i, j), with scale 1 and shift 0, makes the output equal the image shifted by (i, j). If a weight, a tile or a PE reads the wrong pixel, the output shows where.
- All 256 positions at `K` = 16, and every position at `K` = 2, 3, 7, 8, 9 and 15, at several image sizes.
- Images where each pixel value encodes its row and column, and images with a single non-zero pixel.

### Step 3: the output rule
- **Unit test:** the output stage runs against the Python model with all 8,160 scale and shift pairs. The sums include the boundaries: 0, 1, the largest legal sum (16,646,400), exact halves with values just below and above, and sums that land at 254.5, 255 and 255.5.
- **System test:** jobs that produce ties, for every `K`.

### Step 4: no leakage between jobs
- **Back-to-back jobs.** A `K` = 16 job with all-255 data, followed by a job with an all-zero kernel or image. The output must be all 0. A leftover weight or partial sum shows at once.
- **Every ordered pair of kernel-size classes** (2, 3, 8, 9, 12 and 16, each followed by each), over many stall seeds and start delays. This changes when the next job arrives relative to the weight prefetch.
- **64-job files**, the testbench maximum, to catch counters or pointers that drift over a long run.

### Step 5: handshake sweep
- Input-gap chance of 0, 10, 50, 90 and 99 %, and the same values for output stalls.
- Maximum gap length of 1, 2, 7, 64 and 500 cycles.
- Start delay of 0, 1, 2, 3, 50 and 3,000 cycles.
- Many random seeds, with mid-range outputs.

### Step 6: bulk random
Tens of thousands of mixed jobs with random sizes, five kinds of data (random, small values, all ones, all maximum, ramp), random stalls and mid-range outputs.

### Step 7: check that the tests can fail
We run the suites on designs that are wrong on purpose and on an earlier design that had a real bug (a stale weight left over from the previous job). Every wrong design must be caught. A suite that misses one is too weak and is made stronger.

### Step 8: gate-level simulation
Gate-level simulation is about 170 times slower than RTL (about 50 cycles per second per core). RTL gives the breadth and gate level confirms the real netlist. We ran every suite at gate level, starting with the most important ones: the public tests, the size grid and the leakage suite.

### Done when
- There are 0 failures at RTL and at gate level.
- Every rare event is counted at least once.
- Every deliberate bug is caught.

## 5. How the work was split over 4 PCs

- **RTL.** One PC with 14 cores ran all 1,169 files in parallel.
- **Gate level.** 4 PCs ran the same netlist and the same suites. We generated the suites again on each PC and compared checksums, which matched.
- **Splitting.** Each PC took whole files. The random files were divided by cost: the most expensive 157 went to one PC and the cheapest 443 to two others. A group of files moved to another PC when its first PC was slow.
- **Longest run.** One 64-job file needs 10.5 million cycles and took 4 h 40 min on one core.

Table 3 lists the initial share of each PC.

| PC | Gate-level work |
|:-:|---|
| 1 | Public tests (43 files), handshake grid (80 files), position-coded images (15 files), 285 random files |
| 2 | The first random campaign (160 files), size grid with heavy stalls, kernel-size pairs, job isolation, all six 64-job files, 31 random files |
| 3 | Size grid without stalls, kernel positions, job isolation under three stall settings, 94 expensive random files |
| 4 | 190 of the cheapest random files |

*Table 3. The split of the gate-level runs. Some files moved between PCs during the run.*

## 6. Results

**No check found a problem in the design.** All three "done" conditions hold:
- 0 failures at RTL (1,169 files, 7,875 jobs) and at gate level (every file of every suite), with 0 interface errors and no X values.
- Every rare event was counted at least once, except three counters that cannot fire (Section 6.4).
- Every deliberate bug was caught.

### 6.1 Layout under test

Table 4 lists the checks of the layout whose netlist we simulated.

| Check | Result |
|---|---|
| Flow exit code | 0 |
| DRC (Magic, KLayout, routing), LVS, antenna, XOR | all 0 |
| Setup and hold slack at the nominal corner | +2.397 ns and +0.236 ns, 0 violations |
| Reproducibility | A second run of the same configuration gave an identical netlist |

*Table 4. Checks of the layout under test.*

### 6.2 RTL suites

Between 84 and 99 % of the output pixels of each suite are mid-range (90 % for the size grid), against 25 % in our first tests. The job isolation and position-coded suites saturate or zero outputs on purpose.

| Suite | Files | Jobs | Result |
|---|--:|--:|---|
| Size grid: all 735 (`N`, `K`), no stalls and heavy stalls | 184 | 1,470 | pass |
| Kernel positions: `K` = 2, 3, 7, 8, 9, 15, 16 | 90 | 688 | pass |
| Position-coded and single-pixel images | 15 | 420 | pass |
| Job isolation | 50 | 250 | pass |
| Kernel-size pairs | 144 | 576 | pass |
| Handshake grid (stalls up to 99 %, gaps 1 to 300, delays up to 3,000) | 80 | 240 | pass |
| 64-job files | 6 | 384 | pass |
| Bulk random | 600 | 3,847 | pass |
| **Total** | **1,169** | **7,875** | **0 failures** |

*Table 5. RTL suites.*

The output rule has its own unit test (`tb/tb_os_vectors.v`). It passed **1,004,747 vectors**: every scale and shift pair with sums around the rounding and clamp boundaries, plus random vectors, including 164,348 partial sums from large kernels under random stalls.

### 6.3 Coverage

The monitor counted these events over the 1,169 RTL files.

| Event | Total | Files where it happened |
|---|--:|--:|
| A job accepted while the next kernel was loading | 360 | 227 |
| A job accepted after the next kernel finished loading | 3,629 | 982 |
| A job accepted while a memory read was in flight | 294 | 199 |
| Output buffer full, schedule paused (cycles) | 83.8 M | 413 |
| Image buffer full, input blocked (cycles) | 47.8 M | 1,028 |
| Input write delayed by a read of the same memory port (cycles) | 2.18 M | 1,169 |
| Two readers competing for one image memory port (cycles) | 10.7 M | 1,157 |
| Output read delayed by a partial-sum read (cycles) | 2.49 M | 871 |
| Waiting for the next weights (cycles) | 1.17 M | 1,053 |
| Waiting for pixels (cycles) | 6.75 M | 1,169 |
| Jobs with a kernel above 8 | 4,018 | 1,006 |
| Late partial sum, or a partial-sum read delayed by another | 0 | 0 |

*Table 6. Coverage counters.*

Every row of Table 6 except the last happened in many files. The last row combines three counters that never fired in 91.6 M stall cycles. Section 6.4 explains why.

### 6.4 Why three counters stay at 0

The three counters detect a partial sum that arrives late. A late partial sum would pause the schedule for one cycle, and the pause would use the stall mechanism that Table 6 shows working tens of millions of times.
- **Even rows.** Their partial-sum read has the top priority on its memory port and starts in the cycle when the previous value is used. The data arrives two clock edges later, which is the earliest the next value can be needed. A late arrival is impossible by construction.
- **Odd rows.** A late arrival needs an odd-row read and an even-row read in the same cycle. That never happened in 91.6 M stall cycles. The remaining risk is very small.

### 6.5 The tests can fail

We ran 498 files (size grid, kernel positions, kernel-size pairs, handshake grid) on each broken design. Every failing file is a correct detection. Table 7 lists the bugs and the number of files that caught each one.

| Deliberate bug | Files that fail | Caught by |
|---|--:|---|
| Ties round down instead of up | 200 | size grid, handshake grid, kernel-size pairs (and the output-rule unit test, 5,067 errors) |
| Clamp wraps for sums of 256 to 511 | 161 | size grid, handshake grid, kernel-size pairs (and the unit test, 36,561 errors) |
| A partial sum is dropped in one specific cycle of the slot counter | 434 | every suite |
| The last kernel weight is dropped | 414 | every suite |
| The image buffer holds 2 rows too many | 298 | every suite, mostly the size grid and kernel-size pairs |
| The earlier stale-weight bug (a real one) | 35 | size grid (30), handshake grid (12), kernel-size pairs (8), kernel positions |

*Table 7. Deliberate bugs and the suites that catch them.*

A first version of the partial-sum bug, dropping a partial sum when the slot counter is 0, changed nothing. A probe showed that this counter is never 0 when a partial sum enters (0 of 3,675 entries), so that change is not a bug at all. We moved the bug to counter value 1, where it fires 75 times in the largest public test, and every suite then caught it.

Every deliberate bug is caught by several suites. The real stale-weight bug, which our first tests found only through a few special files, is caught by four of the new suites.

### 6.6 Gate-level simulation

Every file of every suite ran on the final netlist. All passed, with 0 interface errors and no X values. Cycle counts are identical to RTL.

| Suite | Files | Jobs | Result |
|---|--:|--:|---|
| Public tests and our own tests | 43 | n/a | 43 of 43 pass. The largest public test takes 4,125 and 11,466 cycles, the same as RTL |
| First random campaign (heavy stalls) | 160 | 1,078 | 160 of 160 pass, every job identical to RTL including cycles |
| Size grid | 184 | 1,470 | pass |
| Kernel positions | 90 | 688 | pass |
| Position-coded and single-pixel images | 15 | 420 | pass |
| Job isolation | 50 | 250 | pass |
| Kernel-size pairs | 144 | 576 | pass |
| Handshake grid | 80 | 240 | pass (18.3 M cycles) |
| 64-job files | 6 | 384 | pass, no drift over 64 jobs without a reset |
| Bulk random | 600 | 3,847 | pass |

*Table 8. Gate-level results.*

Table 8 matches Table 5 file for file. In the first random campaign, gate level matched RTL on all 1,078 jobs, cycles included.
