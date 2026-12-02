# 09_ddr3 — DDR3 读写测试（MIG + 串口 + 图形化结果）

> 板卡：**FII-PRX100T**（Fraser Innovation）｜FPGA：**XC7A100T-2FGG676I**
> DDR3：**Micron MT41J128M16HA-125**（U30，2 Gb，x16，256 MB，单 rank）
> 工具：Vivado 2020.2｜MIG 7 Series v4.2（native 接口）

本示例用 Xilinx MIG 7 Series 控制器对板载 DDR3 做**地址相关图案的整段写/读校验**，
通过板载 CP2102 串口（115200-8-N-1）用 6 条命令控制，并提供 PC 端图形化工具
`host/ddr3_gui.py` 显示校准/忙碌/通过状态、错误数和首个错误地址。

验证方式：写入按地址反算的图案 → 全部读回逐字比较 → 统计错误数并记录首个错误地址。
因此结果不只是"通/不通"，还能定位到具体出错地址。

---

## 1. 硬件参数

| 项 | 值 |
|---|---|
| DDR3 芯片 | Micron **MT41J128M16HA-125**（MIG 器件库 `DDR3_SDRAM/Components/MT41J128M16XX-125`） |
| 容量 / 位宽 | 2 Gb = **256 MB**，x16，单 rank，8 bank |
| 行列地址 | Row = 14，Col = 10，Bank = 3 |
| DDR3 速率 | **DDR3-800（存储时钟 400 MHz，数据率 800 MT/s）** |
| MIG app 时钟 | **100 MHz**（4:1 PHY 比例，ui_clk） |
| app 数据宽度 | **128 bit**（= 一个 BL8 突发 = 16 字节） |
| app 地址宽度 | 28 bit（MIG native 地址单位 = 存储器字 = 16 bit = 2 字节） |
| 板载时钟 | 50 MHz 单端晶振，`sys_clk_i` = **D18**（Bank 16，3.3 V） |
| 串口 | CP2102，115200-8-N-1，FPGA RX = **L17**、TX = **L18** |
| DDR3 供电 | VCCO Bank13 = 1.5 V，SSTL15；VCCAUX_IO 按 1.8 V |
| 复位 | 板上无复位按键，上电复位 256 拍后释放 |

> **为什么不是 DDR3-1600？**
> 用 MIG 4.2 实际生成验证：对 `xc7a100t-fgg676-2`，MIG 给出的 DDR3 存储时钟允许范围
> 上限为 **400 MHz**；`TimePeriod = 1250 ps（800 MHz / DDR3-1600）`、`1600 ps`、
> `2000 ps` 都会报
> `CRITICAL WARNING [Mig7series 79-155] Memory Time Period ... is not supported for MIG`。
> 400 MHz（DDR3-800）可正常生成。所以本示例按 **DDR3-800** 运行。
> 如果换用支持更高频率的器件/速度等级，只需改 `rtl/mig_prj/mig.prj` 里的
> `TimePeriod` / `mrCasLatency` / `mr2CasWriteLatency` 后重新生成。

### DDR3 引脚（原理图已逐球核对，共 47 个；CS# 不用 FPGA 引脚）

| 信号 | 球号 | 信号 | 球号 | 信号 | 球号 |
|---|---|---|---|---|---|
| A0 | W20 | A5 | T17 | BA1 | W18 |
| A1 | V18 | A6 | V14 | BA2 | Y20 |
| A2 | U14 | A7 | U16 | CAS# | U19 |
| A3 | T18 | A8 | T14 | RAS# | U20 |
| A4 | V17 | A9 | U15 | WE# | V19 |
| A10 | W21 | A11 | V16 | CK0P | U21 |
| A12 | W19 | A13 | T15 | CK0N | V21 |
| BA0 | T19 | CKE | Y21 | ODT | T20 |
| DM0 | U26 | DM1 | Y22 | RESET# | U24 |
| DQ0 | Y25 | DQ4 | Y26 | DQ8 | Y23 |
| DQ1 | V24 | DQ5 | V26 | DQ9 | AA22 |
| DQ2 | AA25 | DQ6 | W25 | DQ10 | W23 |
| DQ3 | U25 | DQ7 | W26 | DQ11 | AA23 |
| DQ12 | V23 | DQ13 | AB25 | DQ14 | U22 |
| DQ15 | AA24 | DQS0P | AB26 | DQS0N | AC26 |
| DQS1P | AB24 | DQS1N | AC24 | | |

