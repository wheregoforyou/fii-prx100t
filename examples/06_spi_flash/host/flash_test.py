#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
SPI Flash 串口测试脚本（Python）

设计要点：
  · 每条串口命令封装成一个函数，参数按该命令实际需要给出
      - 读/擦：只要地址
      - 写单字节：地址 + 数据
      - 整页写：地址 + 一个数据文件路径（数据放文件里）
  · 页写函数内部会把文件读成字节流，一页最多 256 字节；
    文件超过 256 字节时自动按页拆分，逐页写入。
  · 协议见同目录 ../串口命令说明.md

依赖：pyserial   安装：pip install pyserial

命令行用法：
  python flash_test.py --port COM28 id
  python flash_test.py --port COM28 status
  python flash_test.py --port COM28 read   0x001000
  python flash_test.py --port COM28 write  0x001000 0x5A
  python flash_test.py --port COM28 erase  0x001000
  python flash_test.py --port COM28 chip-erase
  python flash_test.py --port COM28 read-page  0x001000 --out dump.bin
  python flash_test.py --port COM28 write-page 0x001000 data/page.bin
  python flash_test.py --port COM28 verify     0x001000 data/page.bin
  python flash_test.py --port COM28 self-test
  python flash_test.py make-sample data/page.bin          # 生成示例数据

在代码里调用：
  from flash_test import SpiFlash
  with SpiFlash("COM28") as f:
      print(f.jedec_id().hex(" "))
      f.sector_erase(0x001000)
      f.write_page_from_file(0x001000, "data/page.bin")
      ok, bad = f.verify_file(0x001000, "data/page.bin")
