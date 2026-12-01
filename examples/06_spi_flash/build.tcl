# =============================================================================
# 06_spi_flash —— 构建脚本
#
# 用法（在 Vivado Tcl Console 里，或命令行）：
#     cd examples/06_spi_flash
#     vivado -mode batch -source build.tcl
# =============================================================================

set EXAMPLE_DIR [file normalize [file dirname [info script]]]
set REPO_ROOT   [file normalize [file join $EXAMPLE_DIR .. ..]]

source [file join $REPO_ROOT script vivado_common.tcl]

fii_build \
    -name   spi_flash \
    -part   xc7a100tfgg676-2 \
    -top    top \
    -example $EXAMPLE_DIR \
    -sources [list \
        [file join $REPO_ROOT rtl common uart uart_rx.v]    \
        [file join $REPO_ROOT rtl common uart uart_tx.v]    \
        [file join $REPO_ROOT rtl common clk  clk_pll.v]    \
        [file join $REPO_ROOT rtl common spi  spi_master.v] \
        [file join $EXAMPLE_DIR rtl top.v]                  \
        [file join $EXAMPLE_DIR rtl flash_ctrl.v]           \
    ] \
    -constraints [list \
        [file join $EXAMPLE_DIR constrs spi_master.xdc]     \
    ]
