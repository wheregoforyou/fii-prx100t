# FII-PRX100T 板卡 FPGA 引脚表（速查）

> **用途**：后续在该板做其他实验时直接查表，不必再解析原理图 PDF。
> **器件**：XC7A100T-2FGG676I（Artix-7，676 球 FGG 封装）
> **依据**：《FII_PRX100T_DDR_V1.1_SCH_2020_0515.pdf》Rev DDRV1.0，24 页
> **可信度**：该 PDF **没有文本层**（文字已转矢量），本表由 260 dpi 渲染逐页识读；
> 150 个球号已全部用 Vivado 封装库 `xc7a100tfgg676` 校验存在（0 个无效球）。

---
## 一、Bank 与电压
| Bank | VCCO | 主要用途 |
|---|---|---|
| 14 | **3.3V** | LED、数码管、SPI Flash、I2C、USB、RISC-V JTAG |
| 15 | **3.3V** | 千兆以太网 RGMII、CH9350、串口、32.768k、扩展 GPIO |
| 16 | **3.3V** | HDMI 输入、音频 WM8988、AD/DA、TFT、**50 MHz 主时钟** |
| 13 | 1.5V | DDR3 |
| 34 / 35 | 1.0 / 1.2V | DDR3（MIG 用，不手工绑脚） |
| 0 / 12 / 33 | 见原理图第 10 页 | 配置 Bank / 未用 |

## 二、按功能速查
### 时钟与复位
| 信号 | 网络 | 球 | 说明 |
|---|---|---|---|
| 50 MHz 主时钟 | `C10_50MCLK` | **D18** | CY1 (KC5032A50.0000MCMGE00) → R114 33Ω → C10 |
| 32.768 kHz | `CLK_32K` | **H21** | OSC1 32.768k → R113 33Ω |
| 复位 | — | — | 板上无外部复位按键，用内部上电复位即可 |

> ⚠ 原理图第 8 页有批注 `change C10_50MCLK with clk_32K`，若该板真被改动，D18 就不是 50 MHz。上板前建议先用串口回环确认时钟频率。

### 串口 UART（USB-UART：CP2102）
| 网络 | 球 | 方向 |
|---|---|---|
| `TTL_TX` | **L17** | CP2102 TXD(25) 输出 → FPGA 接收（即 FPGA 的 RXD） |
| `TTL_RX` | **L18** | FPGA 发送 → CP2102 RXD(24) 输入（即 FPGA 的 TXD） |

> 命名是站在 USB-UART 芯片一侧的，别搞反：**FPGA 收 L17、发 L18**。

### SPI Flash（N25Q128A13BSE40F / MX25L12835F，128 Mb）
| 网络 | 球 | Flash 引脚 | 串联电阻 |
|---|---|---|---|
| `SPI_CS_N` | **P18** | 1 CS# | R118 33Ω |
| `SPI_SCLK` | **M22** | 6 SCK | R122 33Ω + R150 22Ω |
| `SPI_IO` | **R14** | 5 SI | R123 33Ω |
| `SPI_SO` | **R15** | 2 DO | R119 33Ω |
| `SPI_WP_N` | **P14** | 3 WP# | R121 33Ω（R116 4.7k 上拉） |
| `SPI_HOLD` | **N14** | 7 HOLD# | R120 33Ω（R117 4.7k 上拉） |

> JEDEC ID：Micron N25Q128 = `20 BA 18`；Macronix MX25L12835F = `C2 20 18`。**不是** W25Q128 的 `EF 40 18`。

### LED（低电平点亮）
| 网络 | 球 |
|---|---|
| `LED0` | N17 |
| `LED1` | M19 |
| `LED2` | P16 |
| `LED3` | N16 |
| `LED4` | N19 |
| `LED5` | P19 |
| `LED6` | N24 |
| `LED7` | N23 |

### 数码管 SEG（**段 PA–PG + DP，位选 D0–D5**）

> ⚠️ 网络命名与功能是**反直觉**的（2026-12-02 查原理图第 3 页确认）：
> - `SEG_PA`~`SEG_PG` = **段线 A~G**（经 R67~R74 串阻接 LG3661BH）
> - `SEG_3V3_D0`~`D5` = **位选**（经 2K 电阻驱动 NDS336P P 沟道 MOS 高边开关）
> - `SEG_DP` = 小数点
>
> 显示器件：**LG3661BH**（6 位共阳数码管）
> 极性结论：段低有效、位选低有效（P-MOS 栅极拉低导通）

