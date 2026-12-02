# FII-PRX100T 开发板 —— 仓库设计与功能规划

> 目的：在把现有工程推上 Git 之前，先把「板子能测什么」和「仓库该长什么样」定下来，
> 避免边做边改导致历史杂乱、目录膨胀。
> 编写日期：2026-12-01

---

## 一、先看终点：全部测完时仓库是什么样子

**终点形态**：仓库里是一排**互相独立、各自可构建**的示例工程，每个示例对应一个器件/功能；
顶层有一张状态表，一眼看出哪些已测、哪些没测。

```text
README.md                  ← 板卡介绍 + 功能状态总表（✔/⬜）
docs/                      ← 原理图、引脚表、约定
rtl/common/                ← 复用模块（UART/SPI/同步器/PLL…）
examples/                  ← 每个功能一个独立示例
    01_led/  02_key/  03_seg/ … 20_xadc/
每个 examples/xx 内部：
    rtl/  tb/  constrs/  build.tcl  README.md
```

**判断标准**：新人 clone 下来，`cd examples/05_spi_flash && tclsh build.tcl` 就能出 bit，
不用交流、不用找 .xpr。

---

## 二、板子能测的全部功能（功能清单）

> ⚠️ **主框图（第 1 页）是通用宣传图，与实际详细原理图不完全一致**（2026-12-02 逐页核对 24 页原理图后确认）：
>
> | 模块 | 主框图 | 实际原理图 | 结论 |
> |---|---|---|---|
> | **SRAM (256K×2)** | ✅ 标注 | 无任何页面/芯片/网络 | **本板没有 SRAM** |
> | **CAMERA** | ✅ 标注 | **有**：连接器 P6（MIPI CSI，2 组时钟 + 8 条数据 lane + SPI 控制） | 本板有 MIPI 摄像头接口（早前误判为"没有"，因网络名是 `CAM1_*` 而搜索用了 `CAM_`） |
> | TFT LCD | ✅ 标注 | 只有 `TFT_CS`/`TPEN_CS` 两根片选 | 数据走 GPIO 排针，需外接屏 |
>
> 判断依据：`FIICompany: XXX of` 提取出的 24 页功能名称为
> Power / SEG_GPIO / Button_Led / I2C_UART / JTAG_OSC_FLASH / FPGA_Bank×3 /
> FPGA 电源×2 / MGT / GND / ETHERNET / USB / USB_FPGA / SW / HDMI / PCIE /
> USB_2_UART / AUDIO / AD_DA / DDR / DDR_Termination_Reg
> —— 没有 SRAM 的独立页（且全文无 SRAM 芯片）；CAMERA 无独立页但与 PCIe 同在第 19 页（连接器 P6）；TFT 无独立页（只有 2 根片选）。
> **另外**：PCIe（第 19 页）和 MIPI 摄像头（第 19 页 P6）都是**真实存在**的，
> 之前的清单漏掉了它们，本次已补入。
>
> 下文清单中已按实际原理图标注。

依据：`FII_PRX100T_DDR_V1.1_SCH_2020_0515.pdf`（24 页）+ 已提取的引脚表。

### A. 基础人机（最简单，用来验板子活着）

| # | 功能 | 外设 | 接口 | 测什么 | 难度 |
|:--:|---|---|---|---|:--:|
| 01 | LED | 8×LED（低有效） | GPIO | 跑马灯/呼吸 | ★ |
| 02 | 按键 | 7×KEY | GPIO | **不做独立示例**（纯 GPIO，必要时并入其它例子） | ★ |
| 03 | 数码管 | 6 位 7 段 + DP | 动态扫描 | 显示计数/时间 | ★★ |
| 04 | 拨码开关 | 8×SWITCH | GPIO | **不做独立示例**（纯 GPIO） | ★ |

### B. 通信与存储

