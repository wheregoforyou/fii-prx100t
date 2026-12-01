##=============================================================================
## 约束文件 : spi_master.xdc
## 板卡     : FII-PRX100T (xc7a100tfgg676-2)
## 工程     : SPI Master Flash 读写测试
##=============================================================================

##─────────────────────────────────────────────────────────────
## 系统时钟 50 MHz（输入 MMCM，PLL 输出 100 MHz 由 Vivado 自动推导）
##─────────────────────────────────────────────────────────────
set_property PACKAGE_PIN D18 [get_ports sys_clk]
set_property IOSTANDARD  LVCMOS33 [get_ports sys_clk]
create_clock -period 20.000 -name sys_clk [get_ports sys_clk]

##─────────────────────────────────────────────────────────────
## 复位：使用内部上电复位，无外部复位端口，无需约束
##─────────────────────────────────────────────────────────────

##─────────────────────────────────────────────────────────────
## 配置 Bank 电压（消除 CFGBVS-1 DRC 警告）
## FII-PRX100T: Bank 0 由 VCCO_0 = 3.3V 供电
##─────────────────────────────────────────────────────────────
set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]

##─────────────────────────────────────────────────────────────
## UART（通过 USB-UART 芯片连接 PC）
##─────────────────────────────────────────────────────────────
## FPGA 接收（PC 发送）
set_property PACKAGE_PIN L17 [get_ports uart_rxd]
set_property IOSTANDARD  LVCMOS33 [get_ports uart_rxd]

## FPGA 发送（PC 接收）
set_property PACKAGE_PIN L18 [get_ports uart_txd]
set_property IOSTANDARD  LVCMOS33 [get_ports uart_txd]

##─────────────────────────────────────────────────────────────
## SPI Flash（W25Q128 / 用户 SPI Flash）
##─────────────────────────────────────────────────────────────
set_property PACKAGE_PIN P18 [get_ports flash_cs_n]
set_property IOSTANDARD  LVCMOS33 [get_ports flash_cs_n]

set_property PACKAGE_PIN M22 [get_ports flash_clk]
set_property IOSTANDARD  LVCMOS33 [get_ports flash_clk]

set_property PACKAGE_PIN R14 [get_ports flash_mosi]
set_property IOSTANDARD  LVCMOS33 [get_ports flash_mosi]

set_property PACKAGE_PIN R15 [get_ports flash_miso]
set_property IOSTANDARD  LVCMOS33 [get_ports flash_miso]

set_property PACKAGE_PIN P14 [get_ports flash_wp_n]
set_property IOSTANDARD  LVCMOS33 [get_ports flash_wp_n]

set_property PACKAGE_PIN N14 [get_ports flash_hold_n]
set_property IOSTANDARD  LVCMOS33 [get_ports flash_hold_n]

## 若 SPI_SCLK 引脚为 SRCC 时钟引脚，综合时可能报 DRC 警告，
## 以下约束允许驱动该引脚（纯输出时一般无问题，如报错取消注释）
# set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets flash_clk_OBUF]

##─────────────────────────────────────────────────────────────
## LED（低有效）
##─────────────────────────────────────────────────────────────
set_property PACKAGE_PIN N17 [get_ports {led[0]}]
set_property PACKAGE_PIN M19 [get_ports {led[1]}]
set_property PACKAGE_PIN P16 [get_ports {led[2]}]
set_property PACKAGE_PIN N16 [get_ports {led[3]}]
set_property PACKAGE_PIN N19 [get_ports {led[4]}]
set_property PACKAGE_PIN P19 [get_ports {led[5]}]
set_property PACKAGE_PIN N24 [get_ports {led[6]}]
set_property PACKAGE_PIN N23 [get_ports {led[7]}]
set_property IOSTANDARD  LVCMOS33 [get_ports {led[*]}]

##─────────────────────────────────────────────────────────────
## 时序例外
##─────────────────────────────────────────────────────────────
## UART RXD 异步输入，设为假路径
set_property IOB FALSE [get_ports uart_rxd]
set_false_path -from [get_ports uart_rxd]

## Flash MISO 为 SPI 数据输入，相对 sys_clk 无严格时序约束
## SPI CLK = 6.25 MHz，远低于 50 MHz，时序裕量充足
set_false_path -from [get_ports flash_miso]
