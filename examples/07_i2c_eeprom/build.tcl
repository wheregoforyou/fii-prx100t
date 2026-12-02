# =============================================================================
# 07_i2c_eeprom -- build script
#
# Usage:
#     cd examples/07_i2c_eeprom
#     vivado -mode batch -source build.tcl
#
# Output: examples/07_i2c_eeprom/build/eeprom_test.bit
#
# NOTE: keep this file ASCII-only (non-ASCII in Tcl strings can crash Vivado).
# =============================================================================

set EXAMPLE_DIR [file normalize [file dirname [info script]]]
set REPO_ROOT   [file normalize [file join $EXAMPLE_DIR .. ..]]

source [file join $REPO_ROOT script vivado_common.tcl]

fii_build \
    -name   eeprom_test \
    -part   xc7a100tfgg676-2 \
    -top    top_eeprom \
    -example $EXAMPLE_DIR \
    -sources [list \
        [file join $REPO_ROOT rtl common uart uart_rx.v]     \
        [file join $REPO_ROOT rtl common uart uart_tx.v]     \
        [file join $REPO_ROOT rtl common i2c  i2c_master.v]  \
        [file join $EXAMPLE_DIR rtl top_eeprom.v]            \
    ] \
    -constraints [list \
        [file join $EXAMPLE_DIR constrs eeprom.xdc]          \
    ]