| 网络 | 球 | 功能 |
|---|---|---|
| `SEG_3V3_D0` | P21 | 位选 0（最右） |
| `SEG_3V3_D1` | R25 | 位选 1 |
| `SEG_3V3_D2` | K25 | 位选 2 |
| `SEG_3V3_D3` | N18 | 位选 3 |
| `SEG_3V3_D4` | R17 | 位选 4 |
| `SEG_3V3_D5` | R16 | 位选 5（最左） |
| `SEG_DP` | P24 | 小数点 |
| `SEG_PA` | K26 | 段 A |
| `SEG_PB` | M20 | 段 B |
| `SEG_PC` | L20 | 段 C |
| `SEG_PD` | N21 | 段 D |
| `SEG_PE` | N22 | 段 E |
| `SEG_PF` | T24 | 段 F |
| `SEG_PG` | P23 | 段 G |

### I2C EEPROM（AT24C02N）
| 网络 | 球 |
|---|---|
| `I2C_SCL` | R20 |
| `I2C_SDA` | R21 |

### 千兆以太网 RGMII（RTL8211）
| 网络 | 球 |
|---|---|
| `ETH_INT_N` | J19 |
| `NPHY_MDC` | F22 |
| `NPHY_MDIO` | J20 |
| `RGMII_RX0` | L14 |
| `RGMII_RX1` | K15 |
| `RGMII_RX2` | J14 |
| `RGMII_RX3` | J15 |
| `RGMII_RXCK` | K21 |
| `RGMII_RXCTL` | M14 |
| `RGMII_TX0` | K16 |
| `RGMII_TX1` | K17 |
| `RGMII_TX2` | K18 |
| `RGMII_TX3` | H19 |
| `RGMII_TXCK` | J16 |
| `RGMII_TXCTL` | G20 |
| `nRST_RTL8211` | G21 |

### USB 键鼠（CH9350）
| 网络 | 球 |
|---|---|
| `CH9350_RST` | M17 |
| `CH9350_RX` | J18 |
| `CH9350_TX` | H18 |

### USB（FPGA 直连）
| 网络 | 球 |
|---|---|
| `FPGA_USB0_FULL` | P25 |
| `FPGA_USB0_LOW` | P20 |
| `FPGA_USB0_N` | M26 |
| `FPGA_USB0_P` | N26 |
| `FPGA_USB0_PWR_DET` | T22 |
| `FPGA_USB0_PWR_EN` | R22 |
| `FPGA_USB1_FULL` | T25 |
| `FPGA_USB1_LOW` | R23 |
| `FPGA_USB1_N` | P26 |
| `FPGA_USB1_P` | R26 |
| `FPGA_USB1_PWR_DET` | R18 |
| `FPGA_USB1_PWR_EN` | T23 |

### 音频 WM8988
| 网络 | 球 |
|---|---|
| `WM_LRCK` | H15 |
| `WM_MCLK` | H17 |
| `WM_MISO` | G19 |
| `WM_MOSI` | F20 |
| `WM_SCLK` | F18 |

### AD/DA
| 网络 | 球 |
|---|---|
| `ADDA_I2C_SCL` | E20 |
| `ADDA_I2C_SDA` | C19 |

### TFT LCD / 触摸
| 网络 | 球 |
|---|---|
| `TFT_CS` | H14 |
| `TPEN_CS` | G15 |

### RISC-V CPU JTAG
| 网络 | 球 |
|---|---|
| `CPU_TRST_N` | M24 |
| `CPU_TRTCK` | M25 |
| `CPU_TSRST_N` | L25 |
| `CPU_TTCK` | M21 |
| `CPU_TTDI` | L22 |
| `CPU_TTDO` | L24 |
| `CPU_TTMS` | L23 |

### HDMI 输入（共 29 根）
| 网络 | 球 | 网络 | 球 |
|---|---|---|---|
| `HDMI_R_CLK` | B19 | `HDMI_R_D0` | B24 |
| `HDMI_R_D1` | D21 | `HDMI_R_D10` | A19 |
| `HDMI_R_D11` | D20 | `HDMI_R_D12` | D19 |
| `HDMI_R_D13` | A18 | `HDMI_R_D14` | C18 |
| `HDMI_R_D15` | B17 | `HDMI_R_D16` | A17 |
| `HDMI_R_D17` | C17 | `HDMI_R_D18` | F17 |
| `HDMI_R_D19` | E17 | `HDMI_R_D2` | A23 |
| `HDMI_R_D20` | G17 | `HDMI_R_D21` | D16 |
| `HDMI_R_D22` | E16 | `HDMI_R_D23` | F15 |
| `HDMI_R_D3` | C22 | `HDMI_R_D4` | B22 |
| `HDMI_R_D5` | A22 | `HDMI_R_D6` | C21 |
| `HDMI_R_D7` | B21 | `HDMI_R_D8` | A20 |
| `HDMI_R_D9` | B20 | `HDMI_R_DE` | A24 |
| `HDMI_R_HPD_IN` | H16 | `HDMI_R_HSYNC` | C24 |
| `HDMI_R_I2S0` | B26 | `HDMI_R_I2S1` | D24 |
| `HDMI_R_I2S2` | C26 | `HDMI_R_I2S3` | E21 |
| `HDMI_R_INT` | E18 | `HDMI_R_LRCLK` | F19 |
| `HDMI_R_MCLK` | D23 | `HDMI_R_SCLK` | E22 |
| `HDMI_R_SPDIF` | B25 | `HDMI_R_VSYNC` | A25 |

