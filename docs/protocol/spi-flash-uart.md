# SPI Flash 串口命令说明

> 工程：`D:\lzb_upupup\project\vivado_test\spi_master`
> 板卡：FII-PRX100T（XC7A100T-2FGG676I）｜Flash：N25Q128A13BSE40F（16 MB）
> 接口：UART **115200-8-N-1** ｜ 更新：2026-12-01

---

## 一、一分钟上手

```text
1) 烧 bit：Vivado → Open Hardware Manager → Auto Connect
           → Program Device → spi_master.runs/impl_1/top.bit
2) 开串口：板子标 USB-UART 的 USB 口 → 设备管理器看是 COM几 → 115200-8-N-1
3) 验链路：HEX 发送 04，应立刻回 3 字节 20 BA 18
```

回 `20 BA 18` 就说明「PC → FPGA → SPI Flash」整条链路通了，可以往下做读写。

---

## 二、命令总表

| 命令 | 功能 | 请求字节（HEX） | 应答 | 实测耗时 |
|:---:|---|---|---|---|
| `0x01` | 读 1 字节 | `01 A2 A1 A0` | 1 字节数据 | < 1 ms |
| `0x02` | 写 1 字节 | `02 A2 A1 A0 DATA` | `AA` | ~ 1 ms |
| `0x03` | 扇区擦除（4 KB） | `03 A2 A1 A0` | `AA` | 70 ms |
| `0x04` | 读 JEDEC ID | `04` | 3 字节 | < 1 ms |
| `0x05` | 读状态寄存器 | `05` | 1 字节 | < 1 ms |
| `0x06` | 片擦除（16 MB） | `06` | `AA` | ~ 30 s |
| `0x07` | **整页连读** | `07 A2 A1 A0 LEN` | `LEN` 字节 | 24 ms / 256 B |
| `0x08` | **整页连写** | `08 A2 A1 A0 LEN DATA…` | `AA` | 38 ms / 256 B |

**字段说明**

| 符号 | 含义 |
|---|---|
| `A2 A1 A0` | 24 位地址，高字节在前（例：`0x001000` → `00 10 00`） |
| `LEN` | 传输长度；**`0` 表示 256**，`1`–`255` 表示该字节数；最大 256（一页） |
| `DATA…` | 写数据，紧跟 `LEN` 之后连续发 `LEN` 个字节 |
| `AA` | 完成 ACK（表示 Flash 内部编程/擦除已完成） |

---

## 三、三条铁律（最容易踩的坑）

| # | 规则 | 不遵守的后果 |
|:---:|---|---|
| 1 | **写之前必须先擦除对应扇区** | Flash 只能把 `1` 写成 `0`；不擦直接写 = 新旧值按位与，数据看起来"写坏了" |
| 2 | 整页写的地址按 **256 字节对齐** | 页编程在页内回卷：从 `0x10F` 写 256 字节会绕回 `0x100`，覆盖前面的数据 |
| 3 | 串口必须 **115200-8-N-1** | 波特率不对 → 全是乱码或完全没响应 |

---

## 四、典型操作流程

### 场景 A：验证链路（最快）

```text
发: 04
收: 20 BA 18        ← Micron N25Q128；若回 C2 20 18 则是 Macronix MX25L128
```

### 场景 B：写一页并回读校验（推荐流程）

```text
① 擦除扇区 0x001000
   发: 03 00 10 00
   收: AA

② 整页写 256 字节到 0x001000（DATA 为 00 01 02 … FF）
   发: 08 00 10 00 00 + 256 字节数据
   收: AA

③ 整页读回
   发: 07 00 10 00 00
   收: 256 字节，应与写入一致
```

### 场景 C：读 1 字节 / 改 1 字节

```text
读: 01 00 00 10                 → 回该地址 1 字节
写: 02 00 00 10 5A              → 回 AA（记得先擦除所在扇区）
```

---

## 五、上位机脚本（不用记字节，直接调函数）

在 Vivado Tcl Console 或 tclsh 中：

```tcl
source {D:/lzb_upupup/project/vivado_test/spi_master/script/flash_uart_ctrl.tcl}
flash_open COM28
```

