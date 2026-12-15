#!/usr/bin/env bash
# lint.sh - Verilator -Wall lint of the RTL in rtl/files.f (top conv_accel), with the PDK SRAM
# models so the macros resolve. Warnings from the models themselves are not ours and are hidden.
# Needs verilator on PATH (e.g. inside the LibreLane nix-shell). Exit 0 only when our RTL is clean.
set -euo pipefail
cd "$(dirname "$0")/.."
PDK=${PDK:-$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A 2>/dev/null | head -1)}
M=$PDK/libs.ref/sky130_sram_macros/verilog
# shellcheck disable=SC2046
out=$(verilator --lint-only -Wall --top-module conv_accel $(cat rtl/files.f) \
      "$M/sky130_sram_2kbyte_1rw1r_32x512_8.v" "$M/sky130_sram_1kbyte_1rw1r_32x256_8.v" 2>&1 || true)
ours=$(printf '%s\n' "$out" | grep -E '^%(Warning|Error)-' | grep -v 'sky130_sram_' || true)
if [ -n "$ours" ]; then
    printf '%s\n' "$ours"
    echo "lint: FAIL ($(printf '%s\n' "$ours" | wc -l) message(s) in our RTL)"
    exit 1
fi
echo "lint: PASS (0 warnings in our RTL)"
