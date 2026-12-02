# =============================================================================
# 09_ddr3 -- extra board constraints (DDR3 pins are constrained by MIG's XDC)
#
# Board : FII-PRX100T  (xc7a100tfgg676-2)
# Clock : 50 MHz oscillator on D18 (Bank 16, 3.3V)
# UART  : on-board CP2102 USB-UART, 115200-8-N-1 (rx=L17, tx=L18)
#
# This file is read AFTER the MIG-generated mig_0.xdc:
#   * MIG's XDC contains the DDR3 pin/PHY placement constraints and must be
#     applied as well.
#   * With SystemClock = "No Buffer" MIG does not constrain sys_clk_i at all,
#     so this file provides the pin, IOSTANDARD and create_clock for it.
#
# NOTE: keep this file ASCII-only (Vivado Tcl interpreter is sensitive to
#       non-ASCII characters in constraint scripts).
# =============================================================================

## ---- configuration bank voltage (removes CFGBVS-1 DRC warning) -------------
set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]

## ---- 50 MHz system clock (D18, Bank 16 = 3.3 V) ----------------------------
# MIG is configured with SystemClock = "No Buffer", so the MIG-generated XDC does
# NOT constrain sys_clk_i (it assumes the user already has a buffered clock).
# The IBUF+BUFG live in top_ddr3.v; constrain the pin + clock here.
set_property -dict {PACKAGE_PIN D18 IOSTANDARD LVCMOS33} [get_ports sys_clk_i]
create_clock -period 20.000 -name sys_clk [get_ports sys_clk_i]

## ---- UART (CP2102) ---------------------------------------------------------
# FPGA receive (PC -> FPGA)
set_property -dict {PACKAGE_PIN L17 IOSTANDARD LVCMOS33} [get_ports uart_rxd]
# FPGA transmit (FPGA -> PC)
set_property -dict {PACKAGE_PIN L18 IOSTANDARD LVCMOS33} [get_ports uart_txd]

## ---- timing exceptions -----------------------------------------------------
# UART RXD is asynchronous to sys_clk (2-FF synchronizer inside uart_rx)
set_property IOB FALSE [get_ports uart_rxd]
set_false_path -from [get_ports uart_rxd]

## ---- DDR3 bank 13 reference voltage ---------------------------------------
# Bank 13 is the 1.5 V DDR3 bank.  Its VREF pin (W18) is used as DDR3 BA1, so
# there is no pin left to supply the external 0.75 V reference that the SSTL15
# input buffers (DDR3 DQ/DQS read path) need.  Use the internally generated
# VREF of the bank instead; without this the placer fails with
#   DRC BIVRU-1 ("Bank 13 contains ports that use a reference voltage").
set_property INTERNAL_VREF 0.75 [get_iobanks 13]
