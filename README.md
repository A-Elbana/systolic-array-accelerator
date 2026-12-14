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

  There is no output SRAM: results go from the array straight to `output_stage` →
  `out_packer` → `skid_buffer`. Two feed lanes load 8 row registers with 4 pixels each on a
  turn-taking schedule, so the array gets 8 pixels every clock.
- **Why, and how to go back** to 8×8 tiles with a 1 KB output reorder SRAM:
  [docs/mem_subsys_explained.md](docs/mem_subsys_explained.md), section 6.
  The full review is in [docs/review.md](docs/review.md).

## Testing an RTL module

From the repository root, compile a module's testbench with Icarus Verilog and run it with `vvp`:

```sh
iverilog -g2005 -o <module> tb/tb_<module>.v -f rtl/files.f
vvp <module> > <module>.log
```

Replace each `<module>` placeholder with the module name. Use its matching testbench at `tb/tb_<module>.v`. The RTL file list includes the module dependencies.

| Testbench | Covers | Pass line |
|---|---|---|
| `tb/tb_pe.v` | `pe` | `ALL_PE_TESTS_PASS` |
| `tb/tb_systolic_array.v` | `pe`, `systolic_array` | `ALL_ARRAY_TESTS_PASS` |
| `tb/tb_output_stage.v` | `output_stage` | `ALL_OUTPUT_STAGE_TESTS_PASS` |
| `tb/tb_io_side.v` | `out_packer`, `skid_buffer` | `PASS: All tb_io_side tests` |
| `tb/tb_mem_subsys.v` | `mem_subsys` + PDK SRAM models | `ALL_MEM_SUBSYS_TESTS_PASS` |
| `tb/tb_array_feed.v` | `mem_subsys` feeding `systolic_array` for whole jobs with real SRAM models: one output row per pass (the design), plus 8×8 tiles (kept for a possible revert) | `ALL_ARRAY_FEED_TESTS_PASS` |

`tb_io_side` writes a waveform only when run with `vvp <module> +vcd`.

### Testing `mem_subsys` (needs the PDK SRAM models)

`mem_subsys.v` is not yet in `rtl/files.f` (it will be added with `controller.v` and `conv_accel.v`; until then `files.f` must stay compilable without the SRAM models), and its SRAM models come from the PDK. The testbench must come **before** the models on the command line: the models have no `` `timescale `` and inherit the testbench's 1 ns.

```sh
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
M=$PDK/libs.ref/sky130_sram_macros/verilog
iverilog -g2005 -s tb_mem_subsys -o mem_subsys tb/tb_mem_subsys.v rtl/mem_subsys.v \
    $M/sky130_sram_2kbyte_1rw1r_32x512_8.v $M/sky130_sram_1kbyte_1rw1r_32x256_8.v
vvp mem_subsys > mem_subsys.log
```

The feeder + array test also needs `pe.v` and `systolic_array.v`:

```sh
iverilog -g2005 -s tb_array_feed -o array_feed tb/tb_array_feed.v rtl/pe.v rtl/systolic_array.v \
    rtl/mem_subsys.v $M/sky130_sram_2kbyte_1rw1r_32x512_8.v $M/sky130_sram_1kbyte_1rw1r_32x256_8.v
vvp array_feed > array_feed.log
```