| 函数 | 说明 | 示例 |
|---|---|---|
| `flash_open <COMx>` | 打开串口（默认 115200） | `flash_open COM28` |
| `flash_close` | 关闭串口 | `flash_close` |
| `flash_jedec_id` | 读 JEDEC ID | `flash_jedec_id` |
| `flash_status` | 读状态寄存器 | `flash_status` |
| `flash_read <addr>` | 读 1 字节 | `flash_read 0x001000` |
| `flash_write <addr> <data>` | 写 1 字节 | `flash_write 0x001000 0x5A` |
| `flash_sector_erase <addr>` | 擦 4 KB 扇区 | `flash_sector_erase 0x001000` |
| `flash_chip_erase` | 全片擦除（30 s） | `flash_chip_erase` |
| `flash_read_burst <addr> <len>` | **整页连读**，返回字节列表 | `flash_read_burst 0x001000 256` |
| `flash_write_burst <addr> <list>` | **整页连写** | `flash_write_burst 0x001000 $d` |
| `flash_read_page <addr> <len>` | 连读并打印 hexdump | `flash_read_page 0x001000` |
| `flash_write_page <addr> <list>` | 连写一页 | `flash_write_page 0x001000 $d` |
| `flash_verify <addr> <list>` | 逐字节比对 | `flash_verify 0x001000 $d` |
| `flash_quick_test` | 一键自检 | `flash_quick_test` |
| `flash_help` | 打印命令帮助 | `flash_help` |

`flash_read_page` 的输出长这样：

```text
READ DUMP  @0x001000  长度=256  (0x07 整页连续读)
           00 01 02 03 04 05 06 07  08 09 0A 0B 0C 0D 0E 0F
         +------------------------------------------------
 0x001000 | 00 01 02 03 04 05 06 07  08 09 0A 0B 0C 0D 0E 0F
 0x001010 | 10 11 12 13 14 15 16 17  18 19 1A 1B 1C 1D 1E 1F
 ...
```

### Python 脚本（`script/flash_test.py`）

一条命令一个函数；**页写的数据放在文件里**，把文件路径当参数传进去。

#### 交互模式（推荐：自己连、自己敲）

不带任何子命令直接运行，就进入交互会话：

```bash
cd D:\lzb_upupup\project\vivado_test\spi_master
python script\flash_test.py
```

```text
============================================================
 SPI Flash 交互模式
============================================================
未连接串口。先执行  open_port("COM28")，或用 ports() 看有哪些口
输入 help_flash() 看全部命令；exit() 退出

flash> ports()                      # 先看有哪些串口
flash> open_port("COM28")           # 手动连接
已连接 COM28 @ 115200
flash> jedec_id()                   # 单项测：读 ID
JEDEC ID = 20 BA 18
flash> read_page(0x001000, 32)      # 单项测：读 32 字节（自动打印）
flash> write_page(0x001000, "data/page.bin")   # 页写：数据来自文件
flash> verify(0x001000, "data/page.bin")       # 回读比对
flash> self_test()                  # 也可以一键跑完整自测
flash> exit()                       # 退出（Ctrl+Z 回车 也行）
```

要点：
- 连一次串口，后续所有命令都作用在这个连接上，**不用每次重开**
- 交互模式里可以直接写 Python 表达式，例如 `d = read_page(0x1000); len(d)`
- 输入 `help_flash()` 随时看命令表

#### 批处理模式（脚本调用/CI 用）

```bash
python script/flash_test.py --port COM28 self-test
python script/flash_test.py --port COM28 id
python script/flash_test.py --port COM28 write-page 0x001000 data/page.bin
python script/flash_test.py --port COM28 read-page  0x001000 --out dump.bin
```

#### 函数一览（交互模式和代码里通用）

| 函数 | 参数 | 对应命令 |
|---|---|---|
| `open_port(port, baud=115200)` | 串口号 | — |
| `close_port()` / `ports()` | — | — |
| `jedec_id()` | — | `0x04` |
| `status()` | — | `0x05` |
| `read_byte(addr)` | 地址 | `0x01` |
| `write_byte(addr, data)` | 地址 + 数据 | `0x02` |
| `sector_erase(addr)` | 地址 | `0x03` |
| `chip_erase()` | — | `0x06` |
| `read_page(addr, length=256)` | 地址（+长度） | `0x07` |
| `read_page_file(addr, path)` | 地址 + 文件 | `0x07` 存文件 |
| **`write_page(addr, path)`** | **地址 + 文件路径** | `0x08` |
| `verify(addr, path)` | 地址 + 文件 | 回读比对 |
| `self_test(addr=0x1000)` | 地址 | 全链路自检 |

#### 命令行全集（批处理）

```bash
python flash_test.py --port COM28 id
python flash_test.py --port COM28 status
python flash_test.py --port COM28 read  0x001000
python flash_test.py --port COM28 write 0x001000 0x5A
python flash_test.py --port COM28 erase 0x001000
python flash_test.py --port COM28 chip-erase
python flash_test.py --port COM28 read-page  0x001000 --out dump.bin
python flash_test.py --port COM28 write-page 0x001000 data/page.bin
python flash_test.py --port COM28 verify     0x001000 data/page.bin
python flash_test.py --port COM28 self-test
python flash_test.py make-sample data/page.bin     # 生成 256 字节示例数据
```

