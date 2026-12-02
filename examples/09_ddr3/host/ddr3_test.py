#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
DDR3 读写测试工具（串口交互）

架构：
    板卡 = MIG(DDR3 控制器) + 测试引擎 + UART 命令接口
    PC   = 本脚本，发命令、看结果

特点：
    · 测试在**板卡内部**跑（写入图案 → 读回比对 → 统计错误），
      只有结果过串口，所以不受 115200 波特率限制
    · 支持按地址反算的图案，出错能定位到具体地址
    · 可读单字、写单字，做定点调试

依赖：pyserial
用法：
    python ddr3_test.py                      # 交互模式
    python ddr3_test.py --port COM28 status
    python ddr3_test.py --port COM28 test --addr 0 --len 262144
    python ddr3_test.py --port COM28 self-test
"""
from __future__ import annotations

import argparse
import os
import struct
import sys
import time

try:
    import serial
except ImportError:  # pragma: no cover
    sys.exit("缺少 pyserial，请先安装：pip install pyserial")

# ─────────────────────────── 协议常量 ───────────────────────────
CMD_STATUS = 0x01        # 01                -> 4B: calib,busy,pass,rsv
CMD_TEST   = 0x02        # 02 ADDR[4] LEN[4] -> AA（后台跑测试）
CMD_RESULT = 0x03        # 03                -> 8B: err_cnt[4], first_err_addr[4]
CMD_READ   = 0x04        # 04 ADDR[4]        -> 4B data
CMD_WRITE  = 0x05        # 05 ADDR[4] DATA[4]-> AA
CMD_CLEAR  = 0x06        # 06                -> AA

ACK = 0xAA

# DDR3 参数（MT41J128M16HA-125，256 MB）
DDR3_SIZE_BYTES = 256 * 1024 * 1024
WORD_BYTES = 4
DDR3_WORDS = DDR3_SIZE_BYTES // WORD_BYTES      # 67,108,864


class Ddr3Error(Exception):
    """通信或测试失败"""


class Ddr3Tester:
    """DDR3 测试封装：一条命令一个方法"""

    def __init__(self, port: str = "COM28", baud: int = 115200, verbose: bool = False):
        self.port = port
        self.baud = baud
        self.verbose = verbose
        self.ser: serial.Serial | None = None

    # ── 连接 ─────────────────────────────────────────────
    def open(self) -> "Ddr3Tester":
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

    def __enter__(self) -> "Ddr3Tester":
        return self.open()

    def __exit__(self, *exc) -> None:
        self.close()

    # ── 底层收发 ─────────────────────────────────────────
    def _xfer(self, payload: bytes, nresp: int, timeout: float = 1.0) -> bytes:
        if self.ser is None:
            raise Ddr3Error("串口未打开")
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
            raise Ddr3Error(f"接收超时：期望 {nresp} 字节，实际 {len(buf)}")
        if self.verbose:
            print(f"[rx] {buf.hex(' ')}")
        return bytes(buf)

    # ─────────────────── 6 条命令 ────────────────────────
    def status(self) -> dict:
        """0x01 读状态"""
        r = self._xfer(bytes([CMD_STATUS]), 4, 1.0)
        st = {
            "calib_done": bool(r[0]),
            "busy": bool(r[1]),
            "last_pass": bool(r[2]),
            "reserved": r[3],
        }
        print(f"  calib_done = {st['calib_done']}   busy = {st['busy']}   "
              f"last_pass = {st['last_pass']}")
        return st

    def wait_calib(self, timeout: float = 10.0) -> bool:
        """等 MIG 校准完成（上电后通常 1~3 秒）"""
        t0 = time.time()
        while time.time() - t0 < timeout:
            if self.status()["calib_done"]:
                print(f"  MIG 校准完成（{time.time()-t0:.2f} s）")
                return True
            time.sleep(0.3)
        print(f"  等待 {timeout}s 校准仍未完成 —— 硬件/MIG 配置可能有问题")
        return False

    def start_test(self, addr: int = 0, length: int = 0x40000) -> None:
        """0x02 启动后台测试（addr/length 单位：32 位字）"""
        if addr < 0 or addr >= DDR3_WORDS:
            raise ValueError(f"地址超范围 0..{DDR3_WORDS-1}")
        if not 1 <= length <= DDR3_WORDS:
            raise ValueError(f"长度 1..{DDR3_WORDS}")
        payload = bytes([CMD_TEST]) + struct.pack(">II", addr, length)
        r = self._xfer(payload, 1, 2.0)
        if r[0] != ACK:
            raise Ddr3Error(f"启动测试失败：ACK=0x{r[0]:02X}")

    def result(self) -> tuple[int, int]:
        """0x03 读测试结果 → (错误数, 首错地址)"""
        r = self._xfer(bytes([CMD_RESULT]), 8, 2.0)
        err_cnt, first_addr = struct.unpack(">II", r)
        return err_cnt, first_addr

    def wait_test(self, timeout: float = 120.0) -> tuple[int, int]:
        """等测试跑完并返回结果"""
        t0 = time.time()
        while time.time() - t0 < timeout:
            if not self.status()["busy"]:
                return self.result()
            time.sleep(0.1)
        raise Ddr3Error(f"测试超时（>{timeout}s）")

    def read_word(self, addr: int) -> int:
        """0x04 读 1 个 32 位字"""
        if not 0 <= addr < DDR3_WORDS:
            raise ValueError("地址超范围")
        r = self._xfer(bytes([CMD_READ]) + struct.pack(">I", addr), 4, 1.0)
        return struct.unpack(">I", r)[0]

    def write_word(self, addr: int, data: int) -> None:
        """0x05 写 1 个 32 位字"""
        if not 0 <= addr < DDR3_WORDS:
            raise ValueError("地址超范围")
        r = self._xfer(bytes([CMD_WRITE]) + struct.pack(">II", addr, data & 0xFFFFFFFF), 1, 1.0)
        if r[0] != ACK:
            raise Ddr3Error(f"写失败：ACK=0x{r[0]:02X}")

    def clear(self) -> None:
        """0x06 清错误计数"""
        r = self._xfer(bytes([CMD_CLEAR]), 1, 1.0)
        if r[0] != ACK:
            raise Ddr3Error(f"清计失败：ACK=0x{r[0]:02X}")

    # ─────────────────── 高层封装 ───────────────────
    def run_test(self, addr: int = 0, length: int = 0x40000, timeout: float = 120.0) -> bool:
        """跑一次完整测试并打印结论"""
        mb = length * WORD_BYTES / (1024 * 1024)
        print(f"  启动测试：起始字地址 0x{addr:08X}（{addr*4/1024/1024:.2f} MB），"
              f"长度 {length} 字（{mb:.2f} MB）")
        t0 = time.time()
        self.start_test(addr, length)
        err_cnt, first_addr = self.wait_test(timeout)
        dt = time.time() - t0
        print(f"  测试完成（{dt:.2f} s，{mb/dt:.2f} MB/s 等效）")
        if err_cnt == 0:
            print(f"  ✅ PASS：{length} 个字全部正确")
            return True
        print(f"  ❌ FAIL：{err_cnt} / {length} 个字出错，首个错误地址 0x{first_addr:08X}")
        return False

    def dump_words(self, addr: int, count: int) -> list[int]:
        """连续读若干个字（每字一条命令，较慢）"""
        out = []
        for i in range(count):
            out.append(self.read_word(addr + i))
        return out

    # ─────────────────── 自检 ───────────────────
    def self_test(self) -> bool:
        ok = True

        print("\n[1/4] 等待 MIG 校准")
        if not self.wait_calib(10.0):
            print("  未校准，后续测试无意义")
            return False

        print("\n[2/4] 单字读写（0x05 / 0x04）")
        try:
            for addr, val in ((0x0, 0xDEADBEEF), (0x100, 0x12345678), (0x7FFFF, 0xA5A5A5A5)):
                self.write_word(addr, val)
                got = self.read_word(addr)
                good = (got == val)
                ok &= good
                print(f"  [0x{addr:06X}] 写 0x{val:08X} 读 0x{got:08X}  "
                      f"{'OK' if good else 'MISMATCH'}")
        except Exception as exc:
            print(f"  失败: {exc}")
            ok = False

        print("\n[3/4] 图案测试：1 MB")
        try:
            ok &= self.run_test(0x000000, 0x40000)
        except Exception as exc:
            print(f"  失败: {exc}")
            ok = False

        print("\n[4/4] 图案测试：偏移地址（检查地址线）")
        try:
            # 从 64MB 处开始，只有高位地址线工作正常才能通过
            ok &= self.run_test(0x1000000, 0x10000)
        except Exception as exc:
            print(f"  失败: {exc}")
            ok = False

        print("\n" + "=" * 50)
        print(" DDR3 自检结果: " + ("PASS" if ok else "FAIL"))
        print("=" * 50)
        return ok


# ═══════════════════════ 交互模式 ═══════════════════════
_dev: Ddr3Tester | None = None


def _need() -> Ddr3Tester:
    if _dev is None or _dev.ser is None or not _dev.ser.is_open:
        raise Ddr3Error('串口未打开，先执行  open_port("COM28")')
    return _dev


def open_port(port: str = "COM28", baud: int = 115200) -> Ddr3Tester:
    """打开串口"""
    global _dev
    if _dev is not None:
        _dev.close()
    try:
        _dev = Ddr3Tester(port, baud).open()
    except Exception as exc:
        _dev = None
        raise Ddr3Error(f"打不开 {port}：{exc}") from None
    print(f"已连接 {port} @ {baud}  （输入 help_ddr() 看命令）")
    return _dev


def close_port() -> None:
    global _dev
    if _dev is not None:
        _dev.close()
        _dev = None
        print("串口已关闭")


def ports() -> list[str]:
    """列出可用串口"""
    from serial.tools import list_ports
    found = [p.device for p in list_ports.comports()]
    for p in list_ports.comports():
        print(f"  {p.device:<8} {p.description}")
    if not found:
        print("  （没有找到串口）")
    return found


def status() -> dict:
    """读状态（calib_done / busy / last_pass）"""
    return _need().status()


def wait_calib(timeout: float = 10.0) -> bool:
    """等 MIG 校准完成"""
    return _need().wait_calib(timeout)


def test(addr: int = 0, length: int = 0x40000) -> bool:
    """跑图案测试并打印结果（addr/length 单位：32 位字）"""
    return _need().run_test(addr, length)


def result() -> tuple[int, int]:
    """读上次测试结果 (错误数, 首错地址)"""
    n, a = _need().result()
    print(f"  错误数 = {n}，首错地址 = 0x{a:08X}")
    return n, a


def read_word(addr: int) -> int:
    """读 1 个 32 位字"""
    v = _need().read_word(addr)
    print(f"  [0x{addr:08X}] = 0x{v:08X}")
    return v


def write_word(addr: int, data: int) -> None:
    """写 1 个 32 位字"""
    _need().write_word(addr, data)
    print(f"  [0x{addr:08X}] <- 0x{data & 0xFFFFFFFF:08X}  OK")


def dump(addr: int = 0, count: int = 16) -> list[int]:
    """连续读若干个字并打印"""
    d = _need().dump_words(addr, count)
    for i in range(0, len(d), 4):
        chunk = d[i:i+4]
        print("  0x%08X | " % (addr + i) + "  ".join(f"{w:08X}" for w in chunk))
    return d


def clear() -> None:
    """清错误计数"""
    _need().clear()
    print("  已清零")


def self_test() -> bool:
    """完整自检（约 30 秒）"""
    return _need().self_test()


HELP = """\
──────────────── DDR3 测试命令 ────────────────
连接
  open_port("COM28")           打开串口
  close_port()                 关闭串口
  ports()                      列出可用串口

