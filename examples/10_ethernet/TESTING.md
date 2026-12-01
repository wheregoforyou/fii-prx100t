# 以太网功能测试指南（人工验证用）

> 目标：你不用信我，按下面步骤自己跑一遍，看到预期输出即确认功能正常。
> 预计耗时：**快速验证 1 分钟**，完整验证 5 分钟。

---

## 一、测试前准备（3 件事）

### 1. 网线：PC 有线网卡 ↔ 板子网口（直连）

- 拔掉 PC 原来接局域网的那根网线，插到板子的以太网口
- **WiFi 不用动**，上网不受影响
- 板子的 `POWER` 灯亮、网口指示灯闪烁 = PHY 起来了

### 2. 板子里要有以太网比特流

板子断电重来后必须重新烧录。两种方式：

**方式 A：Vivado 图形界面**
```
Vivado → Open Hardware Manager → Auto Connect
     → Program Device → 选
D:\lzb_upupup\project\fii-prx100t\examples\10_ethernet\build\eth_loopback.bit
```

**方式 B：命令行**
```powershell
cd D:\lzb_upupup\project\fii-prx100t\examples\10_ethernet\build
# 用 Vivado Tcl Console 执行：
#   open_hw_manager; connect_hw_server
#   open_hw_target; set dev [lindex [get_hw_devices] 0]
#   set_property PROGRAM.FILE {D:/lzb_upupup/project/fii-prx100t/examples/10_ethernet/build/eth_loopback.bit} $dev
#   program_hw_devices $dev
```

烧录成功的标志：输出里有 `End of startup status: HIGH`。

### 3. 确认串口号

设备管理器 → 端口 → `Silicon Labs CP210x` 后面那个 `COMx`。
本文按 **COM28** 写，实际不一样就替换。

> ⚠️ 测试前**关掉串口助手（SSCOM 等）**，否则端口被占用，工具打不开。

---

## 二、快速验证（1 分钟，3 步）

打开 PowerShell：

```powershell
cd D:\lzb_upupup\project\fii-prx100t\examples\10_ethernet\host
python eth_test.py
```

进入交互模式后依次输入：

```text
eth> open_iface()
eth> open_serial("COM28")
eth> check("../frames/test60.txt")
```

### 预期输出（这就是"通过"的样子）

```text
eth> open_iface()
以太网口已打开: \Device\NPF_{...}

eth> open_serial("COM28")
串口已打开: COM28 @ 115200

eth> check("../frames/test60.txt")
  → 发送 60 字节（test60.txt）
  0x0000 | FF FF FF FF FF FF 24 4B FE 06 9D 22 08 00 41 42 | ......$K..."..AB
  0x0010 | 43 44 45 ...                                          | CDE...
  0x0030 | 63 64 65 66 67 68 69 6A 6B 6C 6D 6E             | cdefghijklmn

  ← 收到 60 字节
  0x0000 | 24 4B FE 06 9D 22 FF FF FF FF FF FF 08 00 41 42 | $K..."........AB
  ...
  0x0030 | 63 64 65 66 67 68 69 6A 6B 6C 6D 6F             | cdefghijklmo
                             ↑ 注意这里：6E 变成了 6F

  [OK ] 长度一致               60 vs 60
  [OK ] 目的/源 MAC 互换        dst=24:4B:FE:06:9D:22 src=FF:FF:FF:FF:FF:FF
  [OK ] 帧内容末字节 +1          0x6F vs 期望 0x6F

  结果: PASS ✓
```

**三条全 OK 就是通过。**

---

## 三、完整验证（5 步，逐步确认每一环）

### 步骤 1：看链路速率（确认板子活着）

```powershell
# 另开一个 PowerShell 窗口
Get-NetAdapter | Where-Object Description -match Realtek |
    Select-Object Description, Status, LinkSpeed
```

