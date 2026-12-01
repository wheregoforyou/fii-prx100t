# =============================================================================
# 10_ethernet —— 引脚与时钟约束
# 板卡 FII-PRX100T / XC7A100T-2FGG676I
# 依据：FII_PRX100T_DDR_V1.1_SCH_2020_0515.pdf + docs/pinout.md
# =============================================================================

# ───────────────────────── 系统 ─────────────────────────
set_property -dict {PACKAGE_PIN D18  IOSTANDARD LVCMOS33} [get_ports sys_clk]
create_clock -period 20.000 -name sys_clk [get_ports sys_clk]

# 注意：板卡没有外部复位按键（docs/pinout.md），复位由内部 MMCM 锁定产生，
# 所以这里不约束 sys_rst_n（顶层已去掉该端口）

# ───────────────────────── UART ─────────────────────────
set_property -dict {PACKAGE_PIN L17  IOSTANDARD LVCMOS33} [get_ports uart_rxd]
set_property -dict {PACKAGE_PIN L18  IOSTANDARD LVCMOS33} [get_ports uart_txd]

# ──────────────────── RGMII 发送（Bank 15）────────────────────
set_property -dict {PACKAGE_PIN K16  IOSTANDARD LVCMOS33} [get_ports {rgmii_txd_pin[0]}]
set_property -dict {PACKAGE_PIN K17  IOSTANDARD LVCMOS33} [get_ports {rgmii_txd_pin[1]}]
set_property -dict {PACKAGE_PIN K18  IOSTANDARD LVCMOS33} [get_ports {rgmii_txd_pin[2]}]
set_property -dict {PACKAGE_PIN H19  IOSTANDARD LVCMOS33} [get_ports {rgmii_txd_pin[3]}]
set_property -dict {PACKAGE_PIN G20  IOSTANDARD LVCMOS33} [get_ports rgmii_tx_ctl_pin]
set_property -dict {PACKAGE_PIN J16  IOSTANDARD LVCMOS33} [get_ports rgmii_txc_pin]

# ──────────────────── RGMII 接收（Bank 15）────────────────────
set_property -dict {PACKAGE_PIN L14  IOSTANDARD LVCMOS33} [get_ports {rgmii_rxd_pin[0]}]
set_property -dict {PACKAGE_PIN K15  IOSTANDARD LVCMOS33} [get_ports {rgmii_rxd_pin[1]}]
set_property -dict {PACKAGE_PIN J14  IOSTANDARD LVCMOS33} [get_ports {rgmii_rxd_pin[2]}]
set_property -dict {PACKAGE_PIN J15  IOSTANDARD LVCMOS33} [get_ports {rgmii_rxd_pin[3]}]
set_property -dict {PACKAGE_PIN M14  IOSTANDARD LVCMOS33} [get_ports rgmii_rx_ctl_pin]
set_property -dict {PACKAGE_PIN K21  IOSTANDARD LVCMOS33} [get_ports rgmii_rxc_pin]

# PHY 送来的 25MHz 接收时钟（100M 模式下）
create_clock -period 40.000 -name rgmii_rxc [get_ports rgmii_rxc_pin]

# ───────────────────── SMI（MDC/MDIO）─────────────────────
set_property -dict {PACKAGE_PIN F22  IOSTANDARD LVCMOS33} [get_ports phy_mdc]
set_property -dict {PACKAGE_PIN J20  IOSTANDARD LVCMOS33} [get_ports phy_mdio]
# PHY 复位（低有效），G21 = nRST_RTL8211
set_property -dict {PACKAGE_PIN G21  IOSTANDARD LVCMOS33} [get_ports phy_rst_n]

# ───────────────────────── LED ─────────────────────────
set_property -dict {PACKAGE_PIN N17  IOSTANDARD LVCMOS33} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN M19  IOSTANDARD LVCMOS33} [get_ports {led[1]}]
set_property -dict {PACKAGE_PIN P16  IOSTANDARD LVCMOS33} [get_ports {led[2]}]
set_property -dict {PACKAGE_PIN N16  IOSTANDARD LVCMOS33} [get_ports {led[3]}]
set_property -dict {PACKAGE_PIN N19  IOSTANDARD LVCMOS33} [get_ports {led[4]}]
set_property -dict {PACKAGE_PIN P19  IOSTANDARD LVCMOS33} [get_ports {led[5]}]
set_property -dict {PACKAGE_PIN N24  IOSTANDARD LVCMOS33} [get_ports {led[6]}]
set_property -dict {PACKAGE_PIN N23  IOSTANDARD LVCMOS33} [get_ports {led[7]}]

# =============================================================================
# 时序约束说明
# -----------------------------------------------------------------------------
# 100M RGMII 时钟只有 25MHz（周期 40ns），时序非常宽松，这里只做基本约束：
#   · TX 侧：数据由 ODDR 在 25MHz 时钟上发出，与 TXC 同源
#   · RX 侧：数据由 PHY 用 RXC 发送，FPGA 用 IDDR 在 RXC 上采样
# 先保证功能打通；需要更严谨时可补 set_output_delay / set_input_delay。
# =============================================================================

# 25MHz 生成时钟（MMCM 输出经 BUFG）——让工具知道 clk_25m 来自 sys_clk
create_generated_clock -name clk_25m -source [get_ports sys_clk] -divide_by 2 \
    [get_pins {u_clk_25m/g_mmcm.u_bufg/O}]

# 异步时钟组：25M 系统时钟 与 PHY 送来的 RXC
set_clock_groups -asynchronous -group [get_clocks clk_25m] -group [get_clocks rgmii_rxc]

# SMI 是慢速管理接口，不约束
