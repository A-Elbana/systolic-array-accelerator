# systolic-array-accelerator

A systolic-array accelerator for 2D convolution, taken from RTL to GDS in the sky130 process.

## Architecture at a glance

- **Compute:** 8×8 output-stationary systolic array (`pe.v`, `systolic_array.v`). One pass of
  the array computes **one whole output row**: PE(r, c) computes output column `8·(7−r) + c`, so
  draining the array (bottom row first) yields the row already in row-major order.
- **Memory** (`mem_subsys.v`), 5 KB of PDK SRAM in 3 macros:

  | Instance | Macro | Holds |
  |---|---|---|
  | `u_mem.u_img_sram0` | `sky130_sram_2kbyte_1rw1r_32x512_8` | image, even words |
  | `u_mem.u_img_sram1` | `sky130_sram_2kbyte_1rw1r_32x512_8` | image, odd words |
  | `u_mem.u_kern_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | kernel (≤ 64 words) |

  There is no output SRAM: results go from the array straight to 4 `output_stage` lanes →
  `out_packer` (1–4 pixels per clock into 32-bit words) → `skid_buffer`. Two feed lanes load 8 row registers with 4 pixels each on a
  turn-taking schedule, so the array gets 8 pixels every clock.
- **Control** (`controller.v`): one FSM. It loads the kernel and the image, then runs one pass
  per output row (feed, weights, clear) and drains 4 output pixels per clock. `conv_accel.v`
  wires the blocks together. Design: [docs/superpowers/specs/2026-12-14-controller-top-design.md](docs/superpowers/specs/2026-12-14-controller-top-design.md).
- **Graded workload (p6):** 4,813 cycles (N=64, K=3) + 20,986 cycles (N=64, K=16) = 25,799.
- **Why, and how to go back** to 8×8 tiles with a 1 KB output reorder SRAM:
  [docs/mem_subsys_explained.md](docs/mem_subsys_explained.md), section 6.
  The full review is in [docs/review.md](docs/review.md).

## Running the tests

Everything is run from the repository root. Simulations need the PDK SRAM models; the scripts
find them under `~/.ciel` (set `PDK=<path to sky130A>` to override). The SRAM models have no
`` `timescale ``, so on any hand-written command the testbench goes **first** and the models
**last** (they inherit the testbench's 1 ns).

### Whole design (official testbench)

```sh
scripts/run_tests.sh tests/public            # the public tests p1–p6
scripts/run_tests.sh tb/tests                # our own stress tests
scripts/run_tests.sh tests/public/p6         # one test
```

`run_tests.sh` compiles `tb/tb_conv_accel.v` with `rtl/files.f` and the SRAM models, runs each
test (writing `<test>.out`), then `scripts/check.py`. It exits 0 only when every test passes.
For a waveform, compile as the script does and run `vvp -n sim.vvp +test=<test> +vcd`.

Our own tests are generated with the gold model by `tb/tests/make_tests.sh` (8 tests, 113 jobs:
every K at N = 64, an N sweep, a thinned N × K cross product (every K with three N), odd sizes,
extreme values, heavy stalls on both streams, back-to-back jobs, every end-of-job packing case).

### Lint

```sh
scripts/lint.sh        # Verilator -Wall on rtl/files.f; needs verilator (LibreLane nix-shell)
```

Exits 0 only when our RTL has no warnings at all; there are no lint waivers in the RTL. The PDK
SRAM models' own warnings are hidden.

### Block testbenches

```sh
scripts/run_unit_tests.sh
```

| Testbench | Covers | Pass line |
|---|---|---|
| `tb/tb_pe.v` | `pe` | `ALL_PE_TESTS_PASS` |
| `tb/tb_systolic_array.v` | `pe`, `systolic_array` | `ALL_ARRAY_TESTS_PASS` |
| `tb/tb_output_stage.v` | `output_stage` | `ALL_OUTPUT_STAGE_TESTS_PASS` |
| `tb/tb_io_side.v` | `out_packer` (1–4 pixels per clock), `skid_buffer #(33)` | `PASS: All tb_io_side tests` |
| `tb/tb_mem_subsys.v` | `mem_subsys` + PDK SRAM models | `ALL_MEM_SUBSYS_TESTS_PASS` |
| `tb/tb_array_feed.v` | `mem_subsys` feeding `systolic_array` for whole jobs with real SRAM models: one output row per pass (the design), plus 8×8 tiles (kept for a possible revert) | `ALL_ARRAY_FEED_TESTS_PASS` |

One by hand, for example:

```sh
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
M=$PDK/libs.ref/sky130_sram_macros/verilog
iverilog -g2005 -s tb_array_feed -o array_feed tb/tb_array_feed.v rtl/pe.v rtl/systolic_array.v \
    rtl/mem_subsys.v $M/sky130_sram_2kbyte_1rw1r_32x512_8.v $M/sky130_sram_1kbyte_1rw1r_32x256_8.v
vvp -n array_feed > array_feed.log
```

`tb_io_side` writes a waveform only when run with `vvp <sim> +vcd`.

`rtl/files.f` lists every RTL file in compile order and no PDK models (the grader adds them).