"""

from __future__ import annotations

import argparse
import os
import sys
import time

try:
    import serial  # pyserial
except ImportError:  # pragma: no cover
    sys.exit("缺少 pyserial，请先安装：pip install pyserial")

# ─────────────────────────── 协议常量 ───────────────────────────
PAGE_SIZE = 256          # 页大小
SECTOR_SIZE = 4096       # 扇区大小

CMD_READ = 0x01          # 读 1 字节
CMD_WRITE = 0x02         # 写 1 字节
CMD_SECTOR_ERASE = 0x03  # 扇区擦除
CMD_JEDEC = 0x04         # 读 JEDEC ID
CMD_STATUS = 0x05        # 读状态寄存器
CMD_CHIP_ERASE = 0x06    # 片擦除
CMD_READ_PAGE = 0x07     # 整页连读
CMD_WRITE_PAGE = 0x08    # 整页连写

ACK = 0xAA               # 写/擦完成应答

# 各命令的默认超时（秒）
T_SHORT = 1.0            # 读 ID / 状态 / 单字节读
T_WRITE = 5.0            # 写 1 字节
T_ERASE = 5.0            # 扇区擦除（实测 ~70ms，留足裕量）
T_CHIP_ERASE = 60.0      # 片擦除（约 30s）
UART_BYTE_S = 10.0 / 115200.0   # 115200-8-N-1 每字节耗时 ≈ 86.8µs


class FlashError(Exception):
    """通信或 Flash 操作失败"""


def hexdump(data: bytes, base_addr: int = 0, max_bytes: int | None = 256, title: str | None = None) -> None:
    """
    打印十六进制数据（16 字节一行，带地址和 ASCII 侧栏）

    参数
        data       要打印的字节
        base_addr  第一字节对应的 Flash 地址
        max_bytes  最多打印多少字节（None 表示全部）
        title      可选的标题行
    """
    if title:
        print(f"  {title}")
    n = len(data) if max_bytes is None else min(len(data), max_bytes)
    for row in range(0, n, 16):
        seg = data[row:min(row + 16, n)]
        hex_part = " ".join(f"{b:02X}" for b in seg)
        ascii_part = "".join(chr(b) if 32 <= b < 127 else "." for b in seg)
        print(f"  0x{base_addr + row:06X} | {hex_part:<47} | {ascii_part}")
    if n < len(data):
        print(f"  …（共 {len(data)} 字节，只显示前 {n} 字节，用 --max-print 调整）")


class SpiFlash:
    """把 8 条串口命令各自封装成一个方法"""

    def __init__(self, port: str = "COM28", baud: int = 115200, verbose: bool = False):
        self.port = port
        self.baud = baud
        self.verbose = verbose
        self.ser: serial.Serial | None = None

    # ── 连接管理 ──────────────────────────────────────────────
    def open(self) -> "SpiFlash":
        self.ser = serial.Serial(self.port, self.baud, timeout=0.05)
        time.sleep(0.3)                       # 等 FPGA 侧稳定
        self.ser.reset_input_buffer()
        self.ser.reset_output_buffer()
        if self.verbose:
            print(f"[open] {self.port} @ {self.baud}")
        return self

    def close(self) -> None:
        if self.ser is not None and self.ser.is_open:
            self.ser.close()
            if self.verbose:
                print("[close]")

    def __enter__(self) -> "SpiFlash":
        return self.open()

    def __exit__(self, *exc) -> None:
        self.close()

    # ── 底层收发 ──────────────────────────────────────────────
    @staticmethod
    def _addr3(addr: int) -> bytes:
        """24 位地址 → 3 字节，高字节在前"""
        if not 0 <= addr <= 0xFFFFFF:
            raise ValueError(f"地址超出 24 位范围: 0x{addr:X}")
        return bytes([(addr >> 16) & 0xFF, (addr >> 8) & 0xFF, addr & 0xFF])

    @staticmethod
    def _len1(length: int) -> int:
        """长度 → 协议里的 LEN 字节（0 表示 256）"""
        if not 1 <= length <= PAGE_SIZE:
            raise ValueError(f"长度必须在 1..{PAGE_SIZE}，实际 {length}")
        return 0 if length == PAGE_SIZE else length

    def _xfer(self, payload: bytes, nresp: int, timeout: float) -> bytes:
        """发送 payload，读回 nresp 字节；不足则抛超时"""
        if self.ser is None:
            raise FlashError("串口未打开")
        self.ser.reset_input_buffer()
        self.ser.write(payload)
        self.ser.flush()
        if self.verbose:
            print(f"[tx] {len(payload):3d}B  {payload[:16].hex(' ')}{' …' if len(payload) > 16 else ''}")

        buf = bytearray()
        deadline = time.time() + timeout
        while len(buf) < nresp and time.time() < deadline:
            chunk = self.ser.read(nresp - len(buf))
            if chunk:
                buf += chunk
        if len(buf) < nresp:
            raise FlashError(f"接收超时：期望 {nresp} 字节，实际收到 {len(buf)} 字节")
        if self.verbose:
            print(f"[rx] {nresp:3d}B  {bytes(buf[:16]).hex(' ')}{' …' if nresp > 16 else ''}")
        return bytes(buf)

    def _expect_ack(self, payload: bytes, timeout: float, what: str) -> None:
        ack = self._xfer(payload, 1, timeout)[0]
        if ack != ACK:
            raise FlashError(f"{what} 失败：ACK=0x{ack:02X}（期望 0xAA）")

    # ─────────────────────── 8 条命令 ────────────────────────
    def jedec_id(self) -> bytes:
        """0x04 读 JEDEC ID → 3 字节（N25Q128 应为 20 BA 18）"""
        return self._xfer(bytes([CMD_JEDEC]), 3, T_SHORT)

    def status(self) -> int:
        """0x05 读状态寄存器 → 1 字节（bit0 = WIP）"""
        return self._xfer(bytes([CMD_STATUS]), 1, T_SHORT)[0]

    def read_byte(self, addr: int) -> int:
        """0x01 读 1 字节：只需地址"""
        return self._xfer(bytes([CMD_READ]) + self._addr3(addr), 1, T_SHORT)[0]

    def write_byte(self, addr: int, data: int) -> None:
        """0x02 写 1 字节：地址 + 数据（需先擦除所在扇区）"""
        payload = bytes([CMD_WRITE]) + self._addr3(addr) + bytes([data & 0xFF])
        self._expect_ack(payload, T_WRITE, f"写 0x{addr:06X}")

    def sector_erase(self, addr: int) -> None:
        """0x03 扇区擦除（4KB）：只需地址"""
        payload = bytes([CMD_SECTOR_ERASE]) + self._addr3(addr)
        self._expect_ack(payload, T_ERASE, f"擦除扇区 0x{addr:06X}")

    def chip_erase(self) -> None:
        """0x06 片擦除（整片 16MB，约 30 秒）"""
        self._expect_ack(bytes([CMD_CHIP_ERASE]), T_CHIP_ERASE, "片擦除")

    def read_page(self, addr: int, length: int = PAGE_SIZE) -> bytes:
        """0x07 整页连读：地址 + 长度"""
        l8 = self._len1(length)
        payload = bytes([CMD_READ_PAGE]) + self._addr3(addr) + bytes([l8])
        # 256 字节 ≈ 22ms 传输，留 3 倍余量
        return self._xfer(payload, length, 0.3 + length * UART_BYTE_S * 3)

    def write_page(self, addr: int, data: bytes) -> None:
        """0x08 整页连写（低层接口）：地址 + 字节流，最多 256 字节"""
        if not data:
            raise ValueError("页数据为空")
        if len(data) > PAGE_SIZE:
            raise ValueError(f"一页最多 {PAGE_SIZE} 字节，实际 {len(data)}")
        l8 = self._len1(len(data))
        payload = bytes([CMD_WRITE_PAGE]) + self._addr3(addr) + bytes([l8]) + bytes(data)
        self._expect_ack(payload, T_WRITE, f"写页 0x{addr:06X}")

    # ─────────────────── 面向文件的高层接口 ───────────────────
    def write_page_from_file(self, addr: int, path: str, erase_first: bool = True,
                             show: bool = True, max_print: int = 256) -> int:
        """
        0x08 整页连写（推荐入口）：数据从文件读

        参数
            addr        起始地址（可以不对齐，函数会自动按页边界切分）
            path        数据文件路径；读取全部字节
            erase_first 先把要写的所有扇区擦掉（默认 True，避免"不擦就写"的坑）
            show        打印实际写进去的数据（默认 True）
            max_print   最多打印多少字节

        返回：实际写入的字节数
        """
        if not os.path.isfile(path):
            raise FileNotFoundError(f"数据文件不存在: {path}")
        with open(path, "rb") as fh:
            blob = fh.read()
        if not blob:
            raise ValueError(f"数据文件为空: {path}")

        if show:
            hexdump(blob, addr, max_print,
                    title=f"准备写入 {len(blob)} 字节 ← {os.path.basename(path)}（目标 0x{addr:06X}）")

        # 先擦除所有会被写到的扇区（必须在写之前一次性擦完）
        if erase_first:
            first_sector = addr & ~(SECTOR_SIZE - 1)
            for sect in range(first_sector, addr + len(blob), SECTOR_SIZE):
                self.sector_erase(sect)

        # 按页边界切分：一次写入绝不跨 256 字节页，避免页内回卷
        pos = 0
        while pos < len(blob):
            room = PAGE_SIZE - ((addr + pos) & 0xFF)
            chunk = blob[pos:pos + room]
            self.write_page(addr + pos, chunk)
            if self.verbose:
                print(f"[page] 0x{addr + pos:06X}  {len(chunk)} 字节")
            pos += len(chunk)
        return pos

    def read_page_to_file(self, addr: int, path: str, length: int = PAGE_SIZE) -> bytes:
        """0x07 整页连读，结果写入文件并返回"""
        data = self.read_page(addr, length)
        with open(path, "wb") as fh:
            fh.write(data)
        return data

    def verify_file(self, addr: int, path: str, show: bool = True,
                    max_print: int = 256) -> tuple[bool, int, list, bytes]:
        """
        读回文件内容并逐字节比对

        返回 (是否全部一致, 不一致字节数, 前 10 处差异 [(地址,期望,实际)], 实际读回的数据)
        """
        with open(path, "rb") as fh:
            expect = fh.read()
        # 分段读，单次最多 256 字节
        actual = bytearray()
        for off in range(0, len(expect), PAGE_SIZE):
            n = min(PAGE_SIZE, len(expect) - off)
            actual += self.read_page(addr + off, n)
        actual = bytes(actual)

        if show:
            hexdump(expect, addr, max_print,
                    title=f"期望数据（{len(expect)} 字节 ← {os.path.basename(path)}）")
            hexdump(actual, addr, max_print,
                    title=f"实际读回（{len(actual)} 字节）")

        bad = []
        for i, (e, a) in enumerate(zip(expect, actual)):
            if e != a:
                bad.append((addr + i, e, a))
                if len(bad) >= 10:
                    break
        return (len(bad) == 0, len(bad), bad, actual)

    # ────────────────────────── 自检 ──────────────────────────
    def self_test(self, addr: int = 0x001000, show: bool = True, max_print: int = 256) -> bool:
        """
        跑一遍完整链路：ID → 擦除 → 写页(文件) → 回读校验

        数据文件在临时目录生成，测试完删除。
        """
        import tempfile
        ok_all = True

        def step(title):
            print(f"\n[{title}]")

        try:
            step("1/4 读 JEDEC ID")
            jid = self.jedec_id()
            name = {
                b"\x20\xBA\x18": "Micron N25Q128 (16MB)",
                b"\xC2\x20\x18": "Macronix MX25L12835F (16MB)",
                b"\xEF\x40\x18": "Winbond W25Q128 (16MB)",
            }.get(jid, "未知型号")
            print(f"    JEDEC = {jid.hex(' ').upper()}   {name}")
            # 32 位：能读出 3 字节即说明 UART 与 SPI 都通了
            tmp = os.path.join(tempfile.gettempdir(), "flash_page_test.bin")
            payload = bytes(range(256))
            with open(tmp, "wb") as fh:
                fh.write(payload)
            print(f"    测试数据已生成: {tmp}  (256 字节, 00..FF)")

            step(f"2/4 擦除扇区 0x{addr:06X}")
            t0 = time.time()
            self.sector_erase(addr)
            print(f"    OK  ({int((time.time()-t0)*1000)} ms)")

            step(f"3/4 整页写 256 字节 ← 文件")
            t0 = time.time()
            n = self.write_page_from_file(addr, tmp, erase_first=False,
                                          show=show, max_print=max_print)
            print(f"    OK  写入 {n} 字节  ({int((time.time()-t0)*1000)} ms)")

            step(f"4/4 回读校验")
            t0 = time.time()
            same, nbad, detail, _ = self.verify_file(addr, tmp, show=show, max_print=max_print)
            print(f"    读回 {len(payload)} 字节  ({int((time.time()-t0)*1000)} ms)")
            if same:
                print("    全部匹配 ✓")
            else:
                ok_all = False
                for a, e, g in detail:
                    print(f"    ✗ 0x{a:06X} 期望 {e:02X} 实际 {g:02X}")

            os.unlink(tmp)
        except (FlashError, OSError, ValueError) as exc:
            ok_all = False
            print(f"    失败: {exc}")

        print("\n" + "=" * 46)
        print(" 自检结果: " + ("PASS" if ok_all else "FAIL"))
        print("=" * 46)
        return ok_all


# ═══════════════════════ 交互模式支持 ═══════════════════════
# 这些是模块级函数，交互模式下直接敲名字就能用（不用写 f.xxx）

_flash: SpiFlash | None = None


def _need() -> SpiFlash:
    """取当前连接；未连接时给出友好提示"""
    if _flash is None or _flash.ser is None or not _flash.ser.is_open:
        raise FlashError('串口未连接，先执行  open_port("COM28")')
    return _flash


def open_port(port: str = "COM28", baud: int = 115200) -> SpiFlash:
    """打开串口，后续所有命令都作用在这个连接上"""
    global _flash
    if _flash is not None:
        _flash.close()
        _flash = None
    try:
        _flash = SpiFlash(port, baud).open()
    except Exception as exc:                     # 串口被占用 / 口名不存在
        _flash = None
        raise FlashError(
            f"打不开 {port}：{exc}\n"
            f"  ① 串口可能被别的程序占用（串口助手关窗口后进程可能还在）\n"
            f"  ② 口名可能不对——先执行 ports() 看看有哪些口"
        ) from None
    print(f"已连接 {port} @ {baud}  （输入 help_flash() 看命令）")
    return _flash


def close_port() -> None:
    """关闭当前串口"""
    global _flash
    if _flash is not None:
        _flash.close()
        _flash = None
        print("串口已关闭")
    else:
        print("当前没有连接")


def ports() -> list[str]:
    """列出本机可用的串口"""
    from serial.tools import list_ports
    found = [p.device for p in list_ports.comports()]
    for p in list_ports.comports():
        print(f"  {p.device:<8} {p.description}")
    if not found:
        print("  （没有找到串口）")
    return found


def jedec_id() -> bytes:
    """0x04 读 JEDEC ID"""
    jid = _need().jedec_id()
    print(f"JEDEC ID = {jid.hex(' ').upper()}")
    return jid


def status() -> int:
    """0x05 读状态寄存器"""
    sr = _need().status()
    print(f"STATUS = 0x{sr:02X}   WIP={sr & 1}  WEL={(sr >> 1) & 1}")
    return sr


def read_byte(addr: int) -> int:
    """0x01 读 1 字节"""
    val = _need().read_byte(addr)
    print(f"0x{addr:06X} = 0x{val:02X}")
    return val


def write_byte(addr: int, data: int) -> None:
    """0x02 写 1 字节（需先擦除所在扇区）"""
    _need().write_byte(addr, data)
    print(f"0x{addr:06X} ← 0x{data & 0xFF:02X}   OK")


def sector_erase(addr: int) -> None:
    """0x03 擦除 4KB 扇区"""
    t0 = time.time()
    _need().sector_erase(addr)
    print(f"扇区 0x{addr:06X} 擦除 OK  ({int((time.time()-t0)*1000)} ms)")


def chip_erase() -> None:
    """0x06 全片擦除（约 30 秒）"""
    print("片擦除中，约 30 秒…")
    t0 = time.time()
    _need().chip_erase()
    print(f"片擦除 OK  ({time.time()-t0:.1f} s)")


def read_page(addr: int, length: int = PAGE_SIZE) -> bytes:
    """0x07 整页连读并打印"""
    data = _need().read_page(addr, length)
    hexdump(data, addr, length, title=f"读回数据（{len(data)} 字节）")
    return data


def read_page_file(addr: int, path: str, length: int = PAGE_SIZE) -> bytes:
    """0x07 整页连读并保存到文件，同时打印"""
    data = _need().read_page(addr, length)
    hexdump(data, addr, length, title=f"读回数据（{len(data)} 字节）")
    with open(path, "wb") as fh:
        fh.write(data)
    print(f"已保存 {path}")
    return data


def write_page(addr: int, path: str, erase_first: bool = True) -> int:
    """
    0x08 整页连写：数据来自文件（文件路径作为参数）

    write_page(0x001000, "data/page.bin")
    """
    n = _need().write_page_from_file(addr, path, erase_first=erase_first)
    print(f"写入 {n} 字节到 0x{addr:06X}   OK")
    return n


def verify(addr: int, path: str) -> bool:
    """读回文件内容并比对，打印期望/实际两份"""
    same, nbad, detail, _ = _need().verify_file(addr, path)
    if same:
        print("校验通过：内容完全一致 ✓")
    else:
        print(f"校验失败：{nbad} 处不一致")
        for a, e, g in detail:
            print(f"  0x{a:06X}  期望 {e:02X}  实际 {g:02X}")
    return same


def self_test(addr: int = 0x001000) -> bool:
    """全链路自测：ID → 擦除 → 写页(文件) → 回读校验"""
    return _need().self_test(addr)


HELP_TEXT = """\
──────────────── 交互模式命令 ────────────────
连接
  open_port("COM28")          打开串口
  close_port()                关闭串口
  ports()                     列出可用串口

