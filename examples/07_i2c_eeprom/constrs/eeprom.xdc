# =============================================================================
# 07_i2c_eeprom -- pin / clock constraints
#
# Board : FII-PRX100T  (xc7a100tfgg676-2)
# Clock : 50 MHz oscillator on D18 (Bank 16, LVCMOS33)
# UART  : on-board CP2102 USB-UART, 115200-8-N-1
# I2C   : on-board AT24C02N EEPROM, SCL = R20, SDA = R21 (open drain)
#
# NOTE: keep this file ASCII-only (Vivado Tcl interpreter is sensitive to
#       non-ASCII characters in constraint scripts).
# =============================================================================

## ---- configuration bank voltage (removes CFGBVS-1 DRC warning) -------------
set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]

## ---- 50 MHz system clock ---------------------------------------------------
set_property -dict {PACKAGE_PIN D18 IOSTANDARD LVCMOS33} [get_ports sys_clk]
create_clock -period 20.000 -name sys_clk [get_ports sys_clk]

## ---- UART (CP2102) ---------------------------------------------------------
# FPGA receive (PC -> FPGA)
set_property -dict {PACKAGE_PIN L17 IOSTANDARD LVCMOS33} [get_ports uart_rxd]
# FPGA transmit (FPGA -> PC)
set_property -dict {PACKAGE_PIN L18 IOSTANDARD LVCMOS33} [get_ports uart_txd]

## ---- I2C EEPROM ------------------------------------------------------------
# SCL is push-pull driven by the FPGA
set_property -dict {PACKAGE_PIN R20 IOSTANDARD LVCMOS33} [get_ports eep_scl]
# SDA is open-drain: internal pull-up enabled (board also has an external
# pull-up, so this is a safety net / keeps the bus defined before init)
set_property -dict {PACKAGE_PIN R21 IOSTANDARD LVCMOS33 PULLUP true} [get_ports eep_sda]

## ---- timing exceptions -----------------------------------------------------
# UART RXD is an asynchronous input: synchronizer inside uart_rx
set_property IOB FALSE [get_ports uart_rxd]
set_false_path -from [get_ports uart_rxd]

# I2C SDA is sampled while SCL is high; it is not synchronous to sys_clk,
# and SCL is 100 kHz (10 us period) so there is plenty of margin.
set_false_path -from [get_ports eep_sda]