### 扩展 GPIO（2×16 排针，IO0–IO31）
| 网络 | 球 | 网络 | 球 |
|---|---|---|---|
| `IO0` | J26 | `IO2` | J24 |
| `IO3` | G26 | `IO4` | J25 |
| `IO6` | H26 | `IO7` | G25 |
| `IO24` | F24 | `IO25` | F25 |
| `IO26` | H24 | `IO27` | D25 |
| `IO28` | G24 | `IO29` | E26 |
| `IO30` | E25 | `IO31` | D26 |
| `IO1_CLK_N` | H23 | `IO1_CLK_P` | J23 |

## 三、完整 Bank 表（按球号反查）

### Bank 14（VCCO 3.3V，50 行）
| 球 | 网络 | 归类 |
|---|---|---|
| M19 | `LED1` | LED |
| R14 | `SPI_IO` | SPI Flash |
| R15 | `SPI_SO` | SPI Flash |
| P14 | `SPI_WP_N` | SPI Flash |
| N14 | `SPI_HOLD` | SPI Flash |
| P15 | `NC` | — |
| P16 | `LED2` | LED |
| N16 | `LED3` | LED |
| N17 | `LED0` | LED |
| R16 | `SEG_3V3_D5` | 数码管 SEG |
| R17 | `SEG_3V3_D4` | 数码管 SEG |
| P18 | `SPI_CS_N` | SPI Flash |
| N18 | `SEG_3V3_D3` | 数码管 SEG |
| K25 | `SEG_3V3_D2` | 数码管 SEG |
| K26 | `SEG_PA` | 数码管 SEG |
| M20 | `SEG_PB` | 数码管 SEG |
| L20 | `SEG_PC` | 数码管 SEG |
| L24 | `CPU_TTDO` | RISC-V CPU JTAG |
| L25 | `CPU_TSRST_N` | RISC-V CPU JTAG |
| M24 | `CPU_TRST_N` | RISC-V CPU JTAG |
| M25 | `CPU_TRTCK` | RISC-V CPU JTAG |
| L22 | `CPU_TTDI` | RISC-V CPU JTAG |
| L23 | `CPU_TTMS` | RISC-V CPU JTAG |
| M21 | `CPU_TTCK` | RISC-V CPU JTAG |
| M22 | `SPI_SCLK` | SPI Flash |
| N21 | `SEG_PD` | 数码管 SEG |
| N22 | `SEG_PE` | 数码管 SEG |
| P20 | `FPGA_USB0_LOW` | USB (FPGA 直连) |
| P21 | `SEG_3V3_D0` | 数码管 SEG |
| N23 | `LED7` | LED |
| N24 | `LED6` | LED |
| P19 | `LED5` | LED |
| N19 | `LED4` | LED |
| P23 | `SEG_PG` | 数码管 SEG |
| P24 | `SEG_DP` | 数码管 SEG |
| R20 | `I2C_SCL` | I2C EEPROM (AT24C02) |
| R21 | `I2C_SDA` | I2C EEPROM (AT24C02) |
| R25 | `SEG_3V3_D1` | 数码管 SEG |
| P25 | `FPGA_USB0_FULL` | USB (FPGA 直连) |
| N26 | `FPGA_USB0_P` | USB (FPGA 直连) |
| M26 | `FPGA_USB0_N` | USB (FPGA 直连) |
| T24 | `SEG_PF` | 数码管 SEG |
| T25 | `FPGA_USB1_FULL` | USB (FPGA 直连) |
| R26 | `FPGA_USB1_P` | USB (FPGA 直连) |
| P26 | `FPGA_USB1_N` | USB (FPGA 直连) |
| T22 | `FPGA_USB0_PWR_DET` | USB (FPGA 直连) |
| R22 | `FPGA_USB0_PWR_EN` | USB (FPGA 直连) |
| T23 | `FPGA_USB1_PWR_EN` | USB (FPGA 直连) |
| R23 | `FPGA_USB1_LOW` | USB (FPGA 直连) |
| R18 | `FPGA_USB1_PWR_DET` | USB (FPGA 直连) |