| 看到 | 结论 |
|---|---|
| `Up` / **100 Mbps** | ✅ 板子的 PHY 已被强制到 100M，链路通 |
| `Up` / **1000 Mbps** | ❌ 板子没跑起来（没烧 bit 或没复位）→ 重新烧录 |
| `Disconnected` | ❌ 网线没插好 / 板子没上电 |

> 为什么是 100M？板子初始化时会用 SMI 把 PHY 写成 100M 全双工。**看到 100M 就说明 FPGA 的 SMI 命令已经发出去了**，这本身就是第一个验证点。

### 步骤 2：串口 + SMI（确认 FPGA 在跑，且能读写 PHY 寄存器）

```text
eth> smi_read(2)      # PHY ID 高 16 位
eth> smi_read(3)      # PHY ID 低 16 位
eth> smi_read(0)      # 控制寄存器
```

预期：

```text
  SMI read  phy=1 reg=0x02 -> 0x001C     ← Realtek 厂商号
  SMI read  phy=1 reg=0x03 -> 0xC915     ← RTL8211E
  SMI read  phy=1 reg=0x00 -> 0x2100     ← 100M 全双工、关自协商
```

| 看到 | 结论 |
|---|---|
| `001C` / `C915` / `2100` | ✅ SMI 读写正常，PHY 配置正确 |
| 超时/无响应 | ❌ 串口不对、波特率不对、板子没跑 |
| reg0 不是 `2100` | ❌ PHY 初始化没执行完 |

### 步骤 3：确认板子在收帧

```text
eth> clear_stats()
eth> send_file("../frames/test60.txt")
eth> stats()
```

预期：

```text
  统计: RX=1  CRC错=0  TX=1
```

- `RX≥1` → 板子**收到了**你发的帧（RGMII 接收通）
- `TX≥1` → 板子**反射发回了**（RGMII 发送通）
- `CRC错=0` → 收到的帧 CRC 校验通过

### 步骤 4：核心——反射内容校验

```text
eth> check("../frames/test60.txt")
```

看第三节的三条 OK。

### 步骤 5：自己改内容再验一次（证明不是凑巧）

打开文件 `examples\10_ethernet\frames\test60.txt`，**把最后一行的最后一个字节改掉**，比如 `6E` 改成 `AA`：

```text
... 68 69 6A 6B 6C 6D AA
```

再跑：

```text
eth> check("../frames/test60.txt")
```

预期回帧末字节变成 **`AB`**（AA + 1），其余字节不变。

> 这一步能排除"恰好内容对得上"的可能，证明板子是真的按规则在变换。

---

## 四、验收标准

| # | 检查项 | 通过标准 |
|:--:|---|---|
| 1 | 链路速率 | PC 网卡显示 **100 Mbps** |
| 2 | SMI 读 | reg2=0x001C、reg3=0xC915、reg0=0x2100 |
| 3 | 板子收帧 | `stats()` 的 RX 计数递增，CRC错=0 |
| 4 | MAC 互换 | 回帧目的 MAC = 原源 MAC，源 MAC = 原目的 MAC |
| 5 | 末字节 +1 | 回帧最后一个字节 = 原值 + 1（回绕 0xFF→0x00） |
| 6 | 长度不变 | 回帧长度 = 发送长度 |
| 7 | **FCS 正确** | PC 网卡接受该帧 —— **FCS 错会被网卡静默丢弃，收不到就说明 CRC 算错了** |

第 7 条是隐含但最重要的一条：你收得到，就说明 FPGA 重算的 CRC 是对的。

---

## 五、故障排查

