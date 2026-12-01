# spi_master 工程修订说明

修订日期：2026-11-26　目标器件：xc7a100tfgg676-2（FII-PRX100T）

---

## 一、修掉的 6 个问题

| # | 文件 | 问题 | 后果 |
|---|---|---|---|
| 1 | `rtl/top.v` | uart_rx / uart_tx / spi_master / flash_ctrl 的 `.clk()` 接在一根**从未声明、从未驱动**的 `clk` 线上；顶层也没例化 `clk_pll` | 综合后整片逻辑被当"无时钟死逻辑"删掉，只剩 44 LUT / 61 FF，烧进去 LED 会闪但串口毫无反应 |
| 2 | `rtl/top.v` | 复位只用 256 拍内部上电计数，不等 PLL 锁定 | PLL 未锁定期间逻辑乱跑 |
| 3 | `rtl/top.v` | 响应 FIFO 与 LED 计数器用 `sys_clk`(50 MHz)，命令解析与 Flash 逻辑用 `clk`(100 MHz) | `fc_resp_valid` 是单周期脉冲，跨时钟采样会丢字节 |
| 4 | `rtl/flash_ctrl.v` | WREN 与 PP/SE/CE 之间 CS 高电平只有 1 个 100 MHz 周期 = **10 ns** | 小于 W25Q128 的 tSHSL(50 ns)，写使能可能没锁存 → 偶发写/擦失败 |
| 5 | `rtl/uart_tx.v` | 停止位还没发完就拉低 `tx_busy`，背靠背两帧之间停止位只剩 **约 20 ns** | 真实串口会判帧错误：JEDEC ID（3 字节）、连续读会丢字节 |
| 6 | `script/setup_project.tcl` | `add_files` 列表漏了 `clk_pll.v` | 一键脚本跑出来仍是空壳 |

### 关键改动说明

**问题 1 的修法**（`top.v`）：
```verilog
wire clk, pll_locked;
clk_pll u_pll (.clk_in(sys_clk), .clk_out(clk), .locked(pll_locked));
```
并把全部时序逻辑统一到 `clk`（100 MHz）单一时钟域，`sys_clk` 只作为 PLL 输入。

**问题 4 的修法**（`flash_ctrl.v`）：新增 `localparam [4:0] CS_GAP = 5'd16;`
和 `gap_cnt` 计数器，在 WREN→PP、PP→RDSR、SE→RDSR、CE→RDSR、RDSR→RDSR
五处 CS 上升后的间隙里各等 16 拍 = 160 ns。

**问题 5 的修法**（`uart_tx.v`）：把"停止位输出"和"释放 busy"拆成两个 bit 周期，
停止位保持满 1 bit 后才置 `tx_busy=0`。

---

## 二、验证结果

### 1. 仿真：11/11 通过

新增 `tb/tb_top.v`：50 MHz 时钟 + 真实 `clk_pll` + UART 115200 激励 + W25Q128 行为模型
（支持 9F / 03 / 02 / 05 / 20 / C7 / 06，并模拟 WIP 忙状态以验证轮询）。

| 用例 | 期望 | 结果 |
|---|---|---|
| JEDEC ID (0x04) | `EF 40 18` | OK |
| READ 0x000000 | `0x5A` | OK |
| WRITE 0x000001 = 0xA5 | ACK `0xAA` | OK |
| 读回 0x000001 | `0xA5` | OK |
| STATUS (0x05) | `0x00` | OK |
| 扇区擦除 0x000000 | ACK `0xAA` | OK |
| 擦除后读 0x000001 | `0xFF` | OK |
| 片擦除 (0x06) | ACK `0xAA` | OK |
| 写 0x000010 = 0x3C 并读回 | `0x3C` | OK |

运行：`script\run_sim.bat`（命令行，不用建工程；或在 Vivado 里把 `tb/tb_top.v`
加为 sim_1 的顶层）。

### 2. 综合与实现：时序收敛

| 指标 | 修复前 | 修复后 |
|---|---|---|
| Slice LUTs | 44 | **292** |
| 触发器 FF | 61 | **320** |
| MMCME2_ADV | 0 | **1** |
| IBUF（实际用到的输入） | 1 | **3**（sys_clk / uart_rxd / flash_miso） |
| WNS（建立时间裕量） | — | **+5.506 ns** |
| WHS（保持时间裕量） | — | **+0.011 ns** |
| 布线错误 | 0 | 0 |
| `top.bit` | 2026-03-04 10:28 | **2026-11-26 13:30** |

IBUF 从 1 变 3 是最直接的证据：`uart_rxd` 和 `flash_miso` 此前因为没有活逻辑被优化掉，
现在真正被使用了。