DDR3 芯片的 **CS#（芯片 L2 脚）在板上直接接 GND**（单 rank 常选中），
因此 MIG 配置里把 *Controller CS option* 设为 **Disable**，生成的 MIG 核没有
`ddr3_cs_n` 端口，也**不需要占用任何 FPGA 引脚**。`AE5` 在 FGG676 封装里是未键合
的 NC 球（Vivado `IS_BONDED=0`），不能作为 I/O 使用，所以原计划的"CS 绑 AE5"
不可行，已改为上述方案。

---

## 2. 设计结构

```
top_ddr3.v       顶层：MIG 实例 + 上电复位 + UART 命令解析 + CDC
ddr3_tester.v    测试引擎（ui_clk 100 MHz 域，挂 MIG native app 接口）
mig_prj/mig.prj  MIG 配置（提交进 git；build.tcl 用它生成 IP）
constrs/ddr3.xdc 额外板级约束（sys_clk / UART）——DDR3 引脚由 MIG 生成的 XDC 约束
host/ddr3_gui.py PC 端 tkinter 图形化工具（pyserial）
tb/tb_ddr3.v     测试引擎单元仿真（行为级 app 模型，不跑 MIG）
tb/run_sim.tcl   xsim 一键仿真脚本
```

时钟域：UART 与命令解析在 **50 MHz**（`clk_50`，由 sys_clk_i 经 IBUF+BUFG）域；
测试引擎在 **100 MHz**（MIG ui_clk）域；两个方向都用 toggle 同步握手跨域，命令参数/结果寄存器在握手
前后保持稳定，无多 bit 跨域问题。

---

## 3. MIG 配置要点（`rtl/mig_prj/mig.prj`）

| prj 字段 | 值 | 说明 |
|---|---|---|
| `TargetFPGA` | `xc7a100t-fgg676/-2` | |
| `SystemClock` | `No Buffer` | 200 MHz 系统时钟由 fabric 里 MMCM 产生后送进 MIG（见下） |
| `ReferenceClock` | `Use System Clock` | 参考时钟复用系统时钟 |
| `InputClkFreq` | `200` | MIG 系统时钟 200 MHz（板载 50 MHz 晶振经 MMCM 倍频） |
| `TimePeriod` | `2500` | 存储时钟 400 MHz（DDR3-800） |
| `PHYRatio` | `4:1` | ui_clk = 100 MHz |
| `DataWidth` | `16` | x16 颗粒 |
| `RowAddress` / `ColAddress` / `BankAddress` | 14 / 10 / 3 | 2 Gb x16 |
| `MemoryVoltage` / `VccAuxIO` | `1.5V` / `1.8V` | |
| `mrCasLatency` / `mr2CasWriteLatency` | 6 / 5 | DDR3-800 对应 CL=6, CWL=5 |
| `emrCSSelection` | `Disable` | 板上 CS# 接 GND |
| `PortInterface` | `NATIVE` | 用 app_addr/app_cmd 原生接口 |
| `XADC_En` | `Enabled` | MIG 内部温度监控（默认） |
| `Debug_En` | `OFF` | 不生成调试端口 |
| PinSelection | 47 个 DDR3 引脚（见上表） | DQ/DM = SSTL15，DQS/CK = DIFF_SSTL15，RESET# = LVCMOS15 |

MIG 生成后会追加：
`IN_TERM UNTUNED_SPLIT_50`（Artix-7 HR Bank 内部拆分端接，不需要 DCI 的
VRN/VRP 电阻）、`SLEW FAST`、以及 **PHY 的 LOC 约束**（PHASER/IN_FIFO/OUT_FIFO/
MMCM/PLL），这些都在 MIG 生成的 `mig_0.xdc` 里，`build.tcl` 会把该 XDC 一起读入。

