#!/usr/bin/env bash
# run_unit_tests.sh - runs every block-level testbench in tb/ and prints its result line.
# Exit status: 0 only when every testbench prints its pass line.
set -uo pipefail
cd "$(dirname "$0")/.."
PDK=${PDK:-$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A 2>/dev/null | head -1)}
M=$PDK/libs.ref/sky130_sram_macros/verilog
SRAM="$M/sky130_sram_2kbyte_1rw1r_32x512_8.v $M/sky130_sram_1kbyte_1rw1r_32x256_8.v"
D=$(mktemp -d)
fail=0
run() {   # name, pass pattern, files...
    local name=$1 pat=$2; shift 2
    if ! iverilog -g2005 -s "$name" -o "$D/$name" "$@" 2>"$D/$name.err"; then
        echo "$name: COMPILE ERROR"; cat "$D/$name.err"; fail=1; return
    fi
    vvp -n "$D/$name" > "$D/$name.log" 2>&1
    if grep -q "$pat" "$D/$name.log"; then echo "$name: $(grep -m1 "$pat" "$D/$name.log")"
    else echo "$name: FAIL (log $D/$name.log)"; tail -5 "$D/$name.log"; fail=1; fi
}
run tb_pe             ALL_PE_TESTS_PASS            tb/tb_pe.v rtl/pe.v
run tb_systolic_array ALL_ARRAY_TESTS_PASS         tb/tb_systolic_array.v rtl/pe.v rtl/systolic_array.v
run tb_output_stage   ALL_OUTPUT_STAGE_TESTS_PASS  tb/tb_output_stage.v rtl/output_stage.v
run tb_io_side        "PASS: All tb_io_side"       tb/tb_io_side.v rtl/skid_buffer.v rtl/out_packer.v
# shellcheck disable=SC2086
run tb_mem_subsys     ALL_MEM_SUBSYS_TESTS_PASS    tb/tb_mem_subsys.v rtl/mem_subsys.v $SRAM
# shellcheck disable=SC2086
run tb_array_feed     ALL_ARRAY_FEED_TESTS_PASS    tb/tb_array_feed.v rtl/pe.v rtl/systolic_array.v rtl/mem_subsys.v $SRAM
exit $fail
