# =============================================================================
# vivado_common.tcl -- shared build function for all examples (non-project flow)
#
# Why not create a Vivado project (.xpr)?
#   * .xpr records filesets/hierarchy/paths; it is fragile across machines
#   * Non-project flow depends only on the source list -> fully reproducible,
#     and produces no project files that need to be committed
#
# Usage in examples/<xx>/build.tcl:
#     set EXAMPLE_DIR [file normalize [file dirname [info script]]]
#     set REPO_ROOT   [file normalize [file join $EXAMPLE_DIR .. ..]]
#     source [file join $REPO_ROOT script vivado_common.tcl]
#     fii_build -name xxx -top top -example $EXAMPLE_DIR \
#               -sources [list ...] -constraints [list ...]
#
# Output: <example>/build/<name>.bit   (build/ is gitignored)
#
# IMPORTANT: keep this file ASCII-only. Non-ASCII characters in Tcl strings
#            can crash Vivado's Tcl interpreter ("TclStackFree" error).
# =============================================================================

proc fii_build {args} {
    array set o {
        -name        demo
        -part        xc7a100tfgg676-2
        -top         top
        -example     .
        -sources     {}
        -constraints {}
        -jobs        4
    }
    array set o $args

    if {$o(-top) eq ""} { error "fii_build: missing -top" }
    if {[llength $o(-sources)] == 0} { error "fii_build: -sources is empty" }

    set out_dir [file normalize [file join $o(-example) build]]
    file mkdir $out_dir

    puts ">>> build $o(-name)"
    puts ">>>   part    : $o(-part)"
    puts ">>>   top     : $o(-top)"
    puts ">>>   out dir : $out_dir"

    # ---- check every input exists (fail early with a clear message) ----------
    foreach f $o(-sources) {
        if {![file exists $f]} { error "source not found: $f" }
    }
    foreach f $o(-constraints) {
        if {![file exists $f]} { error "constraint not found: $f" }
    }

    # ---- read sources and constraints ---------------------------------------
    foreach f $o(-sources)     { read_verilog $f }
    foreach f $o(-constraints) { read_xdc     $f }
    puts ">>> loaded [llength $o(-sources)] source file(s), [llength $o(-constraints)] constraint file(s)"

    # ---- synthesis -----------------------------------------------------------
    puts ">>> synthesis ..."
    synth_design -top $o(-top) -part $o(-part)
    write_checkpoint -force [file join $out_dir "${o(-name)}_synth.dcp"]

    # ---- implementation ------------------------------------------------------
    puts ">>> implementation (opt / place / route) ..."
    opt_design
    place_design
    route_design
    write_checkpoint -force [file join $out_dir "${o(-name)}_route.dcp"]

    catch {
        report_timing_summary -file [file join $out_dir "${o(-name)}_timing.rpt"]
    }

    # ---- bitstream -----------------------------------------------------------
    set bit [file join $out_dir "${o(-name)}.bit"]
    puts ">>> write bitstream ..."
    write_bitstream -force $bit

    puts ""
    puts "=================================================="
    puts " DONE : $bit"
    puts " Program : Vivado -> Open Hardware Manager -> Program Device"
    puts "=================================================="
    return $bit
}