> **时钟方案（很关键）**：MIG 在 `ReferenceClock = Use System Clock` 模式下，会把
> `sys_clk_i` 直接接到内部 **IDELAYCTRL 的参考时钟**（生成的
> `mig_7series_v4_2_iodelay_ctrl.v` 里 `assign clk_ref[0] = clk_ref_i`），而本配置的
> `IDELAYE2` 参数 `REFCLK_FREQUENCY = 200`。所以 MIG 的系统时钟**必须是 200 MHz**。
> 板上只有 50 MHz 晶振，因此 `top_ddr3.v` 用 `MMCME2_BASE` 把 50 MHz 倍频到
> 200 MHz（VCO = 800 MHz），再以 `SystemClock = No Buffer` 方式送进 MIG 的
> `sys_clk_i`；50 MHz 经 IBUF+BUFG 后给 UART / 命令逻辑用。
> - 如果直接用 50 MHz 作 MIG 系统时钟，综合/布线虽然能过，但会报 16 条
>   `Timing 38-469` critical warning（IDELAYCTRL 50 MHz vs IDELAYE2 200 MHz），
>   **上板 calibration 会错，不可用**。
> - MIG 若用 `Single-Ended`，会在核内部例化 `IBUFG`，顶层 50 MHz 输入端口就被
>   它占用，外部逻辑不能再把原始端口当时钟用（综合报
>   `port <sys_clk_i> has illegal connections`）。
> - `constrs/ddr3.xdc` 需要给出 `PACKAGE_PIN D18`、`IOSTANDARD LVCMOS33` 和
>   `create_clock -period 20`（MIG 的 XDC 在 No Buffer 模式不会生成这些）。

---

## 4. 串口命令协议

串口参数：**115200-8-N-1**。多字节字段一律**大端**（高字节先发）。

| 命令 | 请求 | 应答 | 说明 |
|:---:|---|---|---|
| `0x01` | `01` | 4 字节 | 状态：b0=calib_done，b1=test_busy，b2=last_pass（1 通过 / 0 失败），b3=保留(0) |
| `0x02` | `02 ADDR[4] LEN[4]` | `AA` | 启动整段测试：地址、长度都是 **32 位字**（每字 4 字节），大端 |
| `0x03` | `03` | 8 字节 | 结果：错误数[4] + 首错地址[4]（32 位字地址，大端） |
| `0x04` | `04 ADDR[4]` | 4 字节 | 读 1 个 32 位字（取 MIG 128 bit 读数据中对应的 32 bit lane） |
| `0x05` | `05 ADDR[4] DATA[4]` | `AA` | 写 1 个 32 位字（用 app_wdf_mask 只写该字） |
| `0x06` | `06` | `AA` | 清错误计数和首错地址 |

- FPGA 忙（整段测试运行中）时再发 `0x02/0x04/0x05/0x06` 返回 **`0xEE`**。
- `0x02` 收到后**立即**回 `AA`，测试在后台运行；用 `0x01` 轮询 `busy` 等到 0
  后读 `0x03` 取结果。
- 地址单位是 32 位字；测试引擎内部按 128 bit（4 个 32 位字）对齐访问，
  起始地址会**向下对齐**到 4 字的倍数，范围会覆盖到 `ADDR+LEN` 所在的完整 128 bit 字。
- `ADDR+LEN` 超过 64 M 个 32 位字（256 MB）或回绕时，测试直接判失败（`last_pass=0`）。

### 测试图案

对 32 位字地址 K：`DATA(K) = K ^ 0xA5C35A96`。
图案与地址强相关，读写用同一公式自校验；出现错误时由 `first_err_addr` 给出确切字地址。

---

## 5. 构建

```bash
cd examples/09_ddr3
vivado -mode batch -source build.tcl
```

产物（`examples/09_ddr3/build/`，该目录已 gitignore）：

| 文件 | 说明 |
|---|---|
| `ddr3_test.bit` | **比特流**（3.6 MB） |
| `ddr3_test_timing.rpt` | 时序报告（WNS/TNS/时钟摘要） |
| `ddr3_test_utilization.rpt` | 资源占用报告 |
| `ddr3_test_clock_util.rpt` | 时钟资源报告 |
| `mig_0.xci` | MIG 生成的 IP 配置文件（构建时自动生成，此处另存一份便于查看） |
| `mig_0_generated.xdc` / `mig_0_generated.prj` / `mig_0_datasheet.txt` | MIG 实际生成的约束/配置/参数摘要 |

构建流程（非工程模式，`script/vivado_common.tcl::fii_build`）：

1. **生成 MIG IP**：MIG 的 XML 配置只能在 project 模式里生成，所以 build.tcl 先在
   `build/mig_ip/` 建一个临时工程，用
   `create_ip -name mig_7series ...` + `set_property CONFIG.XML_INPUT_FILE rtl/mig_prj/mig.prj`
   + `generate_target {instantiation_template synthesis implementation}` 生成 IP，
   然后关闭工程。
