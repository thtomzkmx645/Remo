"""输入自检：开一个自己的测试窗口，只在这个窗口里打字、点击、滚动，最后把鼠标放回原处、关掉窗口。
结果写到 %LOCALAPPDATA%\\Remo\\selftest.json。必须在登录的桌面里运行（计划任务启动），SSH 里看不到桌面。
"""

import ctypes
import json
import os
import sys
import threading
import time
import tkinter as tk
import traceback

APP_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, APP_DIR)
ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))

import winapps  # noqa: E402
import winput  # noqa: E402

OUT = os.path.join(os.environ["LOCALAPPDATA"], "Remo", "selftest.json")
res: dict = {}
inj = winput.Injector()
inj.defer = lambda delay, fn: threading.Timer(delay, fn).start()

root = tk.Tk()
root.title("Remo 自检（几秒后自动关闭）")
root.geometry("560x300+200+200")
txt = tk.Text(root, font=("Microsoft YaHei UI", 12), undo=False)
txt.pack(fill="both", expand=True)
keylog: list[str] = []
txt.bind("<KeyPress>", lambda e: keylog.append(f"↓{e.keysym}/{e.state:#x}"), add="+")
txt.bind("<KeyRelease>", lambda e: keylog.append(f"↑{e.keysym}"), add="+")
start_cursor = winput._cursor()


def text() -> str:
    return txt.get("1.0", "end-1c")


def tests() -> None:
    try:
        time.sleep(1.0)
        hwnd = int(root.wm_frame(), 16)
        res["切到前台"] = winapps.bring_to_front(hwnd)
        time.sleep(0.3)

        # 指针：绝对定位准不准、相对移动按缩放换算
        x = txt.winfo_rootx() + txt.winfo_width() // 2
        y = txt.winfo_rooty() + txt.winfo_height() // 2
        inj._move_to(x, y)
        time.sleep(0.05)
        res["定位"] = {"目标": [x, y], "实际": list(winput._cursor())}
        scale = inj._scale_at(x, y)
        inj._pos = None
        inj.move(10, 5)
        time.sleep(0.05)
        cx, cy = winput._cursor()
        res["相对移动"] = {"缩放": scale, "期望": [round(10 * scale), round(5 * scale)], "实际": [cx - x, cy - y]}

        # 点一下文本框拿到焦点
        inj.click("left", 1)
        time.sleep(0.2)
        res["焦点在文本框"] = str(root.focus_get()) == str(txt)

        inj.text("Remo 测试 ✓ 😀", False)
        time.sleep(0.3)
        res["打中文和表情"] = text()

        inj.key("a", ["ctrl"])
        time.sleep(0.05)
        inj.key("delete", [])
        time.sleep(0.2)
        res["Ctrl+A 再删除后剩下"] = text()

        inj.text("abc\ndef", False)
        time.sleep(0.3)
        res["换行（Shift+回车）"] = text()

        ime = winput._ime_window()
        res["输入法"] = {"窗口": bool(ime), "开着": ime and winput._ime_msg(ime, winput.IMC_GETOPENSTATUS),
                      "转换模式": ime and winput._ime_msg(ime, winput.IMC_GETCONVERSIONMODE)}
        keylog.clear()
        inj.key("left", ["ctrl", "shift"])
        time.sleep(0.15)
        res["按键记录 Ctrl+Shift+←"] = " ".join(keylog)
        keylog.clear()
        inj.key("X", [])
        time.sleep(0.2)
        res["按键记录 X"] = " ".join(keylog)
        keylog.clear()
        GetKeyState = ctypes.windll.user32.GetAsyncKeyState
        res["此刻按着的键"] = [hex(v) for v in (0x10, 0x11, 0x12, 0xA0, 0xA1, 0xA2, 0xA3, 0x5B) if GetKeyState(v) & 0x8000]
        res["Ctrl+Shift+← 选词再打大写 X"] = text()

        inj.key_hold(("shift", ()), True)
        inj.key("y", [])
        inj.key_hold(("shift", ()), False)
        time.sleep(0.2)
        res["按住 Shift 打 y"] = text()
        res["按键记录 Shift+y"] = " ".join(keylog)
        time.sleep(0.8)
        res["输入法 0.8 秒后的转换模式"] = ime and winput._ime_msg(ime, winput.IMC_GETCONVERSIONMODE)

        txt.delete("1.0", "end")
        txt.insert("1.0", "\n".join(f"第 {i} 行" for i in range(300)))
        txt.see("1.0")
        time.sleep(0.2)
        before = txt.yview()[0]
        for _ in range(10):
            inj.scroll(0, -40, "changed")  # 内容向上走 = 往下看
            time.sleep(0.016)
        time.sleep(0.3)
        res["滚动"] = {"之前": round(before, 3), "之后": round(txt.yview()[0], 3)}
    except Exception:
        res["出错"] = traceback.format_exc()
    finally:
        winput._send(winput._mouse(0))  # 空事件
        ctypes.windll.user32.SetCursorPos(*start_cursor)
        res["鼠标已放回"] = list(winput._cursor()) == list(start_cursor)
        with open(OUT, "w", encoding="utf-8") as f:
            json.dump(res, f, ensure_ascii=False, indent=1)
        root.after(0, root.destroy)


threading.Thread(target=tests, daemon=True).start()
root.after(20000, root.destroy)
root.mainloop()
