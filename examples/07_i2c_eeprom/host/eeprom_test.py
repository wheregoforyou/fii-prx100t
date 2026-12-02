#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
I2C EEPROM 串口交互测试工具（AT24C02，256 字节）

功能：
  · 读写单个字节
  · 顺序连读（一次命令读任意长度）
  · 写文件 / 读回校验
  · 整片 dump（256 字节）
  · 一键自检

依赖：pyserial

用法：
    python eeprom_test.py                     # 交互模式
    python eeprom_test.py --port COM28 id
    python eeprom_test.py --port COM28 dump
    python eeprom_test.py --port COM28 self-test
"""
from __future__ import annotations

import argparse
import os
import sys
import time

try:
    import serial
except ImportError:  # pragma: no cover
    sys.exit("缺少 pyserial，请先安装：pip install pyserial")

# ─────────────────────────── 协议常量 ───────────────────────────
CMD_READ  = 0x01        # 01 ADDR            -> 1 字节
CMD_WRITE = 0x02        # 02 ADDR DATA       -> AA（内部等 5ms 写周期）
CMD_BURST = 0x03        # 03 ADDR LEN        -> LEN 字节（LEN=0 表示 256）
CMD_PING  = 0x04        # 04                 -> AA

ACK        = 0xAA
EEPROM_SIZE = 256       # AT24C02
PAGE_SIZE   = 8         # AT24C02 页大小
T_WRITE     = 1.0       # 写 1 字节的响应超时（5ms 写周期 + 串口往返，留足余量）
T_READ      = 0.5       # 读 1 字节超时


class EepromError(Exception):
    """通信或 EEPROM 操作失败"""


def hexdump(data: bytes, base_addr: int = 0, max_bytes: int = 256,
            title: str | None = None) -> None:
    """16 字节一行打印（带地址和 ASCII 侧栏）"""
    if title:
        print(f"  {title}")
    n = min(len(data), max_bytes)
    for row in range(0, n, 16):
        seg = data[row:min(row + 16, n)]
        hx = " ".join(f"{b:02X}" for b in seg)
        asc = "".join(chr(b) if 32 <= b < 127 else "." for b in seg)
        print(f"  0x{base_addr + row:04X} | {hx:<47} | {asc}")
    if n < len(data):
        print(f"  …（共 {len(data)} 字节，只显示前 {n} 字节）")


class I2cEeprom:
    """AT24C02 串口访问封装：一条命令一个方法"""

    def __init__(self, port: str = "COM28", baud: int = 115200, verbose: bool = False):
        self.port = port
        self.baud = baud
        self.verbose = verbose
        self.ser: serial.Serial | None = None

    # ── 连接 ──────────────────────────────────────────────
    def open(self) -> "I2cEeprom":
        self.ser = serial.Serial(self.port, self.baud, timeout=0.05)
        time.sleep(0.2)
        self.ser.reset_input_buffer()
        self.ser.reset_output_buffer()
        if self.verbose:
            print(f"[open] {self.port} @ {self.baud}")
        return self

    def close(self) -> None:
        if self.ser is not None and self.ser.is_open:
            self.ser.close()

    def __enter__(self) -> "I2cEeprom":
        return self.open()

    def __exit__(self, *exc) -> None:
        self.close()

    # ── 底层收发 ──────────────────────────────────────────
    def _xfer(self, payload: bytes, nresp: int, timeout: float) -> bytes:
        if self.ser is None:
            raise EepromError("串口未打开")
        self.ser.reset_input_buffer()
        self.ser.write(payload)
        self.ser.flush()
        if self.verbose:
            print(f"[tx] {payload.hex(' ')}")

        buf = bytearray()
        deadline = time.time() + timeout
        while len(buf) < nresp and time.time() < deadline:
            chunk = self.ser.read(nresp - len(buf))
            if chunk:
                buf += chunk
        if len(buf) < nresp:
            raise EepromError(f"接收超时：期望 {nresp} 字节，实际 {len(buf)}")
        if self.verbose:
            print(f"[rx] {buf.hex(' ')}")
        return bytes(buf)

    @staticmethod
    def _chk(addr: int) -> int:
        if not 0 <= addr < EEPROM_SIZE:
            raise ValueError(f"地址超出范围 0..{EEPROM_SIZE-1}: 0x{addr:X}")
        return addr

    # ────────────────────── 4 条命令 ───────────────────────
    def ping(self) -> bool:
        """0x04 心跳：回 AA 表示板子在线"""
        r = self._xfer(bytes([CMD_PING]), 1, T_READ)
        ok = (r[0] == ACK)
        print("  ping:", "OK (0xAA)" if ok else f"FAIL (0x{r[0]:02X})")
        return ok

    def read_byte(self, addr: int) -> int:
        """0x01 读 1 字节"""
        v = self._xfer(bytes([CMD_READ, self._chk(addr)]), 1, T_READ)[0]
        if self.verbose:
            print(f"  [0x{addr:02X}] = 0x{v:02X}")
        return v

    def write_byte(self, addr: int, val: int) -> None:
        """0x02 写 1 字节（板子内部等 5ms 写周期后回 ACK）"""
        r = self._xfer(bytes([CMD_WRITE, self._chk(addr), val & 0xFF]), 1, T_WRITE)
        if r[0] != ACK:
            raise EepromError(f"写 0x{addr:02X} 失败：ACK=0x{r[0]:02X}")

    def read_range(self, addr: int, length: int) -> bytes:
        """0x03 顺序连读（最多 256 字节）"""
        self._chk(addr)
        if not 1 <= length <= EEPROM_SIZE:
            raise ValueError(f"长度 1..{EEPROM_SIZE}")
        l8 = 0 if length == EEPROM_SIZE else length
        # 每字节 I2C 读约 0.4ms，按 1ms/字节给超时
        timeout = 0.5 + length * 0.001
        return self._xfer(bytes([CMD_BURST, addr, l8]), length, timeout)

    # ─────────────────── 面向整片的高层接口 ───────────────────
    def read_all(self) -> bytes:
        """读整片 256 字节"""
        return self.read_range(0, EEPROM_SIZE)

    def dump(self, addr: int = 0, length: int = EEPROM_SIZE) -> bytes:
        """读一段并打印 hexdump"""
        data = self.read_range(addr, length)
        hexdump(data, addr, title=f"EEPROM 0x{addr:02X}..0x{addr+length-1:02X}（{length} 字节）")
        return data

    def write_bytes(self, addr: int, data: bytes, progress: bool = False) -> int:
        """
        逐字节写入（AT24C02 每字节 5ms 写周期，256 字节约 1.3 秒）

        返回写入字节数
        """
        n = 0
        for i, b in enumerate(data):
            a = addr + i
            if a >= EEPROM_SIZE:
                raise ValueError(f"写入越界：0x{a:X}")
            self.write_byte(a, b)
            n += 1
            if progress and (i + 1) % 16 == 0:
                print(f"    已写 {i+1}/{len(data)}")
        return n

    def write_file(self, addr: int, path: str) -> int:
        """把文件内容写到 EEPROM"""
        if not os.path.isfile(path):
            raise FileNotFoundError(f"文件不存在: {path}")
        with open(path, "rb") as fh:
            blob = fh.read()
        if len(blob) > EEPROM_SIZE:
            raise ValueError(f"文件 {len(blob)} 字节，超过 EEPROM 容量 {EEPROM_SIZE}")
        hexdump(blob, addr, title=f"准备写入 {len(blob)} 字节 ← {os.path.basename(path)}")
        t0 = time.time()
        n = self.write_bytes(addr, blob)
        print(f"  写入 {n} 字节完成（{time.time()-t0:.2f} s）")
        return n

    def verify_file(self, addr: int, path: str) -> bool:
        """读回并与文件比对"""
        with open(path, "rb") as fh:
            expect = fh.read()
        actual = self.read_range(addr, len(expect))
        bad = [(addr + i, e, a) for i, (e, a) in enumerate(zip(expect, actual)) if e != a]
        if bad:
            print(f"  校验失败：{len(bad)} 处不一致")
            for a, e, g in bad[:8]:
                print(f"    0x{a:02X}  期望 {e:02X}  实际 {g:02X}")
            return False
        print(f"  校验通过：{len(expect)} 字节完全一致 ✓")
        return True

    def fill(self, addr: int, value: int, length: int) -> None:
        """用固定值填充一段（写测试用）"""
        self.write_bytes(addr, bytes([value & 0xFF] * length))

    # ────────────────────────── 自检 ──────────────────────────
    def self_test(self) -> bool:
        """
        自检流程：心跳 → 读写单字节 → 连读 → 写整片图案 → 整片校验 → 恢复

        注意：会覆盖整片 EEPROM（0x00~0xFF），并清掉原来的内容。
        """
        ok = True

        print("\n[1/5] 心跳（0x04）")
        try:
            ok &= self.ping()
        except Exception as exc:
            print(f"    失败: {exc}")
            return False

        print("\n[2/5] 单字节读写（0x02 / 0x01）")
        try:
            for addr, val in ((0x00, 0x5A), (0x7F, 0xC3), (0xFF, 0x3C)):
                self.write_byte(addr, val)
                got = self.read_byte(addr)
                good = (got == val)
                ok &= good
                print(f"    0x{addr:02X}: 写 0x{val:02X} 读 0x{got:02X}  {'OK' if good else 'MISMATCH'}")
        except Exception as exc:
            print(f"    失败: {exc}")
            ok = False

        print("\n[3/5] 连续读（0x03）")
        try:
            d = self.read_range(0x00, 16)
            hexdump(d, 0x00, title="前 16 字节")
        except Exception as exc:
            print(f"    失败: {exc}")
            ok = False

        print("\n[4/5] 整片写图案并校验")
        try:
            pattern = bytes((i ^ 0xA5) & 0xFF for i in range(EEPROM_SIZE))
            t0 = time.time()
            self.write_bytes(0, pattern)
            print(f"    写入 256 字节（{time.time()-t0:.2f} s）")
            back = self.read_all()
            bad = sum(1 for a, b in zip(back, pattern) if a != b)
            print(f"    读回 256 字节，不匹配 {bad}")
            if bad:
                ok = False
        except Exception as exc:
            print(f"    失败: {exc}")
            ok = False

        print("\n[5/5] 恢复：整片写 0x00")
        try:
            self.write_bytes(0, bytes([0x00] * EEPROM_SIZE))
            print("    完成")
        except Exception as exc:
            print(f"    失败: {exc}")
            ok = False

        print("\n" + "=" * 46)
        print(" 自检结果: " + ("PASS" if ok else "FAIL"))
        print("=" * 46)
        return ok


# ═══════════════════════ 交互模式 ═══════════════════════
_dev: I2cEeprom | None = None


def _need() -> I2cEeprom:
    if _dev is None or _dev.ser is None or not _dev.ser.is_open:
        raise EepromError('串口未打开，先执行  open_port("COM28")')
    return _dev


def open_port(port: str = "COM28", baud: int = 115200) -> I2cEeprom:
    """打开串口"""
    global _dev
    if _dev is not None:
        _dev.close()
    try:
        _dev = I2cEeprom(port, baud).open()
    except Exception as exc:
        _dev = None
        raise EepromError(
            f"打不开 {port}：{exc}\n"
            f"  ① 串口可能被别的程序占用（串口助手关窗口后进程可能还在）\n"
            f"  ② 口名可能不对——先执行 ports() 看看有哪些口"
        ) from None
    print(f"已连接 {port} @ {baud}  （输入 help_eep() 看命令）")
    return _dev


def close_port() -> None:
    global _dev
    if _dev is not None:
        _dev.close()
        _dev = None
        print("串口已关闭")
    else:
        print("当前没有连接")


def ports() -> list[str]:
    """列出本机可用串口"""
    from serial.tools import list_ports
    found = [p.device for p in list_ports.comports()]
    for p in list_ports.comports():
        print(f"  {p.device:<8} {p.description}")
    if not found:
        print("  （没有找到串口）")
    return found


def ping() -> bool:
    """心跳：板子在线则回 AA"""
    return _need().ping()


def read_byte(addr: int) -> int:
    """读 1 字节"""
    v = _need().read_byte(addr)
    print(f"  EEPROM[0x{addr:02X}] = 0x{v:02X}")
    return v


def write_byte(addr: int, val: int) -> None:
    """写 1 字节（约 5ms）"""
    _need().write_byte(addr, val)
    print(f"  EEPROM[0x{addr:02X}] <- 0x{val & 0xFF:02X}  OK")


def read_range(addr: int, length: int) -> bytes:
    """顺序连读"""
    d = _need().read_range(addr, length)
    hexdump(d, addr, title=f"读回 {length} 字节")
    return d


def dump() -> bytes:
    """整片 dump（256 字节）"""
    return _need().dump()


def write_range(addr: int, hexstr: str) -> None:
    """按十六进制字符串写一段，如 write_range(0x10, "11 22 33")"""
    data = bytes(int(x, 16) for x in hexstr.replace(":", " ").split())
    n = _need().write_bytes(addr, data)
    print(f"  写入 {n} 字节到 0x{addr:02X} 完成")


def write_file(addr: int, path: str) -> None:
    """把文件写进 EEPROM"""
    _need().write_file(addr, path)


def verify_file(addr: int, path: str) -> bool:
    """读回并与文件比对"""
    return _need().verify_file(addr, path)


def fill(value: int, length: int = EEPROM_SIZE, addr: int = 0) -> None:
    """用固定值填一段（写测试）"""
    t0 = time.time()
    _need().fill(addr, value, length)
    print(f"  填充 0x{value:02X} × {length} 字节完成（{time.time()-t0:.2f} s）")


def self_test() -> bool:
    """完整自检（会覆盖整片 EEPROM）"""
    return _need().self_test()


HELP = """\
──────────────── I2C EEPROM 测试命令 ────────────────
连接
  open_port("COM28")          打开串口
  close_port()                关闭串口
  ports()                     列出可用串口

