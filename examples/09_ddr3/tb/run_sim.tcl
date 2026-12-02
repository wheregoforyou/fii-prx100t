# =============================================================================
# 09_ddr3/tb/run_sim.tcl -- run the ddr3_tester unit simulation with xsim
#
# Usage:
#   cd examples/09_ddr3/tb
#   vivado -mode batch -source run_sim.tcl
#
# It only compiles rtl/ddr3_tester.v + tb_ddr3.v (no MIG), so it runs in a few
# seconds. The full MIG + DDR3 system simulation is intentionally not part of
# this example (MIG simulation needs 100+ generated RTL files and a long
# calibration phase).
# =============================================================================
set TB_DIR [file normalize [file dirname [info script]]]
set EX_DIR [file normalize [file join $TB_DIR ..]]
set OUT    [file join $EX_DIR build sim]

file mkdir $OUT
cd $OUT

set BIN [file join $::env(XILINX_VIVADO) bin]
set XVLOG [file join $BIN xvlog.bat]
set XELAB [file join $BIN xelab.bat]
set XSIM  [file join $BIN xsim.bat]

puts ">>> xvlog"
puts [exec $XVLOG [file join $EX_DIR rtl ddr3_tester.v] [file join $TB_DIR tb_ddr3.v]]

puts ">>> xelab"
puts [exec $XELAB tb_ddr3 -debug typical -s tb_ddr3_sim]

puts ">>> xsim"
puts [exec $XSIM tb_ddr3_sim -runall]
