#!/usr/bin/env bash
# run_tests.sh - compiles conv_accel with the official testbench and runs tests on it.
#
#   scripts/run_tests.sh tests/public/p1 tests/public/p6     # chosen tests (no extension)
#   scripts/run_tests.sh tests/public tb/tests               # every *.in in these folders
#
#   NETLIST=final/nl/conv_accel.nl.v scripts/run_tests.sh tests/public   # gate-level (GLS)
#
# Each test writes <test>.out next to its .in; scripts/check.py then compares it with <test>.exp.
# The testbench comes first and the PDK SRAM models last: the models have no `timescale and
# must inherit the testbench's 1 ns. Set PDK to override the sky130A path.
# With NETLIST set, the netlist and the sky130_fd_sc_hd cell models replace rtl/files.f; the
# cells are simulated without delays (UNIT_DELAY empty), as the grader does.
# Tests run in parallel (JOBS, default: number of CPUs).
# Exit status: 0 only when every test passes.
set -euo pipefail
cd "$(dirname "$0")/.."

PDK=${PDK:-$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A 2>/dev/null | head -1)}
M=$PDK/libs.ref/sky130_sram_macros/verilog
[ -d "$M" ] || { echo "run_tests.sh: SRAM models not found under $M (set PDK)"; exit 2; }
[ $# -ge 1 ] || { echo "usage: $0 <test or folder>..."; exit 2; }

tests=()
for a in "$@"; do
    if [ -d "$a" ]; then
        for f in "$a"/*.in; do tests+=("${f%.in}"); done
    else
        tests+=("${a%.in}")
    fi
done

if [ -z "${SIM:-}" ]; then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    SIM=$tmp/sim.vvp
fi
SRAMS=("$M/sky130_sram_2kbyte_1rw1r_32x512_8.v" "$M/sky130_sram_1kbyte_1rw1r_32x256_8.v")
if [ -n "${NETLIST:-}" ]; then
    C=$PDK/libs.ref/sky130_fd_sc_hd/verilog
    iverilog -g2012 -DFUNCTIONAL -DUNIT_DELAY= -s tb_conv_accel -o "$SIM" tb/tb_conv_accel.v \
        "$NETLIST" "$C/primitives.v" "$C/sky130_fd_sc_hd.v" "${SRAMS[@]}"
else
    # shellcheck disable=SC2046
    iverilog -g2005 -s tb_conv_accel -o "$SIM" tb/tb_conv_accel.v $(cat rtl/files.f) "${SRAMS[@]}"
fi

export SIM
printf '%s\n' "${tests[@]}" | xargs -P "${JOBS:-$(nproc)}" -I{} \
    sh -c 'vvp -n "$SIM" +test="$1" | grep "^\[TB\]" || true' _ {}
python3 scripts/check.py "${tests[@]}"