基本读写
  ping()                      心跳（回 0xAA 表示板子在线）
  read_byte(0x10)             读 1 字节
  write_byte(0x10, 0x5A)      写 1 字节（约 5ms）
  read_range(0x00, 16)        顺序连读并打印
  dump()                      整片 256 字节 dump

批量
  write_range(0x10, "11 22 33")   按十六进制字符串写
  write_file(0x00, "data/x.bin")  写文件
  verify_file(0x00, "data/x.bin") 读回校验
  fill(0x00)                      整片填 0x00
  fill(0xFF, 128)                 前 128 字节填 0xFF

整体
  self_test()                 完整自检（会覆盖整片）
  help_eep()                  显示帮助
  exit()                      退出

提示
  · AT24C02 容量 256 字节，页 8 字节，写 1 字节需 5ms
  · 地址支持 0x10 或 16 两种写法
  · 交互模式里可以直接写 Python 表达式
────────────────────────────────────────────────"""


def help_eep() -> None:
    print(HELP)


def interactive(port: str | None = None) -> int:
    import code as _code
    import sys as _sys

    print("=" * 60)
    print(" I2C EEPROM (AT24C02) 交互测试")
    print("=" * 60)
    if port:
        try:
            open_port(port)
        except EepromError as exc:
            print(f"自动连接失败：{exc}")
    else:
        print('未连接串口。先执行  open_port("COM28")，或用 ports() 看有哪些口')
    print("输入 help_eep() 看命令；exit() 退出")
    print()

    _sys.ps1 = "eep> "
    _sys.ps2 = "  ...  "

    ns = {
        "open_port": open_port, "close_port": close_port, "ports": ports,
        "ping": ping, "read_byte": read_byte, "write_byte": write_byte,
        "read_range": read_range, "dump": dump,
        "write_range": write_range, "write_file": write_file,
        "verify_file": verify_file, "fill": fill,
        "self_test": self_test, "help_eep": help_eep, "hexdump": hexdump,
        "exit": exit, "quit": exit,
    }
    console = _code.InteractiveConsole(locals=ns)
    try:
        console.interact(banner="", exitmsg="")
    finally:
        if _dev is not None:
            _dev.close()
    return 0


# ─────────────────────────── 命令行 ───────────────────────────
def _int(s: str) -> int:
    return int(s, 0)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="I2C EEPROM (AT24C02) 串口测试")
    ap.add_argument("--port", default=None, help="串口号（默认 COM28）")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("-v", "--verbose", action="store_true", help="打印收发原始字节")
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("id", help="心跳测试")
    sub.add_parser("dump", help="整片 dump")
    sub.add_parser("self-test", help="完整自检")
    p = sub.add_parser("read", help="读 1 字节");  p.add_argument("addr", type=_int)
    p = sub.add_parser("write", help="写 1 字节"); p.add_argument("addr", type=_int); p.add_argument("val", type=_int)
    p = sub.add_parser("range", help="连读");      p.add_argument("addr", type=_int); p.add_argument("len", type=_int)
    p = sub.add_parser("wf", help="写文件");       p.add_argument("addr", type=_int); p.add_argument("file")
    p = sub.add_parser("vf", help="校验文件");     p.add_argument("addr", type=_int); p.add_argument("file")
    args = ap.parse_args(argv)

    if args.cmd is None:
        return interactive(args.port)

    port = args.port or os.environ.get("EEP_PORT") or "COM28"
    dev = I2cEeprom(port, args.baud, args.verbose)
    try:
        dev.open()
        if args.cmd == "id":
            dev.ping()
        elif args.cmd == "dump":
            dev.dump()
        elif args.cmd == "self-test":
            return 0 if dev.self_test() else 1
        elif args.cmd == "read":
            v = dev.read_byte(args.addr); print(f"0x{args.addr:02X} = 0x{v:02X}")
        elif args.cmd == "write":
            dev.write_byte(args.addr, args.val); print(f"0x{args.addr:02X} <- 0x{args.val & 0xFF:02X}  OK")
        elif args.cmd == "range":
            hexdump(dev.read_range(args.addr, args.len), args.addr)
        elif args.cmd == "wf":
            dev.write_file(args.addr, args.file)
        elif args.cmd == "vf":
            return 0 if dev.verify_file(args.addr, args.file) else 2
    except Exception as exc:
        print(f"错误: {exc}", file=sys.stderr)
        return 1
    finally:
        dev.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
