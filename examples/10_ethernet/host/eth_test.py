#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
以太网帧回环反射测试 —— PC 端交互工具

板子行为：收到一帧 → 校验 CRC → 目的/源 MAC 互换 → 载荷最后一个字节 +1
          → 重算 FCS 发回。
本工具负责：发帧（内容来自文本文件）、收帧、校验三条规则；另外经串口做 SMI 读。

依赖：pyserial、scapy（scapy 需要 Npcap）

用法：
    python eth_test.py                    # 进交互模式
    python eth_test.py --frame frames/test.txt send     # 批处理：发一帧
    python eth_test.py --frame frames/test.txt check    # 批处理：发一帧并校验回环
"""
from __future__ import annotations

import argparse
import os
import sys
import time

# ─────────────────────────── 协议常量 ───────────────────────────
CMD_SMI_READ  = 0x10
CMD_SMI_WRITE = 0x11
CMD_STATS     = 0x12
CMD_CLR_STATS = 0x13
CMD_PHY_RESET = 0x14
ACK           = 0xAA

PAGE = 64


# ─────────────────────────── 帧文件 ───────────────────────────
def load_frame_file(path: str) -> bytes:
    """
    读帧文件：每行若干十六进制字节，'#' 后为注释，忽略空行

    示例：
        # 目的 MAC
        FF FF FF FF FF FF
        24 4B FE 06 9D 22
        08 00
        41 42 43 44 45 46 47 48
    """
    if not os.path.isfile(path):
        raise FileNotFoundError(f"帧文件不存在: {path}")
    data = bytearray()
    with open(path, "r", encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, 1):
            line = line.split("#")[0].strip()
            if not line:
                continue
            for tok in line.split():
                try:
                    data.append(int(tok, 16))
                except ValueError:
                    raise ValueError(f"{path}:{lineno} 无法解析 '{tok}'")
    if not data:
        raise ValueError(f"帧文件为空: {path}")
    return bytes(data)


def hexdump(data: bytes, base: int = 0, title: str | None = None, max_len: int = 256) -> None:
    """16 字节一行打印"""
    if title:
        print(f"  {title}")
    n = min(len(data), max_len)
    for row in range(0, n, 16):
        seg = data[row:min(row + 16, n)]
        hx = " ".join(f"{b:02X}" for b in seg)
        asc = "".join(chr(b) if 32 <= b < 127 else "." for b in seg)
        print(f"  0x{base + row:04X} | {hx:<47} | {asc}")
    if n < len(data):
        print(f"  …（共 {len(data)} 字节，只显示前 {n} 字节）")


def mac_str(b: bytes) -> str:
    return ":".join(f"{x:02X}" for x in b)


# ─────────────────────────── 主类 ───────────────────────────
class EthTest:
    """以太网 + 串口（SMI）两路通道的封装"""

    def __init__(self, verbose: bool = False):
        self.iface = None
        self.ser = None
        self.verbose = verbose
        self.last_frame = None

    # ── 网卡 ──────────────────────────────────────────────
    def ifaces(self):
        """列出 scapy 能看到的网卡"""
        from scapy.all import conf
        out = []
        for i, (name, iface) in enumerate(conf.ifaces.items()):
            desc = getattr(iface, "description", "") or ""
            print(f"  [{i}] {name:<28} {desc}")
            out.append((name, desc))
        return out

    def _auto_iface(self) -> str:
        """自动挑有线的物理网卡（排除 WiFi / 虚拟 / 蓝牙 / 回环）"""
        from scapy.all import conf
        exclude = ("loopback", "vmware", "virtual", "wi-fi", "wifi", "wireless",
                   "wlan", "802.11", "bluetooth", "wan miniport", "wi-fi direct")
        include = ("realtek", "gbe", "gigabit", "ethernet", "825", "i21", "i22")
        candidates = []
        for name, iface in conf.ifaces.items():
            desc = ((getattr(iface, "description", "") or "") + " " + name).lower()
            if any(k in desc for k in exclude):
                continue
            if any(k in desc for k in include):
                candidates.append(name)
        if len(candidates) == 1:
            return candidates[0]
        if not candidates:
            raise RuntimeError("没找到有线网卡，用 ifaces() 看列表后 open_iface(名字)")
        raise RuntimeError("找到多块可能的网卡，请用 open_iface(名字) 指定：" + ", ".join(candidates))

    def open_iface(self, name: str | None = None):
        """打开网卡（默认自动挑）"""
        if name is None:
            name = self._auto_iface()
        self.iface = name
        print(f"以太网口已打开: {name}")
        return name

    def close_iface(self):
        self.iface = None
        print("以太网口已关闭")

    # ── 串口（SMI/统计）──────────────────────────────────
    def open_serial(self, port: str = "COM28", baud: int = 115200):
        import serial
        self.ser = serial.Serial(port, baud, timeout=0.05)
        time.sleep(0.2)
        self.ser.reset_input_buffer()
        print(f"串口已打开: {port} @ {baud}")
        return self.ser

    def close_serial(self):
        if self.ser:
            self.ser.close()
            self.ser = None
            print("串口已关闭")

    def _uart(self, payload: bytes, nresp: int, timeout: float = 2.0) -> bytes:
        if self.ser is None:
            raise RuntimeError('串口未打开，先 open_serial("COM28")')
        self.ser.reset_input_buffer()
        self.ser.write(payload)
        self.ser.flush()
        buf = bytearray()
        end = time.time() + timeout
        while len(buf) < nresp and time.time() < end:
            chunk = self.ser.read(nresp - len(buf))
            if chunk:
                buf += chunk
        if len(buf) < nresp:
            raise TimeoutError(f"串口超时：期望 {nresp} 字节，收到 {len(buf)}")
        return bytes(buf)

    # ── SMI ──────────────────────────────────────────────
    def smi_read(self, reg: int, phy: int = 1) -> int:
        """读 PHY 寄存器（0x10）"""
        r = self._uart(bytes([CMD_SMI_READ, phy & 0x1F, reg & 0x1F]), 2)
        val = (r[0] << 8) | r[1]
        print(f"  SMI read  phy={phy} reg=0x{reg:02X} -> 0x{val:04X}")
        return val

    def smi_write(self, reg: int, val: int, phy: int = 1) -> None:
        """写 PHY 寄存器（0x11）"""
        hi, lo = (val >> 8) & 0xFF, val & 0xFF
        r = self._uart(bytes([CMD_SMI_WRITE, phy & 0x1F, reg & 0x1F, hi, lo]), 1, 5.0)
        if r[0] != ACK:
            raise RuntimeError(f"SMI 写失败 ACK=0x{r[0]:02X}")
        print(f"  SMI write phy={phy} reg=0x{reg:02X} <- 0x{val:04X}  OK")

    def stats(self) -> dict:
        """读统计（0x12）"""
        r = self._uart(bytes([CMD_STATS]), 4)
        st = {
            "rx_frames": (r[0] << 8) | r[1],
            "crc_errors": r[2],
            "tx_frames": r[3],
        }
        print(f"  统计: RX={st['rx_frames']}  CRC错={st['crc_errors']}  TX={st['tx_frames']}")
        return st

    def clear_stats(self) -> None:
        self._uart(bytes([CMD_CLR_STATS]), 1)
        print("  统计已清零")

    def phy_reset(self) -> None:
        self._uart(bytes([CMD_PHY_RESET]), 1, 5.0)
        print("  PHY 复位命令已发出")

    # ── 收发帧 ───────────────────────────────────────────
    def send_frame(self, data: bytes) -> None:
        """从网卡发一帧（不含 FCS，网卡硬件会自动补）"""
        if self.iface is None:
            raise RuntimeError('网卡未打开，先 open_iface()')
        from scapy.all import sendp
        sendp(data, iface=self.iface, verbose=0)
        if self.verbose:
            hexdump(data, title=f"已发送 {len(data)} 字节")

    def send_file(self, path: str) -> bytes:
        """从文本文件读帧内容并发出"""
        data = load_frame_file(path)
        hexdump(data, title=f"发送 {len(data)} 字节 ← {os.path.basename(path)}")
        self.send_frame(data)
        return data

    def recv_frame(self, timeout: float = 3.0, ignore: bytes | None = None) -> bytes | None:
        """
        收一帧（抓包方式，最多等 timeout 秒）

        ignore：忽略与它相同的帧（避免抓到本机发出的那帧）
        """
        if self.iface is None:
            raise RuntimeError('网卡未打开，先 open_iface()')
        import threading
        from scapy.all import AsyncSniffer

        got = []
        ev = threading.Event()

        def cb(pkt):
            raw = bytes(pkt)
            if ignore is not None and raw == ignore:
                return
            got.append(raw)
            ev.set()

        sn = AsyncSniffer(iface=self.iface, prn=cb, store=False)
        sn.start()
        try:
            ev.wait(timeout)
        finally:
            sn.stop()
        return got[0] if got else None

    def reflect_test(self, path: str, timeout: float = 3.0) -> bool:
        """
        核心测试：发一帧 → 等板子回 → 校验三条规则

        规则：
          1. 目的 MAC = 原源 MAC，源 MAC = 原目的 MAC
          2. 帧内容最后一个字节 = 原值 + 1
          3. 长度不变

        注意：必须先开抓包再发帧。板子反射只要几百微秒，先发后抓会漏掉。
        """
        import threading
        from scapy.all import AsyncSniffer

        sent = load_frame_file(path)
        hexdump(sent, title=f"→ 发送 {len(sent)} 字节（{os.path.basename(path)}）")

        got = []
        ev = threading.Event()

        def cb(pkt):
            raw = bytes(pkt)
            if raw == sent:          # 忽略本机发出的那帧
                return
            got.append(raw)
            ev.set()

        sn = AsyncSniffer(iface=self.iface, prn=cb, store=False)
        sn.start()
        try:
            time.sleep(0.2)          # 等抓包真正起来
            self.send_frame(sent)
            ev.wait(timeout)
        finally:
            sn.stop()

        recv = got[0] if got else None
        print()
        if recv is None:
            print("✗ 超时：没有收到回环帧")
            print("  检查：网线是否直连、板子是否已烧 eth 比特流、PHY 是否 link")
            return False

        hexdump(recv, title=f"← 收到 {len(recv)} 字节")
        print()

        checks = []
        # 1. 长度
        checks.append(("长度一致", len(recv) == len(sent), f"{len(recv)} vs {len(sent)}"))
        # 2. MAC 互换
        mac_ok = (len(recv) >= 12 and recv[0:6] == sent[6:12] and recv[6:12] == sent[0:6])
        checks.append(("目的/源 MAC 互换", mac_ok,
                       f"dst={mac_str(recv[0:6]) if len(recv)>=6 else '?'} "
                       f"src={mac_str(recv[6:12]) if len(recv)>=12 else '?'}"))
        # 3. 最后字节 +1
        last_ok = len(recv) >= 1 and recv[-1] == ((sent[-1] + 1) & 0xFF)
        checks.append(("帧内容末字节 +1", last_ok,
                       f"0x{recv[-1]:02X} vs 期望 0x{(sent[-1]+1)&0xFF:02X}" if len(recv) else "?"))

        all_ok = True
        for name, ok, detail in checks:
            print(f"  [{'OK ' if ok else 'FAIL'}] {name:<18} {detail}")
            all_ok &= ok

        print()
        print("  结果: " + ("PASS ✓" if all_ok else "FAIL ✗"))
        return all_ok

    # ── 自检 ─────────────────────────────────────────────
    def self_test(self, frame_path: str | None = None) -> bool:
        """完整自检：SMI 读 ID → 统计清零 → 发帧校验回环 → 统计复查"""
        ok = True
        print("\n[1/4] SMI 读 PHY ID（寄存器 2/3）")
        try:
            id1 = self.smi_read(2)
            id2 = self.smi_read(3)
            print(f"    PHY ID = 0x{id1:04X}{id2:04X}  (RTL8211 通常为 0x001CC916)")
        except Exception as exc:
            print(f"    SMI 失败: {exc}")
            ok = False

        print("\n[2/4] 统计清零")
        try:
            self.clear_stats()
        except Exception as exc:
            print(f"    失败: {exc}")
            ok = False

        print("\n[3/4] 帧回环校验")
        path = frame_path or os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                          "..", "frames", "test.txt")
        try:
            ok &= self.reflect_test(path)
        except Exception as exc:
            print(f"    失败: {exc}")
            ok = False

        print("\n[4/4] 统计复查")
        try:
            st = self.stats()
            if st["rx_frames"] < 1 or st["tx_frames"] < 1:
                print("    RX/TX 计数为 0，收发链路可能有问题")
                ok = False
        except Exception as exc:
            print(f"    失败: {exc}")
            ok = False

        print("\n" + "=" * 46)
        print(" 自检结果: " + ("PASS" if ok else "FAIL"))
        print("=" * 46)
        return ok


# ─────────────────────────── 交互模式 ───────────────────────────
_t = EthTest()


def open_iface(name: str | None = None):
    """打开网卡（不传参数则自动挑有线网卡）"""
    return _t.open_iface(name)


def ifaces():
    """列出可用网卡"""
    return _t.ifaces()


def open_serial(port: str = "COM28", baud: int = 115200):
    """打开串口（SMI/统计用）"""
    return _t.open_serial(port, baud)


def close_all():
    _t.close_serial()
    _t.close_iface()


def smi_read(reg: int, phy: int = 1) -> int:
    """读 PHY 寄存器"""
    return _t.smi_read(reg, phy)


def smi_write(reg: int, val: int, phy: int = 1) -> None:
    """写 PHY 寄存器"""
    return _t.smi_write(reg, val, phy)


def stats():
    """读统计"""
    return _t.stats()


def clear_stats():
    return _t.clear_stats()


def send_file(path: str) -> bytes:
    """从文件发一帧"""
    return _t.send_file(path)


def send_hex(s: str) -> None:
    """从十六进制字符串发一帧，如 send_hex("FFFFFFFFFFFF 244BFE069D22 0800 4142")"""
    data = bytes(int(x, 16) for x in s.replace(":", " ").split())
    hexdump(data, title=f"发送 {len(data)} 字节")
    _t.send_frame(data)


def recv(timeout: float = 3.0):
    """收一帧并打印"""
    f = _t.recv_frame(timeout)
    if f is None:
        print("  超时，没收到帧")
    else:
        hexdump(f, title=f"收到 {len(f)} 字节")
    return f


def check(path: str) -> bool:
    """发帧并校验回环（核心测试）"""
    return _t.reflect_test(path)


def self_test() -> bool:
    """完整自检"""
    return _t.self_test()


HELP = """\
──────────────── 以太网测试命令 ────────────────
连接
  ifaces()                    列出网卡
  open_iface()                自动打开有线网卡（或 open_iface("名字")）
  open_serial("COM28")        打开串口（SMI/统计用）
  close_all()                 全部关闭

