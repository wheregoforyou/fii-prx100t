# =============================================================================
# 03_seg —— 6 位数码管动态扫描示例
# 板卡 FII-PRX100T / XC7A100T-2FGG676I
# =============================================================================

# ───────────────────────── 系统时钟 ─────────────────────────
set_property -dict {PACKAGE_PIN D18  IOSTANDARD LVCMOS33} [get_ports sys_clk]
create_clock -period 20.000 -name sys_clk [get_ports sys_clk]

# ───────────────────── 段线 PA..PG（A..G）─────────────────────
set_property -dict {PACKAGE_PIN K26  IOSTANDARD LVCMOS33} [get_ports {seg[0]}]
set_property -dict {PACKAGE_PIN M20  IOSTANDARD LVCMOS33} [get_ports {seg[1]}]
set_property -dict {PACKAGE_PIN L20  IOSTANDARD LVCMOS33} [get_ports {seg[2]}]
set_property -dict {PACKAGE_PIN N21  IOSTANDARD LVCMOS33} [get_ports {seg[3]}]
set_property -dict {PACKAGE_PIN N22  IOSTANDARD LVCMOS33} [get_ports {seg[4]}]
set_property -dict {PACKAGE_PIN T24  IOSTANDARD LVCMOS33} [get_ports {seg[5]}]
set_property -dict {PACKAGE_PIN P23  IOSTANDARD LVCMOS33} [get_ports {seg[6]}]

# ──────────────────── 位选 D0..D5（D0 = 最右位）────────────────────
set_property -dict {PACKAGE_PIN P21  IOSTANDARD LVCMOS33} [get_ports {dig_sel[0]}]
set_property -dict {PACKAGE_PIN R25  IOSTANDARD LVCMOS33} [get_ports {dig_sel[1]}]
set_property -dict {PACKAGE_PIN K25  IOSTANDARD LVCMOS33} [get_ports {dig_sel[2]}]
set_property -dict {PACKAGE_PIN N18  IOSTANDARD LVCMOS33} [get_ports {dig_sel[3]}]
set_property -dict {PACKAGE_PIN R17  IOSTANDARD LVCMOS33} [get_ports {dig_sel[4]}]
set_property -dict {PACKAGE_PIN R16  IOSTANDARD LVCMOS33} [get_ports {dig_sel[5]}]

# ───────────────────────── 小数点 ─────────────────────────
set_property -dict {PACKAGE_PIN P24  IOSTANDARD LVCMOS33} [get_ports dp]
