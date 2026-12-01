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
CMD_GET_SPEED    = 0x15   # 读速率设置（EEPROM[0]）
CMD_SET_SPEED    = 0x16   # 写速率设置
CMD_EEPROM_READ  = 0x17   # 读 EEPROM 任意字节
CMD_EEPROM_WRITE = 0x18   # 写 EEPROM 任意字节
CMD_LINK_STATUS  = 0x19   # 读链路状态
CMD_DIAG         = 0x1A   # 诊断计数器（phy_clk 频率 + RX 字节数）
ACK           = 0xAA

SPEED_100M = 0            # EEPROM[0] = 0x00
SPEED_1G   = 1            # EEPROM[0] = 0x01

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

    # ── 速率 / EEPROM ────────────────────────────────────
    @staticmethod
    def speed_name(v: int) -> str:
        return "1000M" if v == SPEED_1G else "100M"

    def get_speed(self) -> int:
        """读当前速率设置（0=100M, 1=1000M）"""
        v = self._uart(bytes([CMD_GET_SPEED]), 1)[0]
        print(f"  速率设置 = {self.speed_name(v)}   (EEPROM[0] = 0x{v:02X})")
        return v

    def set_speed(self, speed) -> int:
        """
        设速率并写入 EEPROM[0]（掉电保存），随后板子重新初始化 PHY

        speed: 1000/'1g'/1  → 1000M
               100/'100m'/0 → 100M
        """
        if isinstance(speed, str):
            s = speed.strip().lower()
            val = SPEED_1G if s in ("1000", "1000m", "1g", "gigabit", "1") else SPEED_100M
        else:
            val = SPEED_1G if int(speed) >= 1000 else SPEED_100M
        r = self._uart(bytes([CMD_SET_SPEED, val]), 1, 10.0)
        if r[0] != ACK:
            raise RuntimeError(f"设置速率失败 ACK=0x{r[0]:02X}")
        print(f"  已设为 {self.speed_name(val)}，写入 EEPROM 并重新初始化 PHY")
        print("  （链路会断开重连，等 5~10 秒后网卡速率才会变）")
        return val

    def eeprom_read(self, addr: int) -> int:
        """读 EEPROM 任意字节"""
        v = self._uart(bytes([CMD_EEPROM_READ, addr & 0xFF]), 1)[0]
        print(f"  EEPROM[0x{addr:02X}] = 0x{v:02X}")
        return v

    def eeprom_write(self, addr: int, val: int) -> None:
        """写 EEPROM 任意字节（AT24C02，掉电保存）"""
        r = self._uart(bytes([CMD_EEPROM_WRITE, addr & 0xFF, val & 0xFF]), 1, 10.0)
        if r[0] != ACK:
            raise RuntimeError(f"EEPROM 写失败 ACK=0x{r[0]:02X}")
        print(f"  EEPROM[0x{addr:02X}] <- 0x{val & 0xFF:02X}  OK")

    def link_status(self) -> dict:
        """读链路状态（速率/链路/双工）"""
        r = self._uart(bytes([CMD_LINK_STATUS]), 3)
        st = {
            "speed": "1000M" if (r[0] & 0x02) else "100M",
            "link_up": bool(r[1] & 1),
            "full_duplex": bool(r[2] & 1),
        }
        print(f"  链路: {st['speed']}  {'UP' if st['link_up'] else 'DOWN'}  "
              f"{'全双工' if st['full_duplex'] else '半双工'}")
        return st

    def diag(self) -> dict:
        """
        读诊断计数器（1G 排查用）

        phy_freq_1ms: 最近 1ms 内 phy_clk 的周期数
                      100M 时应 ≈25000（25MHz）；1G 时应 ≈125000（125MHz）
        rx_byte_cnt : 累计收到的有效字节数（0 = 根本没有数据进来）
        """
        r = self._uart(bytes([CMD_DIAG]), 8, timeout=3.0)
        phy_freq = int.from_bytes(r[0:4], "big")
        byte_cnt = int.from_bytes(r[4:8], "big")
        mhz = phy_freq / 1000.0

        # 按当前配置的速率判断是否正常
        try:
            spd = self._uart(bytes([CMD_GET_SPEED]), 1)[0]
            expect = 125000 if spd == SPEED_1G else 25000
            expect_name = "125MHz(1G)" if spd == SPEED_1G else "25MHz(100M)"
        except Exception:
            expect, expect_name = None, "?"

        print(f"  phy_clk : {phy_freq} 周期/ms  →  约 {mhz:.1f} MHz")
        if phy_freq == 0:
            print("            ⚠ phy_clk 完全没动 → 时钟或 BUFGMUX 有问题")
        elif expect is not None and abs(phy_freq - expect) <= expect // 10:
            print(f"            ✅ 与当前配置吻合（{expect_name}）")
        elif expect is not None:
            print(f"            ❌ 与当前配置不符（期望 {expect_name} → ≈{expect}）")
        else:
            print("            （未能读取速率设置，无法判断）")
        print(f"  RX 字节 : {byte_cnt}  ('0' 表示 RGMII 侧一个字节都没收到)")
        return {"phy_freq_1ms": phy_freq, "rx_byte_cnt": byte_cnt, "phy_mhz": mhz}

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
            if raw == sent:                      # 忽略本机发出的那帧
                return
            # 只接受"我们这一帧的反射"：
            #   ① 目的 MAC = 我们发出的源 MAC（MAC 已互换）
            #   ② 长度一致
            #   ③ 第 12 字节起到倒数第 2 字节完全相同（只有最后一个字节会 +1）
            # 直连链路上 Windows 会周期性发组播，它们的反射也会"dst=本机"，
            # 所以必须用③把它们排除掉。
            if len(raw) != len(sent) or len(raw) < 14:
                return
            if raw[0:6] != sent[6:12]:
                return
            if raw[12:len(sent) - 1] != sent[12:len(sent) - 1]:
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

    def test_speeds(self, frame_path: str, wait_s: float = 9.0) -> bool:
        """
        依次测 100M 和 1000M 两档速率（会写 EEPROM），最后恢复原来的设置

        流程：读原设置 → 设 100M → 等链路 → 反射校验
                            → 设 1000M → 等链路 → 反射校验
                            → 恢复原设置
        """
        import time as _t
        original = self.get_speed()
        results = {}

        for label, val in (("100M", SPEED_100M), ("1000M", SPEED_1G)):
            print(f"\n{'='*52}")
            print(f" 测试 {label}")
            print(f"{'='*52}")
            self.set_speed(val)
            print(f"  等链路重新协商（{wait_s:.0f} 秒）...")
            _t.sleep(wait_s)

            ok = False
            for attempt in (1, 2):
                try:
                    print(f"  第 {attempt} 次尝试反射校验")
                    ok = self.reflect_test(frame_path, timeout=3.0)
                    if ok:
                        break
                except Exception as exc:
                    print(f"    失败: {exc}")
                if attempt == 1:
                    print("  再等 5 秒重试...")
                    _t.sleep(5.0)
            results[label] = ok

        print(f"\n恢复原设置: {self.speed_name(original)}")
        self.set_speed(original)

        print("\n" + "=" * 52)
        print(" 双速率测试结果")
        print("=" * 52)
        for label, ok in results.items():
            print(f"  {label:<6} {'PASS ✓' if ok else 'FAIL ✗'}")
        all_ok = all(results.values())
        print(f"\n  总结: {'PASS' if all_ok else 'FAIL'}")
        print("=" * 52)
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


