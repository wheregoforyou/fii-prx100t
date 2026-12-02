# =============================================================================
# 03_seg -- build script
#
# Usage:
#     cd examples/03_seg
#     vivado -mode batch -source build.tcl
#
# NOTE: keep this file ASCII-only (non-ASCII in Tcl strings can crash Vivado).
# =============================================================================

set EXAMPLE_DIR [file normalize [file dirname [info script]]]
set REPO_ROOT   [file normalize [file join $EXAMPLE_DIR .. ..]]

source [file join $REPO_ROOT script vivado_common.tcl]

fii_build \
    -name   seg_disp \
    -part   xc7a100tfgg676-2 \
    -top    top_seg \
    -example $EXAMPLE_DIR \
    -sources [list \
        [file join $EXAMPLE_DIR rtl seg_scan.v] \
        [file join $EXAMPLE_DIR rtl top_seg.v]  \
    ] \
    -constraints [list \
        [file join $EXAMPLE_DIR constrs seg.xdc] \
    ]