---

## 三、上板怎么用

1. Vivado → Open Hardware Manager → Auto Connect → Program Device，
   比特流：`spi_master.runs/impl_1/top.bit`
2. 串口助手 / 或 Vivado Tcl 控制台：
   ```tcl
   source {D:/lzb_upupup/project/vivado_test/spi_master/script/flash_uart_ctrl.tcl}
   flash_open COM3
   flash_jedec_id          ;# 应返回 EF 40 18
   flash_sector_erase 0x000000
   flash_write 0x000000 0x55
   flash_read  0x000000    ;# 应返回 55
   ```
3. LED 指示：LED0 心跳闪烁 = FPGA 在跑；LED1 亮 = 收到串口数据；
   LED2 灭 = Flash 空闲。

---

## 四、还可以再优化（本次未做）

1. **页写**：现在 `0x02` 每次只写 1 字节，等于一次完整的 WREN+PP+轮询，
   写满 256 字节的页要 256 次，很慢。要提速需让 `flash_ctrl` 的 PP 支持
   连续送多个数据字节。
2. **超时保护**：`S_POLL_CHECK` 在 WIP 一直为 1 时会无限轮询，建议加超时计数。
3. **`top_uart_test.v`** 未受本次修改影响，仍可单独用来验证串口硬件。

---

## 五、文件变更清单

| 文件 | 状态 |
|---|---|
| `rtl/top.v` | 修改（补 PLL、复位、统一时钟域） |
| `rtl/flash_ctrl.v` | 修改（CS 间隙计时） |
| `rtl/uart_tx.v` | 修改（停止位保持满 1 bit） |
| `tb/tb_top.v` | **新增**（端到端测试平台） |
| `script/run_sim.bat` | **新增**（命令行一键仿真） |
| `script/setup_project.tcl` | 修改（补 clk_pll.v） |
| `rtl/backup_before_fix/` | 修改前的原始 7 个 RTL 文件备份 |

---

## 六、新增功能：整页连续读写（2026-11-30）

### 协议

| 命令 | 请求（HEX） | 应答 |
|---|---|---|
| `0x07` 整页连读 | `07 A2 A1 A0 LEN` | LEN 字节（`LEN=0` 表示 256） |
| `0x08` 整页连写 | `08 A2 A1 A0 LEN DATA[0..LEN-1]` | `0xAA`（完成 ACK） |

LEN 取值 0 或 1..255，0 表示 256（一页）；写之前仍需先擦除对应扇区。

### 实现要点

- `top.v`：256 字节页缓冲 `pbuf`，写页时先收满再交给 flash_ctrl；`0x08` 的长度字节决定收几个数据字节
- `flash_ctrl.v`：新增页缓冲读口 `buf_addr/buf_data` 与反压信号 `resp_ready`；突发读按 FIFO 空位限速，突发写在 SPI 侧连续送出
- FIFO 仍是 4 深，靠反压把 SPI 的 1.3 µs/字节 降到 UART 的 87 µs/字节，不需要额外大缓冲

### 实测数据（2026-11-30，实物板）

| 操作 | 耗时 | 结果 |
|---|---|---|
| 扇区擦除 0x001000 | 70 ms | ACK=AA |
| **整页写 256 字节** | **38 ms** | ACK=AA |
| **整页读 256 字节** | **24 ms** | 256 字节 0 不匹配 |

对比原来"逐字节命令"的读法：256 字节需 1280 字节串口流量约 111 ms，现在 24 ms，**快约 4.6 倍**，已贴近 UART 115200 的物理上限。

### 踩到的坑（已修）

`resp_valid` 写入响应 FIFO 后，`fifo_cnt` 要到**下一拍**才更新。原来在捕获后立即检查 `resp_ready`，看到的是旧计数，于是每次都多发一个字节，多出来的在 FIFO 满时被静默丢弃——现象是"每隔一个字节错位一个"。
修法：捕获后加一个 `S_RD_SETTLE` 空转拍再判断，问题消失。

### 文件变更

| 文件 | 变更 |
|---|---|
| `rtl/top.v` | 新增页缓冲、`0x07/0x08` 解析、`resp_ready` 连到 flash_ctrl |
| `rtl/flash_ctrl.v` | 新增突发读写状态、页缓冲读口、S_RD_SETTLE |
| `tb/tb_top.v` | 新增用例 [10][11]：整页写 32 字节 + 整页读回校验 |
| `tb/tb_burst.v` | 新增：整页连读最小复现（8 字节） |
| `script/flash_uart_ctrl.tcl` | `flash_read_page`/`flash_write_page` 改用单条命令；新增 `flash_read_burst`/`flash_write_burst` |