#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
ddr3_gui.py -- FII-PRX100T DDR3 读写测试上位机（图形化）

依赖：
    pip install pyserial

用法：
    python ddr3_gui.py

协议（串口 115200-8-N-1，多字节字段大端）：
    0x01                          -> 4B 状态 {calib_done, busy, last_pass, 0}
    0x02 ADDR[4] LEN[4]           -> AA  启动测试（地址/长度单位：32 位字）
    0x03                          -> 8B 结果 {err_cnt[4], first_err_addr[4]}
    0x04 ADDR[4]                  -> 4B 读回的字
    0x05 ADDR[4] DATA[4]          -> AA  写 1 个 32 位字
    0x06                          -> AA  清错误
    0xEE 表示 FPGA 忙 / 超时 / 非法命令

说明：
  * ADDR / LEN 的单位是 32 位字（4 字节）。测试引擎内部按 128 位（4 个 32 位字）
    对齐访问，所以起始地址会被向下对齐到 4 的倍数，长度向上取整覆盖。
  * 启动测试后 FPGA 立即返回 AA，测试在后台运行；本工具会自动轮询状态直到
    测试结束，然后自动读取结果。
"""

import sys
import time
import tkinter as tk
from tkinter import ttk, messagebox

try:
    import serial
    from serial.tools import list_ports
except ImportError:
    print("缺少 pyserial，请先执行: pip install pyserial")
    sys.exit(1)

BAUD = 115200
STATUS_POLL_MS = 300

# 板载 DDR3：256 MB，按 32 位字地址空间 = 64 M 字
MEM_WORDS = 64 * 1024 * 1024


def be32(value: int) -> bytes:
    return int(value & 0xFFFFFFFF).to_bytes(4, "big")


def show_addr(value: int) -> str:
    return f"0x{value:08X}"


class Ddr3Gui(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("FII-PRX100T DDR3 读写测试")
        self.geometry("820x640")
        self.resizable(True, True)

        self.ser = None
        self.busy_poll_job = None

        self._build_ui()
        self._refresh_ports()
        self.log("就绪：选择串口后点击“连接”。")
        self.log("提示：上电后 MIG 校准约需几十毫秒，状态里 calib_done=1 才能测试。")

    # ------------------------------------------------------------------ UI --
    def _build_ui(self):
        pad = {"padx": 6, "pady": 3}

        # ---- 连接 --------------------------------------------------------
        frm = ttk.LabelFrame(self, text="串口连接")
        frm.pack(fill="x", **pad)
        ttk.Label(frm, text="端口").pack(side="left")
        self.cmb_port = ttk.Combobox(frm, width=12, state="readonly")
        self.cmb_port.pack(side="left", padx=4)
        ttk.Button(frm, text="刷新", command=self._refresh_ports).pack(side="left", padx=4)
        self.btn_conn = ttk.Button(frm, text="连接", command=self._toggle_connect)
        self.btn_conn.pack(side="left", padx=8)
        self.lbl_conn = ttk.Label(frm, text="未连接", foreground="gray")
        self.lbl_conn.pack(side="left", padx=8)

        # ---- 状态灯 ------------------------------------------------------
        frm = ttk.LabelFrame(self, text="状态（0x01）")
        frm.pack(fill="x", **pad)
        self.lamps = {}
        for key, text in (("calib", "MIG 校准完成"), ("busy", "测试运行中"),
                          ("pass", "上次测试通过")):
            cell = ttk.Frame(frm)
            cell.pack(side="left", padx=14, pady=4)
            cv = tk.Canvas(cell, width=26, height=26, highlightthickness=0)
            cv.pack(side="left")
            oval = cv.create_oval(4, 4, 22, 22, fill="#B0B0B0", outline="#555")
            ttk.Label(cell, text=text).pack(side="left", padx=4)
            self.lamps[key] = (cv, oval, tk.Label(cell, text="?"))
            self.lamps[key][2].pack(side="left", padx=2)

        ttk.Button(frm, text="刷新状态", command=self.poll_status).pack(side="right", padx=8)

        # ---- 测试控制 ----------------------------------------------------
        frm = ttk.LabelFrame(self, text="整段读写测试（0x02 / 0x03）")
        frm.pack(fill="x", **pad)
        ttk.Label(frm, text="起始地址(32 位字，十六进制)").grid(row=0, column=0, sticky="w", **pad)
        self.ent_start = ttk.Entry(frm, width=14)
        self.ent_start.insert(0, "0x00000000")
        self.ent_start.grid(row=0, column=1, **pad)
        ttk.Label(frm, text="长度(32 位字，十六进制)").grid(row=0, column=2, sticky="w", **pad)
        self.ent_len = ttk.Entry(frm, width=14)
        self.ent_len.insert(0, "0x00040000")   # 1 MB / 4 = 256K 字
        self.ent_len.grid(row=0, column=3, **pad)

        self.btn_test = ttk.Button(frm, text="启动测试", command=self.start_test)
        self.btn_test.grid(row=0, column=4, padx=10)
        self.btn_result = ttk.Button(frm, text="读取结果", command=self.read_result)
        self.btn_result.grid(row=0, column=5, padx=6)
        self.btn_clr = ttk.Button(frm, text="清错误", command=self.clear_errors)
        self.btn_clr.grid(row=0, column=6, padx=6)

        self.pbar = ttk.Progressbar(frm, mode="determinate", maximum=100, length=180)
        self.pbar.grid(row=1, column=0, columnspan=5, sticky="we", **pad)

        # ---- 结果 --------------------------------------------------------
        frm = ttk.LabelFrame(self, text="测试结果（0x03）")
        frm.pack(fill="x", **pad)
        self.lbl_err = tk.Label(frm, text="错误数: -", font=("Consolas", 14))
        self.lbl_err.pack(side="left", padx=16, pady=6)
        self.lbl_first = tk.Label(frm, text="首错地址: -", font=("Consolas", 14))
        self.lbl_first.pack(side="left", padx=16)
        self.lbl_verdict = tk.Label(frm, text="", font=("Microsoft YaHei", 16, "bold"))
        self.lbl_verdict.pack(side="right", padx=16)

        # ---- 单字读写 ----------------------------------------------------
        frm = ttk.LabelFrame(self, text="单字读写（0x04 / 0x05）")
        frm.pack(fill="x", **pad)
        ttk.Label(frm, text="地址(32 位字)").grid(row=0, column=0, sticky="w", **pad)
        self.ent_rd_addr = ttk.Entry(frm, width=14)
        self.ent_rd_addr.insert(0, "0x00000000")
        self.ent_rd_addr.grid(row=0, column=1, **pad)
        ttk.Button(frm, text="读 1 字", command=self.read_word).grid(row=0, column=2, padx=6)
        ttk.Label(frm, text="数据(十六进制)").grid(row=0, column=3, sticky="w", **pad)
        self.ent_wr_data = ttk.Entry(frm, width=14)
        self.ent_wr_data.insert(0, "0xDEADBEEF")
        self.ent_wr_data.grid(row=0, column=4, **pad)
        ttk.Button(frm, text="写 1 字", command=self.write_word).grid(row=0, column=5, padx=6)

        # ---- 日志 --------------------------------------------------------
        frm = ttk.LabelFrame(self, text="日志")
        frm.pack(fill="both", expand=True, **pad)
        self.txt = tk.Text(frm, height=10, font=("Consolas", 10), state="disabled")
        self.txt.pack(side="left", fill="both", expand=True)
        sb = ttk.Scrollbar(frm, command=self.txt.yview)
        sb.pack(side="right", fill="y")
        self.txt.configure(yscrollcommand=sb.set)

    # ------------------------------------------------------------- helpers --
    def log(self, text: str):
        ts = time.strftime("%H:%M:%S")
        self.txt.configure(state="normal")
        self.txt.insert("end", f"[{ts}] {text}\n")
        self.txt.see("end")
        self.txt.configure(state="disabled")

    def _refresh_ports(self):
        ports = [p.device for p in list_ports.comports()]
        self.cmb_port["values"] = ports
        if ports and not self.cmb_port.get():
            self.cmb_port.current(0)

    def _toggle_connect(self):
        if self.ser and self.ser.is_open:
            self._disconnect()
        else:
            self._connect()

    def _connect(self):
        port = self.cmb_port.get().strip()
        if not port:
            messagebox.showwarning("提示", "没有可用串口，请插入 USB 线后点“刷新”。")
            return
        try:
            self.ser = serial.Serial(port, BAUD, timeout=1.0, write_timeout=1.5)
        except Exception as exc:
            self.ser = None
            messagebox.showerror("串口打开失败", str(exc))
            return
        time.sleep(0.1)
        self.ser.reset_input_buffer()
        self.lbl_conn.configure(text=f"已连接 {port}", foreground="green")
        self.btn_conn.configure(text="断开")
        self.log(f"已连接 {port} @ {BAUD}")
        self.poll_status()

    def _disconnect(self):
        if self.busy_poll_job:
            self.after_cancel(self.busy_poll_job)
            self.busy_poll_job = None
        if self.ser:
            try:
                self.ser.close()
            except Exception:
                pass
        self.ser = None
        self.lbl_conn.configure(text="未连接", foreground="gray")
        self.btn_conn.configure(text="连接")
        for key in self.lamps:
            self._set_lamp(key, None)
        self.log("串口已断开")

    def _require_serial(self) -> bool:
        if not self.ser or not self.ser.is_open:
            messagebox.showwarning("提示", "请先连接串口。")
            return False
        return True

    def _xfer(self, req: bytes, resp_len: int) -> bytes:
        """发请求，收固定长度应答，任何异常返回 b''。"""
        self.ser.reset_input_buffer()
        self.ser.write(req)
        data = b""
        deadline = time.time() + 3.0
        while len(data) < resp_len and time.time() < deadline:
            chunk = self.ser.read(resp_len - len(data))
            if chunk:
                data += chunk
            else:
                break
        return data

    def _tx_hex(self, data: bytes) -> str:
        return " ".join(f"{b:02X}" for b in data)

    def _set_lamp(self, key: str, value):
        cv, oval, lbl = self.lamps[key]
        if value is None:
            cv.itemconfigure(oval, fill="#B0B0B0")
            lbl.configure(text="?")
        elif value:
            cv.itemconfigure(oval, fill="#3CB371")
            lbl.configure(text="1")
        else:
            cv.itemconfigure(oval, fill="#E07050")
            lbl.configure(text="0")

    # -------------------------------------------------------------- status --
    def poll_status(self):
        if not self._require_serial():
            return
        data = self._xfer(b"\x01", 4)
        if len(data) != 4:
            self.log("状态读取失败（无应答）")
            return
        calib, busy, last_pass, _ = data
        self._set_lamp("calib", bool(calib & 1))
        self._set_lamp("busy", bool(busy & 1))
        self._set_lamp("pass", bool(last_pass & 1))
        self.log(f"状态: calib_done={calib & 1} busy={busy & 1} last_pass={last_pass & 1}")
        return bool(busy & 1)

    # --------------------------------------------------------------- test ---
    def start_test(self):
        if not self._require_serial():
            return
        try:
            addr = int(self.ent_start.get(), 0)
            length = int(self.ent_len.get(), 0)
        except ValueError:
            messagebox.showerror("参数错误", "地址/长度必须是数字（支持 0x…）")
            return
        if length <= 0:
            messagebox.showerror("参数错误", "长度必须大于 0")
            return
        if addr < 0 or addr + length > MEM_WORDS:
            messagebox.showerror(
                "参数错误",
                f"地址范围越界：0x{addr:X} + 0x{length:X} 超过 256 MB（64 M 个 32 位字）")
            return

        data = self._xfer(b"\x02" + be32(addr) + be32(length), 1)
        if data == b"\xAA":
            self.log(f"启动测试: addr=0x{addr:08X} len=0x{length:08X} "
                     f"（约 {length * 4 / 1024 / 1024:.2f} MB）")
            self.pbar.configure(value=0)
            self._poll_busy()
        elif data == b"\xEE":
            self.log("启动被拒绝：FPGA 忙（0xEE）")
            messagebox.showwarning("FPGA 忙", "上一次测试还没结束。")
        else:
            self.log("启动无应答/应答错误")

    def _poll_busy(self):
        busy = self.poll_status()
        if busy is None:
            self.log("状态轮询中断")
            return
        if busy:
            val = (self.pbar["value"] + 8) % 100
            self.pbar.configure(value=val)
            self.busy_poll_job = self.after(STATUS_POLL_MS, self._poll_busy)
        else:
            self.pbar.configure(value=100)
            self.log("测试结束，自动读取结果 …")
            self.after(100, self.read_result)

    def read_result(self):
        if not self._require_serial():
            return
        data = self._xfer(b"\x03", 8)
        if len(data) != 8:
            self.log("结果读取失败（无应答）")
            return
        err = int.from_bytes(data[0:4], "big")
        first = int.from_bytes(data[4:8], "big")
        self.lbl_err.configure(text=f"错误数: {err} (0x{err:08X})")
        self.lbl_first.configure(text=f"首错地址: {show_addr(first)}")
        if err == 0:
            self.lbl_verdict.configure(text="PASS", foreground="green")
            self.log("结果: PASS，未发现错误")
        else:
            self.lbl_verdict.configure(text="FAIL", foreground="red")
            self.log(f"结果: FAIL，错误数 {err}，首错地址 {show_addr(first)}")

    def clear_errors(self):
        if not self._require_serial():
            return
        data = self._xfer(b"\x06", 1)
        if data == b"\xAA":
            self.lbl_err.configure(text="错误数: 0")
            self.lbl_first.configure(text="首错地址: -")
            self.lbl_verdict.configure(text="")
            self.log("已清错误计数")
        else:
            self.log("清错误失败（FPGA 忙或超时）")

    # ---------------------------------------------------------- single word --
    def read_word(self):
        if not self._require_serial():
            return
        try:
            addr = int(self.ent_rd_addr.get(), 0)
        except ValueError:
            messagebox.showerror("参数错误", "地址必须是数字（支持 0x…）")
            return
        data = self._xfer(b"\x04" + be32(addr), 4)
        if len(data) == 4:
            val = int.from_bytes(data, "big")
            self.log(f"读 {show_addr(addr)} = 0x{val:08X}")
            return val
        if data == b"\xEE":
            self.log("读被拒绝：FPGA 忙（0xEE）")
        else:
            self.log("读失败（无应答）")
        return None

    def write_word(self):
        if not self._require_serial():
            return
        try:
            addr = int(self.ent_rd_addr.get(), 0)
            val = int(self.ent_wr_data.get(), 0)
        except ValueError:
            messagebox.showerror("参数错误", "地址/数据必须是数字（支持 0x…）")
            return
        data = self._xfer(b"\x05" + be32(addr) + be32(val), 1)
        if data == b"\xAA":
            self.log(f"写 {show_addr(addr)} <= 0x{val & 0xFFFFFFFF:08X}")
            # 立即读回验证
            self.after(20, self.read_word)
        elif data == b"\xEE":
            self.log("写被拒绝：FPGA 忙（0xEE）")
        else:
            self.log("写失败（无应答）")


def main():
    app = Ddr3Gui()
    app.mainloop()


if __name__ == "__main__":
    main()