单条命令（每个对应一个串口命令）
  jedec_id()                  0x04  读 JEDEC ID
  status()                    0x05  读状态寄存器
  read_byte(0x1000)           0x01  读 1 字节
  write_byte(0x1000, 0x5A)    0x02  写 1 字节
  sector_erase(0x1000)        0x03  擦 4KB 扇区
  chip_erase()                0x06  全片擦除（约 30s）

整页命令
  read_page(0x1000)           0x07  整页连读（默认 256 字节，自动打印）
  read_page(0x1000, 64)       0x07  只读 64 字节
  write_page(0x1000, "data/page.bin")        0x08 从文件写一页
  write_page(0x1000, "a.bin", erase_first=False)   不先擦除
  read_page_file(0x1000, "dump.bin")         读一页存文件
  verify(0x1000, "data/page.bin")            回读比对（打印期望/实际）

整体
  self_test()                 跑完整自测
  help_flash()                显示本帮助
  exit()                      退出（Ctrl+Z 回车 也可以）

提示
  · 地址支持 0x1000 或 4096 两种写法
  · 交互模式里可以直接写 python 表达式，例如  d = read_page(0x1000); len(d)
  · 写之前记得擦除；write_page 默认会自动擦
─────────────────────────────────────────────"""


def help_flash() -> None:
    """显示交互模式帮助"""
    print(HELP_TEXT)


def interactive(port: str | None = None, baud: int = 115200) -> int:
    """进入交互模式；port 非空时自动连接"""
    import code as _code
    import sys as _sys

    print("=" * 60)
    print(" SPI Flash 交互模式")
    print("=" * 60)
    if port:
        try:
            open_port(port, baud)
        except (FlashError, OSError) as exc:
            print(f"自动连接 {port} 失败：{exc}")
            print('可以先执行 ports() 看有哪些口，再 open_port("COMx")')
    else:
        print('未连接串口。先执行  open_port("COM28")，或用 ports() 看有哪些口')
    print("输入 help_flash() 看全部命令；exit() 退出")
    print()

    _sys.ps1 = "flash> "
    _sys.ps2 = "  ...  "

    ns = {
        "open_port": open_port, "close_port": close_port, "ports": ports,
        "jedec_id": jedec_id, "status": status,
        "read_byte": read_byte, "write_byte": write_byte,
        "sector_erase": sector_erase, "chip_erase": chip_erase,
        "read_page": read_page, "read_page_file": read_page_file,
        "write_page": write_page, "write_page_file": write_page,
        "verify": verify, "self_test": self_test,
        "help_flash": help_flash, "hexdump": hexdump,
        "SpiFlash": SpiFlash, "exit": exit, "quit": exit,
    }
    console = _code.InteractiveConsole(locals=ns)
    try:
        console.interact(banner="", exitmsg="")
    finally:
        if _flash is not None:          # 退出时静默关闭，不打印提示
            _flash.close()
    return 0


# ─────────────────────────── 命令行 ───────────────────────────
def _parse_int(s: str) -> int:
    return int(s, 0)          # 支持 0x 前缀或十进制


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        description="SPI Flash 串口测试（一条命令一个函数）",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="示例:\n"
               "  python flash_test.py --port COM28 id\n"
               "  python flash_test.py --port COM28 write-page 0x001000 data/page.bin\n"
               "  python flash_test.py --port COM28 verify     0x001000 data/page.bin\n",
    )
    ap.add_argument("--port", default=None, help="串口号（默认 COM28 或环境变量 FLASH_PORT）")
    ap.add_argument("--baud", type=int, default=115200, help="波特率，默认 115200")
    ap.add_argument("-v", "--verbose", action="store_true", help="打印收发字节")
    ap.add_argument("--max-print", type=int, default=256, help="数据最多打印多少字节，默认 256")
    ap.add_argument("--no-show", action="store_true", help="不打印读写的数据内容")
    sub = ap.add_subparsers(dest="cmd", required=False)

    sub.add_parser("id", help="读 JEDEC ID")
    sub.add_parser("status", help="读状态寄存器")

    p = sub.add_parser("read", help="读 1 字节")
    p.add_argument("addr", type=_parse_int)

    p = sub.add_parser("write", help="写 1 字节")
    p.add_argument("addr", type=_parse_int)
    p.add_argument("data", type=_parse_int, help="数据，如 0x5A")

    p = sub.add_parser("erase", help="扇区擦除 4KB")
    p.add_argument("addr", type=_parse_int)

    sub.add_parser("chip-erase", help="片擦除（约 30s）")

    p = sub.add_parser("read-page", help="整页连读并打印/存文件")
    p.add_argument("addr", type=_parse_int)
    p.add_argument("--len", dest="length", type=int, default=PAGE_SIZE, help="长度 1..256，默认 256")
    p.add_argument("--out", help="把数据写入该文件")

    p = sub.add_parser("write-page", help="整页连写，数据来自文件")
    p.add_argument("addr", type=_parse_int)
    p.add_argument("file", help="数据文件路径")
    p.add_argument("--no-erase", action="store_true", help="不先擦除（默认会先擦）")

    p = sub.add_parser("verify", help="读回文件内容并比对")
    p.add_argument("addr", type=_parse_int)
    p.add_argument("file", help="期望数据文件")

    p = sub.add_parser("self-test", help="完整链路自检")
    p.add_argument("--addr", type=_parse_int, default=0x001000)

    p = sub.add_parser("make-sample", help="生成示例数据文件")
    p.add_argument("file")
    p.add_argument("--size", type=int, default=PAGE_SIZE)
    p.add_argument("--pattern", choices=["inc", "rand"], default="inc")

    args = ap.parse_args(argv)

    # 没给子命令 → 进交互模式（串口由用户自己 open_port 连接）
    if args.cmd is None:
        explicit = args.port or os.environ.get("FLASH_PORT")
        return interactive(explicit, args.baud)

    # 批处理模式下的串口名
    port = args.port or os.environ.get("FLASH_PORT") or "COM28"

    # make-sample 不需要串口
    if args.cmd == "make-sample":
        os.makedirs(os.path.dirname(os.path.abspath(args.file)), exist_ok=True)
        if args.pattern == "inc":
            data = bytes((i & 0xFF) for i in range(args.size))
        else:
            data = os.urandom(args.size)
        with open(args.file, "wb") as fh:
            fh.write(data)
        print(f"已生成 {args.file}  {len(data)} 字节 ({args.pattern})")
        return 0

    try:
        with SpiFlash(port, args.baud, args.verbose) as fl:
            if args.cmd == "id":
                jid = fl.jedec_id()
                print(f"JEDEC ID = {jid.hex(' ').upper()}")
            elif args.cmd == "status":
                sr = fl.status()
                print(f"STATUS = 0x{sr:02X}   WIP={sr & 1}  WEL={(sr >> 1) & 1}")
            elif args.cmd == "read":
                print(f"0x{args.addr:06X} = 0x{fl.read_byte(args.addr):02X}")
            elif args.cmd == "write":
                fl.write_byte(args.addr, args.data)
                print(f"0x{args.addr:06X} ← 0x{args.data & 0xFF:02X}   OK")
            elif args.cmd == "erase":
                t0 = time.time()
                fl.sector_erase(args.addr)
                print(f"扇区 0x{args.addr:06X} 擦除 OK  ({int((time.time()-t0)*1000)} ms)")
            elif args.cmd == "chip-erase":
                print("片擦除中，约 30 秒…")
                t0 = time.time()
                fl.chip_erase()
                print(f"片擦除 OK  ({time.time()-t0:.1f} s)")
            elif args.cmd == "read-page":
                data = fl.read_page(args.addr, args.length)
                if not args.no_show:
                    hexdump(data, args.addr, args.max_print, title=f"读回数据（{len(data)} 字节）")
                if args.out:
                    with open(args.out, "wb") as fh:
                        fh.write(data)
                    print(f"已保存 {args.out}  ({len(data)} 字节)")
            elif args.cmd == "write-page":
                n = fl.write_page_from_file(args.addr, args.file,
                                            erase_first=not args.no_erase,
                                            show=not args.no_show, max_print=args.max_print)
                print(f"写入 {n} 字节到 0x{args.addr:06X}  OK")
            elif args.cmd == "verify":
                same, nbad, detail, _ = fl.verify_file(args.addr, args.file,
                                                       show=not args.no_show, max_print=args.max_print)
                if same:
                    print("校验通过：内容完全一致 ✓")
                else:
                    print(f"校验失败：{nbad} 处不一致")
                    for a, e, g in detail:
                        print(f"  0x{a:06X}  期望 {e:02X}  实际 {g:02X}")
                    return 2
            elif args.cmd == "self-test":
                return 0 if fl.self_test(args.addr, show=not args.no_show,
                                         max_print=args.max_print) else 1
    except (FlashError, OSError, ValueError) as exc:
        print(f"错误: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
