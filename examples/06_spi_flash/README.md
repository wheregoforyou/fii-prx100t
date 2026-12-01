# 06 · SPI Flash 读写（UART 命令控制）

通过串口发命令，读写板载 **N25Q128**（16 MB SPI NOR Flash），
支持单字节读写、扇区擦除，以及**整页 256 字节连续读写**。

---

## 数据通路

```text
PC ──USB──▶ CP2102 ──UART 115200──▶ FPGA ──SPI Mode0 6.25MHz──▶ N25Q128
                                      │
                          uart_rx → 命令解析 → flash_ctrl → spi_master
                          uart_tx ← 响应 FIFO ←┘
```

---

## 引脚

| 信号 | 球 | Bank | 说明 |
|---|---|---|---|
| `sys_clk` | D18 | 16 | 50 MHz 晶振（经 MMCM 倍频到 100 MHz） |
| `uart_rxd` | L17 | 15 | CP2102 TXD → FPGA |
| `uart_txd` | L18 | 15 | FPGA → CP2102 RXD |
| `flash_cs_n` | P18 | 14 | 片选 |
| `flash_clk` | M22 | 14 | SPI 时钟 |
| `flash_mosi` | R14 | 14 | 主出从入 |
| `flash_miso` | R15 | 14 | 主入从出 |
| `flash_wp_n` | P14 | 14 | 写保护（常高） |
| `flash_hold_n` | N14 | 14 | 保持（常高） |
| `led[0..7]` | N17 M19 P16 N16 N19 P19 N24 N23 | 14 | 低有效指示 |

完整引脚表见 [`docs/pinout.md`](../../docs/pinout.md)。

---

## 串口协议（115200-8-N-1）

| 命令 | 功能 | 请求 | 应答 | 耗时 |
|:---:|---|---|---|---|
| `0x01` | 读 1 字节 | `01 A2 A1 A0` | 数据 | < 1 ms |
| `0x02` | 写 1 字节 | `02 A2 A1 A0 D` | `AA` | ~1 ms |
| `0x03` | 扇区擦除 4 KB | `03 A2 A1 A0` | `AA` | 70 ms |
| `0x04` | 读 JEDEC ID | `04` | 3 字节 | < 1 ms |
| `0x05` | 读状态寄存器 | `05` | 1 字节 | < 1 ms |
| `0x06` | 片擦除 | `06` | `AA` | ~30 s |
| `0x07` | 整页连读 | `07 A2 A1 A0 LEN` | LEN 字节 | 24 ms / 256 B |
| `0x08` | 整页连写 | `08 A2 A1 A0 LEN DATA…` | `AA` | 38 ms / 256 B |

`LEN=0` 表示 256（一页）。完整说明见
[`docs/protocol/spi-flash-uart.md`](../../docs/protocol/spi-flash-uart.md)。

---

## 构建

```bash
cd examples/06_spi_flash
vivado -mode batch -source build.tcl
```

产物：`build/spi_flash/spi_flash.runs/impl_1/top.bit`

---

## 上板测试

### 方式一：Python 交互模式（推荐）

```bash
python host/flash_test.py
```

```text
flash> open_port("COM28")
flash> jedec_id()                        → 20 BA 18
flash> sector_erase(0x001000)
flash> write_page(0x001000, "data/page.bin")
flash> verify(0x001000, "data/page.bin")
flash> self_test()
```

### 方式二：串口助手手动

勾选 **HEX 显示 + HEX 发送**，取消「加回车换行」，
发 `04`，应回 `20 BA 18`。

---

## 实测数据（2026-12，实物板）

| 项 | 结果 |
|---|---|
| JEDEC ID | `20 BA 18`（Micron N25Q128，16 MB） |
| 扇区擦除 | 57–70 ms |
| 整页写 256 B | 23–38 ms |
| 整页读 256 B | 24 ms，256 字节 0 不匹配 |
| 仿真 | 11 项全 PASS（含 32 B 整页写+读） |
| 资源 | 292→（新增页缓冲后）见综合报告，时序 WNS +5.5 ns |

---

## 目录内容

| 路径 | 内容 |
|---|---|
| `rtl/top.v` | 顶层：PLL、复位、命令解析、页缓冲、响应 FIFO、LED |
| `rtl/flash_ctrl.v` | Flash 命令状态机（含整页连续读写、CS 时序） |
| `tb/tb_top.v` | 主仿真：JEDEC / 读写 / 擦除 / 整页读写 |
| `tb/tb_burst.v` | 整页连读最小复现（8 字节） |
| `constrs/spi_master.xdc` | 引脚与时钟约束 |
| `host/flash_test.py` | PC 端工具（交互模式 + 批处理） |
| `data/page.bin` | 256 字节测试向量（00…FF） |

---

## 已知限制

- 一次命令最多一页（256 字节）；跨页要分多条命令
- 读速度受 UART 115200 限制（约 24 ms/页），SPI 侧远未饱和
- 写之前必须擦除（Flash 只能 1→0）；`write_page` 默认自动擦
- `0x02` 单字节写与 `0x08` 整页写的内部实现已统一（都走页缓冲）