### Bank 15（VCCO 3.3V，50 行）
| 球 | 网络 | 归类 |
|---|---|---|
| K18 | `RGMII_TX2` | 以太网 RTL8211 |
| K15 | `RGMII_RX1` | 以太网 RTL8211 |
| J16 | `RGMII_TXCK` | 以太网 RTL8211 |
| J14 | `RGMII_RX2` | 以太网 RTL8211 |
| J15 | `RGMII_RX3` | 以太网 RTL8211 |
| K16 | `RGMII_TX0` | 以太网 RTL8211 |
| K17 | `RGMII_TX1` | 以太网 RTL8211 |
| M14 | `RGMII_RXCTL` | 以太网 RTL8211 |
| L14 | `RGMII_RX0` | 以太网 RTL8211 |
| M15 | `NC` | — |
| L15 | `NC` | — |
| M16 | `NC` | — |
| M17 | `CH9350_RST` | USB 键鼠 (CH9350) |
| J19 | `ETH_INT_N` | 以太网 |
| H19 | `RGMII_TX3` | 以太网 RTL8211 |
| L17 | `TTL_TX` | 串口 UART (CP2102) |
| L18 | `TTL_RX` | 串口 UART (CP2102) |
| K20 | `NC` | — |
| J20 | `NPHY_MDIO` | 以太网 PHY 管理 |
| J18 | `CH9350_RX` | USB 键鼠 (CH9350) |
| H18 | `CH9350_TX` | USB 键鼠 (CH9350) |
| G20 | `RGMII_TXCTL` | 以太网 RTL8211 |
| G21 | `nRST_RTL8211` | 以太网 RTL8211 |
| K21 | `RGMII_RXCK` | 以太网 RTL8211 |
| J21 | `NC` | — |
| H21 | `CLK_32K` | 时钟 |
| H22 | `NC` | — |
| J23 | `IO1_CLK_P` | 扩展 GPIO |
| H23 | `IO1_CLK_N` | 扩展 GPIO |
| G22 | `NC` | — |
| F22 | `NPHY_MDC` | 以太网 PHY 管理 |
| J24 | `IO2` | 扩展 GPIO (2x16 排针) |
| H24 | `IO26` | 扩展 GPIO (2x16 排针) |
| F23 | `NC` | — |
| E23 | `NC` | — |
| K22 | `NC` | — |
| K23 | `NC` | — |
| G24 | `IO28` | 扩展 GPIO (2x16 排针) |
| F24 | `IO24` | 扩展 GPIO (2x16 排针) |
| E25 | `IO30` | 扩展 GPIO (2x16 排针) |
| D25 | `IO27` | 扩展 GPIO (2x16 排针) |
| E26 | `IO29` | 扩展 GPIO (2x16 排针) |
| D26 | `IO31` | 扩展 GPIO (2x16 排针) |
| H26 | `IO6` | 扩展 GPIO (2x16 排针) |
| G26 | `IO3` | 扩展 GPIO (2x16 排针) |
| G25 | `IO7` | 扩展 GPIO (2x16 排针) |
| F25 | `IO25` | 扩展 GPIO (2x16 排针) |
| J25 | `IO4` | 扩展 GPIO (2x16 排针) |
| J26 | `IO0` | 扩展 GPIO (2x16 排针) |
| L19 | `NC` | — |