2. 从 `build/mig_ip/migip.gen/.../mig_0/` 收集 **MIG 生成的 RTL**（67 个 .v，
   排除 `*_sim.v`）和 **MIG 生成的 mig_0.xdc**。
3. 调 `fii_build` 走非工程模式：`read_verilog` 全部 RTL → `read_xdc`
   （**先 MIG 的 XDC，后本工程的 ddr3.xdc**）→ `synth_design` → `opt/place/route`
   → `write_bitstream`。
4. 第二次构建会复用 `build/mig_ip` 里已生成的 IP（只要 `mig.prj` 没改）。

> **路径必须是纯 ASCII！** Vivado 2020.2 的 Tcl 在含中文的工作目录下会报
> `TclStackFree: incorrect freePtr` 崩溃（本仓库正式路径是 ASCII 的，没问题）。

---

## 6. 上板测试

1. 烧写 `build/ddr3_test.bit`（Vivado Hardware Manager，或 `program_fpga.tcl` 等工具）。
2. 连接 USB-UART（CP2102），115200-8-N-1。
3. 上电/烧写后先用 `0x01` 查状态：`calib_done` 必须为 1（MIG 校准完成，通常上电后
   几十~几百 µs 内完成，建议烧写后等 1 s 再查）。
4. 跑一段测试（默认 1 MB = 0x40000 个 32 位字）：

   ```text
   发送: 02 00 00 00 00 00 04 00 00
         地址 = 0x00000000，长度 = 0x00040000（1 MB / 4B）
   应答: AA
   之后轮询 01 直到 busy=0，再发 03：
   应答: err_cnt[4] + first_err_addr[4]
   ```

5. 单字读写自检：

   ```text
   05 00 00 00 00 12 34 56 78      -> AA     (写 0x12345678 到 0x00000000)
   04 00 00 00 00                  -> 12 34 56 78
   06                              -> AA     (清错误)
   ```

6. 图形化工具（推荐）：

   ```bash
   pip install pyserial
   python host/ddr3_gui.py
   ```

   选择串口 → 连接 → 填起始地址/长度 → 启动测试；工具会自动轮询状态、
   显示校准/忙碌/通过指示灯，结束后自动读取错误数和首错地址。

### 实测结果

本次交付完成了 **完整 Vivado 构建（0 ERROR）** 和 **测试引擎单元仿真（全部 PASS）**；
上板实测待硬件验证（本开发环境没有开发板）。上板时建议按以下顺序：

1. 烧写后等待 1 s，用 `0x01` 确认 `calib_done=1`；
2. 先跑小范围（如 `ADDR=0x0, LEN=0x1000`，16 KB）确认 `PASS`；
3. 再逐步加大到 1 MB / 16 MB，最后可跑满 256 MB（`LEN=0x04000000`）。

若首轮 `calib_done` 一直为 0，优先检查：D18 是否确实为 50 MHz、DDR3 供电
（1.5 V）、MIG XDC 是否被一起读入（PHY LOC 约束）、以及下面第 9 节的注意事项。

---

## 7. 仿真

```bash
cd examples/09_ddr3/tb
vivado -mode batch -source run_sim.tcl
```

`tb_ddr3.v` 用行为级 MIG app 模型对 `ddr3_tester` 做单元仿真，覆盖：

- 单字写/读（对齐、非对齐 lane）
- 1 KB 数据整段写/读校验
- 按地址公式独立读取验证
- 错误注入（翻转 1 字节）→ 检查 `err_cnt` 与 `first_err_addr`
- 清错误

结果（本地跑通）：

```
PASS: read @00000040 = cafe1234
PASS: read @00000047 = 55aa00ff
PASS: clean test over 1 KB words (256 app words)
PASS: read @00000425 = a5c35eb3
PASS: error injection caught, err_cnt=1 first_err_addr=000004b0
PASS: clear error counters
TB RESULT: ALL PASS
```

