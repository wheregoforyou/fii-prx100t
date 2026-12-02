# 07 — 串口访问 I2C EEPROM（AT24C02）示例

在 **FII-PRX100T**（XC7A100T-2FGG676I）开发板上，用 PC 串口（115200-8-N-1）
通过 FPGA 读写板载 **AT24C02N** I2C EEPROM 的独立示例。

- 串口命令解析 → `i2c_master` → EEPROM 读写
- 读操作走 I2C 随机读（dummy write + 重复 START），读到的字节**直接经 UART 发出**，不需要大缓冲
- 写操作内部等待 **5 ms** 擦写周期后才回 ACK
- 参数等待有 **50 ms 超时保护**，命令字节后迟迟等不到参数会自动回到空闲

---

## 1. 功能

| 命令 | 请求字节流 | 应答 | 说明 |
|:---:|---|---|---|
| `0x01` | `01 ADDR` | 1 字节 | 随机读：返回 EEPROM[ADDR] |
| `0x02` | `02 ADDR DATA` | `AA` | 字节写：等 5 ms 写周期后回 ACK |
| `0x03` | `03 ADDR LEN` | LEN 字节 | 顺序连读（地址自增，8 bit 自然回绕）；`LEN=0` 表示 256，最多 256 |
| `0x04` | `04` | `AA` | 心跳 / 设备应答测试 |

- 所有多字节请求/应答均为 **单字节顺序**，低字节（唯一字节）先传。
- 非法命令字节被直接忽略（不产生应答），解析器留在等待命令状态。
- 一次命令执行过程中（I2C 事务、5 ms 写周期、UART 发送）不接收新命令，
  PC 端应等到应答后再发下一条。

### 时序关系

```
0x03 顺序读：
  每字节 = 一次完整随机读事务 ≈ 43 us(SCL 100kHz 下约 430us)
  UART 每字节 = 87 us
  => I2C 比 UART 慢，UART 永远等 I2C，不会溢出

0x02 写：
  I2C 写事务完成(STOP) ──► 等待 250000 周期(5 ms) ──► UART 回 0xAA
```

---

## 2. 目录内容

| 文件 | 说明 |
|---|---|
| `rtl/top_eeprom.v` | 顶层：上电复位、UART 收发、I2C 主机例化、命令解析/执行状态机 |
| `tb/tb_eeprom.v` | 仿真：AT24C02 从机行为模型 + UART 主机行为 + 自检（含 5 ms 写周期检查） |
| `constrs/eeprom.xdc` | 引脚/时钟约束（50 MHz、UART、I2C，SDA 内部上拉） |
| `build.tcl` | 构建脚本，调用仓库通用 `script/vivado_common.tcl` 的 `fii_build` |

复用的公共模块（**未修改**）：

| 模块 | 说明 |
|---|---|
| `rtl/common/uart/uart_rx.v` | UART 接收，115200-8-N-1 |
| `rtl/common/uart/uart_tx.v` | UART 发送，115200-8-N-1 |
| `rtl/common/i2c/i2c_master.v` | I2C 主机，字节写 / 随机读，SCL 推挽 + SDA 开漏 |

---

## 3. 引脚

| 信号 | FPGA 球号 | 方向 | 电平标准 | 说明 |
|---|---|---|---|---|
| `sys_clk` | **D18** | 输入 | LVCMOS33 | 板载 50 MHz 晶振；`create_clock -period 20` |
| `uart_rxd` | **L17** | 输入 | LVCMOS33 | 板载 CP2102 TXD → FPGA（PC 发） |
| `uart_txd` | **L18** | 输出 | LVCMOS33 | FPGA → CP2102 RXD（PC 收） |
| `eep_scl` | **R20** | 输出 | LVCMOS33 | I2C 时钟，FPGA 推挽驱动（100 kHz） |
| `eep_sda` | **R21** | 双向 | LVCMOS33 + `PULLUP` | I2C 数据，开漏；约束里打开内部上拉（板上另有外部上拉） |

> 时钟域只有 `sys_clk` 一个。Bank 14/15/16 为 3.3 V，可用 LVCMOS33。
> `uart_rxd`、`eep_sda` 是异步输入，XDC 中已加 `set_false_path`。

---

## 4. AT24C02N 参数（本示例依赖）

| 参数 | 值 |
|---|---|
| 容量 | 256 字节（8 bit 字地址，`0x00`–`0xFF`） |
| 页大小 | 8 字节（本示例只做单字节写，不跨页） |
| 写周期（tWR） | 最大 5 ms，期间器件不响应（NACK） |
| 7 bit 器件地址 | `0x50`（A2/A1/A0 接地；写地址字节 `0xA0`，读地址字节 `0xA1`） |
| 接口速率 | 标准模式 100 kHz |
| 供电 | 1.8–5.5 V（板上 3.3 V） |

