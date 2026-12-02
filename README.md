# FII-PRX100T 开发板 FPGA 示例集

> 板卡：**FII-PRX100T**（Fraser Innovation）｜FPGA：**XC7A100T-2FGG676I**（Artix-7，676 球）
> 工具：Vivado 2020.2 ｜ 原理图：`docs/schematic/`

本仓库是这块板子的**逐器件验证示例集**：每个功能一个独立、可单独构建的示例工程，
从 LED 心跳一直做到 DDR3 / 千兆以太网 / HDMI。

---

## 功能状态总表

| # | 功能 | 器件 / 接口 | 状态 | 示例目录 |
|:--:|---|---|:--:|---|
| 01 | LED | 8×LED（低有效） | ⬜ | `examples/01_led` |
| 02 | 按键 | 7×KEY（KEY1~7=M4,L4,L5,K5,R1,P1,R7） | — | 纯 GPIO，不单独做示例 |
| 03 | 数码管 | LG3661BH 共阳，6 位 | ✅ | `examples/03_seg` |
| 04 | 拨码开关 | 8×SWITCH | — | 纯 GPIO，不单独做示例 |
| 05 | UART | CP2102，115200 | ⬜ | `examples/05_uart` |
| 06 | SPI Flash | N25Q128 (16 MB) | ✅ | `examples/06_spi_flash` |
| 07 | I2C EEPROM | AT24C02，256B | ✅ | `examples/07_i2c_eeprom` |
| 08 | ~~异步 SRAM~~ | **本板不存在**（仅主框图标注） | — | — |
| 09 | DDR3 | MIG | ⬜ | `examples/09_ddr3` |
| 10 | 以太网 | RTL8211E / RGMII 100M | ✅ | `examples/10_ethernet` |
| 11 | HDMI 输入 | 板载接收芯片 | ⬜ | `examples/11_hdmi_in` |
| 12 | TFT LCD | 仅 2 根片选，数据走 GPIO 排针 | ⬜ | `examples/12_tft` |
| 13 | 触摸屏 | TPEN | ⬜ | `examples/13_touch` |
| 14 | 音频 | codec / I2S | ⬜ | `examples/14_audio` |
| 15 | AD/DA | 板载 AD、DA | ⬜ | `examples/15_adda` |
| 16 | XADC | FPGA 内置 | ⬜ | `examples/16_xadc` |
| 17 | USB 键鼠 | CH9350 | ⬜ | `examples/17_ch9350` |
| 18 | USB 直连 | FPGA_USB0/1 | ⬜ | `examples/18_usb` |
| 19 | RISC-V 软核 | 内置 CPU + JTAG | ⬜ | `examples/19_riscv` |
| 20 | PMOD / 扩展 IO | 4×PMOD + 16×2 | ⬜ | `examples/20_gpio` |
| 21 | PCIe x4 | **母槽 P6**（与摄像头共线）；FPGA 仅 Endpoint，需转接板 | ⬜ | `examples/21_pcie` |
| 22 | MIPI 摄像头 | 连接器 P6（CSI 2 时钟 + 8 lane） | ⬜ | `examples/22_mipi_cam` |

✅ 已完成　⬜ 未开始　🔧 进行中

> 排期与依赖关系见 [`docs/board-features.md`](docs/board-features.md)。

---

## 目录结构

```text
.
├── docs/                 文档：原理图、引脚表、协议、功能规划
│   ├── schematic/        板卡原理图 PDF
│   ├── pinout.md         FPGA 引脚表（150 条 ball↔net）
│   ├── board-features.md 全部可测功能 + 仓库规划
│   └── protocol/         各功能的串口/总线协议
├── rtl/common/           跨示例复用的 RTL（UART / I2C / SPI / PLL）
├── script/               通用构建脚本
│   └── vivado_common.tcl
└── examples/             每个功能一个独立示例
    └── 06_spi_flash/
        ├── rtl/          本示例专用 RTL
        ├── tb/           仿真平台
        ├── constrs/      XDC 约束
        ├── host/         PC 端工具（Python / Tcl）
        ├── data/         测试向量
        ├── build.tcl     一键构建
        └── README.md     引脚、协议、实测记录
```

---

## 快速开始

### 环境

| 项 | 要求 |
|---|---|
| Vivado | 2020.2（其他版本大概率可用，未验证） |
| Python | 3.8+，需要 `pyserial`（`pip install pyserial`） |
| 驱动 | JTAG 用 Digilent/libusbK 驱动；USB-UART 用 CP210x 驱动 |

### 构建某个示例

```bash
cd examples/06_spi_flash
vivado -mode batch -source build.tcl
```

构建产物在 `examples/06_spi_flash/build/`（已 gitignore），
最后会打印比特流路径。

### 烧录

Vivado → Open Hardware Manager → Auto Connect → Program Device →
选 `examples/xx/build/<name>/<name>.runs/impl_1/top.bit`

---

## 约定

- **只提交源码**：RTL、约束、测试、脚本、文档；不提交 `.xpr` / `.bit` / 运行日志
- **项目用 Tcl 生成**，不依赖已保存的工程文件，保证任何机器上可复现
- **一个功能一个示例**，目录名 `NN_功能`，README 里写清引脚、协议、实测数据
- 提交信息格式：`<type>(<scope>): <说明>`，如 `feat(seg): 六位数码管动态扫描`

细节见 [`docs/board-features.md`](docs/board-features.md) 第五、六节。

---

## 文档索引

| 文档 | 内容 |
|---|---|
| [docs/pinout.md](docs/pinout.md) | FPGA 全部引脚（ball ↔ net ↔ Bank） |
| [docs/board-features.md](docs/board-features.md) | 20 项功能清单、仓库结构、里程碑 |
| [docs/protocol/spi-flash-uart.md](docs/protocol/spi-flash-uart.md) | SPI Flash 串口协议与命令 |
| [docs/spi-flash-changelog.md](docs/spi-flash-changelog.md) | SPI Flash 示例的修订记录 |