| # | 功能 | 外设 | 接口 | 测什么 | 难度 |
|:--:|---|---|---|---|:--:|
| 05 | UART | CP2102 | UART 115200 | 回环、收发 | ★ |
| 06 | SPI Flash | N25Q128（16MB） | SPI Mode0 | **已测**：ID/读/写/擦/整页连读连写 | ★★ |
| 07 | I2C EEPROM | AT24C02 | I2C | 读写 + 掉电保持 | ★★ |
| 08 | 异步 SRAM | 2 片（250K×2） | 并行地址/数据 | 全地址读写、March C 算法 | ★★★ |
| 09 | DDR3 | 板上 DDR3 颗粒 | MIG（Bank13/34/35） | MIG 例化、读写/带宽测试 | ★★★★★ |

### C. 高速接口

| # | 功能 | 外设 | 接口 | 测什么 | 难度 |
|:--:|---|---|---|---|:--:|
| 10 | 千兆以太网 | RTL8211 | RGMII + MDIO | 先读 PHY ID，再做 UDP 回环 | ★★★★★ |
| 11 | HDMI 输入 | 板载接收芯片 | 并行视频 | 分辨率/时序检测、彩条 | ★★★★★ |
| 12 | TFT LCD | 仅 2 根片选 | — | 原理图里只有 `TFT_CS`(H14) / `TPEN_CS`(G15)，**没有专用数据总线**；推断屏插在 GPIO 排针上共用 IO | ★★★★ |
| 13 | 触摸屏 | TPEN 信号 | SPI/I2C | 坐标读取 | ★★★ |

### D. 模拟与音频

| # | 功能 | 外设 | 接口 | 测什么 | 难度 |
|:--:|---|---|---|---|:--:|
| 14 | 音频 | codec（网络 `WM_*`） | I2S | 正弦波输出 / 录音回放 | ★★★★ |
| 15 | AD/DA | 板载 AD、DA | 并行 + `ADDA_I2C` | 采集波形 / 输出波形 | ★★★ |
| 16 | XADC | FPGA 内置 | 内部 | 温度、供电电压 | ★★ |

### E. USB 与处理器

| # | 功能 | 外设 | 接口 | 测什么 | 难度 |
|:--:|---|---|---|---|:--:|
| 17 | USB 键鼠 | CH9350 | UART | 读键值上报 | ★★★ |
| 18 | USB 直连 | `FPGA_USB0/1_P/N` | USB PHY | 枚举/回环 | ★★★★★ |
| 19 | RISC-V 软核 | 内置 CPU | JTAG + 存储 | 下载运行、串口打印 | ★★★★★ |

### E-2. 高速串行 / 视频输入

| # | 功能 | 外设 | 接口 | 测什么 | 难度 |
|:--:|---|---|---|---|:--:|
| 21 | **PCIe** | **x4 母槽 P6**（与 MIPI 摄像头共用引脚） | 4×GTP + PCIe 硬核（**仅 Endpoint**） | 需转接卡：枚举、BAR 读写、DMA | ★★★★★ |
| 22 | **MIPI 摄像头** | 连接器 P6 | MIPI CSI（2 时钟 + 8 数据 lane）+ SPI 控制 | 上电配置、采集一帧 | ★★★★★ |

> **PCIe 的实际形态（2026-12-02 结合实物照片 + 原理图 + Vivado 查证）**：
>
> | 项 | 结论 | 依据 |
> |---|---|---|
> | 连接器 | **x4 母槽（receptacle）P6**，不是金手指 | 实物照片（丝印 CAMERA 旁）+ 原理图 A1~A32/B1~B32 |
> | 引脚 | 64 脚 = PCIe x4 标准槽 | 原理图 P6 引脚表 |
> | **共线** | 与 **MIPI 摄像头**信号共用同一连接器 | 同一批 `CAM1_*` / `PET*` / `PER*` 网络都落在 P6 |
> | FPGA 能力 | PCIe 硬核**仅支持 Endpoint** | Vivado：`CONFIG.Device_Port_Type` 唯一可选值 `PCI_Express_Endpoint_device` |
> | 速率 | Gen1 2.5 GT/s（硬核支持 Gen2） | `pcie_7x` IP 默认 Link_Speed |
>
> 由此推断：
> - 板子**不能直接插进 PC 的 PCIe 插槽**（这是母槽）
> - FPGA **只能当 Endpoint**，所以也**不能当主机**去驱动插进来的 PCIe 卡
> - P6 的实际用途应该是 **FII 自家的摄像头模块/转接模块**（用卡的"金手指"插进这个母槽，
>   同一批引脚按模式分别走 MIPI 或 PCIe）
> - 想真正接 PC 测 PCIe，需要 **"母槽 → 金手指"的转接板**（FII 原厂件或自制）