SMI / 状态
  smi_read(reg, phy=1)        读 PHY 寄存器，如 smi_read(2)
  smi_write(reg, val)         写 PHY 寄存器
  stats()                     读收发统计
  clear_stats()               统计清零
  phy_reset()                 重新初始化 PHY

帧收发
  send_file("frames/test.txt")        从文件发一帧
  send_hex("FFFFFFFFFFFF 244BFE069D22 0800 4142")   直接发
  recv()                              收一帧
  check("frames/test.txt")            ★ 发一帧并校验回环（核心）

整体
  self_test()                 完整自检
  help_eth()                  显示帮助
  exit()                      退出
────────────────────────────────────────────────"""


def help_eth():
    print(HELP)


def interactive(frame_path: str | None = None) -> int:
    import code as _code

    print("=" * 60)
    print(" 以太网帧回环反射测试 —— 交互模式")
    print("=" * 60)
    print("先 open_iface() 打开网卡，open_serial('COM28') 打开串口")
    print("输入 help_eth() 看命令；exit() 退出")
    print()

    try:
        open_iface()
    except Exception as exc:
        print(f"（自动打开网卡失败：{exc}）\n")

    ns = {
        "ifaces": ifaces, "open_iface": open_iface, "open_serial": open_serial,
        "close_all": close_all,
        "smi_read": smi_read, "smi_write": smi_write, "stats": stats,
        "clear_stats": clear_stats, "phy_reset": lambda: _t.phy_reset(),
        "send_file": send_file, "send_hex": send_hex, "recv": recv,
        "check": check, "self_test": self_test, "hexdump": hexdump,
        "help_eth": help_eth, "exit": exit, "quit": exit,
    }
    import sys as _sys
    _sys.ps1 = "eth> "
    _sys.ps2 = "  ...  "
    console = _code.InteractiveConsole(locals=ns)
    try:
        console.interact(banner="", exitmsg="")
    finally:
        _t.close_serial()
    return 0


# ─────────────────────────── 命令行 ───────────────────────────
def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="以太网帧回环反射测试")
    ap.add_argument("--iface", help="网卡名（默认自动挑有线网卡）")
    ap.add_argument("--port", default=None, help="串口号（SMI 用，默认 COM28）")
    ap.add_argument("--frame", help="帧文件路径")
    ap.add_argument("-v", "--verbose", action="store_true")
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("send", help="发一帧")
    sub.add_parser("check", help="发一帧并校验回环")
    sub.add_parser("smi", help="读 PHY ID")
    sub.add_parser("stats", help="读统计")
    sub.add_parser("self-test", help="完整自检")
    args = ap.parse_args(argv)

    if args.cmd is None:
        return interactive(args.frame)

    _t.verbose = args.verbose
    try:
        _t.open_iface(args.iface)
        if args.cmd in ("smi", "stats", "self-test"):
            _t.open_serial(args.port or "COM28")
        if args.cmd == "send":
            if not args.frame:
                print("需要 --frame", file=sys.stderr)
                return 2
            _t.send_file(args.frame)
        elif args.cmd == "check":
            if not args.frame:
                print("需要 --frame", file=sys.stderr)
                return 2
            return 0 if _t.reflect_test(args.frame) else 1
        elif args.cmd == "smi":
            _t.smi_read(2)
            _t.smi_read(3)
        elif args.cmd == "stats":
            _t.stats()
        elif args.cmd == "self-test":
            return 0 if _t.self_test(args.frame) else 1
    except Exception as exc:
        print(f"错误: {exc}", file=sys.stderr)
        return 1
    finally:
        _t.close_serial()
    return 0


if __name__ == "__main__":
    sys.exit(main())