def get_speed():
    """读当前速率设置（0=100M, 1=1000M）"""
    return _t.get_speed()


def set_speed(speed):
    """设置速率并写入 EEPROM（掉电保存）：set_speed(1000) 或 set_speed(100)"""
    return _t.set_speed(speed)


def eeprom_read(addr: int):
    """读 EEPROM 任意字节"""
    return _t.eeprom_read(addr)


def eeprom_write(addr: int, val: int):
    """写 EEPROM 任意字节"""
    return _t.eeprom_write(addr, val)


def link_status():
    """读链路状态（速率/链路/双工）"""
    return _t.link_status()


def diag():
    """读诊断计数器（phy_clk 实际频率 / RX 字节数），1G 排查用"""
    return _t.diag()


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


def test_speeds(path: str = "../frames/test60.txt") -> bool:
    """双速率测试：100M 和 1000M 各测一遍（会改 EEPROM，最后恢复原设置）"""
    return _t.test_speeds(path)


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

速率 / EEPROM
  get_speed()                 读当前速率设置（EEPROM[0]）
  set_speed(1000)             设为 1000M 并写 EEPROM（掉电保存）
  set_speed(100)              设为 100M 并写 EEPROM
  link_status()               读链路状态（速率/UP/双工）
  diag()                      诊断：phy_clk 实际频率 + RX 字节数（1G 排查）
  eeprom_read(addr)           读 EEPROM 任意字节
  eeprom_write(addr, val)     写 EEPROM 任意字节

帧收发
  send_file("frames/test.txt")        从文件发一帧
  send_hex("FFFFFFFFFFFF 244BFE069D22 0800 4142")   直接发
  recv()                              收一帧
  check("frames/test.txt")            ★ 发一帧并校验回环（核心）

整体
  self_test()                 完整自检（当前速率）
  test_speeds()               双速率测试：100M + 1000M 各测一遍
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
        "get_speed": get_speed, "set_speed": set_speed, "link_status": link_status,
        "diag": diag,
        "eeprom_read": eeprom_read, "eeprom_write": eeprom_write,
        "send_file": send_file, "send_hex": send_hex, "recv": recv,
        "check": check, "self_test": self_test, "hexdump": hexdump,
        "test_speeds": test_speeds,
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