| 现象 | 最可能原因 | 处理 |
|---|---|---|
| 网卡显示 1000 Mbps | 板子没烧比特流 / 上电后没重新烧 | 重新烧 `eth_loopback.bit` |
| `open_serial` 报"拒绝访问" | 串口被占用 | 关掉串口助手；任务管理器结束 `sscom*.exe` |
| `smi_read` 超时 | COM 口不对 / 波特率不对 / 板子没跑 | 换 COM 号重试；确认板子已烧录 |
| `check()` 超时收不到回帧 | 网线没直连 / 防火墙 / 板子没烧 | 确认网线插板子；先关防火墙试 |
| 长度不一致 | 帧短于 60 字节 | 以太网最小帧 60 字节，用 `test60.txt` 这种长度 |
| 末字节不对 | 文件里最后一个字节不是你以为的那个 | 数一下文件最后一行 |
| 反射帧内容乱 | RGMII 采样点问题 | 找开发调 PHY 的 RGMII delay |

---

## 六、串口助手手动测（不想用 Python 时）

| 步骤 | 操作 |
|---|---|
| 1 | SSCOM 选 COM28，115200，勾 **HEX 显示 + HEX 发送**，取消"加回车换行" |
| 2 | 发 `12`（读统计）→ 应回 4 字节 |
| 3 | 发 `10 01 02`（读 PHY reg2）→ 应回 `00 1C` |
| 4 | 发 `10 01 00`（读 PHY reg0）→ 应回 `21 00` |

串口命令表：

| 命令 | 请求 | 应答 |
|:---:|---|---|
| `0x10` SMI 读 | `10 PHYAD REGAD` | 2 字节（高在前） |
| `0x11` SMI 写 | `11 PHYAD REGAD DHI DLO` | `AA` |
| `0x12` 读统计 | `12` | 4 字节（RX高 RX低 CRC错 TX） |
| `0x13` 清统计 | `13` | `AA` |
| `0x14` PHY 复位重init | `14` | `AA` |

---

## 七、双速率与 EEPROM 验证（2026-12-01 新增）

```text
eth> get_speed()                  # 读当前速率设置（0=100M, 1=1000M）
eth> eeprom_read(0)               # 直接看 EEPROM[0] 原始值
eth> link_status()                # 链路状态
```

### 切到 1000M

```text
eth> set_speed(1000)              # 写 EEPROM（掉电保存）+ 重新初始化 PHY
# 等 10 秒左右，PC 网卡会重新协商到 1000 Mbps
eth> link_status()
eth> check("../frames/test60.txt")
```

> ⚠️ **当前版本 1G 数据通路尚未打通**：链路能协商到 1000M（`link_status` 能看到），
> 但板子收不到帧。原因是 RTL8211E 的 RGMII 接收时序问题（详见 README 第十节）。
> **100M 是完全正常的，正式支持的就是 100M。**
> 如果误切到 1G 收不到帧，用 `set_speed(100)` 切回来即可。

### 诊断命令（排障用）

```text
eth> diag()      # phy_clk 实际频率 + RX 字节数
```

- `phy_clk ≈ 125.0 MHz` → 1G 时钟正常（如果还是 25.0 MHz 说明时钟没切）
- `RX 字节` 在 1G 下会疯狂增长到饱和 → 说明接收侧采到了错误电平（已知问题）

### 切回 100M

```text
eth> set_speed(100)
# 等 10 秒，链路回到 100 Mbps
eth> check("../frames/test60.txt")     # 应 PASS
```

### EEPROM 任意字节读写（验证掉电保存）

```text
eth> eeprom_write(0x10, 0x5A)     # 写
eth> eeprom_read(0x10)            # 读回 0x5A
```
断电重启后再 `eeprom_read(0x10)`，值仍是 `0x5A` 就说明掉电保存成功。

### 注意

- 切速率时链路会断开重连，**10 秒内不要测试收发**
- 速率设置存在 EEPROM[0]：`0x01` = 1G，其他值 = 100M
- 新 EEPROM 默认是 `0xFF` → 启动按 **100M**

---

## 八、测试记录（自己填）

| 日期 | PHY ID | 链路速率 | 反射测试 | 备注 |
|---|---|---|---|---|
| | | | | |