#### 在代码里 import 使用

```python
from flash_test import SpiFlash

with SpiFlash("COM28") as f:
    print(f.jedec_id().hex(" "))                       # 20 ba 18
    f.write_page_from_file(0x001000, "data/page.bin")
    ok, bad, detail, actual = f.verify_file(0x001000, "data/page.bin")
    print("校验:", "PASS" if ok else f"{bad} 处不一致")
```

**读写的数据都会打印出来**，格式 16 字节一行（地址 + HEX + ASCII 侧栏）：

```text
  准备写入 256 字节 ← page.bin（目标 0x001000）
  0x001000 | 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F | ................
  0x001010 | 10 11 12 13 14 15 16 17 18 19 1A 1B 1C 1D 1E 1F | ................
  ...
  实际读回（256 字节）
  0x001000 | 00 01 02 03 ...                                     | ................
```

默认最多打印 256 字节：`--max-print N` 调整上限，`--no-show` 关闭打印（批量脚本用）。

依赖 `pyserial`（`pip install pyserial`）。起始地址**不必** 256 对齐——脚本会按页边界自动切分；文件超过一页时自动分页写，并先把涉及的所有扇区擦掉。

---

## 六、用串口助手手动测

| 步骤 | 操作 |
|---|---|
| 1 | 打开 SSCOM，选 `COM28`（CP210x），**115200** |
| 2 | 勾上 **HEX 显示** 和 **HEX 发送**；**取消**「加回车换行」 |
| 3 | 点「打开串口」 |
| 4 | 发送框填 `04`，点「发送」 |
| 5 | 接收区出现 `20 BA 18` 即成功 |

> 如果勾了「加回车换行」，会在命令后面多送 `0D 0A`。单字节命令（`04`）不受影响（解析器会忽略非法命令字），但多字节命令会被打乱，务必取消。

---

## 七、故障排查

| 现象 | 最可能原因 | 处理 |
|---|---|---|
| 发什么都不回 | ①没烧 bit ②COM 口选错 ③串口被别的程序占用 | 看 Vivado 的 `End of startup status: HIGH`；确认 COM 口；关掉占用程序 |
| 回的字节是乱码 | 波特率不是 115200，或板子时钟不是 50 MHz | 检查串口设置；用 `04` 验证 |
| 擦除后写进去读出来不对 | 忘了先擦 / 地址跨页 | 先 `03` 再 `08`；地址按 256 对齐 |
| 整页读只回了一部分 | `LEN` 与实际不符，或上位机读超时太短 | `LEN=0` 表示 256；读 256 字节把超时设 ≥ 200 ms |
| 写/擦一直等不到 AA | Flash 忙（WIP=1），或 SPI 引脚接触不良 | 等久一点；`05` 读状态看 bit0 |
| `flash_open` 报"拒绝访问" | 串口被占用（常见于串口助手没真正退出） | 任务管理器结束 `sscom5.13.1.exe` |

---

## 八、参数速查

| 项目 | 值 |
|---|---|
| Flash 型号 | N25Q128A13BSE40F（备选 MX25L12835F），16 MB |
| JEDEC ID | `20 BA 18`（Micron）/ `C2 20 18`（Macronix） |
| 页大小 | 256 字节 |
| 扇区大小 | 4 KB |
| 块大小 | 64 KB |
| SPI 模式 / 速率 | Mode 0（CPOL=0, CPHA=0）/ 6.25 MHz |
| UART | 115200-8-N-1，每字节 86.8 µs |
| FPGA 主时钟 | 50 MHz 晶振 → MMCM → 100 MHz |
| 关键引脚 | `sys_clk=D18` `uart_rxd=L17` `uart_txd=L18` `flash_cs_n=P18` `flash_clk=M22` `flash_mosi=R14` `flash_miso=R15` `flash_wp_n=P14` `flash_hold_n=N14` |

> 引脚完整表（含 LED/数码管/以太网/HDMI 等）见同目录 `FII-PRX100T_引脚表.md`，或调用 skill `fii-prx100t-board-io`。

---

## 九、性能参考

| 操作 | 逐字节命令（旧） | 整页命令（新） | 提升 |
|---|---|---|---|
| 读 256 字节 | ~111 ms | **24 ms** | 4.6× |
| 写 256 字节 | ~111 ms（256 次 WTEN+PP+轮询） | **38 ms** | ~3× |

读已贴近 UART 物理上限（纯传输 22.7 ms）；想再快只能提高波特率或改 SPI 侧一次多字节。