### F. 扩展

| # | 功能 | 外设 | 接口 | 测什么 | 难度 |
|:--:|---|---|---|---|:--:|
| 20 | PMOD / 扩展 IO | 4×PMOD + 16×2 排针 | GPIO `IO0..IO31` | 环回、逻辑分析 | ★ |

> 说明：具体芯片型号以原理图为准（如音频 codec、AD/DA、HDMI 接收器未逐一确认），
> 写进各自示例的 README 里再核对。

---

## 三、仓库结构（推荐）

采用 **单仓 monorepo + 每功能独立示例 + 公共模块复用**。

```text
fii-prx100t/
├── README.md                     # 板卡简介 + 环境要求 + 功能状态总表
├── .gitignore                    # 忽略所有 Vivado 生成物（见第四节）
│
├── docs/
│   ├── schematic/
│   │   └── FII_PRX100T_DDR_V1.1_SCH_2020_0515.pdf
│   ├── pinout.md                 # FPGA 引脚表（已有）
│   ├── board-features.md         # 本文档（功能清单）
│   ├── protocol/                 # 各功能的串口/总线协议说明
│   │   └── spi-flash-uart.md     # ← 现在的「串口命令说明.md」放这
│   └── conventions.md            # 命名 / 编码 / 提交规范
│
├── rtl/
│   └── common/                   # 跨示例复用的 RTL（只读引用，不复制）
│       ├── clk/ clk_pll.v
│       ├── uart/ uart_rx.v uart_tx.v
│       ├── spi/  spi_master.v
│       └── misc/ 同步器、消抖、复位
│
├── examples/                     # ★ 核心：一个功能一个独立工程
│   ├── 01_led/
│   │   ├── rtl/top.v
│   │   ├── constrs/led.xdc
│   │   ├── tb/tb_top.v
│   │   ├── build.tcl             # 一键建工程 + 综合 + 实现 + bit
│   │   └── README.md             # 引脚、现象、实测记录
│   ├── 03_seg/
│   ├── 05_uart/
│   ├── 06_spi_flash/             # ← 现在这个工程迁移到这里
│   │   ├── rtl/top.v flash_ctrl.v
│   │   ├── constrs/spi_master.xdc
│   │   ├── tb/tb_top.v tb_burst.v
│   │   ├── host/flash_test.py    # PC 端工具跟着示例走
│   │   ├── data/page.bin
│   │   ├── build.tcl
│   │   └── README.md
│   └── …
│
├── script/                       # 跨示例通用的构建脚本
│   ├── vivado_common.tcl         # 建工程/加源/综合实现的公共函数
│   └── git_hooks/                # 可选：提交前检查
│
└── tools/                        # 跨示例通用的 PC 端工具
    └── (暂无；重复两次以上再提到这里)
```

### 三个关键决定

| 决定 | 理由 |
|---|---|
| **不提交 `.xpr`，提交 `build.tcl`** | .xpr 里存绝对路径，换个盘就废；Tcl 建工程可复现、可 diff |
| **公共 RTL 放 `rtl/common`，示例用相对路径引用** | 不复制粘贴，改一次处处生效 |
| **每个示例自带 README（含实测数据）** | 等于给每个功能留测试记录，新人不用问 |

---

## 四、`.gitignore`（Vivado 生成物一律不提交）

```gitignore
# ── Vivado 生成物 ──
*.jou
*.log
*.str
*.pb
*.wdb
*.wcfg
*.dcp
*.bit
*.bin
*.ltx
.Xil/
*.cache/
*.runs/
*.hw/
*.sim/
*.ip_user_files/
*.gen/
*.xpr
*.xpr.dep
*.xpr.orig
vivado_*.backup.*

# ── Python ──
__pycache__/
*.pyc

# ── 系统 ──
Thumbs.db
.DS_Store
```

