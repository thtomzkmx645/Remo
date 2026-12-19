"""托盘图标和配对窗口。tkinter 在主线程，托盘图标在自己的线程，之间用队列传话。"""

from __future__ import annotations

import ctypes
import logging
import os
import queue
import threading
import tkinter as tk
from ctypes import wintypes
from tkinter import messagebox

log = logging.getLogger("remo.ui")
APP_DIR = os.path.dirname(os.path.abspath(__file__))

BG = "#F2F2F7"
CARD = "#FFFFFF"
INK = "#1C1C1E"
SUB = "#6E6E73"
ACCENT = "#0A84FF"
GREEN = "#34C759"


class UI:
    def __init__(self, server, cfg, show_event: str, pairing_url, describe) -> None:
        self.server = server
        self.cfg = cfg
        self.pairing_url = pairing_url
        self.describe = describe  # () ->（电脑名，局域网地址）
        self.q: queue.Queue = queue.Queue()
        self.root = tk.Tk()
        self.root.withdraw()
        self.root.title("Remo")
        try:
            self.icon_img = tk.PhotoImage(file=os.path.join(APP_DIR, "remo.png"))
            self.root.iconphoto(True, self.icon_img.subsample(max(1, self.icon_img.width() // 64)))
        except tk.TclError:
            self.icon_img = None
        self.scale = self.root.winfo_fpixels("1i") / 96
        self.font = "Microsoft YaHei UI"
        self.win: tk.Toplevel | None = None
        self.devices: list[str] = []
        self.tray = None
        server.on_devices = lambda devices, new: self.q.put(("devices", devices, new))
        self._watch_show_event(show_event)
        self._start_tray()
        self.root.after(150, self._poll)

    # ---------- 线程间传话

    def _poll(self) -> None:
        try:
            while True:
                item = self.q.get_nowait()
                kind = item[0]
                if kind == "show":
                    self.show_pairing()
                elif kind == "devices":
                    self._devices_changed(item[1], item[2])
                elif kind == "quit":
                    self.quit()
                    return
        except queue.Empty:
            pass
        self.root.after(150, self._poll)

    def _watch_show_event(self, name: str) -> None:
        """再运行一次 Remo（开始菜单里点）时，那边会触发这个事件：打开配对窗口"""
        k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        k32.CreateEventW.restype = wintypes.HANDLE
        h = k32.CreateEventW(None, False, False, name)
        if not h:
            return

        def wait():
            while True:
                if k32.WaitForSingleObject(wintypes.HANDLE(h), 0xFFFFFFFF) == 0:
                    self.q.put(("show",))

        threading.Thread(target=wait, name="show-event", daemon=True).start()

    # ---------- 托盘

    def _start_tray(self) -> None:
        try:
            import pystray
            from PIL import Image
        except ImportError:
            log.warning("没装 pystray / Pillow，不显示托盘图标")
            return
        try:
            image = Image.open(os.path.join(APP_DIR, "remo.png"))
        except OSError:
            image = Image.new("RGBA", (64, 64), ACCENT)

        def status(_item):
            return ("已连接：" + "、".join(self.devices)) if self.devices else "没有手机连着"

        menu = pystray.Menu(
            pystray.MenuItem("配对手机…", lambda: self.q.put(("show",)), default=True),
            pystray.MenuItem(status, None, enabled=False),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("退出 Remo", lambda: self.q.put(("quit",))),
        )
        self.tray = pystray.Icon("Remo", image, "Remo", menu)
        threading.Thread(target=self.tray.run, name="tray", daemon=True).start()

    # ---------- 配对窗口

    def show_pairing(self) -> None:
        if self.win and self.win.winfo_exists():
            self._refresh()
            self.win.deiconify()
            self.win.lift()
            self.win.focus_force()
            return
        s = self.scale
        w = tk.Toplevel(self.root, bg=BG)
        w.title("Remo · 配对手机")
        w.resizable(False, False)
        w.protocol("WM_DELETE_WINDOW", w.withdraw)
        self.win = w
        pad = int(24 * s)

        tk.Label(w, text="用 iPhone 上的 Remo 扫一扫", font=(self.font, 15, "bold"), bg=BG, fg=INK).pack(
            padx=pad, pady=(pad, int(4 * s)))
        tk.Label(w, text="打开 Remo →「添加电脑」→ 扫这个二维码，也可以直接用相机扫",
                 font=(self.font, 9), bg=BG, fg=SUB).pack(padx=pad)

        card = tk.Frame(w, bg=CARD, highlightthickness=0)
        card.pack(padx=pad, pady=int(16 * s))
        self.qr_label = tk.Label(card, bg=CARD, bd=0)
        self.qr_label.pack(padx=int(16 * s), pady=int(16 * s))

        self.name_label = tk.Label(w, font=(self.font, 11, "bold"), bg=BG, fg=INK)
        self.name_label.pack()
        self.addr_label = tk.Label(w, font=(self.font, 9), bg=BG, fg=SUB)
        self.addr_label.pack(pady=(int(2 * s), 0))
        self.status_label = tk.Label(w, font=(self.font, 10), bg=BG)
        self.status_label.pack(pady=(int(12 * s), 0))

        row = tk.Frame(w, bg=BG)
        row.pack(pady=(int(16 * s), pad))
        tk.Button(row, text="重新生成配对码", font=(self.font, 9), relief="flat", bg="#E5E5EA", fg=INK,
                  activebackground="#D1D1D6", padx=int(12 * s), pady=int(4 * s), bd=0,
                  command=self._reset).pack(side="left", padx=int(6 * s))
        tk.Button(row, text="完成", font=(self.font, 9, "bold"), relief="flat", bg=ACCENT, fg="white",
                  activebackground="#0060DF", activeforeground="white", padx=int(18 * s), pady=int(4 * s), bd=0,
                  command=w.withdraw).pack(side="left", padx=int(6 * s))
        self._refresh()
        w.update_idletasks()
        x = (w.winfo_screenwidth() - w.winfo_reqwidth()) // 2
        y = (w.winfo_screenheight() - w.winfo_reqheight()) // 3
        w.geometry(f"+{x}+{y}")
        w.lift()
        w.attributes("-topmost", True)
        w.after(300, lambda: w.attributes("-topmost", False))
        w.focus_force()

    def _refresh(self) -> None:
        if not self.win:
            return
        url = self.pairing_url()
        self.qr_image = _qr_photo(url, int(6 * self.scale))
        self.qr_label.configure(image=self.qr_image)
        name, ip = self.describe()
        self.name_label.configure(text=name)
        ip = ip or "没有网络"
        self.addr_label.configure(text=f"{ip} · 端口 {self.server.port or '…'}")
        if self.devices:
            self.status_label.configure(text="已连接：" + "、".join(self.devices), fg=GREEN)
        else:
            self.status_label.configure(text="等手机连上…（手机和电脑要在同一个局域网）", fg=SUB)

    def _reset(self) -> None:
        if not messagebox.askyesno("重新生成配对码", "之前配对过的手机都要重新扫码才能连上。确定吗？", parent=self.win):
            return
        self.server.reset_pairing()
        self._refresh()

    def _devices_changed(self, devices: list[str], new: str | None) -> None:
        self.devices = devices
        if self.tray:
            try:
                self.tray.update_menu()
            except Exception:
                pass
        if self.win and self.win.winfo_exists() and self.win.state() != "withdrawn":
            self._refresh()
            if new:
                # 刚配好：给用户看一眼「已连接」，然后自己关掉
                self.win.after(2500, self.win.withdraw)

    def quit(self) -> None:
        if self.tray:
            try:
                self.tray.stop()
            except Exception:
                pass
        self.root.destroy()

    def run(self, show_pairing: bool) -> None:
        if show_pairing:
            self.root.after(300, self.show_pairing)
        self.root.mainloop()


def _qr_photo(text: str, box: int) -> tk.PhotoImage:
    import qrcode
    qr = qrcode.QRCode(border=0, error_correction=qrcode.constants.ERROR_CORRECT_M)
    qr.add_data(text)
    qr.make(fit=True)
    m = qr.get_matrix()
    n = len(m)
    img = tk.PhotoImage(width=n * box, height=n * box)
    rows = []
    for r in m:
        row = "{" + " ".join(("#000000" if v else "#ffffff") for v in r for _ in range(box)) + "}"
        rows.extend([row] * box)
    img.put(" ".join(rows))
    return img


def run(server, cfg, show_pairing: bool, show_event: str, pairing_url, describe) -> None:
    UI(server, cfg, show_event, pairing_url, describe).run(show_pairing)