> 完整 MIG + DDR3 模型的系统级仿真很重（需要编译 MIG 生成的 100+ 个 RTL 文件并跑
> 完 MIG 校准），本示例按任务要求只做测试引擎的单元仿真。若要做系统仿真，
> 可从 `build/mig_ip/.../example_design/sim/` 取 `ddr3_model.sv` 和
> `xsim_files.prj`，并在 MIG 核上定义 `` `define SKIP_CALIB `` 跳过真实校准。

---

## 8. 构建结果 / 时序

构建环境：Vivado 2020.2，`xc7a100tfgg676-2`，`vivado -mode batch -source build.tcl`。

| 项 | 结果 |
|---|---|
| 综合 | 0 errors / 0 critical warnings / 63 warnings |
| 实现（opt/place/route） | 0 errors / 0 critical warnings |
| 时序约束 | `All user specified timing constraints are met` |
| **WNS / TNS** | **+0.994 ns / 0.000 ns**（0 个失败终点，共 15657 个） |
| **WHS / THS** | **+0.056 ns / 0.000 ns**（0 个失败终点，共 15655 个） |
| 脉冲宽度 WPWS/TPWS | 0.000 / 0.000（0 个失败） |
| 比特流 | `build/ddr3_test.bit`（3.6 MB），`write_bitstream` 0 errors |
| 主要时钟 | sys_clk 50 MHz、clk_200 200 MHz、mem_refclk 400 MHz、ui_clk 100 MHz |

资源占用（`build/ddr3_test_utilization.rpt`）：

| 资源 | 使用 | 总量 | 占比 |
|---|---|---|---|
| Slice LUTs | 5318 | 63400 | 8.39% |
| Slice Registers | 4911 | 126800 | 3.87% |
| Block RAM Tile | 0 | 135 | 0% |
| DSP | 0 | 240 | 0% |
| Bonded IOB | 50 | 300 | 16.67% |
| BUFGCTRL | 3 | 32 | 9.38% |
| MMCME2_ADV / PLLE2_ADV | 2 / 1 | 6 / 6 | 33% / 17% |

> 说明：50 个 IOB = 47 个 DDR3 信号 + UART RX/TX + 50 MHz 时钟；
> `write_bitstream` 阶段仅有 3 条 MIG 自身的常规 warning（`BUFC-1` DQS IBUFDS 无负载、
> `REQP-1709` PLL CLKOUT3 缓冲类型），Xilinx MIG 参考设计同样会出现，可忽略。
> `report_timing_summary` 的约束检查里有一条 "2 个输出端口无 output delay"（UART TX 等
> 低速信号）与一条 "input false path"（UART RX），不影响 DDR3 时序。

---

## 9. 已知限制与上板注意

1. **校准时间**：MIG 校准在 `sys_rst` 释放后自动进行，`calib_done=1` 之前不要发测试命令。
2. **频率**：受 MIG 对 xc7a100t-2 的限制，DDR3 只跑到 400 MHz 存储时钟（DDR3-800），
   这是 MIG 4.2 对该器件的允许上限，不是板子/颗粒的限制。
3. **地址单位**：串口协议地址/长度是 32 位字；单字读写支持任意字地址（内部按 lane 处理），
   整段测试按 4 字对齐覆盖。
4. **CS#**：板上 DDR3 CS# 接 GND，MIG 关闭 CS 输出；如果以后改用带 CS 引脚的板子，
   需要把 `emrCSSelection` 改回 `Enable` 并给 `ddr3_cs_n` 分配一个同 Bank 的 I/O。
5. **DDR3 引脚属于 Bank 13（1.5 V）**，不要把这些球当 3.3 V IO 用；
   `constrs/ddr3.xdc` 只约束 sys_clk/UART，DDR3 引脚全部由 MIG XDC 负责。
6. **Bank 13 的 VREF**：该 Bank 的 VREF 引脚（W18）在板上用作 DDR3 BA1，因此
   `constrs/ddr3.xdc` 里加了 `set_property INTERNAL_VREF 0.75 [get_iobanks 13]`
   使用内部参考电压。没有这条约束时布局阶段会报 `DRC BIVRU-1`。这是 Artix-7
   HR Bank 的标准做法，不需要板上额外的 VREF 分压电阻。
7. **端接**：MIG 生成的 XDC 对 DQ/DQS/DM 使用 `IN_TERM UNTUNED_SPLIT_50`
   （Artix-7 HR Bank 内部拆分端接）。板上若另有外部端接电阻属于正常，不影响。
8. **时钟**：MIG 系统时钟必须为 200 MHz（内部要当 IDELAYCTRL 参考时钟），
   本工程由 MMCM 从 50 MHz 产生；如果改动 MIG 的 `InputClkFreq`，必须同步改
   `top_ddr3.v` 里 `u_mmcm_200` 的参数，否则会出现 IDELAYCTRL 频率不匹配的
   16 条 `Timing 38-469` critical warning（构建能过但上板 calibration 错）。
9. 若板子被改过（原理图第 8 页批注 `change C10_50MCLK with clk_32K`），
   D18 不再是 50 MHz，串口和 DDR3 都会工作异常——先用串口回环确认时钟。

---

## 九、⏸ 开发状态（暂停点，2026-12-02）

本示例**尚未完成**，工作保存在 `wip/ddr3` 分支。当前进度：

### ✅ 已完成并在硬件上验证

| 项 | 结果 |
|---|---|
| MIG 生成 + 构建 | 0 ERROR，WNS +0.994 / WHS +0.064，时序全满足 |
| **MIG 校准（init_calib_complete）** | **PASS**（串口读状态 `01 00 00 00`） |
| 单字读写在多个地址 | **PASS**：`0x0`、`0x100`、`0x7FFFF`、`0x3FFFFFF`（256MB 末尾）都正确 |
| UART 协议 | 修好后正常（状态命令 4 字节完整返回） |

> 单字读写能跨 256MB 全范围通过，说明**DDR3 颗粒、MIG 校准、地址线、数据线都是好的**。

### ✅ 已定位并修复的两个 bug

1. **UART 发送握手丢字节**（`top_ddr3.v`）
   - 现象：状态命令只回 2 字节 `01 00`，应为 4 字节
   - 原因：`P_TX` 在 `utx_busy` 还没拉高时就发下一个 start，被 TX 丢弃 → 每隔一个字节丢一个
   - 修复：新增 `P_TXW` 状态，先等 `utx_busy` 拉高再回 `P_TX` 等它结束
   - 状态：**已验证修复**（4 字节正确返回）

2. **写通道 app_en / app_wdf_wren 错位**（`ddr3_tester.v`）
   - 现象：单字读写先通过 → 跑一次批量测试后，**连单字读写也坏了**（读到被移位/错乱的数据）
   - 根因：`assign app_wdf_wren = wr_issue;` 是电平信号，在 `app_rdy` 为低、`app_wdf_rdy` 为高时
     数据被推进 MIG 的写 FIFO 但命令没发出去 → **数据比命令多推**，此后所有读写错位
   - 修复：新增 `wire wr_fire = wr_issue && app_rdy && app_wdf_rdy;`
     让 `app_en` 和 `app_wdf_wren` **只在两者同时 ready 的那一拍**一起拉高
   - 状态：**代码已改，但尚未上板验证**（改完的构建+测试被中止）

### ⏭ 恢复开发时的第一步

```powershell
cd examples\09_ddr3
vivado -mode batch -source build.tcl        # MIG 已缓存，约 4 分钟
vivado -mode batch -source build\program.tcl
python host\ddr3_test.py                    # 交互模式
```

验证顺序（**关键**：先单字 → 再批量 → 再单字，确认批量不再污染状态）：

```python
open_port("COM28")
status()                 # calib_done 必须为 True
write_word(0, 0xDEADBEEF); read_word(0)      # A) 批量前单字
test(0, 0x1000)          # B) 16KB 批量
write_word(0, 0xDEADBEEF); read_word(0)      # C) 批量后再单字 ← 这次必须还是 OK
test(0, 0x40000)         # D) 1MB
test(0x1000000, 0x40000) # E) 64MB 偏移
test(0x3FF0000, 0x4000)  # F) 末尾
```

- 若 C 仍 MISMATCH → 写通道握手还有问题
- 若 A/C 正常但 B/D 失败 → 问题在批量读回比较（注意 `exp0..exp3` 是组合逻辑依赖 live `cur_addr`，
  虽然当前是串行发读，但要确认 MIG 的读延迟内 `cur_addr` 不变）

### ⚠️ 恢复时注意

1. **不要改 MIG `InputClkFreq=200` 而不同步改 `top_ddr3.v` 的 MMCM**（50→200MHz），否则构建不报错但校准会失败
2. DDR3 只能跑 **DDR3-800（400MHz 存储时钟）**，MIG 4.2 对该器件不接受更高
3. CS 用 `Controller CS option = Disable`（板上 CS# 接地），不需要也不存在 cs_n 引脚
4. Bank13 需要 `INTERNAL_VREF 0.75`（VREF 脚被 BA1 占用）
5. 上板测试前等 1~2 秒让 MIG 完成校准