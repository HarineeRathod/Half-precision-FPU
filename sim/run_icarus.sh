#!/bin/sh
# Needs Icarus Verilog. Run from any folder: sh sim/run_icarus.sh [+vcd]
set -e
cd "$(dirname "$0")"
iverilog -g2005 -o fpu_tb ../tb/tb_fpu.v ../rtl/*.v
vvp fpu_tb "$@"