### Bank 16（VCCO 3.3V，50 行）
| 球 | 网络 | 归类 |
|---|---|---|
| H17 | `WM_MCLK` | 音频 WM8988 |
| H14 | `TFT_CS` | TFT LCD |
| H15 | `WM_LRCK` | 音频 WM8988 |
| G17 | `HDMI_R_D20` | HDMI 输入 |
| F17 | `HDMI_R_D18` | HDMI 输入 |
| F18 | `WM_SCLK` | 音频 WM8988 |
| F19 | `HDMI_R_LRCLK` | HDMI 输入 |
| G15 | `TPEN_CS` | TFT 触摸 |
| F15 | `HDMI_R_D23` | HDMI 输入 |
| G19 | `WM_MISO` | 音频 WM8988 |
| F20 | `WM_MOSI` | 音频 WM8988 |
| H16 | `HDMI_R_HPD_IN` | HDMI 输入 |
| G16 | `NC` | — |
| C17 | `HDMI_R_D17` | HDMI 输入 |
| B17 | `HDMI_R_D15` | HDMI 输入 |
| E16 | `HDMI_R_D22` | HDMI 输入 |
| D16 | `HDMI_R_D21` | HDMI 输入 |
| A17 | `HDMI_R_D16` | HDMI 输入 |
| A18 | `HDMI_R_D13` | HDMI 输入 |
| B19 | `HDMI_R_CLK` | HDMI 输入 |
| A19 | `HDMI_R_D10` | HDMI 输入 |
| E17 | `HDMI_R_D19` | HDMI 输入 |
| E18 | `HDMI_R_INT` | HDMI 输入 |
| D18 | `C10_50MCLK` | 时钟 |
| C18 | `HDMI_R_D14` | HDMI 输入 |
| D19 | `HDMI_R_D12` | HDMI 输入 |
| C19 | `ADDA_I2C_SDA` | AD/DA |
| E20 | `ADDA_I2C_SCL` | AD/DA |
| D20 | `HDMI_R_D11` | HDMI 输入 |
| B20 | `HDMI_R_D9` | HDMI 输入 |
| A20 | `HDMI_R_D8` | HDMI 输入 |
| C21 | `HDMI_R_D6` | HDMI 输入 |
| B21 | `HDMI_R_D7` | HDMI 输入 |
| B22 | `HDMI_R_D4` | HDMI 输入 |
| A22 | `HDMI_R_D5` | HDMI 输入 |
| E21 | `HDMI_R_I2S3` | HDMI 输入 |
| D21 | `HDMI_R_D1` | HDMI 输入 |
| C22 | `HDMI_R_D3` | HDMI 输入 |
| C23 | `NC` | — |
| B25 | `HDMI_R_SPDIF` | HDMI 输入 |
| A25 | `HDMI_R_VSYNC` | HDMI 输入 |
| A23 | `HDMI_R_D2` | HDMI 输入 |
| A24 | `HDMI_R_DE` | HDMI 输入 |
| C26 | `HDMI_R_I2S2` | HDMI 输入 |
| B26 | `HDMI_R_I2S0` | HDMI 输入 |
| C24 | `HDMI_R_HSYNC` | HDMI 输入 |
| B24 | `HDMI_R_D0` | HDMI 输入 |
| D23 | `HDMI_R_MCLK` | HDMI 输入 |
| D24 | `HDMI_R_I2S1` | HDMI 输入 |
| E22 | `HDMI_R_SCLK` | HDMI 输入 |

## 四、原理图图页索引（24 页）
| 页 | 内容 |
|---|---|
| 1 | 整板框图 |
| 2 | Power |
| 3 | GPIO / 数码管 |
| 4 | 按键 BUTTON / LED |
| 5 | I2C / UART（CP2102） |
| 6 | JTAG / 晶振 XTAL / FLASH |
| 7 | FPGA Bank13(1.5V) + Bank14(3.3V) |
| 8 | FPGA Bank15(3.3V) + Bank16(3.3V) |
| 9 | FPGA Bank34/35（DDR3，1.0/1.2V） |
| 10 | 各 Bank VCCO 供电 |
| 11 | FPGA 内核电源 |
| 12 起 | DDR3 颗粒 / 其余外设 |

## 五、已知缺口 / 使用注意
1. **按键 KEY1~KEY7**（2026-12-02 从第 9 页 U70 引脚确认）：按键在**第 4 页**（PB1~PB7，TL3301EF100QG，另一端接 GND），经 22Ω 串阻 R82~R88 接到 FPGA：

   | 按键 | FPGA 球 | 网络 |
   |---|---|---|
   | KEY1 | M4 | PB1 |
   | KEY2 | L4 | PB2 |
   | KEY3 | L5 | PB3 |
   | KEY4 | K5 | PB4 |
   | KEY5 | R1 | PB5 |
   | KEY6 | P1 | PB6 |
   | KEY7 | R7 | PB7 |

   按下时拉到 GND → **低有效**，FPGA 侧需开上拉（`PULLUP`）。
   注意：**按键与数码管是两套独立 IO，没有复用**（早前"数码管/按键复用"的说法有误，已更正）。
2. **DDR3**（Bank13/34/35）未逐球收录——用 MIG IP 时不需要手工绑脚，需要时查第 7、9 页。
3. 所有 3.3V Bank 的 `IOSTANDARD` 用 `LVCMOS33`；`sys_clk` 约束 `create_clock -period 20.000`。
4. 球号只保证在封装里存在且与原理图网络对应；**电平/复位极性**请以原理图为准。
