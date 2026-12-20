# systolic-array-accelerator

A 2D convolution accelerator for CMPG307, taken from RTL to GDS in sky130 with LibreLane 3.0.14.
It uses an 8 × 8 weight-stationary systolic array with one hop per cycle and two SRAM macros
(3 KB). It runs N = 16..64 and K = 2..16, and accepts jobs back to back.

The submitted run is `ws1hop_8372064_15ns_d55` (`final/`). It has a 12.603 ns effective period,
an area of 1.101 mm², and uses 36.96 mW. The design is described in [docs/design.md](docs/design.md),
and its verification in [docs/verification.md](docs/verification.md).

## Layout

| Path | Content |
|---|---|
| `rtl/` | RTL, Verilog-2005; the top module `conv_accel` is in `rtl/conv_accel.v` |
| `rtl/files.f` | RTL file list in compile order (the PDK macro models are not listed) |
| `tb/` | Testbenches: the course testbench, unit testbenches and monitors (below) |
| `tests/public/` | Public tests (`.in` jobs, `.exp` expected outputs) |
| `tests/mine/` | Our directed tests (`s*`), fuzz tests (`f*`) and random tests (`r*`), in the same format |
| `model/gold.py` | Course gold model; writes the expected output of any job |
| `scripts/` | Test checking, test generators and the regression runner (below) |
| `config/config.json` | LibreLane configuration of the submitted run |
| `config/lib/` | Fixed copies of the SRAM `.lib` files (`scripts/patch_sram_libs.py`) |
| `final/` | The submitted run's `final/` folder (without `odb/`, `mag/`, `mag_gds/`, `klayout_gds/`; GDS gzipped) |
| `docs/` | Design document and verification report |

## Requirements

- Icarus Verilog **12.0** at `/usr/bin/iverilog` (`iverilog -V`). Icarus 13 in the LibreLane
  nix-shell can't read the PDK SRAM models.
- The sky130 PDK installed by the course guide. The commands below use
  `PDK=$PDK_ROOT/sky130A/libs.ref`, with
  `PDK_ROOT=~/.ciel/ciel/sky130/versions/8afc8346a57fe1ab7934ba5a6056ea8b43078e71`.
- Python 3 for `scripts/` and `model/`.

Run every command from the repository root.

## Running a test on the full design (RTL)

```sh
S=$PDK/sky130_sram_macros/verilog
iverilog -g2005 -o sim.vvp tb/tb_conv_accel.v -f rtl/files.f \
    $S/sky130_sram_1kbyte_1rw1r_32x256_8.v $S/sky130_sram_2kbyte_1rw1r_32x512_8.v
vvp -n sim.vvp +test=tests/public/p1        # writes tests/public/p1.out
python3 scripts/check.py tests/public/p1    # compares p1.out with p1.exp
```

`python3 scripts/check.py tests/public` checks every test in a folder; the exit code is 0
only when every test passes.

## Gate-level simulation of the submitted netlist

```sh
iverilog -g2005 -DFUNCTIONAL -DUNIT_DELAY=#0 -o gls.vvp tb/tb_conv_accel.v final/nl/conv_accel.nl.v \
    $PDK/sky130_fd_sc_hd/verilog/primitives.v $PDK/sky130_fd_sc_hd/verilog/sky130_fd_sc_hd.v \
    $S/sky130_sram_1kbyte_1rw1r_32x256_8.v $S/sky130_sram_2kbyte_1rw1r_32x512_8.v
vvp -n gls.vvp +test=tests/public/p1
```

## Regression runner

`scripts/runverif.sh` runs every test of a folder in parallel, then checks the results and
writes a `SUMMARY` file:

```sh
scripts/runverif.sh tests/mine results/mine                                   # RTL
scripts/runverif.sh tests/public results/gls gls final/nl/conv_accel.nl.v -j 8  # gate level
```

It silences the `$display` lines of the SRAM models (their behaviour is unchanged). In RTL mode it
also loads `tb/cov_mon.v`, which counts the corner cases each test reaches (stall kinds, ring full,
back-to-back jobs) into the logs.

## Unit testbenches

Each one is self-checking and prints `..._TESTS_PASSED` or `..._TESTS_FAILED`:

