# HW Convolution Accelerator

**An 8×8 weight-stationary systolic array that computes 2D convolution on 8-bit images**, taken from RTL to GDS in sky130A.

 Every multiply-accumulate of every output pixel happens in the array. The image, the kernel, the partial sums and the output queue live in two SRAM macros (3 KB in total).

| Clock target | Worst setup slack | Effective period | Reference workload | Area | Power | Energy | SRAM | Flip-flops |
|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|
| 15 ns | +2.397 ns | 12.603 ns | 15,591 cycles, 196.5 µs | 1.101 mm² | 36.96 mW | 7.26 µJ | 3 KB of 8 KB | 4,394 |

The reference workload is two jobs: N=64 with K=3, and N=64 with K=16. All figures come from the submitted run (`final/metrics.json`) and from the cycle counts of its testbench runs. Section 15 shows the arithmetic.

---

## Design guide

The table follows the order of the document. Sections 1 to 9 describe the architecture, sections 10 to 15 give the numbers behind it, and sections 16 and 17 cover verification and the team.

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
| A | Appendix | Commands to reproduce the results | [Appendix](#appendix-reproducing-the-results) |

### Terms

| Term | Meaning |
|---|---|
| N, K, O | Image size, kernel size, output size. O = N - K + 1 |
| M, s | Output scale and shift. `out = min(round(acc * M / 2^s), 255)` |
| Step | A clock cycle in which the schedule advances. A stall freezes every step-based register |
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
| `controller.v` | Job FSM, input aligner, schedule, feed registers, weight loader, port arbiter | 433 | [§6](#6-controller) |
| `conv_accel.v` | Top level. Connects the blocks and holds no logic | 0 | this section |

---

## 3. Compute core

The array has 64 identical PEs. Each value moves one PE per clock cycle. The partial sum of one output pixel travels through all 64 PEs and gains one product in each of them.

### 3.1 The processing element

A PE holds one weight. Everything else passes through registers to its neighbours.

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

The sum is 24 bits wide because the largest possible value is 256 weights × 255 × 255 = 16,646,400, which is below 2²⁴ = 16,777,216. When `stall` is high, the pixel, sum, token and active weight registers hold their values. The shadow register `w_sh` keeps shifting, because it only changes while the array computes.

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

Number the feed slots `i = 0, 1, 2, ...`, one pixel per row feed per cycle. A pixel fed in slot `i` into column 0 is at column `c` at time `i + c`. A sum that enters row 0 in slot `s0` is at chain position `u` (column `7 - u`) at time `s0 + u`. They meet when

```text
i + (7 - u) = s0 + u        which gives        i = s0 - 7 + 2u
```

Consecutive chain positions therefore meet pixels two slots apart. Odd rows give the same result with mirrored geometry. For K = 8 and kernel row 0, a sum that enters in slot `s0` meets the following pixels:

| Chain position `u` | Column | Weight | Pixel slot |
|:-:|:-:|:-:|:-:|
| 0 | 7 | W[0][0] | s0 - 7 |
| 1 | 6 | W[0][1] | s0 - 5 |
| 2 | 5 | W[0][2] | s0 - 3 |
| 3 to 5 | 4 to 2 | W[0][3] to W[0][5] | s0 - 1, s0 + 1, s0 + 3 |
| 6 | 1 | W[0][6] | s0 + 5 |
| 7 | 0 | W[0][7] | s0 + 7 |

All eight slots have the same parity, so they carry the same problem. They hold the eight consecutive pixels `X[0][j]` to `X[0][j+7]` of one image row. The next 56 chain positions do the same for kernel rows 1 to 7. The controller delays the pixel stream of each row so that the slots line up (section 4.4).

Two problems are interleaved because a sum skips every second slot. It advances two slots in the pixel time frame for each PE it passes. The skipped slots carry a second problem:

```text
feed slot :  0   1   2   3   4   5   6   7   ...
problem   :  B   A   B   A   B   A   B   A
             B = output row 2p, odd steps      A = output row 2p+1, even steps
```

The sums of problem B and problem A enter the chain on alternate steps, and each only meets pixels of its own problem. In steady state all 64 PEs do one useful multiply-accumulate in every cycle.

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

A pass has `L` slots. Slot `n` carries pixel column `8*kc + n`.

| Case | Pass length `L` |
|---|---|
| K up to 8 | `L = N` |
| K above 8, tile column `kc = 0` | `L0 = max(O + 7, 41)` |
| K above 8, tile column `kc = 1` | `L1 = max(N - 8, O + 4, 41)` |

`O + 7` is the window of an 8-wide tile that must cover O outputs. `N - 8` is the number of pixel columns left for the second tile column (`N - 8 = O + K - 9`). The floor of 41 slots and the `O + 4` term keep the chain and the partial-sum write-back from overlapping. **TODO: confirm the exact reason for the two minimums with the author of the controller.**

One slot lasts two cycles. The table compares the schedule with the measured cycle counts.

| Job | Pairs and slots | Schedule cycles | Measured cycles | Difference |
|---|---|--:|--:|--:|
| N=64, K=3 | 31 pairs × 64 slots × 2 | 3,968 | 4,125 | 157 |
| N=64, K=16 | 25 pairs × 4 passes × 56 slots × 2 | 11,200 | 11,466 | 266 |

The difference is the startup, the weight loads, and the drain of the chain and the output path.

### 4.3 `pass_tracker.v`: where am I in the schedule

Every consumer of the schedule needs to know the current pair, tile and slot. The consumers are the pixel streams, the chain entry and the chain exit. Instead of broadcasting one counter, each consumer has its own small counter that starts a fixed number of slots after the first one.

```text
pass_tracker: slot n (6 bits), tile kt (2), pair p (5), done (1)   = 14 flip-flops
11 trackers:  B0, A0 to A7 (one per pixel stream), A8 and A9 (mark the chain exit)
```

The counters advance in the order slot, then tile, then pair, so the four tiles of one pair run back to back. A tracker also reports the next pass, which lets a pixel stream prefetch across a pass boundary. The eleven trackers cost 154 flip-flops.

### 4.4 `pix_stream.v`: one pixel per slot for each array row

Nine streams feed the array. B0 reads image row `2p`. A0 to A7 read image rows `2p + 1 + r`, and 8 rows lower for the second tile row of a large kernel. In pass `(p, kt)` and slot `n`, a stream delivers

```text
pixel = image[2p + ROWOFS + 8*kr][8*kc + n]      (0 if the row or column is outside the image or kernel)
```

- A stream reads 32-bit words from the image ring, 4 pixels per word. It holds the word in use and prefetches the next word as soon as the prefetch register is free. This takes 58 flip-flops per stream.
- When a needed word has not arrived, the stream raises `starve` and the controller freezes the whole schedule.
- Stream B0 starts first. Stream A_r starts `8r + 7` steps after B0 (its tracker is enabled when the slot counter `sig` reaches `4r + 4`). This stagger lines up the rows as the snake chain requires.

---

## 5. Memory

Two SRAM macros hold all bulk data and take 3,072 bytes of the 8 KB budget. The image does not fit in a macro, so it passes through a ring of 24 rows.

### 5.1 Address maps

```text
u_sram_img (512 words of 32 bits)
  [  0 .. 383]  image ring   24 rows x 16 words   addr = {row slot[4:0], word[3:0]}
  [384 .. 447]  kernel       16 rows x  4 words   addr = {3'b110, row[3:0], word[1:0]}
  [448 .. 511]  unused
u_sram_kp (256 words of 32 bits)
  [  0 .. 127]  partial sums (K above 8)          addr = {1'b0, m[5:0], problem}
  [128 .. 255]  output ring  128 packed words     addr = {1'b1, word[6:0]}
```

### 5.2 Why a ring, and why 24 rows

A 64×64 image is 4,096 bytes, which is more than the 2 KB macro. The pixel streams only need a sliding window of rows, so the image goes through a ring.

- The loader may write image row `r` only while `r < 2*p_A7 + 24`, or after stream A7 has finished. A7 is the slowest stream. It still needs rows from `2*p_A7`, so the window is 24 rows long and starts at the slowest reader.
- The write slot and the read slot are both `row mod 24`.
- 24 is the largest ring that fits below the kernel area: 24 rows × 16 words = 384, which is where the kernel starts. A pass reads up to 17 image rows (K = 16), and the extra rows let the loader run ahead. **TODO: the smallest ring depth that still passes all tests has not been measured.**

### 5.3 Ports and arbitration

| Port | Users, highest priority first |
|---|---|
| `u_sram_img` port 0 (read and write) | stream B0, stream A0, stream A7, shadow-weight reads, kernel and image writes |
| `u_sram_img` port 1 (read) | streams A1 to A6 |
| `u_sram_kp` port 0 (write) | partial-sum writes and output-ring writes, which never happen in the same cycle |
| `u_sram_kp` port 1 (read) | partial-sum reads (problem B first), then output-ring reads |

Image port 1 serves six streams. Each stream needs one word per 8 cycles, so the six together use 6 of every 8 cycles (75 %), and each request is served within 7 cycles.

### 5.4 Registered partial-sum read

The SRAM output is valid only after the falling clock edge. Feeding it straight into the entry PE put the SRAM read, the entry mux and the 8×8 multiply-add into one half-cycle path of about 4.8 ns. The read is therefore captured one step early into a register (`psb_d` and `psa_d`), and the chain entry takes the value only from that register.

### 5.5 What stays in flip-flops

Registers hold only the working set: the operands moving through the array, the weights inside the PEs, the words in transit in the pixel streams and the aligner, and the control state. The image rows, the kernel, the partial sums and the output words are all in the macros.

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
| Compute one output row per pass | A sum meets a pixel only every second slot, so half of all slots would be idle and every job would take about twice as long |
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
| Weight-stationary dataflow | Output-stationary | On the reference workload, an output-stationary design measured 291 µs, 1.246 mm² and 28.8 µJ. The first weight-stationary run measured 206 µs, 1.091 mm² and 7.05 µJ. Weight-stationary needs 0.71× the time, 0.88× the area and 0.24× the energy. Both runs are from the 16 December design point and are not the final numbers |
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

The design has 4,464 flip-flops before optimisation and 4,394 after flattened synthesis. The PEs hold 70 % of them.

| Block | Instances | Flip-flops each | Total | What it stores |
|---|--:|--:|--:|---|
| `pe` | 64 | 49 | 3,136 | Active weight 8, shadow weight 8, pixel 8, sum 24, token 1 |
| `pix_stream` | 9 | 58 | 522 | Current word (bytes 1 to 3) 24, prefetched word 32, valid and in-flight bits |
| `pass_tracker` | 11 | 14 | 154 | Pair 5, tile 2, slot 6, done 1 |
| `controller` | 1 | 433 | 433 | Job configuration and pass lengths, the 56-bit input aligner, row and slot counters, step parity, the 8×8-bit feed registers, partial-sum prefetch (2 × 24 bits), exit identity, loader state with a 32-bit half row, token age |
| `out_ring` | 1 | 153 | 153 | Two packers 76, reader and 2-word queue 77 |
| `output_stage` | 1 | 66 | 66 | Stage 1: 1 + 1 + 32 + 5 + 9. Stage 2: 1 + 8 + 9 |
| Total, hierarchical | | | 4,464 | |
| After flattened synthesis | | | 4,394 | 4,391 `dfrtp_2` and 3 `dfstp_2`. Flattening removes 70 constant or unused bits |

`systolic_array.v`, `mem_subsys.v` and `conv_accel.v` hold no registers of their own. The per-block counts come from a hierarchical synthesis run. The flattened total comes from `stat.rpt` of the submitted run. Flip-flops take 115,453 µm² of the 449,968 µm² of standard-cell area at synthesis (25.7 %). That area is before placement and differs from the final area in section 15.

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
| Clock latency | 1.751 to 2.703 ns, skew 0.952 ns |

The critical setup path starts at a `pix_stream` configuration register (`cfg_k`), runs through about 30 cells of the controller's input-accept logic, and ends at the `in_ready` output. The data arrives at 9.353 ns. The required time is 15.000 - 0.250 (uncertainty) - 3.000 (output delay) = 11.750 ns. It is a control path to an output port. It is not the multiply-add inside the PE.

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

Two flow checks are not enforced at their default strictness. The violations of section 12.4 are a third group. No setting waives them, but they remain because we did not repair them.

| Waived check | Setting | Reason | Evidence |
|---|---|---|---|
| Setup, hold, slew and capacitance at the `ss` and `ff` corners | Violation corners limited to `nom_tt_025C_1v80` | The SRAM macros ship `.lib` files for the typical corner only, so the other corners cannot be judged with the macros included | At the `ss` corner the run reports setup -5.96 ns and hold -1.19 ns |
| Magic DRC inside the SRAM macros | `MAGIC_DRC_USE_GDS` with `MAGIC_DRC_MAGLEFS` (abstract views of the macros) | The macros are vendor layout and not ours, so Magic checks them through their abstract views and checks our own layout in full | KLayout DRC reports 0. **TODO: attach the result of the full-GDS Magic DRC, which is still to be produced** |
| Slew, capacitance and fanout limits | None. The violations remain | Repairing them changes `final/` and invalidates the gate-level simulation | Counts in section 12.4. Setup slack is positive with +2.397 ns of margin |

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

The output rule is tested exhaustively at unit level. The whole accelerator is tested with 1,169 generated files, the directed and public tests in RTL simulation, and every test file again on the final gate-level netlist. All of them pass.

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

The full plan and results are in [`Verification and Testing.md`](Verification%20and%20Testing.md).

---

## 17. Team

| Member | Contribution |
|---|---|
| TODO | |
| TODO | |
| TODO | |
| TODO | |

---

## Appendix: reproducing the results

```bash
# Build the RTL simulation with the course testbench
iverilog -g2005 -o sim.vvp -s tb_conv_accel tb/tb_conv_accel.v -f rtl/files.f \
    "$PDK_ROOT/sky130A/libs.ref/sky130_sram_macros/verilog/sky130_sram_2kbyte_1rw1r_32x512_8.v" \
    "$PDK_ROOT/sky130A/libs.ref/sky130_sram_macros/verilog/sky130_sram_1kbyte_1rw1r_32x256_8.v"

# Run one test and compare with the expected output
vvp -n sim.vvp +test=tests/public/p1 +out=p1.out
python3 scripts/check.py tests/public/p1

# Run a whole folder of tests, in RTL or on a gate-level netlist, in parallel
scripts/runverif.sh <test_dir> <result_dir> [rtl | gls <netlist.v>] [-j N]
python3 scripts/check.py <result_dir>

# Physical flow
librelane config/config.json
```

Use the system Icarus Verilog 12 for gate-level runs. Version 13 breaks the SRAM models. The metrics quoted in this document are in `final/metrics.json`.
