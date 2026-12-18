#!/usr/bin/env bash
# runverif.sh - runs every test of a folder in parallel and checks it (verification campaign).
#
# usage: scripts/runverif.sh <test_dir> <result_dir> [rtl|gls <netlist.v>] [-j N]
#   rtl (default): RTL from rtl/files.f (or the file list in $RTLF) plus tb/cov_mon.v (coverage counts in the logs)
#   gls:           the given gate-level netlist with the PDK cell models (no delays)
# Simulation uses the PDK SRAM models with their $display lines silenced (behaviour unchanged).
# Writes <result_dir>/<test>.out/.log/.exp, then <result_dir>/SUMMARY (check.py result,
# interface errors, timeouts, coverage totals). Run from the repository root.
set -u
TD=$1; RD=$2; shift 2
MODE=rtl; NL=""; J=12
while [ $# -gt 0 ]; do
  case $1 in
    rtl) MODE=rtl ;;
    gls) MODE=gls; NL=$2; shift ;;
    -j) J=$2; shift ;;
  esac
  shift
done
PDK=${PDK_ROOT:-$HOME/.ciel/ciel/sky130/versions/8afc8346a57fe1ab7934ba5a6056ea8b43078e71}/sky130A/libs.ref
mkdir -p "$RD"
SR=$RD/_sram; mkdir -p "$SR"
sed -E 's/\$display\(.*\);/;/' $PDK/sky130_sram_macros/verilog/sky130_sram_1kbyte_1rw1r_32x256_8.v > $SR/sram1k.v
sed -E 's/\$display\(.*\);/;/' $PDK/sky130_sram_macros/verilog/sky130_sram_2kbyte_1rw1r_32x512_8.v > $SR/sram2k.v
VVP=$RD/_sim.vvp
if [ $MODE = rtl ]; then
  iverilog -g2005 -o $VVP -s tb_conv_accel -s cov_mon tb/tb_conv_accel.v tb/cov_mon.v \
    -f ${RTLF:-rtl/files.f} $SR/sram1k.v $SR/sram2k.v || exit 2
else
  iverilog -g2005 -DFUNCTIONAL -DUNIT_DELAY=#0 -o $VVP -s tb_conv_accel tb/tb_conv_accel.v "$NL" \
    $PDK/sky130_fd_sc_hd/verilog/primitives.v $PDK/sky130_fd_sc_hd/verilog/sky130_fd_sc_hd.v \
    $SR/sram1k.v $SR/sram2k.v 2>&1 | grep -iv warning
  [ -f $VVP ] || exit 2
fi
T0=$(date +%s)
ls "$TD"/*.in | sed 's/\.in$//' | xargs -P $J -I{} sh -c \
  'b=$(basename {}); cp {}.exp '"$RD"'/$b.exp; vvp -n '"$VVP"' +test={} +out='"$RD"'/$b.out > '"$RD"'/$b.log 2>&1'
T1=$(date +%s)
{
  echo "suite $TD  mode $MODE ${NL}  $(date)  wall $((T1 - T0)) s"
  python3 scripts/check.py "$RD" > $RD/_check.txt 2>&1; echo "check.py exit $?"
  tail -1 $RD/_check.txt
  echo "files with FAIL lines:"; grep -h "FAIL" $RD/_check.txt | sed 's/ job.*//' | sort -u | head -50
  echo "interface errors / timeouts:"; grep -L " 0 interface errors" $RD/*.log | grep -v _check | head -50
  echo "jobs: $(grep -h '^job' $RD/*.exp | wc -l)"
  echo "coverage totals (sum over files, files with count > 0):"
  grep -h '^COV' $RD/*.log | awk '{s[$2]+=$3; if ($3>0) f[$2]++} END {for (k in s) printf "  %-38s %12d  in %d files\n", k, s[k], f[k]}' | sort
} > $RD/SUMMARY
cat $RD/SUMMARY