| Testbench | Unit | What it checks |
|---|---|---|
| `tb/tb_pe.v` | `pe.v` | MAC, pixel and token pass-through, shadow weight shifts (also during a stall), weight switch on the token, stall, a mid-run reset; random inputs against a model |
| `tb/tb_systolic_array.v` | `systolic_array.v` | Every sum leaving the 64-PE chain against a closed-form model of the snake (the pixel each PE sees, the weight switch as the token passes); two weight sets loaded through the shadow chain, one while computing; random stalls |
| `tb/tb_output_stage.v` | `output_stage.v` | `min(round(acc × M / 2^s), 255)` with halves rounding up: s = 0 and 31, exact halves, saturation, the largest sum, every M; partial sums passing unchanged; metadata; stalls |
| `tb/tb_os_vectors.v` | `output_stage.v` | The same rule against 1,004,747 vectors from the gold model (`scripts/mkosvec.py`) |
| `tb/tb_mem_subsys.v` | `mem_subsys.v` | Both SRAM macros through every port the design uses, with the PDK models: full and byte-masked writes, reads on both ports, a read during a write |
| `tb/tb_out_ring.v` | `out_ring.v` | Output packing and reordering: every output size O = 1..63, the interleaved rows of the array, masked writes, words leaving in row-major order with the last word zero-padded, `all_sent`; random gaps, read-grant loss and output back-pressure that fills the 128-word ring |

```sh
iverilog -g2005 -o pe.vvp   tb/tb_pe.v rtl/pe.v                                      && vvp -n pe.vvp
iverilog -g2005 -o sa.vvp   tb/tb_systolic_array.v rtl/systolic_array.v rtl/pe.v     && vvp -n sa.vvp
iverilog -g2005 -o os.vvp   tb/tb_output_stage.v rtl/output_stage.v                  && vvp -n os.vvp
iverilog -g2005 -o ring.vvp tb/tb_out_ring.v rtl/out_ring.v                          && vvp -n ring.vvp
iverilog -g2005 -o mem.vvp  tb/tb_mem_subsys.v rtl/mem_subsys.v \
    $S/sky130_sram_1kbyte_1rw1r_32x256_8.v $S/sky130_sram_2kbyte_1rw1r_32x512_8.v      && vvp -n mem.vvp
python3 scripts/mkosvec.py vec.txt
iverilog -g2005 -o osv.vvp  tb/tb_os_vectors.v rtl/output_stage.v                    && vvp -n osv.vvp +vec=vec.txt
```

The controller (`controller.v`, `pix_stream.v`, `pass_tracker.v`), including the input word
aligner, is tested on the full design with `tb/tb_conv_accel.v`, using the public tests, the
tests in `tests/mine` and the generated suites.

## Generating tests

All generators write tests with `model/gold.py`, in the format of the public tests:

- `scripts/mkverif.py <suite> <dir>`: the verification suites: every size, position-revealing
  images, back-to-back leakage, handshake sweeps, bulk random. M and s are chosen so that the
  outputs spread over 0..255.
- `scripts/mkfuzz.py` and `scripts/mkhidden.py`: random and hidden-test-style files.
- `scripts/mkosvec.py`: output-rule vectors for `tb/tb_os_vectors.v`.

## Running the flow

```sh
python3 scripts/patch_sram_libs.py          # writes config/lib/ (already committed)
cd ~/librelane && nix-shell --run "cd <repo> && librelane --run-tag <tag> config/config.json"
```

## Overlapped version (bonus)

Level B of the overlapped-jobs bonus accepts the next job while the current one is still running. It uses these files, and no base file is changed:

- `rtl/files_overlapped.f`: the shared base files plus `rtl/controller_overlapped.v`, `rtl/out_ring_overlapped.v`, `rtl/pix_stream_overlapped.v` and `rtl/conv_accel_overlapped.v` (the top module is still `conv_accel`).
- `config/config_overlapped.json`: the base configuration with only `VERILOG_FILES` changed.
- `final_overlapped/`: the views of the flow run of this version.

RTL test of one file (`<sram1k.v>` and `<sram2k.v>` are the two SRAM models of the PDK):

```sh
iverilog -g2005 -o ov.vvp tb/tb_conv_accel.v -f rtl/files_overlapped.f <sram1k.v> <sram2k.v>
vvp -n ov.vvp +test=tests/public/p1
```

Gate level: compile the same testbench with `final_overlapped/nl/conv_accel.nl.v` as in the gate-level section above.

Regression of a folder, on the overlapped RTL:

```sh
RTLF=rtl/files_overlapped.f scripts/runverif.sh <test_dir> <result_dir> rtl
```

and on its gate-level netlist:

```sh
scripts/runverif.sh <test_dir> <result_dir> gls final_overlapped/nl/conv_accel.nl.v
```

The `ovl` suite of `scripts/mkverif.py` builds the job-boundary tests, and `tb/batch_mon.v` and `tb/ovl_mon.v` measure the batch total and count the boundary cases.