对应参数在 `top_eeprom.v` 中：

```verilog
parameter integer I2C_CLK_DIV = 250        // 50MHz/(2*250) = 100 kHz
parameter integer WR_CYCLE    = 250_000    // 5 ms @ 50 MHz
parameter integer TMO_CYCLE   = 2_500_000  // 50 ms 参数超时
localparam [6:0]  DEV_ADDR    = 7'h50;
```

---

## 5. 构建

Vivado 2020.2，非工程（non-project）流程，只需要源文件列表，不产生 `.xpr`：

```bash
cd examples/07_i2c_eeprom
vivado -mode batch -source build.tcl
```

- 器件：`xc7a100tfgg676-2`
- 顶层：`top_eeprom`
- 输出：`build/eeprom_test.bit`（以及 `*_synth.dcp` / `*_route.dcp` / `*_timing.rpt`）

> 若路径中含非 ASCII 字符（中文等），Vivado 可能报路径错误；
> 可把整个仓库复制到纯 ASCII 临时路径再构建，例如
> `C:\Temp\fii_prx100t_build\`，构建脚本中的相对路径会自动适配。

构建结果（详见文末「验证结果」）：0 ERROR，bit 已生成。

---

## 6. 仿真

用 Vivado 自带 xsim，编译 RTL + TB 后运行，TB 会自己驱动 UART 并检查 EEPROM 模型：

```bash
cd <仓库根目录>

# 1) 编译
xvlog rtl/common/uart/uart_rx.v \
      rtl/common/uart/uart_tx.v \
      rtl/common/i2c/i2c_master.v \
      examples/07_i2c_eeprom/rtl/top_eeprom.v \
      examples/07_i2c_eeprom/tb/tb_eeprom.v

# 2) 展开
xelab -debug typical tb_eeprom -s tb_eeprom_sim

# 3) 运行（-R 表示运行到 $finish 后退出）
xsim tb_eeprom_sim -R
```

同理，若仓库路径含中文，建议复制到 ASCII 临时目录再跑 xsim。

### TB 结构

- **AT24C02 从机模型**（`tb_eeprom.v` 内的 `at24c02_model`）：
  - 7 bit 地址 `0x50` 匹配才 ACK，否则 NACK；
  - 字节写：`{DEV,0}+WORD+DATA`，STOP 时写入存储阵列；
  - 随机读：`{DEV,0}+WORD` → 重复 START → `{DEV,1}` → 输出 1 字节；
  - 写周期内（STOP 后 5 ms）对地址 NACK，**如果 DUT 没有等够 5 ms 就发下一笔事务，仿真会失败**；
  - 只在 SCL 上升沿采样、下降沿改变 SDA，符合 I2C 时序。
- **UART 主机行为**：按 8680 ns/bit 发命令字节；后台 `always @(negedge uart_txd)` 采样应答并缓存。
- **自检项**：见下表。

| # | 检查 | 判据 |
|---|---|---|
| 1 | `0x04` 心跳 | 应答 `0xAA` |
| 2 | `0x02` 写 1 字节 @0x10 | 应答 `0xAA`，且 ACK 起始位距 I2C STOP ≥ 5 ms |
| 3 | 写后存储阵列内容 | `mem[0x10] == 0xA5` |
| 4 | `0x01` 读回 @0x10 | 读到 `0xA5` |
| 5 | `0x01` 读预置 @0x30 | 读到 `0x7E` |
| 6 | `0x03` 顺序读 6 字节 @0x20 | `C0 C1 C2 C3 C4 C5` |
| 7 | `0x03` 顺序读 4 字节 @0xFE（跨 0xFF 回绕） | `11 22 33 44` |
| 8 | 非法命令 `0x55` | 无应答；随后 `0x04` 仍回 `0xAA` |

仿真输出结尾应出现：

```
RESULT: SIM PASS
```

---

## 7. 验证结果

实际运行环境：**Vivado 2020.2**，器件 `xc7a100tfgg676-2`，xsim 2020.2。
（工作区路径含中文，仿真与构建都在纯 ASCII 临时目录中进行；下列源码与工作区逐字节一致。）

### 7.1 仿真（xsim）

18 项检查全部 PASS，关键输出（原文）：

```
 TB 07_i2c_eeprom : top_eeprom end-to-end sim
