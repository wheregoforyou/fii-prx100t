# =============================================================================
# 10_ethernet -- build script
#
# Usage:
#     cd examples/10_ethernet
#     vivado -mode batch -source build.tcl
#
# NOTE: keep this file ASCII-only (non-ASCII in Tcl strings can crash Vivado).
# =============================================================================

set EXAMPLE_DIR [file normalize [file dirname [info script]]]
set REPO_ROOT   [file normalize [file join $EXAMPLE_DIR .. ..]]

source [file join $REPO_ROOT script vivado_common.tcl]

fii_build \
    -name   eth_loopback \
    -part   xc7a100tfgg676-2 \
    -top    eth_top \
    -example $EXAMPLE_DIR \
    -sources [list \
        [file join $REPO_ROOT rtl common uart uart_rx.v]      \
        [file join $REPO_ROOT rtl common uart uart_tx.v]      \
        [file join $EXAMPLE_DIR rtl clk_gen.v]                \
        [file join $EXAMPLE_DIR rtl crc32_eth.v]              \
        [file join $EXAMPLE_DIR rtl mdio_master.v]            \
        [file join $REPO_ROOT rtl common i2c i2c_master.v]             \
        [file join $EXAMPLE_DIR rtl rgmii_rx.v]               \
        [file join $EXAMPLE_DIR rtl rgmii_tx.v]               \
        [file join $EXAMPLE_DIR rtl eth_rx.v]                 \
        [file join $EXAMPLE_DIR rtl eth_tx.v]                 \
        [file join $EXAMPLE_DIR rtl eth_top.v]                \
    ] \
    -constraints [list \
        [file join $EXAMPLE_DIR constrs eth.xdc]              \
    ]
