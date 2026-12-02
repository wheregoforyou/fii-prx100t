# =============================================================================
# 09_ddr3 -- build script: DDR3 read/write test (MIG 7 Series native interface)
#
# Usage:
#   cd examples/09_ddr3
#   vivado -mode batch -source build.tcl
#
# Output: examples/09_ddr3/build/ddr3_test.bit
#
# MIG integration notes
# ---------------------
# * MIG customisation only works in *project mode*, so this script first creates
#   a throw-away Vivado project under build/mig_ip, generates the IP from
#   rtl/mig_prj/mig.prj (create_ip + CONFIG.XML_INPUT_FILE + generate_target),
#   then closes the project and continues with the shared non-project flow
#   (script/vivado_common.tcl::fii_build).
# * The generated mig_0.xdc is not just DDR3 pins: it also contains the PHY
#   placement (PHASER/IN_FIFO/OUT_FIFO/MMCM/PLL LOC) and timing exceptions.
#   It therefore has to be applied too. It is listed BEFORE constrs/ddr3.xdc,
#   so the board constraints can override MIG's IOSTANDARD guess for sys_clk_i.
# * The whole repository path must be ASCII-only. Vivado 2020.2 Tcl crashes
#   (TclStackFree) when the working directory contains non-ASCII characters.
# =============================================================================

set EXAMPLE_DIR [file normalize [file dirname [info script]]]
set REPO_ROOT   [file normalize [file join $EXAMPLE_DIR .. ..]]
set PART        xc7a100tfgg676-2

source [file join $REPO_ROOT script vivado_common.tcl]

# ---- 1) generate MIG IP (project mode, kept inside build/) ------------------
set OUT         [file join $EXAMPLE_DIR build]
set MIG_PRJ     [file join $EXAMPLE_DIR rtl mig_prj mig.prj]
set MIG_IP_PROJ [file join $OUT mig_ip]
set MIG_XPR     [file join $MIG_IP_PROJ migip.xpr]

set need_gen 1
if {[file exists $MIG_XPR] && [file exists $MIG_PRJ]} {
    if {[file mtime $MIG_XPR] >= [file mtime $MIG_PRJ]} { set need_gen 0 }
}

if {$need_gen} {
    puts ">>> generating MIG IP from rtl/mig_prj/mig.prj (project mode)"
    if {[file exists $MIG_IP_PROJ]} { file delete -force $MIG_IP_PROJ }
    create_project -force -part $PART migip $MIG_IP_PROJ -quiet
    create_ip -name mig_7series -vendor xilinx.com -library ip -version 4.2 -module_name mig_0
    set_property CONFIG.XML_INPUT_FILE $MIG_PRJ [get_ips mig_0]
    generate_target {instantiation_template synthesis implementation} [get_ips mig_0]
    close_project
} else {
    puts ">>> reusing previously generated MIG IP (build/mig_ip)"
}

# ---- 2) locate generated MIG RTL / XDC --------------------------------------
set MIG_GEN [file join $MIG_IP_PROJ migip.gen sources_1 ip mig_0 mig_0]
set MIG_RTL [file join $MIG_GEN user_design rtl]
set MIG_XDC [file join $MIG_GEN user_design constraints mig_0.xdc]
if {![file exists $MIG_XDC]} { error "MIG generation failed, missing: $MIG_XDC" }

set mig_srcs {}
foreach f [glob -nocomplain [file join $MIG_RTL *.v]] {
    if {[string match "*_sim.v" $f]} { continue }   ;# simulation model only
    lappend mig_srcs $f
}
foreach d {clocking controller ecc ip_top phy ui} {
    foreach f [glob -nocomplain [file join $MIG_RTL $d *.v]] { lappend mig_srcs $f }
}
puts ">>> MIG generated RTL: [llength $mig_srcs] file(s)"

# ---- 3) non-project build via the shared fii_build --------------------------
fii_build \
    -name   ddr3_test \
    -part   $PART \
    -top    top_ddr3 \
    -example $EXAMPLE_DIR \
    -sources [concat $mig_srcs [list \
        [file join $REPO_ROOT rtl common uart uart_rx.v]    \
        [file join $REPO_ROOT rtl common uart uart_tx.v]    \
        [file join $EXAMPLE_DIR rtl ddr3_tester.v]          \
        [file join $EXAMPLE_DIR rtl top_ddr3.v]             \
    ]] \
    -constraints [list \
        $MIG_XDC \
        [file join $EXAMPLE_DIR constrs ddr3.xdc]           \
    ]