---- Test 1 : 0x04 heartbeat ----
[190930 ns] PASS 0x04 heartbeat : aa
---- Test 2 : 0x02 write 1 byte @0x10 = 0xA5 ----
[5830330 ns] PASS 0x02 write ACK : aa
[5830330 ns] PASS write-cycle delay : 5005040 ns (>= 5 ms)
[5830330 ns] PASS EEPROM[0x10] memory content : a5
---- Test 3 : 0x01 read @0x10 ----
[6492930 ns] PASS 0x01 read @0x10 : a5
---- Test 4 : 0x01 read @0x30 ----
[7155530 ns] PASS 0x01 read @0x30 : 7e
---- Test 5 : 0x03 sequential read 6 bytes @0x20 ----
[7904930 ns] PASS 0x03 seq read : c0
[8314930 ns] PASS 0x03 seq read : c1
[8724930 ns] PASS 0x03 seq read : c2
[9134930 ns] PASS 0x03 seq read : c3
[9544930 ns] PASS 0x03 seq read : c4
[9954930 ns] PASS 0x03 seq read : c5
---- Test 6 : 0x03 sequential read 4 bytes @0xFE (wrap) ----
[10704330 ns] PASS 0x03 wrap @0xFE : 11
[11114330 ns] PASS 0x03 wrap @0xFF : 22
[11524330 ns] PASS 0x03 wrap @0x00 : 33
[11934330 ns] PASS 0x03 wrap @0x01 : 44
---- Test 7 : invalid command is ignored ----
[12221130 ns] PASS invalid command ignored
[12386930 ns] PASS 0x04 heartbeat after invalid cmd : aa
==================================================
RESULT: SIM PASS (18 checks)
==================================================
```

写周期时序实测：写事务 I2C STOP 到 `0xAA` 应答起始位间隔 **5,005,040 ns**，
即 5 ms 写等待 + 5 us I2C STOP 收尾 + 少量时钟，符合 ≥ 5 ms 判据，
证明 `0x02` 确实等满了 AT24C02 的写周期才回 ACK。

### 7.2 构建（Vivado 2020.2，non-project flow）

| 项目 | 结果 |
|---|---|
| `synth_design` | **0 errors / 0 critical warnings / 0 warnings**（30 Infos） |
| `opt/place/route` | 0 errors，DRC 0 errors |
| `write_bitstream` | 成功，0 errors / 0 warnings（106 Infos） |
| 时序 | **WNS = +15.061 ns，TNS = 0；WHS = +0.141 ns，THS = 0**（所有约束满足） |
| 资源 | Slice LUT 278（0.44%），Slice FF 261（0.21%），Slices 100，BRAM 0，DSP 0，IOB 5，BUFG 1 |
| bit | `build/eeprom_test.bit`（3,825,895 字节） |

时序/资源报告见 `build/eeprom_test_timing.rpt`、`build/eeprom_test_util.rpt`（未提交，属 build 产物）。

> 说明：由于本机工作区路径含中文，构建时把仓库源码复制到纯 ASCII 临时路径执行，
> 再把 `build/eeprom_test.bit` 等产物拷回本目录。官方仓库路径若为纯 ASCII，可直接构建。

### 7.3 上板

配合 PC 端工具（`host/eeprom_test.py`，另行提供）用板载 CP2102 串口 115200 访问。


---

## 8. 已知限制 / 设计取舍

1. **无错误应答通道**：协议未定义 NACK 上报。若总线上没有 EEPROM（或写周期内被访问），
   `i2c_master` 的 `ack_err` 目前不会改变串口应答（读仍返回总线上的数据，写仍回 `0xAA`）。
   `top_eeprom.v` 中保留了 `unused_ack_err` 连线，便于扩展为 `0xEE` 错误码。
2. **命令执行期间不接收新命令**：UART RX 只在 `ST_CMD` 等状态采样命令字节，
   执行 I2C / 5 ms 写周期 / 发送应答期间到达的字节会被丢弃。PC 端应「发一条、等应答、再发下一条」。
3. **写操作只支持单字节**：没有页写/跨页写命令（AT24C02 页 8 字节）；需要多字节写时由上位机逐字节发 `0x02`。
4. **顺序读的每个字节都是一次完整随机读事务**（效率低于整片连续读），换来实现简单、
   无需页缓冲，且天然处理 256 字节地址回绕。
5. **写周期固定等 5 ms**（250000 周期），不做 ACK 轮询（data polling）；对 AT24C02 足够，但会比实际慢一点。
6. **参数超时 50 ms**：命令字节后 50 ms 内没收齐参数则丢弃该命令回到 IDLE，避免总线卡死。
7. XDC 中给 `eep_sda` 打开了 FPGA 内部上拉；若板上有足够外部上拉，内部上拉可去掉以减小上升沿驱动负担。
