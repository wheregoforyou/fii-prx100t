# =============================================================================
# 10_ethernet —— 引脚与时钟约束（1000M / 100M 双速率 + EEPROM 速率选择）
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

# PHY 送来的接收时钟：100M 时 25MHz，1000M 时 125MHz。
# 这里按最坏情况（125MHz）约束，100M 下自然满足。
create_clock -period 8.000 -name rgmii_rxc [get_ports rgmii_rxc_pin]

# ───────────────────── SMI（MDC/MDIO）─────────────────────
set_property -dict {PACKAGE_PIN F22  IOSTANDARD LVCMOS33} [get_ports phy_mdc]
set_property -dict {PACKAGE_PIN J20  IOSTANDARD LVCMOS33} [get_ports phy_mdio]
# PHY 复位（低有效），G21 = nRST_RTL8211
set_property -dict {PACKAGE_PIN G21  IOSTANDARD LVCMOS33} [get_ports phy_rst_n]

# ─────────────── I2C EEPROM（AT24C02N，Bank 14，3.3V）───────────────
# SCL/SDA 都需要外部上拉；FPGA 侧 SDA 开漏，额外打开内部弱上拉兜底。
set_property -dict {PACKAGE_PIN R20  IOSTANDARD LVCMOS33 PULLUP true} [get_ports i2c_scl]
set_property -dict {PACKAGE_PIN R21  IOSTANDARD LVCMOS33 PULLUP true} [get_ports i2c_sda]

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
# 时钟结构（u_clk_gen）：
#   sys_clk 50MHz
#     └ MMCM: VCO=1000MHz
#          ├ CLKOUT0 = 125MHz → BUFG → clk125（控制域，固定）
#          ├ CLKOUT1 =  25MHz → BUFG → clk25 （100M phy 时钟源）
#          └ BUFGMUX(clk25, clk125, S=speed_1g) → phy 域时钟 phy_clk
#
# 控制域 clk125 与 phy_clk 之间只有同步过的跨域信号（2FF / toggle），
# 所以按异步时钟组处理；phy_clk 统一按 125MHz（8ns）最坏情况约束，
# 100M（25MHz）时自然满足。
# RGMII RXC 是 PHY 送来的源同步时钟，与内部时钟异步。
# =============================================================================

# 125MHz 生成时钟（MMCM CLKOUT0 → BUFG）
create_generated_clock -name clk125 -source [get_ports sys_clk] \
    -multiply_by 5 -divide_by 2 [get_pins {u_clk_gen/g_mmcm.u_bufg125/O}]

# 25MHz 生成时钟（MMCM CLKOUT1 → BUFG）
create_generated_clock -name clk25 -source [get_ports sys_clk] \
    -divide_by 2 [get_pins {u_clk_gen/g_mmcm.u_bufg25/O}]

# phy_clk = BUFGMUX 输出，按 125MHz（8ns = 40ns/5）约束最坏情况
create_generated_clock -name phy_clk -source [get_pins {u_clk_gen/g_mmcm.u_bufg25/O}] \
    -multiply_by 5 [get_pins {u_clk_gen/g_mmcm.u_bufgmux/O}]

# 三个时钟域之间都是显式同步的跨域信号 → 异步时钟组
set_clock_groups -asynchronous \
    -group [get_clocks clk125] \
    -group [get_clocks phy_clk] \
    -group [get_clocks rgmii_rxc]

# SMI/EEPROM 是慢速管理接口，不约束