> 例外：`examples/*/data/*.bin` 这种**测试向量**要提交（它们是输入，不是产物）。
> 可以在 `.gitignore` 里用 `!examples/*/data/*.bin` 反选。

---

## 五、提交与分支规范

| 项 | 约定 |
|---|---|
| 分支 | `main` 永远可构建；开发用 `feat/<功能>`，例如 `feat/03-seg` |
| 合并 | 一个功能完成 → 合并进 main 打 tag |
| tag | 每完成一批功能打 `v0.1`、`v0.2`……；全部完成打 `v1.0` |
| 提交信息 | `<type>(<scope>): <说明>`，例：`feat(seg): 六位数码管动态扫描` |
| type | `feat` 新功能 / `fix` 修 bug / `docs` 文档 / `refactor` 重构 / `test` 测试 |
| 一个提交 | 只做一件事；RTL + 约束 + 测试 + README 一起提交（功能闭环） |

---

## 六、当前状态 → 目标状态：迁移步骤

现在的工程是一个「大杂烩」：`spi_master/` 里同时有 RTL、tb、脚本、PDF、引脚表、修订说明。
直接传上去，后面每加一个功能就会往这个目录里再塞一堆，很快失控。

**建议按下面顺序迁移（一次提交一件事，历史清晰）：**

| 步 | 动作 | 提交信息 |
|:--:|---|---|
| 1 | 建仓库骨架：`README.md`、`.gitignore`、`docs/`、`rtl/common/`、`examples/` | `chore: 初始化仓库骨架` |
| 2 | 把 PDF、引脚表、板卡功能清单放进 `docs/` | `docs: 板卡资料与引脚表` |
| 3 | 通用模块（uart_rx/tx、spi_master、clk_pll）提到 `rtl/common/` | `refactor: 抽取公共 RTL` |
| 4 | 现有工程拆进 `examples/06_spi_flash/`，补 `build.tcl` + `README.md` | `feat(spi-flash): 迁移现有实现并补构建脚本` |
| 5 | 补 `docs/protocol/spi-flash-uart.md`（现在的命令说明） | `docs(flash): 串口协议与命令说明` |
| 6 | 后续每个功能：`feat/xx` 分支 → 一个示例 | — |

---

## 七、里程碑路线图（建议顺序）

按「依赖少 → 依赖多」「验证快 → 验证慢」排：

| 阶段 | 内容 | 产出 |
|:--:|---|---|
| M1 | 01 LED、03 数码管 | 人机外设（按键/拨码属纯 GPIO，不单独做示例） |
| M2 | 05 UART、06 SPI Flash、07 I2C EEPROM、19 XADC | 通信与存储基础 |
| M3 | 08 SRAM、20 扩展 IO | 并行总线能力 |
| M4 | 09 DDR3（MIG） | 高速存储 |
| M5 | 10 以太网、17 CH9350、18 USB | 高速接口 |
| M6 | 14 音频、15 AD/DA、12 TFT、13 触摸 | 模拟与显示 |
| M7 | 11 HDMI、16 摄像头 | 视频链路 |
| M8 | 19 RISC-V 软核 | 处理器 |

每完成一个里程碑打一个 tag，README 的状态表同步打勾。

---

## 八、README 里的功能状态表（长得像这样）

| # | 功能 | 状态 | 示例目录 | 备注 |
|:--:|---|:--:|---|---|
| 01 | LED | ⬜ | `examples/01_led` | |
| 05 | UART | ⬜ | `examples/05_uart` | |
| 06 | SPI Flash | ✅ | `examples/06_spi_flash` | 整页读写 24ms/38ms |
| 07 | I2C EEPROM | ⬜ | `examples/07_i2c_eeprom` | |
| … | | | | |

这张表就是仓库的"仪表盘"，也是交接时最有用的一页。
