# 10 · 千兆网口（RGMII + RTL8211）帧回环反射测试

> 状态：🔧 进行中（2026-12-01 起）
> 目标：PC 用 raw socket 发一帧以太网帧 → 板子收到后校验 CRC →
> 把源/目的 MAC 互换、帧内容最后一个字节 +1、重算 CRC → 发回 PC。
> 同时支持 SMI（MDIO）读写 PHY 寄存器。
>
> **👉 人工测试步骤见 [TESTING.md](TESTING.md)（照着做 1 分钟就能确认功能）**

---

## 一、测试拓扑

```text
   ┌──────────────┐   网线直连    ┌──────────────────────────┐
   │  PC 网卡      │◀────────────▶│ 板子 RTL8211 → RGMII → FPGA│
   │ Realtek GBE   │               │                          │
   └──────┬───────┘               └───────────┬──────────────┘
          │ raw socket (Npcap/scapy)          │
          │                                   │ UART（SMI 控制）
   ┌──────▼───────────────────────────────────▼──────────────┐
   │ PC：eth_test.py 交互式工具                                │
   │   · send_file("frames/x.txt")  发帧                      │
   │   · recv()                     收反射帧                  │
   │   · smi_read(reg) / smi_write() 经串口转发到 FPGA 做 MDIO │
   └──────────────────────────────────────────────────────────┘
```

**速率**：先做 **100 Mbps**（RGMII 时钟 25 MHz），通了再升 1000M。

---

## 二、引脚（Bank 15，3.3V）

| 信号 | 球 | 说明 |
|---|---|---|
| `rgmii_txd[0]` | K16 | RGMII 发送数据 0 |
| `rgmii_txd[1]` | K17 | 数据 1 |
| `rgmii_txd[2]` | K18 | 数据 2 |
| `rgmii_txd[3]` | H19 | 数据 3 |
| `rgmii_tx_ctl` | G20 | TX_CTL（TXEN + TXERR） |
| `rgmii_txc` | J16 | 发送时钟（FPGA 输出，100M 时 25 MHz） |
| `rgmii_rxd[0]` | L14 | 接收数据 0 |
| `rgmii_rxd[1]` | K15 | 数据 1 |
| `rgmii_rxd[2]` | J14 | 数据 2 |
| `rgmii_rxd[3]` | J15 | 数据 3 |
| `rgmii_rx_ctl` | M14 | RX_CTL（RXDV） |
| `rgmii_rxc` | K21 | 接收时钟（PHY 输出） |
| `phy_mdc` | F22 | SMI 时钟 |
| `phy_mdio` | J20 | SMI 数据（双向） |
| `phy_rst_n` | G21 | PHY 复位，低有效 |
| `eth_int_n` | J19 | PHY 中断（可不用） |

串口沿用现有：`uart_rxd=L17`、`uart_txd=L18`、`sys_clk=D18`。

---

## 三、RGMII 在 100M 下的特殊之处（关键）

| 速率 | TXC 时钟 | 数据 |
|---|---|---|
| 1000M | 125 MHz | 4 bit DDR，每周期 8 bit，**每字节一拍** |
| **100M** | **25 MHz** | 4 bit DDR，**同一个 nibble 在上升沿和下降沿各发一次**（重复发送） |
| 10M | 2.5 MHz | 同上 |

所以在 100M 下：

- **发送**：每个 25 MHz 周期输出一个 nibble，用 ODDR 把**同一个 nibble** 同时放到 D1/D2
- **接收**：用 IDDR 同时抓上下沿，两个值相等，取其中一个；**每个字节占 2 个 25 MHz 周期**
- 字节率 = 25 MHz / 2 = 12.5 MB/s = 100 Mbps ✓

I/O 必须用 `ODDR` / `IDDR` 原语，不能用普通寄存器直接驱 DDR 引脚。

---

## 四、FPGA 内部结构

```text
                 ┌─────────────┐
  RGMII RX ─────▶│ rgmii_rx    │─ 8bit/2clk ─▶┌──────────┐
  (IDDR)         │ 字节还原+SFD │             │ eth_rx   │
                 └─────────────┘             │ 帧接收    │
                                             │ +CRC 校验 │
                                             └────┬─────┘
                                                  │ 帧写入 BRAM
                                             ┌────▼─────┐
                                             │ 反射逻辑  │ 换 MAC、末字节+1、重算CRC
                                             └────┬─────┘
                 ┌─────────────┐                  │
  RGMII TX ◀─────│ rgmii_tx    │◀─ nibble ──┌────▼─────┐
  (ODDR)         │ 前导+SFD+IPG│            │ eth_tx   │
                 └─────────────┘            └──────────┘

  SMI： mdio_master ──▶ phy_mdc / phy_mdio
  UART 命令：uart_rx → cmd_parser → {SMI 读写、计数读取}
```

**时钟域**：整个设计统一跑 **25 MHz**（从 50 MHz 晶振用 MMCM 生成），
UART 参数改成 `CLK_FREQ=25_000_000`，避免跨时钟域。

---

## 五、串口控制协议（PC ↔ FPGA，115200-8-N-1）

| 命令 | 请求 | 应答 | 说明 |
|:---:|---|---|---|
| `0x10` | `10 PHYAD REGAD` | 2 字节（高在前） | SMI 读 PHY 寄存器 |
| `0x11` | `11 PHYAD REGAD DHI DLO` | `AA` | SMI 写 PHY 寄存器 |
| `0x12` | `12` | 4 字节 | 读统计：RX 帧数 / CRC 错 / 已反射 |
| `0x13` | `13` | `AA` | 清统计 |
| `0x14` | `14` | `AA` | PHY 复位（拉低 phy_rst_n 10ms） |