状态
  status()                     读状态（校准/忙/上次通过）
  wait_calib()                 等 MIG 校准完成（上电后 1~3 秒）

测试（地址单位：32 位字；256MB = 0x4000000 字）
  test()                       默认测 1MB（从 0 开始）
  test(0x1000000, 0x40000)     从第 64MB 处测 1MB（查高位地址线）
  test(0, 0x4000000)           全片测试（256MB，约几分钟）
  result()                     读上次测试结果（错误数/首错地址）
  clear()                      清错误计数

定点读写
  read_word(0x100)             读 1 个字
  write_word(0x100, 0xDEADBEEF) 写 1 个字
  dump(0, 16)                  连续读 16 个字

整体
  self_test()                  完整自检（约 30 秒）
  help_ddr()                   显示帮助
  exit()                       退出

提示
  · DDR3 = 256MB，字地址范围 0 ~ 0x3FFFFFF
  · 测试在板内跑（写→读→比对），不受串口速度限制
  · 出错地址 = 首错地址，可据此判断是数据线还是地址线问题
──────────────────────────────────────────────"""


def help_ddr() -> None:
    print(HELP)


def interactive(port: str | None = None) -> int:
    import code as _code

    print("=" * 60)
    print(" DDR3 读写测试（MIG + 板内图案比对）")
    print("=" * 60)
    print(f"  DDR3: 256 MB (MT41J128M16HA-125, x16)")
    if port:
        try:
            open_port(port)
        except Ddr3Error as exc:
            print(f"自动连接失败：{exc}")
    else:
        print('未连接。先执行  open_port("COM28")，或 ports() 看有哪些口')
    print("输入 help_ddr() 看命令；exit() 退出\n")

    ns = {
        "open_port": open_port, "close_port": close_port, "ports": ports,
        "status": status, "wait_calib": wait_calib,
        "test": test, "result": result, "clear": clear,
        "read_word": read_word, "write_word": write_word, "dump": dump,
        "self_test": self_test, "help_ddr": help_ddr,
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
    ap = argparse.ArgumentParser(description="DDR3 读写测试（串口）")
    ap.add_argument("--port", default=None, help="串口号（默认 COM28）")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("-v", "--verbose", action="store_true")
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("status", help="读状态")
    sub.add_parser("selftest", help="完整自检")
    p = sub.add_parser("test", help="图案测试")
    p.add_argument("--addr", type=_int, default=0)
    p.add_argument("--len", type=_int, default=0x40000)
    p = sub.add_parser("read", help="读字");  p.add_argument("addr", type=_int)
    p = sub.add_parser("write", help="写字"); p.add_argument("addr", type=_int); p.add_argument("val", type=_int)
    p = sub.add_parser("dump", help="连续读"); p.add_argument("addr", type=_int); p.add_argument("--count", type=_int, default=16)
    args = ap.parse_args(argv)

    if args.cmd is None:
        return interactive(args.port)

    port = args.port or os.environ.get("DDR_PORT") or "COM28"
    dev = Ddr3Tester(port, args.baud, args.verbose)
    try:
        dev.open()
        if args.cmd == "status":
            dev.status()
        elif args.cmd == "selftest":
            return 0 if dev.self_test() else 1
        elif args.cmd == "test":
            return 0 if dev.run_test(args.addr, args.len) else 1
        elif args.cmd == "read":
            v = dev.read_word(args.addr); print(f"0x{args.addr:08X} = 0x{v:08X}")
        elif args.cmd == "write":
            dev.write_word(args.addr, args.val); print(f"0x{args.addr:08X} <- 0x{args.val & 0xFFFFFFFF:08X}  OK")
        elif args.cmd == "dump":
            for i in range(0, args.count, 4):
                ws = [dev.read_word(args.addr + i + j) for j in range(min(4, args.count - i))]
                print("0x%08X | " % (args.addr + i) + "  ".join(f"{w:08X}" for w in ws))
    except Exception as exc:
        print(f"错误: {exc}", file=sys.stderr)
        return 1
    finally:
        dev.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
