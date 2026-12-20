# HW Convolution Accelerator

**An 8×8 weight-stationary systolic array that computes 2D convolution on 8-bit images**, taken from RTL to GDS in sky130A.

Every multiply-accumulate of every output pixel happens in the array. The image, the kernel, the partial sums and the output pixels that wait to be sent live in two SRAM macros (3 KB in total).

| Clock target | Worst setup slack | Effective period | Reference workload | Area | Power | Energy | SRAM | Flip-flops |
|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|
| 15 ns | +2.397 ns | 12.603 ns | 15,591 cycles, 196.5 µs | 1.101 mm² | 36.96 mW | 7.26 µJ | 3 KB of 8 KB | 4,394 |

The reference workload is two jobs: N=64 with K=3, and N=64 with K=16. All figures come from the submitted run (`final/metrics.json`) and from the cycle counts of its testbench runs. Section 15 shows the arithmetic.

---

## Design guide

The table follows the order of the document. Sections 1 to 9 describe the architecture, sections 10 to 15 give the numbers behind it, sections 16 and 17 cover verification and the team, and section 18 describes the overlapped-jobs bonus.

| # | Section | What you find there | Link |
|:-:|---|---|:-:|
| 1 | Interface | The 15 ports, the phases of a job, and how back pressure travels | [§1](#1-interface) |
| 2 | Architecture overview | The block diagram and the role of each RTL file | [§2](#2-architecture-overview) |
| 3 | Compute core | The PE, the snake chain, why a sum meets the right pixel, where the weights sit | [§3](#3-compute-core) |
| 4 | Tiling and large kernels | Passes, tiles, pass length, `pass_tracker.v`, `pix_stream.v` | [§4](#4-tiling-and-large-kernels) |
| 5 | Memory | Two macros, address maps, port arbitration, the 24-row image ring | [§5](#5-memory) |
| 6 | Controller | Job FSM, the single stall signal, weight loader, input aligner | [§6](#6-controller) |
| 7 | Output stage | The two-stage rescaler and its rounding rule | [§7](#7-output-stage) |
| 8 | Output ring | `out_ring.v`: why we added it, what it costs, how it works | [§8](#8-output-ring) |
| 9 | Design decisions | Each major choice, the alternative, and the numbers | [§9](#9-design-decisions) |
| 10 | Flip-flops per block | Count and content of every block | [§10](#10-flip-flops-per-block) |
| 11 | Macros and capacity | The two SRAM macros and the total capacity | [§11](#11-macros-and-capacity) |
| 12 | Flow settings and results | LibreLane configuration, checks, timing | [§12](#12-flow-settings-and-results) |
| 13 | Waived checks | Every check that is not enforced, with reason and evidence | [§13](#13-waived-checks) |
| 14 | The `.lib` side effect | Why some slews are extrapolated | [§14](#14-the-lib-side-effect) |
| 15 | PPA | Time, area, power and energy of the submitted run | [§15](#15-ppa-of-the-submitted-run) |
| 16 | Verification | What was simulated and what it found | [§16](#16-verification) |
| 17 | Team | Who did what | [§17](#17-team) |
| 18 | Bonus: overlapped jobs | Level B, its files, and its area, power and batch cycles beside the base | [§18](#18-bonus-overlapped-jobs-level-b) |
| A | Appendix | Commands to reproduce the results | [Appendix](#appendix-reproducing-the-results) |

### Terms

| Term | Meaning |
|---|---|
| N, K, O | Image size, kernel size, output size. O = N - K + 1 |
| M, s | Output scale and shift. `out = min(round(acc * M / 2^s), 255)` |
| Step | A clock cycle in which the schedule advances. A stall freezes every step-based register. Section 3.3 counts cycles from `t = 0`, the cycle in which the first pixel is in the feed register |
| Slot | One pixel position of a pass. A slot lasts two steps, one for each problem |
| Problem B and A | The two output rows computed together. B is row `2p` and uses odd steps. A is row `2p+1` and uses even steps |
| Pair `p` | The two output rows `2p` and `2p+1` |
| Tile `kt` | An 8×8 piece of the kernel. K up to 8 has one tile. K above 8 has four |
| Pass `(p, kt)` | One pair of output rows computed with one tile. The controller schedules passes |
| Chain position | Index 0 to 63 of a PE along the partial-sum chain |
| Token | A one-bit marker that travels with the sums and tells each PE to switch to its next weight |

---

## 1. Interface

The accelerator has one clock, one reset, a configuration bus, a start/ready/done handshake, and two 32-bit streams with valid/ready flow control.

### 1.1 Ports of `conv_accel`

| Port | Direction | Width | Meaning |
|---|:-:|:-:|---|
| `clk` | in | 1 | Clock. All registers update on the rising edge |
| `rst_n` | in | 1 | Asynchronous reset, active low, applied once at power-up |
| `cfg_image_size` | in | 7 | N, from 16 to 64 |
| `cfg_kernel_size` | in | 5 | K, from 2 to 16 |
| `cfg_scale` | in | 8 | M, from 1 to 255 |
| `cfg_shift` | in | 5 | s, from 0 to 31 |
| `start` | in | 1 | Requests a job. Hold it until the job is accepted |
| `ready` | out | 1 | A new job can be accepted. High only while the accelerator is idle |
| `done` | out | 1 | Pulses for one cycle after the last output word of a job |
| `in_data` | in | 32 | Input word with 4 pixels. The first pixel is in bits 7:0 |
| `in_valid` | in | 1 | `in_data` holds a word |
| `in_ready` | out | 1 | The accelerator can take an input word |
| `out_data` | out | 32 | Output word with 4 pixels. The first pixel is in bits 7:0 |
| `out_valid` | out | 1 | `out_data` holds a word |
| `out_ready` | in | 1 | The receiver can take an output word |

While `rst_n` is low, `ready`, `done`, `in_ready` and `out_valid` are 0. A word moves on a rising edge where `valid` and `ready` are both 1. The unused bytes of the last word of a stream are 0.

### 1.2 Phases of a job

The table lists the phases in order. Image input, compute and output overlap in time, so the phases are not separated by idle gaps.

| Phase | What happens | Signals | Words |
|---|---|---|--:|
| Idle | The accelerator waits for a job | `ready` = 1 | |
| 1. Accept | On the edge where `start` and `ready` are both 1, the configuration is latched and `ready` drops | `start`, `ready`, `cfg_*` | |
| 2. Kernel in | K×K weights in row-major order, written to the kernel area of the image SRAM | `in_valid`, `in_ready` | ⌈K²/4⌉ |
| 3. Image in | N×N pixels in row-major order, starting on a new word. They stream into the 24-row image ring while the array already computes | `in_valid`, `in_ready` | ⌈N²/4⌉ |
| 4. Compute | The schedule starts when the first weight tile and the first image rows are in. It overlaps with image input and with output | internal | |
| 5. Output | O×O pixels in row-major order, 4 per word | `out_valid`, `out_ready` | ⌈O²/4⌉ |
| 6. Done | After the last output word is transferred, `done` is 1 for one cycle. Then `ready` returns | `done`, `ready` | |

Example: N=64 and K=3 take 3 kernel words and 1,024 image words in, and give 961 words out. Jobs follow each other without a reset, and each job can use a different configuration.

### 1.3 How back pressure travels

A receiver that is not ready stops the stage in front of it. That stage stops the one before it, and so on back to the sender. Figure 1 shows the chain and the table below gives the capacity at each stage.

![Back pressure from the output stream to the input stream](images/back-pressure.svg)

*Figure 1. Back pressure from `out_ready` to `in_ready`.*

| Stage | What fills up | Capacity | What stops the stage before it |
|---|---|--:|---|
| Output stream | The receiver is not ready | | `out_ready` = 0 |
| Output queue | Words waiting for the receiver | 2 words | The reader stops reading the ring |
| Output ring | Pixels waiting to be sent | 128 words | `full_stall` |
| Compute path | No storage. One advance signal freezes the array, the output stage and the pixel streams | | `adv` = 0 |
| Image ring | Rows still needed by the slowest pixel stream | 24 rows | `img_space` = 0, so the loader cannot write |
| Input aligner | Bytes of the next input word | 56 bits | `in_ready` = 0 |

No data is dropped. Every stage keeps its data until the next stage accepts it.

---

## 2. Architecture overview

A controller drives one systolic array, two SRAM macros and an output path. The array produces 24-bit sums, the output stage rescales them to 8 bits, and the output ring puts the pixels back in row-major order.

![Block diagram of the accelerator](images/architecture.svg)

*Figure 2. Block diagram. Every connection is a port connection in `conv_accel.v`. `clk` and `rst_n` reach every block and are not drawn.*

Figure 2 has three facts worth knowing before the details. The controller is the only block that talks to the memories, so it also arbitrates their ports. The array's `sum_out` reaches the output stage through the controller, which only passes the wires. The one data path that skips the controller is `rd_data` of SRAM port 1, which goes straight to `out_ring`.

### 2.1 RTL files in compile order (`rtl/files.f`)

| File | Role | Flip-flops | Section |
|---|---|--:|:-:|
| `pe.v` | One processing element, identical in all 64 positions | 49 each | [§3](#3-compute-core) |
| `systolic_array.v` | 8×8 wiring of 64 PEs: sum chain, pixel paths, weight paths | 0 | [§3](#3-compute-core) |
| `pass_tracker.v` | Position (pair, tile, slot) in the schedule for one consumer | 14 each | [§4](#4-tiling-and-large-kernels) |
| `pix_stream.v` | Reads the pixels of one image row from the SRAM, one per slot | 58 each | [§4](#4-tiling-and-large-kernels) |
| `output_stage.v` | Two-stage rescaler `min(round(acc * M / 2^s), 255)` | 66 | [§7](#7-output-stage) |
| `out_ring.v` | Reorders the interleaved output rows and drives the output stream | 153 | [§8](#8-output-ring) |
| `mem_subsys.v` | The two SRAM macros | 0 | [§5](#5-memory) |
| `controller.v` | Job FSM, input aligner, schedule, feed registers, weight loader, port arbiter | 434 | [§6](#6-controller) |
| `conv_accel.v` | Top level. Connects the blocks and holds no logic | 0 | this section |

---

## 3. Compute core

The array has 64 identical PEs. Each value moves one PE per clock cycle. The partial sum of one output pixel travels through all 64 PEs and gains one product in each of them.

### 3.1 The processing element

A PE holds one active weight and one shadow weight for the next tile. Pixels, sums and the token pass through registers to its neighbours.

```verilog
sum_out <= sum_in + pix_in * w_act;   // 8x8 multiply, 24-bit add
pix_out <= pix_in;                    // pixel moves on
tok_out <= tok_in;                    // token moves on
if (tok_in) w_act <= w_sh;            // new weight takes effect
```

| Register | Bits | Content |
|---|--:|---|
| `w_act` | 8 | The weight in use |
| `w_sh` | 8 | The weight of the next tile. It loads while the current tile computes |
| `pix_out` | 8 | The pixel on its way to the next PE |
| `sum_out` | 24 | The partial sum on its way to the next PE |
| `tok_out` | 1 | The weight-switch token |
| Total | 49 | 64 PEs give 3,136 flip-flops |

The sum is 24 bits wide because the largest possible value is 256 weights × 255 × 255 = 16,646,400, which is below 2²⁴ = 16,777,216. When `stall` is high, the pixel, sum, token and active weight registers hold their values. The shadow register `w_sh` ignores `stall`. It changes only when `sh_shift` is high.

### 3.2 The array and the snake chain

![Snake chain through the 64 PEs](images/snake-chain.svg)

*Figure 3. Chain positions, sum flow (red), pixel flow (blue) and shadow-weight flow (green).*

Figure 3 shows how the 64 PEs are connected.

- The partial sums follow a snake. The chain position is `8r + (7 - c)` on even rows and `8r + c` on odd rows. Even rows pass sums from right to left, odd rows from left to right, and the last PE of a row hands the sum to the row below.
- The chain starts at PE(0,7), where `sum_in` and `tok_in` enter. It ends at PE(7,7), where `sum_out` leaves. Only PEs on the array edge connect to the outside.
- Pixels travel along each row against the direction of the sums. Even rows take their pixel at column 0 and odd rows at column 7.
- Shadow weights enter at the top of each column and move down one row on every `sh_shift`.
- Every connection is exactly one register, so every value moves one PE per cycle and no wire spans more than one PE.

### 3.3 Timing of the chain

A sum must meet a different pixel in each PE it visits. This works because the pixels and the sums move toward each other.

The example below uses N = 16 and K = 8, so one 8×8 image tile meets one 8×8 kernel and gives one output pixel. Time `t` counts cycles, with `t = 0` at the cycle in which pixel `X[0][0]` is fed into array row 0. The output pixel `o00` needs the 64 products `W[i][j] * X[i][j]`.

Figure 4 shows the path of the sum of `o00` through the array. The sum enters PE(0,7), collects one product per PE, and leaves at PE(7,7).

```text
             col 0   col 1   col 2   col 3   col 4   col 5   col 6   col 7
 row 0       [W07]<--[W06]<--[W05]<--[W04]<--[W03]<--[W02]<--[W01]<--[W00]<== o00 enters, t = 7
               |                                                                image row 0
               v
 row 1       [W10]-->[W11]-->[W12]-->[W13]-->[W14]-->[W15]-->[W16]-->[W17]    t = 15 to 22
                                                                       |        image row 1
                                                                       v
 row 2       [W27]<--[W26]<--[W25]<--[W24]<--[W23]<--[W22]<--[W21]<--[W20]    t = 23 to 30
               |                                                                image row 2
               v
  ...                    rows 3 to 6 continue the snake, 8 cycles per row

 row 7       [W70]-->[W71]-->[W72]-->[W73]-->[W74]-->[W75]-->[W76]-->[W77]==> sum_out, t = 71
                                                                                image row 7
```

*Figure 4. Path of one sum. Each box is a PE and holds the weight written in it. An arrow is one register, so one hop takes one cycle.*

Each array row works on its own image row, because output row 0 uses image rows 0 to 7. The problem-B pixel stream of row `r` starts `8r` steps after the stream of row 0, which is when the sum reaches row `r`. Problem A starts 7 steps later than problem B in every row (explained below).

#### The meeting rule

Five symbols are enough to describe when a sum and a pixel meet. This section assumes no stall, so one step is one cycle.

| Symbol | Meaning |
|:-:|---|
| `t` | Cycle number. `t = 0` is the cycle in which `X[0][0]` is fed |
| `f` | Feed cycle of a pixel: the cycle in which the feed register of its array row holds it. In that cycle PE(0,0) uses it as its input `pix_in`, and the pixel register `pix_out` of PE(0,0) holds it one cycle later |
| `e` | Entry cycle of a sum: the cycle in which it enters chain position 0 |
| `u` | Chain position of a PE, from 0 to 63. In row 0 the column is `c = 7 - u` |
| slot `n` | Position in a pass. It carries pixel column `8*kc + n`. Slot `n` holds one problem-B pixel, fed at cycle `2n`, and one problem-A pixel, fed at cycle `2n + 7` |

The rule follows from two facts:

1. A pixel fed at cycle `f` is in column `c` at cycle `t = f + c`, because it moves one column per cycle.
2. A sum that entered at cycle `e` is at chain position `u` at cycle `t = e + u`, because it moves one PE per cycle. In row 0 that is column `c = 7 - u`.

They meet in a PE when they are in the same column in the same cycle:

```text
f + (7 - u)  =  e + u          so          f  =  e - 7 + 2u
```

In words: the pixel that meets a sum at chain position `u` was fed at cycle `e - 7 + 2u`. One PE further along the chain, the sum meets the pixel that was fed 2 cycles later. The two move toward each other, so the gap between them closes by two columns per cycle. Odd rows give the same rule with mirrored columns.

**Example for K = 8, array row 0.** The table lists which pixel each sum meets. `o00` enters at `e = 7` and `o01` enters at `e = 9`. Pixel `X[0][j]` of problem B is fed at cycle `2j`.

| `u` | PE | Weight | `o00` meets (fed at `f = 2u`) | `o01` meets (fed at `f = 2u + 2`) |
|:-:|:-:|:-:|:-:|:-:|
| 0 | PE(0,7) | W[0][0] | `X[0][0]` | `X[0][1]` |
| 1 | PE(0,6) | W[0][1] | `X[0][1]` | `X[0][2]` |
| 2 | PE(0,5) | W[0][2] | `X[0][2]` | `X[0][3]` |
| 3 | PE(0,4) | W[0][3] | `X[0][3]` | `X[0][4]` |
| 4 | PE(0,3) | W[0][4] | `X[0][4]` | `X[0][5]` |
| 5 | PE(0,2) | W[0][5] | `X[0][5]` | `X[0][6]` |
| 6 | PE(0,1) | W[0][6] | `X[0][6]` | `X[0][7]` |
| 7 | PE(0,0) | W[0][7] | `X[0][7]` | `X[0][8]` |

The weights stay in place. The later sum `o01` simply meets the pixels one column further to the right, which is the kernel sliding one step. The eight feed cycles of one sum are all even (problem B) or all odd (problem A), so they are eight consecutive pixels of one image row. The next 56 chain positions do the same for kernel rows 1 to 7. The controller delays the pixel stream of each row so that the feed cycles line up (section 4.4).

#### Why two problems are interleaved

Consecutive pixels of one image row are fed 2 cycles apart, so every other feed cycle is unused by that row. The second problem uses those cycles. Problem B takes the even feed cycles and problem A takes the odd ones. Problem A does not start together with problem B, though. Its first pixel is fed **7 cycles after** the first pixel of problem B:

- Problem B: pixel `X0j` is fed at `t = 2j`, and the sum `o0m` enters at `t = 7 + 2m`.
- Problem A: pixel `X1j` is fed at `t = 7 + 2j`, and the sum `o1m` enters at `t = 14 + 2m`.

The odd feed cycles before `t = 7` carry no pixel, and the even entry cycles before `t = 14` carry no problem-A sum. During those cycles the array row works on problem B alone.

![Feed of array row 0 and sums entering PE(0,7)](images/interleave.svg)

*Figure 5. The feed of array row 0 and the sums entering PE(0,7) for pair `p = 0`. Blue is problem B and orange is problem A. Dashed arrows show the meeting rule for the first PE of each problem. Dashed grey boxes are cycles with no pixel or no sum of that problem.*

**Why problem A starts 7 cycles later.** The pixels of problem A of array row `r` are also the pixels of problem B of array row `r + 1`. Row `r + 1` copies them one step later (`feed[r+1] <= feed[r]` on odd steps in `controller.v`). Problem B itself starts 8 steps later in each array row, because the sum reaches the next row after 8 PEs. So the problem-A stream of row `r` must start one step before problem B of row `r + 1`, which is `8(r + 1) - 1 = 8r + 7` steps after problem B of row 0. For row 0 that is 7 steps. The controller enforces this with the tracker start condition `sig >= 4r + 4`, where `sig` counts the slots that stream B0 has delivered (section 4.3).

Figure 5 reads from left to right as time. The top lane shows the pixel that enters column 0 in each cycle. Blue pixels (image row 0) arrive every second cycle from `t = 0`. Orange pixels (image row 1) fill the gaps from `t = 7` on. The bottom lane shows the sum that enters PE(0,7) in each cycle. The first problem-B sum enters at `t = 7` and the first problem-A sum at `t = 14`. The dashed arrows show the rule for the first PE: `X00`, fed at `t = 0`, meets `o00`, which enters at `t = 7`. `X10`, fed at `t = 7`, meets `o10`, which enters at `t = 14`.

**Check against the RTL.** The table lists what a simulation of the real design shows for N = 16 and K = 8, with every pixel value different and every weight equal to 1, so that each value can be followed. "In column `c` at cycle `t`" means that PE(0,`c`) uses the pixel as its input in cycle `t`. The pixel register of that PE holds it one cycle later.

| Event | Cycle `t` | What the RTL shows |
|---|:-:|---|
| `X00` is in `feed[0]` | 0 | `feed[0]` = `X00` |
| `X00` reaches PE(0,6), 6 hops later | 6 | PE(0,6) uses `X00` as its input |
| `X00` meets the first sum in PE(0,7) | 7 | `o00` enters with `sum_in` = 0. `X00 * W00` is in the sum register of PE(0,7) in cycle 8 |
| First problem-A pixel `X10` is in `feed[0]` | 7 | `feed[0]` = `X10` |
| `X10` is in the pixel register of PE(0,0) **and** in `feed[1]`, the input of array row 1 | 8 | Both hold `X10` in the same cycle. Row 1 uses it as a problem-B pixel (last paragraph of this section), and row 0 keeps using it as a problem-A pixel |
| `X10` is in the pixel register of PE(1,7), the first PE of row 1 | 9 | Row 1 passes pixels from column 7 towards column 0 |
| First problem-A sum `o10` enters PE(0,7) and meets `X10` | 14 | The sum register of PE(0,7) holds `X10 * W00` in cycle 15 |

In the cycles before `t = 7`, the odd cycles carry zero in `feed[0]`. The first row therefore takes pixels from both problems in alternation only from `t = 7` on, which is the cycle in which `X10` is loaded. In the register view, one cycle later (`t = 8`), `X10` appears in PE(0,0) and in the feed of row 1 at the same time.

A sum of problem A has an even entry cycle, so by the rule `f = e - 7 + 2u` it only meets odd feed cycles, which carry problem A pixels. Problem B works the same way with odd entry cycles and even feed cycles. The two problems therefore never mix. From `t = 14` on, a pixel is fed and a sum enters in every cycle, and in steady state all 64 PEs do one useful multiply-accumulate in every cycle.

Figure 6 shows array row 0 at three moments: when the first sum enters (`t = 7`), when the first problem-A sum enters (`t = 14`), and one cycle later. Each box is one PE with its weight. The blue and orange chips are the pixel and the sum currently inside it. Blue is problem B (output row 0, image row 0 pixels `X0j`) and orange is problem A (output row 1, image row 1 pixels `X1j`). A green outline marks a PE where a sum and a pixel of the same problem meet, so that PE computes a product in that cycle.

![Array row 0 at t = 7, 14 and 15](images/row0-snapshots.svg)

*Figure 6. Array row 0 at t = 7, 14 and 15. A pixel moves one column to the right per cycle and a sum one column to the left.*

Three things to see in Figure 6:

1. **At `t = 7` only problem B works.** One PE computes a product (`o00 += X00 * W00`). The single orange pixel `X10` has just been fed into column 0, and there is no problem-A sum yet.
2. **At `t = 14` and `t = 15` both problems work.** Problem B pixels are on one parity of columns and problem A pixels on the other, and they swap parity every cycle. Every sum sits in a PE with a pixel of its own problem (the green PEs). At `t = 14` that is 5 PEs, at `t = 15` it is 5 PEs again. A sum is never in a PE with a pixel of the other problem.
3. **Each pixel is used by several sums as it passes.** `X06` meets `o01` with `W05` at `t = 14`, and `X07` meets `o01` with `W06` at `t = 15` (it has moved one column and the sum has moved one column towards it). This is the kernel sliding one step to the right, without any weight moving.

Image row `2p + r` serves output row `2p` at kernel row `r` and output row `2p+1` at kernel row `r - 1`. So the problem-B pixels of array row `r` are the problem-A pixels of array row `r - 1` one step later. Only stream B0 and the A streams read the SRAM. The other B feeds are copied between feed registers.

### 3.4 Where the weights sit and how they switch

| Array row | Column `c` holds | Result |
|---|---|---|
| even | `W[i][8*kc + 7 - c]` | Chain position `8i + u` holds `W[i][u]` |
| odd | `W[i][8*kc + c]` | The same, for the tile at kernel column block `kc` |

Weights beyond the kernel size are loaded as 0, so one array serves every K from 2 to 16.

Weights change between passes without an idle cycle:

1. The loader shifts the next tile into the shadow registers `w_sh`, from the top row down, while the array computes the current tile.
2. A token enters the chain one step before the first sum of a pass that needs new weights.
3. As the token passes each PE, the PE copies `w_sh` into `w_act`. The first sum of the new pass then meets the new weight in every PE.

---

## 4. Tiling and large kernels

A job is a sequence of passes. Each pass slides one 8×8 kernel tile along the full image row for two output rows at once.

### 4.1 Passes and tiles

| | K up to 8 | K above 8 |
|---|---|---|
| Tiles | 1 | 4, `kt = {kr, kc}`, run in the order 0, 1, 2, 3 |
| Weight loads | Once per job | Before every pass |
| Passes per pair | 1 | 4 |
| Pairs | ⌈O/2⌉ | ⌈O/2⌉ |
| Partial sums | None | The sum of a tile is stored in the kp SRAM at the chain exit and re-enters the chain at the start of the next tile |

The four tiles of a pair run back to back. The partial-sum store is therefore indexed only by output column and problem. It never holds more than one pair, and at most 112 words (56 output columns × 2 problems, because K above 8 gives O of 56 or less). All additions of tile sums happen inside the array.

### 4.2 Pass length

A pass has `L` slots, numbered `n = 0` to `L - 1`. The tracker stores `L - 1` (`lm1`, the index of the last slot) and ends the pass when `n` reaches it. Slot `n` carries pixel column `8*kc + n` (section 3.3 explains what a slot is). The controller computes the pass lengths once, when a job is accepted.

| Case | Pass length `L` | Value of `lm1` stored |
|---|---|---|
| K up to 8 | `N` | `N - 1` |
| K above 8, tile column `kc = 0` (tiles 0 and 2) | `max(O + 7, 41)` | `max(O + 6, 40)` |
| K above 8, tile column `kc = 1` (tiles 1 and 3) | `max(N - 8, O + 4, 41)` | `max(N - 9, O + 3, 40)` |

`O = N - K + 1`. Each term is a separate limit. A pass must be at least as long as every one of its terms. The limits are explained below.

#### Limit 1: `L >= O + 7` (tile column 0 of K above 8)

The output pixel in column `m` needs 8 consecutive pixel columns for each kernel row. In a pass with `kc = 0` it uses slots `m` to `m + 7` (section 3.3). The last output column is `m = O - 1`, which needs slot `O + 6`. The pass therefore needs `O + 7` slots.

For K up to 8 the same reasoning applies with `K` weights per row instead of 8. The last output needs slot `O - 1 + K - 1 = N - 1`, so `L = N`. Weights beyond K are 0 and need no real pixels. A single tile means there is no token and no partial sum, so limits 3 and 4 do not apply.

#### Limit 2: `L >= N - 8` (tile column 1)

In a pass with `kc = 1` the weights are the kernel columns 8 to `K - 1`. That is `K - 8` real weights per row, the others are 0. Pixel column 8 is slot 0. The last real weight (kernel column `K - 1`) of the last output (`m = O - 1`) needs pixel column `O - 1 + K - 1 = N - 1`, which is slot `N - 9`. The pass therefore needs `N - 8` slots. This equals `O + K - 9`, so for K = 16 it equals `O + 7` and for K = 9 it equals `O`.

#### Limit 3: `L >= O + 4` (tile column 1)

When K is between 9 and 12, `N - 8` is smaller than `O + 4`, and the pass would end too early for another reason. Problem A starts 7 cycles after problem B (section 3.3). Measured from the entry of the first problem-B sum of a pass, the sums enter as follows:

| Sum | Entry cycle (pass-relative) |
|---|---|
| problem B, output `m` | `2m` |
| problem A, output `m` | `2m + 7` |
| first problem-B sum of the next pass | `2L` |
| weight-switch token of the next pass | `2L - 1` (one step before that sum) |

The token travels with the sums and switches the weights of each PE as it passes. Every sum of the current pass must therefore enter the chain before the token, or it would meet the new weights in some PEs. The last problem-A sum (`m = O - 1`) enters at `2(O - 1) + 7 = 2O + 5`. It must enter no later than `2L - 2`, which gives `2L >= 2O + 7`, so `L >= O + 3.5`, rounded up to `O + 4`. Tile column 0 does not need this limit because `O + 7` is already larger.

#### Limit 4: `L >= 41` (all passes of K above 8)

The tiles of one pair store their partial sums in the kp SRAM and read them back in the next pass (section 4.1). The sum of output `m` enters the chain at cycle `e` in one pass and again at `e + 2L` in the next pass. Between those two moments three things must happen:

| Step | Cycles after entry |
|---|--:|
| The sum travels through all 64 PEs and appears at `sum_out` | 64 |
| Output stage 1 registers it and the controller writes it to the kp SRAM | about 2 |
| The partial-sum read for the next pass is issued, two cycles before the sum enters again | the read happens at `2L - 2` |

The write must be finished before the read is issued, so `2L - 2 >= 64 + 2 + 1` (64 for the chain, about 2 for the output stage, 1 for the SRAM write), which gives `L >= 34`. A minimum length of 34 slots is therefore required. The design uses 41, which is 7 slots (14 cycles) above that minimum. The minimum was checked in simulation on a modified copy of the controller: 20 test files with K from 9 to 16 and N from 16 to 40, with and without heavy stalls, all pass with the floor lowered from 41 to 37 and to 34. Lengths below 34 were not run. The extra margin of 7 slots is a safety margin. It costs time only when N is small, because then the passes are longer than the image row needs.

A second effect also keeps successive tokens at least 64 steps apart. The loader starts the next tile only when the previous token is 64 steps old, because shifting new weights into the shadow registers earlier would change weights that the token has not yet copied (section 6.4). If the load is not finished when the next token is due, the controller stalls the schedule (`stall_tok`). That affects speed only. It does not change the result.

#### Examples

| N | K | O | `L0` (`kc = 0`) | `L1` (`kc = 1`) | Which limit sets the length |
|--:|--:|--:|--:|--:|---|
| 16 | 9 | 8 | 41 | 41 | limit 4 (the pass has only 16 image columns, so most slots deliver zeros) |
| 32 | 12 | 21 | 41 | 41 | limit 4 |
| 64 | 9 | 56 | 63 | 60 | limit 1 for `L0` (`O + 7`) and limit 3 for `L1` (`O + 4`) |
| 64 | 13 | 52 | 59 | 56 | limit 1 for `L0`, and limits 2 and 3 are equal for `L1` (`N - 8 = O + 4 = 56`) |
| 64 | 16 | 49 | 56 | 56 | limits 1 and 2 are equal |

#### Schedule length against measured cycles

One slot lasts two cycles. A pair of output rows takes `2 * L` cycles per pass.

| Job | Pairs and slots | Schedule cycles | Measured cycles | Difference |
|---|---|--:|--:|--:|
| N=64, K=3 | 31 pairs × 64 slots × 2 | 3,968 | 4,125 | 157 |
| N=64, K=16 | 25 pairs × 4 passes × 56 slots × 2 | 11,200 | 11,466 | 266 |

The difference is the startup, the weight loads, and the drain of the chain and the output path.

### 4.3 `pass_tracker.v`: where am I in the schedule

**Purpose.** A `pass_tracker` is a small counter that says which slot of which pass a consumer of the schedule will handle next. It holds the triple `(p, kt, n)`: the pair, the kernel tile and the slot (section 4.1 and 4.2). It also computes the same triple for the pass that follows, so that a consumer can prepare for the next pass in advance.

**Why there are several trackers.** The consumers of the schedule are not in step. Each array row needs its problem-B pixels `8r` steps after row 0 and its problem-A pixels `8r + 7` steps after row 0 (section 3.3), and the chain entry and exit are far apart. Instead of one shared counter with many offset copies, each consumer has its own tracker. A tracker only starts counting when its start condition is met, and all of them run the same counting rule, so they stay a fixed distance apart. A stall freezes every tracker at once because all of them advance only when `adv = 1`.

#### Ports

| Port | Dir | Width | Meaning |
|---|:-:|:-:|---|
| `clr` | in | 1 | A job was accepted. Reset to `(p, kt, n) = (0, 0, 0)` and `done = 0` |
| `adv` | in | 1 | Consume one slot in this cycle. Driven by the controller, see the table below |
| `two_tiles` | in | 1 | K above 8, so each pair has 4 passes (4 tiles). Otherwise 1. The name is historical: it means "more than one tile", and the count is 4 |
| `lm1_0`, `lm1_1` | in | 6 | Index of the last slot (pass length minus 1) for passes with `kc = 0` and `kc = 1` |
| `last_pair` | in | 5 | Number of pairs minus 1, which is `ceil(O/2) - 1` |
| `p`, `kt`, `n` | out | 5, 2, 6 | Current position: pair, tile, slot |
| `done` | out | 1 | Every slot of the job has been consumed |
| `lm1` | out | 6 | Last slot index of the current pass |
| `np`, `nkt`, `ndone` | out | 5, 2, 1 | The pass after the current one: its pair and tile, and whether the current pass is the last one of the job |

#### Counting rule

```verilog
last_tile = !two_tiles || (kt == 3);                    // last tile of this pair
lm1   = (two_tiles && kt[0]) ? lm1_1 : lm1_0;           // kt[0] is kc: which pass length applies
np    = last_tile ? p + 1 : p;                          // pair of the next pass
nkt   = last_tile ? 0     : kt + 1;                     // tile of the next pass
ndone = last_tile && (p == last_pair);                  // current pass is the last of the job

// on every clock edge
if (clr)                    { p = 0; kt = 0; n = 0; done = 0; }
else if (adv && !done) {
    if (n == lm1) { n = 0; p = np; kt = nkt; done = ndone; }   // end of a pass
    else          { n = n + 1; }
}
```

The order is therefore slot, then tile, then pair. For K above 8 the four tiles of one pair run back to back (`kt` = 0, 1, 2, 3) before `p` moves on. For K up to 8 there is no tile step and `p` moves on at the end of every pass.

#### Example: N = 16, K = 9

Here O = 8, so there are 4 pairs and `last_pair = 3`. K above 8 gives `two_tiles = 1`. Both pass lengths are 41 slots, because of the floor of 41 in section 4.2, so `lm1_0 = lm1_1 = 40`. The tracker visits:

| Step of the tracker | `p` | `kt` | `n` | Next pass (`np`, `nkt`) | `ndone` |
|---|:-:|:-:|:-:|:-:|:-:|
| First slot of the job | 0 | 0 | 0 | (0, 1) | 0 |
| Last slot of tile 0 | 0 | 0 | 40 | (0, 1) | 0 |
| First slot of tile 1 | 0 | 1 | 0 | (0, 2) | 0 |
| First slot of tile 3 | 0 | 3 | 0 | (1, 0) | 0 |
| First slot of the second pair | 1 | 0 | 0 | (1, 1) | 0 |
| Last slot of the job | 3 | 3 | 40 | (4, 0) | 1 |
| After that | | | | | `done` = 1 |

The job has 4 pairs × 4 tiles × 41 slots = 656 slots.

#### The 11 trackers in `controller.v`

| Tracker | Advances when | Consumer |
|---|---|---|
| B0 (`u_trk_b0`) | `adv` on odd steps | Pixel stream B0 |
| A0 to A7 (`g_trk[r]`) | `adv` on even steps, once `sig >= 4r + 4`, which is `8r + 7` steps after B0 (the reason is in section 3.3) | Pixel streams A0 to A7. Tracker A0 also names the next problem-B sum entering the chain and the weight-switch token. Tracker A1 names the next problem-A sum. Tracker A7 limits the image ring (section 5.2) |
| A8 | same rule as A0 to A7 | Names the problem-B sum leaving the chain |
| A9 | same rule | Names the problem-A sum leaving the chain |

A8 and A9 feed no pixels. They exist to know, at the chain exit, which output pixel a leaving sum belongs to and whether it is the last tile (so it is rescaled) or a partial sum (so it is stored). All trackers hold the same configuration (`two_tiles`, `lm1_0`, `lm1_1`, `last_pair`). The eleven trackers cost 154 flip-flops (5 + 2 + 6 + 1 = 14 each).

### 4.4 `pix_stream.v`: one pixel per slot for each array row

**Purpose.** A `pix_stream` produces the pixel that one array row needs in every slot of every pass. It reads 32-bit words (4 pixels) from the image ring, keeps one word in use and prefetches the next. It is driven by one `pass_tracker`, which tells it the position `(p, kt, n)`.

There are 9 streams: B0, and A0 to A7. B0 supplies problem B of array row 0. A_r supplies problem A of array row `r`. The problem-B pixels of rows 1 to 7 are copies of the problem-A pixels of the row above (section 3.3), so they need no stream of their own.

![Trackers, pixel streams and feed registers](images/feeders.svg)

*Figure 7. The trackers, the 9 pixel streams and the feed registers. Orange is problem A and blue is problem B. Each stream and its tracker share one row of the figure.*

Figure 7 shows what each stream delivers. Stream A_r delivers the problem-A pixels of array row `r`, which come from image row `2p + r + 1` and use kernel row `r`. The row below takes the same pixels one step later as its problem-B pixels (the dashed arrows), so only B0 and A0 to A7 read the image memory. The streams start 8 steps apart because the sum needs 8 PEs to reach the next array row (section 3.3). Each stream follows its own tracker, which is why there is one tracker per stream (section 4.3). Trackers A8 and A9 have no stream. They only label the sums that leave the chain.

#### Parameters and ports

| Name | Dir | Meaning |
|---|:-:|---|
| `ROWOFS` (parameter) | | Image row of this stream for pair 0 and tile row 0. 0 for B0. `r + 1` for A_r |
| `WROW` (parameter) | | Kernel row of this stream in tile row 0. 0 for B0. `r` for A_r |
| `cfg_n`, `cfg_k` | in | The job's N and K |
| `rows_loaded` | in | Number of image rows completely written to the SRAM ring |
| `p`, `kt`, `n`, `done`, `lm1` | in | Current position, from this stream's tracker |
| `np`, `nkt`, `ndone` | in | The next pass, from the same tracker |
| `rd_req`, `rd_addr`, `rd_gnt`, `rd_data` | | Read request to the image SRAM, address, grant from the controller's arbiter, and the word that comes back one cycle after a grant |
| `active` | in | This stream would consume a slot in this cycle |
| `consume` | in | It does consume one (`active` and the schedule advances, `adv = 1`) |
| `pix` | out | The pixel for the current slot, 0 if no pixel is needed |
| `starve` | out | `active`, a pixel is needed, and its word has not arrived. The controller then stalls the whole schedule |

#### Which pixel is needed

In pass `(p, kt)`, slot `n`, the stream needs

```text
image row   = 2p + ROWOFS + 8 * kt[1]          (kt[1] is kr, the tile row)
image col   =  8 * kt[0] + n                   (kt[0] is kc, the tile column)
kernel row  = WROW + 8 * kt[1]                 (the weight row this array row holds)

need = !done  and  kernel row < K  and  image row < N  and  image col < N
pix  = need ? image[image row][image col] : 0
```

A stream whose kernel row is beyond K, or whose pixel is outside the image, delivers 0 and reads nothing. For example, with K = 3 the streams A3 to A7 (kernel rows 3 to 7) are idle. With K = 9 and tile `kt = 2` (kernel rows 8 to 15) only A0 and B0 are active, because only they have a kernel row below 9.

#### How the data flows

![Data flow inside one pix_stream](images/pix-stream.svg)

*Figure 8. How one `pix_stream` turns a schedule position into a pixel. The numbers 1 to 6 give the order of the steps. The red dashed arrow is the stall request.*

Figure 8 reads left to right in step 1 and right to left in step 2. The tracker gives the position (1). The stream works out which pixel this slot needs and which word it must fetch next, which can already belong to the next pass (2). It asks the image memory for that word as soon as the next-word buffer is free (3). The word arrives one cycle later into the next-word buffer (4). When the stream starts using a new word, its last 3 pixels move to the current-word buffer (5). The pixel is then picked from one of the two buffers, or set to 0 if no pixel is needed (6). If the word is not in the buffer when its first pixel is needed, the stream asks the controller to hold the whole schedule. The exact conditions follow in the sections below.

- A word holds 4 consecutive pixels of one image row. A word boundary is a slot with `n mod 4 = 0`.
- **At a word boundary** the pixel is byte 0 of `nxt`. At the same time bytes 1 to 3 move into `cur` (`take_word`) and `nxt` becomes free.
- **On the other three slots** the pixel is byte 1, 2 or 3 of `cur`.
- **Prefetch.** As soon as `nxt` is free and no read is in flight, the stream requests the word that the next boundary slot will need. One word lasts 4 slots, which is 8 cycles, so the next word has plenty of time to arrive. When the stream is itself at a word boundary and `nxt` is still empty (at the start of a job, or after a stall), the word it requests is the one for the current slot, and `starve` is high until it arrives.
- **Crossing a pass.** If the next word boundary is beyond the end of the current pass (`nb > lm1`), the stream requests the first word of the next pass instead, using `np`, `nkt` and slot 0. There is no wait at a pass boundary.
- **The request is held back** until the word it wants exists: `rd_req` also requires `row < rows_loaded`. If the word is still missing when the slot comes, `starve` goes high.
- **Where the word is.** The ring address is `{row mod 24, word}`, where `word = col[5:2]` selects one of the 16 words of the row (section 5.1).

```text
slot n      :   0     1     2     3  |  4     5     6     7  | ...
pixel from  :  nxt0   cur1  cur2  cur3 | nxt0   cur1  cur2  cur3
at slot 0   :  cur <- bytes 1..3 of word 0, nxt becomes free, request word 1
at slot 4   :  cur <- bytes 1..3 of word 1 (word 1 arrived during slots 0 to 3), request word 2
```

#### State and timing details

- **Registers (58 flip-flops):** `cur` 24, `nxt` 32, `nxt_v` (the prefetched word is valid) 1, `infl` (a read was granted last cycle) 1.
- **A returned word is always captured**, even in a cycle in which the schedule is stalled. A granted request therefore never loses its data.
- **`clr`** (job accepted) clears `nxt_v` and `infl`, so no word of the previous job is used.
- **Stream timing.** B0 consumes a slot on odd steps and A_r on even steps. A stream with a tracker that has not started yet is not `active` and does not starve.

#### Worked example: N = 16, K = 9, stream A0, pass `(p = 0, kt = 1)`

`ROWOFS = 1` and `WROW = 0`. In tile `kt = 1`, `kr = 0` and `kc = 1`, so the stream reads image row `2*0 + 1 + 0 = 1` and image column `8 + n`. The kernel row 0 is below K = 9, so the stream is active. For slots 0 to 7 the column is 8 to 15, which is inside the image. For slots 8 to 40, the column is 16 or more, which is outside the image, so the stream delivers 0 and issues no read. The pass still lasts 41 slots, because every stream and the chain share the same pass length.

---


## 5. Memory

Two SRAM macros hold all bulk data and use 3 KB of the 8 KB budget. One holds the image and the kernel. The other holds the partial sums of large kernels and the output pixels while they wait to be sent. Every access goes through the controller, which decides who may use each port.

### 5.1 What is stored where

![What the two SRAM macros hold](images/memory-map.svg)

*Figure 9. The two memories. Every address selects one 32-bit word. Both bars use the same scale.*

Figure 9 shows four regions. Table 1 adds who writes and who reads each one, and how a word is addressed.

| Region | Words | Content | Written by | Read by | Address |
|---|--:|---|---|---|---|
| Image ring | 0 to 383 | 24 image rows, 16 words per row | Input loader | The 9 pixel streams | `{ring row[4:0], word[3:0]}` |
| Kernel | 384 to 447 | 16 kernel rows, 4 words per row | Input loader | Shadow-weight loader | `{3'b110, row[3:0], word[1:0]}` |
| Unused | 448 to 511 | Nothing | | | |
| Partial sums | 0 to 127 | One 24-bit sum per word, top 8 bits 0 | Output stage, through the controller | Chain entry, through the controller | `{1'b0, m[5:0], problem}` |
| Output ring | 128 to 255 | 4 output pixels per word | Packers of the output ring | Reader of the output ring | `{1'b1, word[6:0]}` |

*Table 1. Contents and addresses. The first three rows are `u_sram_img` and the last two are `u_sram_kp`.*

- **Word, not byte.** An address selects a whole 32-bit word. Only the output ring uses the byte mask of the write port, so that a packer can set one pixel of a word.
- **Partial sums stay 24 bits wide.** A tile's partial sum is stored without rescaling, because rescaling to 8 bits after each tile would add rounding and saturation errors. Only the last tile of a pair is rescaled (section 7). The address holds the output column `m` (0 to 63) and the problem (0 = output row `2p`, 1 = output row `2p+1`). All four tiles of a pair reuse the same words, so at most 56 columns × 2 = 112 words are in use.
- **Image rows.** One image row is 64 pixels, which is 16 words. A row of a smaller image uses only the first words of its 16.

### 5.2 Why the image is a ring of 24 rows

A 64×64 image is 4,096 bytes and does not fit in the 2 KB macro. The pixel streams only need a window of rows that moves down the image, so the macro keeps only that window.

- **The window.** The input loader writes image row `r` into slot `r mod 24`. It may write row `r` only while `r < 2*p_A7 + 24`, where `p_A7` is the pair that stream A7 is working on. A7 is the slowest stream and still needs rows from `2*p_A7`, so the window is 24 rows long and starts at the slowest reader. After A7 has finished, the loader may write freely.
- **Why 24.** A pass reads up to 17 image rows (K = 16). The extra rows let the loader run ahead of the streams. 24 rows × 16 words = 384 words is the largest ring that fits below the kernel, which starts at word 384. Smaller rings were not tried.

### 5.3 Ports and arbitration

Each macro has one read and write port (port 0) and one read port (port 1). Table 2 lists the users of each port, highest priority first.

| Port | Users |
|---|---|
| `u_sram_img` port 0 (read and write) | Stream B0, stream A0, stream A7, shadow-weight reads, then image and kernel writes |
| `u_sram_img` port 1 (read) | Streams A1 to A6 |
| `u_sram_kp` port 0 (write) | Partial-sum writes and output-ring writes. They never happen in the same cycle |
| `u_sram_kp` port 1 (read) | Partial-sum reads (problem B first), then output-ring reads |

*Table 2. Port users in priority order.*

Image port 1 serves six streams. Each stream needs one word per 8 cycles, so the six together use 6 of every 8 cycles (75 %), and each request is served within 7 cycles.

### 5.4 Registered partial-sum read

The SRAM output is valid only after the falling clock edge. Feeding it straight into the entry PE put the SRAM read, the entry mux and the 8×8 multiply-add into one half-cycle path of about 4.8 ns. The read is therefore captured one step early into a register (`psb_d` for problem B and `psa_d` for problem A), and the chain entry takes the value only from that register.

### 5.5 What stays in flip-flops

Flip-flops hold only the working set: the operands moving through the array, the weights inside the PEs, the words in transit in the pixel streams and the input aligner, and the control state. The image rows, the kernel, the partial sums and the output words are all in the macros.

---

## 6. Controller

The controller has a three-state job FSM plus counters and valid bits. One signal, `adv`, advances or freezes the whole schedule.

### 6.1 Two layers of control

| Layer | Mechanism | Size |
|---|---|---|
| Job phases | FSM `IDLE`, `RUN`, `DONE` and counters | 3 states |
| Data movement | Pass trackers, valid bits and the token, which travel with the data | 1 bit per stage |

- **Accept.** In `IDLE`, when `start` and `ready` are both high, the controller latches N, K, O, M and s, derives the pass lengths, and clears the schedule state.
- **Run and done.** `RUN` lasts until the output ring has sent the last word (`ring_all_sent`). `DONE` lasts one cycle and drives `done`. `ready` is high only in `IDLE`, and only after reset has finished.
- **Steps.** Steps alternate between odd and even. Stream B0 delivers a pixel on odd steps and streams A_r on even steps. Sums enter the chain on odd steps (problem B) and even steps (problem A), and leave 64 steps later.

### 6.2 Stall: one advance signal

`adv = run && !stall`. When `adv` is 0, every step-based register, the array and the output stage hold their values. The sources of a stall are:

| Source | Cause |
|---|---|
| `starve` | A pixel word has not arrived from the SRAM |
| Token without weights | A pass must start but the next tile is not yet in the shadow registers |
| Partial sum not ready | A pass of a large kernel needs its stored partial sum and the read has not returned |
| `ring_full_stall` | The output ring is full |

### 6.3 Input aligner

A 56-bit buffer turns 32-bit input words into rows. Kernel rows go to word 384 onward of the image SRAM and image rows go into the ring. The controller accepts a new input word only when the buffer has room and, for image rows, the ring slot it would overwrite is no longer needed.

### 6.4 Shadow-weight loader

The loader fills the shadow registers through the top edge of the array, row 7 first. Each row needs two 32-bit reads from the kernel area, which together give 8 weights. For each column it picks the byte according to the even and odd placement of section 3.4 and zeroes the bytes beyond the kernel size. A load starts only when the previous token is at least 64 steps old, so two tiles never overlap in the chain.

### 6.5 Isolation between jobs

A new job clears all schedule state on accept, including a shadow-weight load that is still in flight. The accept clears come after the loader's updates in the RTL. If they came before, a load that finishes on the same edge as the accept would survive into the next job (section 16 describes the bug this prevented).

---

## 7. Output stage

Two pipeline stages turn a 24-bit sum into an 8-bit pixel. Partial sums of large kernels skip the rescaling.

```text
out = min( round( acc * M / 2^s ), 255 )        round to nearest, exact halves round up
```

| Stage | Work | Registers |
|---|---|---|
| 1 | `acc * M`, a 24×8 multiply with a 32-bit product. For a tile partial sum, M is replaced by 1 | product 32, shift 5, valid, partial-sum flag, metadata 9 |
| 2 | Add `2^(s-1)` (0 when s = 0), shift right by s, saturate. Any bit above bit 7 gives 255 | pixel 8, valid, metadata 9 |

- **Product width.** The largest sum times the largest scale is 16,646,400 × 255 = 4,244,832,000, which is below 2³² = 4,294,967,296. A 32-bit product is therefore exact.
- **Partial sums.** The sum of a tile of a large kernel is multiplied by 1 and leaves after stage 1 for the kp SRAM. A rescaled pixel and a partial sum never reach the stage in the same cycle, so partial sums need no registers of their own.
- **Metadata.** Nine bits (problem, output column, row-end, job-last) travel with the data. The output ring uses them to place each pixel.

Three worked examples:

| acc | M | s | acc × M | divided by 2^s | rounded | out |
|--:|--:|--:|--:|--:|--:|--:|
| 1,000 | 77 | 9 | 77,000 | 150.39 | 150 | 150 |
| 6 | 3 | 2 | 18 | 4.5 | 5 | 5 |
| 4,000 | 77 | 9 | 308,000 | 601.56 | 602 | 255 |

---

## 8. Output ring

`out_ring.v` is our own addition. The array finishes two output rows at a time, interleaved pixel by pixel, but the output stream must be row-major. The ring writes each pixel to its place and reads the words back in order.

### 8.1 Why we added it

The array computes row `2p` (problem B) and row `2p+1` (problem A) together, so their pixels leave the chain alternately: B0, A0, B1, A1, and so on. The output stream needs all of row `2p`, then all of row `2p+1`. Something must reorder the pixels, and it must be memory.

| Alternative | Problem |
|---|---|
| Store the whole output frame, then stream it | The largest output is 63×63 = 3,969 pixels, which is 993 words (3,972 bytes). That is larger than the whole 1 KB macro, and a flip-flop buffer of that size is not affordable |
| Compute one output row per pass | A sum meets a pixel only every second feed cycle, so half of all feed cycles would be idle and every job would take about twice as long |
| A ring of 128 packed words in the kp SRAM | Chosen. It needs 512 bytes of SRAM, 153 flip-flops, and keeps the full array throughput |

### 8.2 How it works

```text
output_stage --pixel, meta--> packer B (row 2p)   --\
                              packer A (row 2p+1) ---+--> byte-masked word write --> kp SRAM [128..255]
                                                                                          |
                                      2-word output queue <-- reader (complete words) <---+
                                              |
                                      out_data, out_valid   (out_ready)
```

- **Packers.** There is one per problem. Pixel number `g` (row-major) belongs to word `g / 4`, byte `g mod 4`. Packer B starts at `g = 0` and packer A at `g = O`. A packer collects bytes and writes the word with a byte mask when the word is full, at the end of its row (the rest of that word belongs to the other row), or at the last pixel of the job (unused bytes are written as 0).
- **Reader.** Every word below the current word of both packers is complete. The reader fetches those words through kp port 1 (when partial-sum reads leave it free) into a 2-word queue that drives `out_data` and `out_valid`.
- **Back pressure.** If a pixel needs a write and the writer is a full ring ahead of the reader (`ahead >= 128`), `full_stall` stops the schedule. `all_sent` rises when the last word of the job has been transferred. It ends the job.
- **Interface to the controller.** Write and read requests go through the controller, which arbitrates the kp ports. Only `rd_data` comes straight from kp port 1.

### 8.3 Cost

| Resource | Amount |
|---|---|
| SRAM | 128 of the 256 words of the kp macro |
| Flip-flops | 153: two packers with 12 + 24 + 2 each (76), and the reader with 10 + 1 + 2×32 + 2 (77) |

---

## 9. Design decisions

Each decision lists what it was weighed against and the evidence.

| Decision | Alternative | Evidence |
|---|---|---|
| Pixels and sums in opposite directions, two problems interleaved | One problem per pass | One multiply-accumulate per PE per cycle in steady state instead of one per two cycles |
| One register per hop, edge-only I/O | Broadcast or wide links | Every wire connects neighbours, so wire length does not grow with the array |
| 24-bit sums | Fewer bits | The largest sum, 16,646,400, needs 24 bits |
| K above 8 as four tiles, partial sums re-enter the chain | Add tile sums in the controller | Every multiply and every addition stays in the array |
| A shadow weight register in each PE | Load weights between passes | 512 more flip-flops (11.5 % of the design) remove the idle gap between tiles |
| Image through a 24-row ring | The whole image in SRAM | A 64×64 image is 4,096 bytes, more than the 2 KB macro. The total stays at 3 KB, 5 KB below the budget |
| Registered partial-sum read | Direct SRAM to adder | Removes a path of about 4.8 ns that shared a half cycle |
| Output ring of 128 words | Frame buffer, or one row per pass | Section 8.1 |
| One advance signal | Per-block handshakes | A single stall condition to verify, and the array and the output stage freeze together |

---

## 10. Flip-flops per block

The hierarchical synthesis counts 4,465 flip-flops and the flattened synthesis of the submitted run counts 4,394. The PEs hold 70 % of them.

| Block | Instances | Flip-flops each | Total | What it stores |
|---|--:|--:|--:|---|
| `pe` | 64 | 49 | 3,136 | Active weight 8, shadow weight 8, pixel 8, sum 24, token 1 |
| `pix_stream` | 9 | 58 | 522 | Current word (bytes 1 to 3) 24, prefetched word 32, valid and in-flight bits |
| `pass_tracker` | 11 | 14 | 154 | Pair 5, tile 2, slot 6, done 1 |
| `controller` | 1 | 434 | 434 | Job configuration and pass lengths, the 56-bit input aligner, row and slot counters, step parity, the 8×8-bit feed registers, partial-sum prefetch (2 × 24 bits), exit identity, loader state with a 32-bit half row, token age |
| `out_ring` | 1 | 153 | 153 | Two packers 76, reader and 2-word queue 77 |
| `output_stage` | 1 | 66 | 66 | Stage 1: 1 + 1 + 32 + 5 + 9. Stage 2: 1 + 8 + 9 |
| Total, hierarchical | | | 4,465 | 3,136 + 522 + 154 + 434 + 153 + 66 |
| After flattened synthesis | | | 4,394 | 4,391 `dfrtp_2` and 3 `dfstp_2`. Flattening lets synthesis remove 71 flip-flops that are constant or unused across module borders |

`systolic_array.v`, `mem_subsys.v` and `conv_accel.v` hold no registers of their own. We verified the per-block counts with a hierarchical Yosys synthesis of `rtl/files.f` (`synth -top conv_accel`, without flattening), which reports one count per module. The flattened total comes from `stat.rpt` of the submitted run. Flip-flops take 115,453 µm² of the 449,968 µm² of standard-cell area at synthesis (25.7 %). That area is before placement and differs from the final area in section 15.

---

## 11. Macros and capacity

| Macro | Instance | Organisation | Size | Holds |
|---|---|---|--:|---|
| `sky130_sram_2kbyte_1rw1r_32x512_8` | `u_sram_img` | 512 × 32 bits | 2 KB | Image ring and kernel |
| `sky130_sram_1kbyte_1rw1r_32x256_8` | `u_sram_kp` | 256 × 32 bits | 1 KB | Partial sums and output ring |
| Total | | | 3,072 bytes | 3 KB of the 8 KB budget |

Both macros have one read-write port and one read-only port. Together they cover 475,251 µm², which is 43.2 % of the final area. They sit at (60, 620) and (830, 640), both with orientation S and a halo of 30 µm, and connect to `vccd1` and `vssd1` through the power grid.

---

## 12. Flow settings and results

The flow is LibreLane 3.0.14 with the sky130A PDK (revision `8afc8346a57fe1ab7934ba5a6056ea8b43078e71`). The configuration is `config/config.json`.

### 12.1 Settings and the reason for each

| Setting | Value | Reason |
|---|---|---|
| `CLOCK_PERIOD` | 15 ns | Closes with +2.397 ns of slack. The effective period is 12.603 ns |
| Die area | 1400 × 1100 µm, absolute | Fixed size, so the macro locations are fixed too |
| Macro placement | `u_sram_img` at (60, 620) S, `u_sram_kp` at (830, 640) S, halo 30 µm | Both macros in the upper part of the die, standard cells below |
| `PL_TARGET_DENSITY_PCT` | 55 | Global routing failed at the default density (GRT-0116). At 55 it closes |
| `GRT_ADJUSTMENT` | default | A value of 0.2 made detailed routing stall at 19.7 k violations |
| `GRT_ANTENNA_REPAIR_ITERS`, `RUN_HEURISTIC_DIODE_INSERTION` | 10, true | Antenna repair |
| Violation corners | `nom_tt_025C_1v80` only | See section 13 |
| `MAGIC_DRC_USE_GDS`, `MAGIC_DRC_MAGLEFS`, `ERROR_ON_MAGIC_DRC` | true, SRAM abstract views, true | See section 13 |
| SDC file | none | The flow's generated constraints apply: 3.0 ns IO delay (20 % of the period) and 0.25 ns uncertainty |
| SRAM `.lib` | patched copies in `config/lib/` | See section 14 |

### 12.2 Checks

| Check | Result |
|---|:-:|
| Magic DRC | 0 |
| KLayout DRC | 0 |
| LVS (devices, nets, pins) | 0 |
| Antenna (nets, pins) | 0, 0 |
| XOR | 0 |
| Route DRC | 0 |
| Disconnected pins, overlaps, power grid, latches, lint errors | 0 |

### 12.3 Timing at the typical corner

| | Value |
|---|--:|
| Worst setup slack | +2.397 ns |
| Worst hold slack | +0.236 ns |
| Clock latency | 1.751 to 2.703 ns (a spread of 0.952 ns) |
| Worst clock skew on a setup path | 1.149 ns |

The critical setup path starts at the controller's latched kernel size (`lat_k`, which the netlist names `cfg_k` of stream A0 because it feeds that port), runs through 29 cells (17 gates and 12 buffers) of the input-accept logic, and ends at the `in_ready` output. The data arrives at 9.353 ns. The required time is 15.000 - 0.250 (uncertainty) - 3.000 (output delay) = 11.750 ns. It is a control path to an output port. It is not the multiply-add inside the PE.

### 12.4 Remaining slew, capacitance and fanout violations

These counts are at the typical corner. The flow reports them and we did not repair them.

| Check | Count | Worst value | Limit |
|---|--:|---|---|
| Max slew | 4,742 | 1.72 ns | 0.75 ns |
| Max capacitance | 63 | 0.213 pF on an SRAM `dout` pin | 0.0276 pF on SRAM `dout` pins |
| Max fanout | 2,373 | 25 loads (a clock leaf buffer) | 10 |

- About half of the slew violations (2,367 pins) are antenna-diode pins (27,521 diodes). 407 are resizer fanout buffers. Eight are SRAM inputs, and the worst is `csb0` of the image macro at 0.832 ns.
- 33 of the capacitance violations are SRAM `dout` pins, whose `.lib` limit is only 0.0276 pF. Six are clock buffers, with a worst of 0.323 pF against 0.2 pF.
- The flow ran its default design repair. We did not run post-global-route repair, we did not buffer the SRAM `dout` pins, and we did not reduce the diode count. Any of these changes `final/` and needs a new gate-level simulation run. Setup has +2.397 ns of margin, so we kept the verified run.

---

## 13. Waived checks

Two flow checks are not enforced at their default strictness. The violations of section 12.4 are a third group. No setting waives them, but they remain because we did not repair them. Section 13.1 lists the warnings that also remain in the run.

| Waived check or remaining violation | Setting | Reason | Evidence |
|---|---|---|---|
| Setup, hold, slew and capacitance at the `ss` and `ff` corners | Violation corners limited to `nom_tt_025C_1v80` | The SRAM macros ship `.lib` files for the typical corner only, so the other corners cannot be judged with the macros included | Setup and hold fail only at the three `ss` corners. At `max_ss` the worst slack is -5.96 ns (setup) and -1.19 ns (hold), with 3,261 setup and 76 hold endpoints failing. The `tt` and `ff` corners have no setup or hold violation. At `max_ss` the slew count rises to 30,819 and the capacitance count to 160. The post-CTS resizer also stopped with the warning RSZ-0062 (unable to repair all setup violations) at a worst slack of -2.29 ns on `in_ready` |
| Magic DRC inside the SRAM macros | `MAGIC_DRC_USE_GDS` with `MAGIC_DRC_MAGLEFS` (abstract views of the macros) | The macros are vendor layout and not ours, so Magic checks them through their abstract views and checks our own layout in full | KLayout DRC runs on the final GDS, which contains the macro layout, and reports 0. Magic DRC reports 0 for our own layout |
| Slew, capacitance and fanout limits | None. The violations remain | Repairing them changes `final/` and invalidates the gate-level simulation | Counts in section 12.4. Setup slack is positive with +2.397 ns of margin |

### 13.1 Flow messages that do not change the result

The run also prints warnings and errors that no setting waives and that we did not remove. Table 3 lists each group, its cause and what it affects. None of them changes a check result in section 12.2.

| Message | Count | Cause | Effect |
|---|--:|---|---|
| Verilator `PINMISSING` (lint warnings) | 4 | The two macro instances in `mem_subsys.v` have no `vccd1` and `vssd1` pins in the RTL, because the flow connects the macro power pins through the power grid | None. Lint errors are 0, power-grid violations are 0 and LVS reports 0 |
| `Unknown layer/datatype in boundary` in `error.log` | 72 lines | The bounding-box step of `58-magic-streamout` reads the vendor GDS of both macros. Cells `sky130_fd_bd_sram__openram_dp_cell_*` use layers that are not in the PDK layer map (33/42, 33/43, 22/21, 22/22, 235/0) | The reader skips those shapes in that step. Magic DRC, KLayout DRC, XOR and LVS then report 0 errors |
| Drivers without parasitic annotation (`timing__unannotated_net__count`) and `STA-1650` | 314 drivers | 277 clock-load cells (`clkload*`), 32 and 4 antenna diodes on pins of the kp and img macros, and 1 tie cell. The diode nets are not found in the SPEF | Timing of these nets is computed without extracted wire parasitics. They carry no data signal: clock-load dummies, antenna diodes and a tie cell |
| `GRT-0281` large fanout | 4 nets | `clk` with 4,399 terminals, `rst_n` with 4,395, and two internal nets with 2,234 and 1,277 | The flow buffers `clk` with its clock tree. The fanout violations that remain are counted in section 12.4 |
| `RSZ-0020` floating nets | 2 | Reported by the resizer during design repair | None seen. LVS reports 0 net differences |
| `DRT-0349`, `GPL-0302`, `STA-1140` | 10, 1, 22 | The router skips a `LEF58_ENCLOSURE` rule on layer `mcon`. The placer notes that a density of 0.55 is low for the free area. The patched `.lib` files are read once for each corner | Messages only. Routing DRC is 0 |

*Table 3. Messages that remain in the run.*

---

## 14. The `.lib` side effect

The shipped `.lib` files of the SRAM macros give `addr0`, `addr1` and `wmask0` a `max_transition` of 0.04 ns, which stops the flow with RSZ-0090. `scripts/patch_sram_libs.py` writes copies to `config/lib/` with 0.5 ns on those pins, and the flow configuration points to the copies.

The side effect is in the timing tables. They stop at 0.04 ns input slew, so any slower edge is extrapolated. In our design the SRAM address inputs reach 0.52 to 0.68 ns, which is 13 to 17 times the table range. `csb0` reaches 0.83 ns. The 33 `dout` pins exceed their capacitance limit, so their output delay is extrapolated too. The SRAM setup and hold numbers on those pins are therefore approximate. The slack of the design is far above the likely error, but the reported values for those pins are not exact.

---

## 15. PPA of the submitted run

The reference workload is the two jobs of the cover table. The cycle counts come from the testbench, and the physical numbers come from `final/metrics.json`.

```text
period    = CLOCK_PERIOD - worst setup slack          = 15.000 - 2.397  = 12.603 ns
cycles    = 4,125 (N=64 K=3) + 11,466 (N=64 K=16)                       = 15,591
time      = 15,591 x 12.603 ns                                          = 196.5 us
area      = 625,736 (standard cells) + 475,251 (macros)                 = 1,100,987 um2 = 1.101 mm2
power     = power__total                                                = 36.96 mW
energy    = 36.96 mW x 196.5 us                                         = 7.26 uJ
```

| Metric | Value |
|---|--:|
| Worst setup and hold slack (`nom_tt_025C_1v80`) | +2.397 ns and +0.236 ns |
| Instances | 174,050 placed, of which 88,989 are standard cells and 2 are macros |
| Utilization | 73.6 % (standard cells alone 61.3 %) |
| Standard-cell area | 625,736 µm² (56.8 %) |
| Macro area | 475,251 µm² (43.2 %). The 2 KB macro is about 284,500 µm² and the 1 KB macro about 190,700 µm² |
| Power | 36.96 mW: internal 27.35, switching 9.59, leakage 0.028 |

### 15.1 Throughput of the reference jobs

| Job | Useful multiplies | Cycles | Per cycle | Share of the 64-multiply peak |
|---|--:|--:|--:|--:|
| N=64, K=3 | 62² × 9 = 34,596 | 4,125 | 8.4 | 13 % |
| N=64, K=16 | 49² × 256 = 614,656 | 11,466 | 53.6 | 84 % |

A 3×3 kernel fills 9 of the 64 PEs in a pass, which limits the small-kernel case. Large kernels keep the array busy.

Cycle counts of the public tests: p1 321, p2 453, p3 3,983, p4 345 / 1,510 / 321, p5 932, p6 4,125 / 11,466.

---

## 16. Verification

The output rule is tested at unit level with 1,004,747 vectors. The whole accelerator is tested with 1,169 generated files, the directed and public tests in RTL simulation, and every test file again on the final gate-level netlist. All of them pass.

| Level | What ran | Result |
|---|---|---|
| Output rule (unit) | `tb_os_vectors` on `output_stage.v`: 1,004,747 vectors of `(acc, M, s)`, including 164,348 tile partial sums under random stalls | All match the gold model |
| System, RTL | 1,169 generated files, public tests 6/6, directed tests (`tests/mine`) 37/37, the course-kit testbench 43/43 | All pass |
| System, gate level | The final netlist with the PDK cell and SRAM models, every suite file, 7,875 jobs | 0 failures, 0 X values, 0 interface errors, cycle counts identical to RTL |

- The PE, the array, the memory and the controller are verified through the system tests, whose results are compared word by word with the gold model.
- The suites cover the full range of N, K, M and s, jobs back to back with different configurations, and random stalls on both streams. M and s are chosen so that outputs are not all saturated, because a job of all 255 hides a wrong sum.
- The gate-level runs were split over four machines. The random campaign used the netlist with checksum `a4a8700f73789732d9f2a1e385d541a0`.
- The simulator is Icarus Verilog 12.0.

**A bug the tests found.** After the last pass of a job, the loader prefetches the next tile from the old kernel. If that finished on the edge where the next job was accepted, its update overrode the accept clears, and the new job's first pass used stale weights. It appeared only with output back pressure and back-to-back jobs with K above 8. The accept clears now come after the loader's updates (section 6.5). The directed tests `s8_bigk_out` and `s9_bigk_both` and the fuzz files `f004`, `f030`, `f044` and `f047` catch it. Every bug we planted deliberately was also caught.

The tests and the runs covered many cycles, in RTL simulation and on the final gate-level netlist.

---

## 17. Team

This section records what each member did, based on the repository history on 20 December.

| Member | What they did |
|---|---|
| Ahmed Wagih | Wrote the submitted weight-stationary RTL (all of `rtl/`) and the flow configuration, and ran the submitted flow. Built the test generators and suites and ran the gate-level verification. |
| Abdelrahman Elbana | Created the repository and the first design iteration: testbenches, the input and output sides, a first memory subsystem and controller. The final design replaced that RTL. Ran the first LibreLane runs and fixed early timing and flow settings. |
| Ahmed Mahmoud Kamal | Built level B of the overlapped-jobs bonus, where accepting a job and starting its schedule are separate steps. This work is not part of the base design. |
| Mazen Ahmed | Wrote this document and its diagrams. Checked it against the RTL by simulation and reproduced the submitted metrics with a second LibreLane run. |

*Table 4. What each member did.*

---

## 18. Bonus: overlapped jobs (level B)

### 18.1 What level B does

The base design accepts the next job only after the previous job's done, so while the last results stream out, the input side and the array wait. Level B accepts the next job while the previous one is still computing or sending its words.

- **Accept and start are two events.** A job is accepted as soon as the input side has taken the previous job's last row: `ready = rst_done && !pend_v && !in_kern && !in_img`. Its configuration goes into a pending set, and the input loader starts at once. The loader depends only on its own state, not on the schedule running.
- **The schedule starts later.** When the schedule is empty and the output ring has room, the pending job becomes the schedule job (`sstart`). The pending set is promoted to the schedule set. The trackers, the pixel streams, the feed registers, the partial-sum flags, the shadow-weight loader, the token age and M and s are cleared or loaded there, not at accept.
- **Two kernel banks.** The kernel is stored in one of two banks (`{2'b11, bank, row, word}`), alternating from job to job. The next job's kernel never overwrites the one that is being read.
- **Absolute ring slots.** The 24-row image ring continues across jobs. Each job records the slot of its row 0 (`sbase`), and every pixel stream adds it to its row slot: `(row mod 24 + sbase) mod 24`.
- **When a row may be written.** A row is written only if it is less than 24 rows above what the running schedule still needs (the slowest stream, A7, in pair `p_a7`). A job that has not started cannot run more than 24 rows ahead of its own row 0.
- **The output ring is unchanged.** Its job-clear input is `sstart`. A third job starts only when the oldest job has been sent, so at most three jobs are in flight: one sending from the ring, one running its schedule, and one loading or waiting.

`ready` rises once the last input row is in the SRAM. The handout asks for `ready` "as soon as the input side can take a new job", and before that point the input side cannot take the next job's rows.

### 18.2 Files

- `rtl/files_overlapped.f` lists the shared base files and `rtl/controller_overlapped.v`, `rtl/out_ring_overlapped.v`, `rtl/pix_stream_overlapped.v` and `rtl/conv_accel_overlapped.v`. The top module is still `conv_accel`.
- `config/config_overlapped.json` is the base configuration with only `VERILOG_FILES` changed.
- `final_overlapped/` holds the views of the run `ws1hop_ovB_27e539b_15ns_d55`, under the same file rules as `final/`.
- No file of the base design is changed. The base RTL, `config/config.json` and `final/` are as submitted.

### 18.3 Results

| | Base | Overlapped (level B) |
|---|--:|--:|
| Effective period (15 ns − nom_tt setup slack) | 12.603 ns | 12.749 ns |
| Area (std cells + macros) | 1,100,987 µm² | 1,112,675 µm² |
| Power (`power__total`) | 36.96 mW | 35.72 mW |
| Flip-flops (flattened synthesis) | 4,394 | 4,532 |
| Batch total cycles, p6 (first acceptance to last done) | 15,592 | 15,392 |
| Batch total cycles, 43 files (public + `tests/mine`, 323 jobs) | 1,743,570 | 1,678,896 (−3.7 %) |
| Batch time, 43 files | 21.97 ms | 21.40 ms |

*Table 5. Base and level B.*

- The batch total is measured by `tb/batch_mon.v` from the first acceptance to the last done. For p6 it is 15,592, one more than the 15,591 of section 15, which is the sum of the two jobs' cycles.
- Power is slightly lower although the design has more logic. This is placement variation between runs, not an effect of the design change.
- The gain is small because under output back pressure the output stream is the bottleneck: the next job's words queue in the same 128-word ring. With an unlimited output buffer the bound would be about 20 %.

### 18.4 Flow and verification

- The flow finished with exit code 0. DRC (Magic and KLayout), LVS, antenna and XOR are 0.
- At nom_tt, setup is +2.251 ns and hold is +0.289 ns. Slew and capacitance violations at nom_tt are 4,640 and 67.
- RTL: public 6 of 6, `tests/mine` 37 of 37 and the `ovl` suite 27 of 27 (450 jobs). All words are identical to the base design.
- Gate level on `final_overlapped/nl` (md5 `84f6cfc4371faf528270ff573e51b2e1`): 61 of 61 files, identical to RTL.
- Every job is accepted before the previous job's done.

---

## Appendix: reproducing the results

```bash
# Build the RTL simulation with the course testbench
iverilog -g2005 -o sim.vvp -s tb_conv_accel tb/tb_conv_accel.v -f rtl/files.f \
    "$PDK_ROOT/sky130A/libs.ref/sky130_sram_macros/verilog/sky130_sram_2kbyte_1rw1r_32x512_8.v" \
    "$PDK_ROOT/sky130A/libs.ref/sky130_sram_macros/verilog/sky130_sram_1kbyte_1rw1r_32x256_8.v"

# Run one test and compare with the expected output
vvp -n sim.vvp +test=tests/public/p1        # writes tests/public/p1.out
python3 scripts/check.py tests/public/p1    # compares p1.out with p1.exp

# Run a whole folder of tests, in RTL or on a gate-level netlist, in parallel
scripts/runverif.sh <test_dir> <result_dir> [rtl | gls <netlist.v>] [-j N]
python3 scripts/check.py <result_dir>

# Physical flow
librelane config/config.json
```

Use the system Icarus Verilog 12 for gate-level runs. Version 13 breaks the SRAM models. The metrics quoted in this document are in `final/metrics.json`.