---

## 六、PC 端帧文件格式

纯文本，每行一个字节的十六进制，`#` 开头为注释：

```text
# frames/test.txt —— 以太网帧（不含 FCS，工具会自动算 CRC 追加）
# 目的 MAC（板子）
FF FF FF FF FF FF
# 源 MAC（PC）
24 4B FE 06 9D 22
# 类型
08 00
# 载荷（任意，最后一个字节会被 +1）
41 42 43 44 45 46 47 48
```

工具读入后自动补 FCS 再发出去。

---

## 七、预期结果

PC 收到反射帧后应满足：

1. 目的 MAC = 原来的源 MAC，源 MAC = 原来的目的 MAC
2. 载荷最后一个字节 = 原值 + 1
3. FCS 正确（Npcap 层能看到；工具会重算校验）

---

## 八、实现进度

| 模块 | 状态 |
|---|---|
| `rtl/crc32_eth.v` | ✅ 仿真验证（标准 check 0xCBF43926、residue 0xDEBB20E3） |
| `rtl/mdio_master.v` | ✅ 上板读 PHY ID 成功（修复 8bit 分频计数位宽） |
| `rtl/i2c_master.v` | ✅ 上板读 EEPROM 成功 |
| `rtl/clk_gen.v` | ✅ MMCM 50→125M/25M + BUFGMUX 选速率 |
| `rtl/rgmii_rx.v` / `rgmii_tx.v` | ✅ 100M 上板正常；1G 待解决（见下） |
| `rtl/eth_rx.v` / `eth_tx.v` | ✅ 100M 上板正常 |
| `rtl/eth_top.v` + XDC | ✅ |
| `host/eth_test.py` | ✅ 含速率/EEPROM 共 10 条命令 |
| 上板验证 | 🔧 **100M ✅ / 1G ❌** |

---

## 九、双速率与 EEPROM（2026-12-01 新增）

**速率选择存在 EEPROM**：AT24C02（`I2C_SCL=R20`、`I2C_SDA=R21`），
地址 `0x00` 存速率：`0x01` = 1000M，其他值（含新片的 `0xFF`、`0x00`）= 100M。
上电时读 EEPROM 决定速率，再按速率初始化 PHY。

| 命令 | 请求 | 应答 | 说明 |
|:---:|---|---|---|
| `0x15` | `15` | 1 字节 | 读速率设置（0=100M, 1=1000M） |
| `0x16` | `16 VAL` | `AA` | 写速率设置（写 EEPROM + 重新初始化） |
| `0x17` | `17 ADDR` | 1 字节 | 读 EEPROM 任意字节 |
| `0x18` | `18 ADDR VAL` | `AA` | 写 EEPROM 任意字节 |
| `0x19` | `19` | 3 字节 | 速率 / 链路 / 双工 |

### 实测状态（2026-12-01 实物板）

| 项 | 结果 |
|---|---|
| 100M 帧反射 | ✅ PASS（MAC 互换 / 末字节+1 / FCS 正确） |
| EEPROM 读写 | ✅ `EEPROM[0]` 在 `0x00`↔`0x01` 写入读出正确，掉电保存 |
| PHY 延迟配置 | ✅ 扩展页 7 / reg 0x1C 写 `0x3000` 成功（bit11 RX delay 由板上 strap 决定，写不进属正常） |
| 速率切换 | ✅ 100M→1G 链路能协商到 1000M（PHYSR 确认） |
| **1G 数据通路** | ❌ **未通**：板子 RX=0，收不到任何帧 |

### 1G 未通的原因（已定位）

RTL8211E 的 **RX 延迟（扩展页 reg 0x1C bit11）在本板不可写**，由硬件 strap 决定；
FPGA 侧用 IDDR 直接采 PHY 送来的 RXC。100M 是 40ns 周期，余量大所以没事；
1G 是 8ns 周期，采样点可能正好落在数据跳变处 → 收到的全是无效数据。

**修复方向**（按优先级）：
1. 在 RXD/RXCTL 上加 `IDELAYE2`（需 `IDELAYCTRL` + 200MHz 参考时钟）——最标准
2. MMCM 输出相移时钟给 IDDR 采样
3. 暂只支持 100M，1G 记为已知限制

---

## 十、实测结果（100M，2026-12-01）

| 项 | 结果 |
|---|---|
| PHY | **RTL8211E**，ID `0x001C C915` |
| 链路 | 100 Mbps（EEPROM 默认值决定） |
| 反射 | 60 字节帧：MAC 互换 ✅、末字节 `0x6E→0x6F` ✅、长度不变 ✅ |
| FCS | PC 网卡接受反射帧 → FPGA 重算的 CRC 正确 ✅ |
| EEPROM | 读 `0x00`/`0x01`、写后回读、掉电保持 ✅ |

### 上板踩到的坑

| 现象 | 原因 | 处理 |
|---|---|---|
| 22 字节帧收不到回环 | 低于以太网最小帧长 60 字节 | 测试帧用 `frames/test60.txt` |
| 先发帧再抓包收不到 | 反射只要几百 µs，抓包晚开就漏 | 工具改为先开 sniffer 再发帧 |
| 抓到不是我们的帧 | 直连链路上 Windows 会发组播，其反射也满足"dst=本机" | 工具增加"内容除末字节外必须一致"的过滤 |
| 100M 强关自协商有时起不了链路 | 部分网卡不接受对端关 AN | 初始化改为"自协商 + 只通告目标速率" |
| Vivado 构建报 `TclStackFree` | 工程路径含中文 | 仓库放纯英文路径构建 |

> ⚠️ **构建注意**：Vivado 对非 ASCII 路径支持不好，`build.tcl` 请在纯英文路径下执行。

