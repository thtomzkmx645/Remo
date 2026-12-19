"""把手机发来的指针 / 滚动 / 按键 / 文字变成 Windows 的输入事件（SendInput）。

所有方法只在输入线程上调用（见 remo_win.py 的 InputWorker），按收到的顺序执行。

和 Mac 版的区别：
- 组合键在手机上已经翻译成 Windows 的说法（cmd = Win 键，ctrl = Ctrl，opt = Alt），这里照着按。
- 指针用绝对坐标定位（不受 Windows 的指针速度和「提高指针精确度」影响），单位换算成物理像素。
- 滚动换算成滚轮刻度（120 = 一格），支持小于一格的高精度滚动。
"""

from __future__ import annotations

import ctypes
import logging
import time
from ctypes import wintypes

log = logging.getLogger("remo.input")

user32 = ctypes.WinDLL("user32", use_last_error=True)
shcore = ctypes.WinDLL("shcore")

ULONG_PTR = ctypes.c_size_t
# 标在每个注入事件上，方便以后区分哪些输入是 Remo 发的
EXTRA = 0x52454D4F  # "REMO"


class MOUSEINPUT(ctypes.Structure):
    _fields_ = [("dx", wintypes.LONG), ("dy", wintypes.LONG), ("mouseData", wintypes.DWORD),
                ("dwFlags", wintypes.DWORD), ("time", wintypes.DWORD), ("dwExtraInfo", ULONG_PTR)]


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [("wVk", wintypes.WORD), ("wScan", wintypes.WORD), ("dwFlags", wintypes.DWORD),
                ("time", wintypes.DWORD), ("dwExtraInfo", ULONG_PTR)]


class HARDWAREINPUT(ctypes.Structure):
    _fields_ = [("uMsg", wintypes.DWORD), ("wParamL", wintypes.WORD), ("wParamH", wintypes.WORD)]


class _INPUTUNION(ctypes.Union):
    _fields_ = [("mi", MOUSEINPUT), ("ki", KEYBDINPUT), ("hi", HARDWAREINPUT)]


class INPUT(ctypes.Structure):
    _anonymous_ = ("u",)
    _fields_ = [("type", wintypes.DWORD), ("u", _INPUTUNION)]


class MONITORINFO(ctypes.Structure):
    _fields_ = [("cbSize", wintypes.DWORD), ("rcMonitor", wintypes.RECT),
                ("rcWork", wintypes.RECT), ("dwFlags", wintypes.DWORD)]


user32.SendInput.argtypes = [wintypes.UINT, ctypes.POINTER(INPUT), ctypes.c_int]
user32.SendInput.restype = wintypes.UINT
user32.GetCursorPos.argtypes = [ctypes.POINTER(wintypes.POINT)]
user32.SetCursorPos.argtypes = [ctypes.c_int, ctypes.c_int]
user32.MonitorFromPoint.argtypes = [wintypes.POINT, wintypes.DWORD]
user32.MonitorFromPoint.restype = wintypes.HMONITOR
user32.GetMonitorInfoW.argtypes = [wintypes.HMONITOR, ctypes.POINTER(MONITORINFO)]
user32.MapVirtualKeyW.argtypes = [wintypes.UINT, wintypes.UINT]
user32.MapVirtualKeyW.restype = wintypes.UINT
user32.VkKeyScanW.argtypes = [wintypes.WCHAR]
user32.VkKeyScanW.restype = ctypes.c_short
user32.GetSystemMetrics.argtypes = [ctypes.c_int]
shcore.GetDpiForMonitor.argtypes = [wintypes.HMONITOR, ctypes.c_int,
                                    ctypes.POINTER(wintypes.UINT), ctypes.POINTER(wintypes.UINT)]

INPUT_MOUSE, INPUT_KEYBOARD = 0, 1
MOUSEEVENTF_MOVE = 0x0001
MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP = 0x0002, 0x0004
MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP = 0x0008, 0x0010
MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP = 0x0020, 0x0040
MOUSEEVENTF_WHEEL, MOUSEEVENTF_HWHEEL = 0x0800, 0x1000
MOUSEEVENTF_VIRTUALDESK, MOUSEEVENTF_ABSOLUTE = 0x4000, 0x8000
KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE = 0x0001, 0x0002, 0x0004
MONITOR_DEFAULTTONULL, MONITOR_DEFAULTTONEAREST = 0, 2
MAPVK_VK_TO_VSC_EX = 4

BUTTON_FLAGS = {
    "left": (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP),
    "right": (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
    "middle": (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP),
}

# 修饰键：手机已经按 Windows 的说法翻译好了（cmd = Win 键）
VK_LSHIFT, VK_LCONTROL, VK_LMENU, VK_LWIN = 0xA0, 0xA2, 0xA4, 0x5B
VK_RSHIFT, VK_RCONTROL, VK_RMENU, VK_RWIN = 0xA1, 0xA3, 0xA5, 0x5C
MOD_VK = {"ctrl": VK_LCONTROL, "opt": VK_LMENU, "shift": VK_LSHIFT, "cmd": VK_LWIN}
# 按 Win、Ctrl、Alt、Shift 的顺序按下（和 Windows 上显示的顺序一致）
MOD_ORDER = ["cmd", "ctrl", "opt", "shift"]
# 单独按住修饰键（按住说话之类）用的键名
MODIFIER_KEYS = {
    "cmd": VK_LWIN, "command": VK_LWIN, "win": VK_LWIN, "rcmd": VK_RWIN,
    "ctrl": VK_LCONTROL, "control": VK_LCONTROL, "rctrl": VK_RCONTROL,
    "opt": VK_LMENU, "option": VK_LMENU, "alt": VK_LMENU, "ropt": VK_RMENU,
    "shift": VK_LSHIFT, "rshift": VK_RSHIFT,
}

KEY_VK = {
    "return": 0x0D, "enter": 0x0D, "escape": 0x1B, "esc": 0x1B, "tab": 0x09,
    "space": 0x20, " ": 0x20, "delete": 0x08, "backspace": 0x08, "forwarddelete": 0x2E,
    "up": 0x26, "down": 0x28, "left": 0x25, "right": 0x27,
    "home": 0x24, "end": 0x23, "pageup": 0x21, "pagedown": 0x22, "insert": 0x2D,
    ";": 0xBA, "=": 0xBB, ",": 0xBC, "-": 0xBD, ".": 0xBE, "/": 0xBF, "`": 0xC0,
    "[": 0xDB, "\\": 0xDC, "]": 0xDD, "'": 0xDE,
}
for _i in range(26):
    KEY_VK[chr(ord("a") + _i)] = 0x41 + _i
for _i in range(10):
    KEY_VK[str(_i)] = 0x30 + _i
for _i in range(1, 25):
    KEY_VK[f"f{_i}"] = 0x6F + _i

# 需要 Shift 才能打出的符号 → 对应的基础键（美式键盘，中文输入法也是这个布局）
SHIFTED = {
    "~": "`", "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
    "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";",
    "\"": "'", "<": ",", ">": ".", "?": "/",
}

# 这些键要带「扩展键」标志，否则会被当成小键盘上的同名键
EXTENDED = {0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x2D, 0x2E,
            VK_RCONTROL, VK_RMENU, VK_LWIN, VK_RWIN, 0x6F, 0x90}

# ---------- 输入法 ----------
# 中文输入法开着「中文模式」时，不带 Ctrl / Alt / Win 的字母键会被它拿去拼字（应用收到的是 VK_PROCESSKEY）。
# 和 Mac 版临时切到 ABC 一样：按这类键前把前台窗口的输入法临时关掉，最后一次按键 0.6 秒后再打开。
# 跨进程只能通过输入法窗口的 WM_IME_CONTROL 消息来查 / 改。
imm32 = ctypes.WinDLL("imm32")
imm32.ImmGetDefaultIMEWnd.argtypes = [wintypes.HWND]
imm32.ImmGetDefaultIMEWnd.restype = wintypes.HWND
user32.SendMessageTimeoutW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM,
                                       wintypes.UINT, wintypes.UINT, ctypes.POINTER(ULONG_PTR)]
user32.SendMessageTimeoutW.restype = wintypes.LPARAM
user32.GetForegroundWindow.restype = wintypes.HWND
user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.c_void_p]


class GUITHREADINFO(ctypes.Structure):
    _fields_ = [("cbSize", wintypes.DWORD), ("flags", wintypes.DWORD), ("hwndActive", wintypes.HWND),
                ("hwndFocus", wintypes.HWND), ("hwndCapture", wintypes.HWND), ("hwndMenuOwner", wintypes.HWND),
                ("hwndMoveSize", wintypes.HWND), ("hwndCaret", wintypes.HWND), ("rcCaret", wintypes.RECT)]


user32.GetGUIThreadInfo.argtypes = [wintypes.DWORD, ctypes.POINTER(GUITHREADINFO)]
WM_IME_CONTROL = 0x0283
IMC_GETCONVERSIONMODE, IMC_SETCONVERSIONMODE = 0x0001, 0x0002
IMC_GETOPENSTATUS, IMC_SETOPENSTATUS = 0x0005, 0x0006
IME_CMODE_NATIVE = 0x0001
SMTO_ABORTIFHUNG = 0x0002


def _ime_window() -> int | None:
    fg = user32.GetForegroundWindow()
    if not fg:
        return None
    gti = GUITHREADINFO(cbSize=ctypes.sizeof(GUITHREADINFO))
    tid = user32.GetWindowThreadProcessId(fg, None)
    target = gti.hwndFocus if user32.GetGUIThreadInfo(tid, ctypes.byref(gti)) and gti.hwndFocus else fg
    return imm32.ImmGetDefaultIMEWnd(target) or None


def _ime_msg(ime: int, cmd: int, value: int = 0) -> int | None:
    out = ULONG_PTR()
    if not user32.SendMessageTimeoutW(ime, WM_IME_CONTROL, cmd, value, SMTO_ABORTIFHUNG, 100, ctypes.byref(out)):
        return None
    return out.value


WHEEL_PER_POINT = 1.2  # 1 个点 ≈ 1.2 个滚轮单位（一格 120 ≈ 浏览器里滚 100 像素）


def _send(*inputs: INPUT) -> None:
    arr = (INPUT * len(inputs))(*inputs)
    if user32.SendInput(len(inputs), arr, ctypes.sizeof(INPUT)) != len(inputs):
        err = ctypes.get_last_error()
        # 5 = 拒绝访问：前台是管理员权限的窗口（Remo 没有管理员权限时按不进去），或者屏幕锁着
        log.debug("SendInput 没发出去（错误 %s）", err)


def _mouse(flags: int, dx: int = 0, dy: int = 0, data: int = 0) -> INPUT:
    i = INPUT(type=INPUT_MOUSE)
    i.mi = MOUSEINPUT(dx, dy, data & 0xFFFFFFFF, flags, 0, EXTRA)
    return i


def _key(vk: int, up: bool) -> INPUT:
    i = INPUT(type=INPUT_KEYBOARD)
    scan = user32.MapVirtualKeyW(vk, MAPVK_VK_TO_VSC_EX)
    flags = KEYEVENTF_KEYUP if up else 0
    if vk in EXTENDED or scan & 0xFF00 == 0xE000:
        flags |= KEYEVENTF_EXTENDEDKEY
    i.ki = KEYBDINPUT(vk, scan & 0xFF, flags, 0, EXTRA)
    return i


def _unicode(unit: int, up: bool) -> INPUT:
    i = INPUT(type=INPUT_KEYBOARD)
    i.ki = KEYBDINPUT(0, unit, KEYEVENTF_UNICODE | (KEYEVENTF_KEYUP if up else 0), 0, EXTRA)
    return i


def _cursor() -> tuple[int, int]:
    p = wintypes.POINT()
    user32.GetCursorPos(ctypes.byref(p))
    return p.x, p.y


def _monitor_rect(hmon) -> tuple[int, int, int, int]:
    mi = MONITORINFO(cbSize=ctypes.sizeof(MONITORINFO))
    user32.GetMonitorInfoW(hmon, ctypes.byref(mi))
    r = mi.rcMonitor
    return r.left, r.top, r.right, r.bottom


class Injector:
    def __init__(self) -> None:
        self._pos: tuple[float, float] | None = None
        self._held_buttons: set[str] = set()
        self._held: dict[tuple, tuple[list[int], int | None]] = {}
        self._scale_cache: tuple[float, int, float] = (0.0, 0, 1.0)  # (时间, 显示器, 缩放)
        self._scroll_rem = [0.0, 0.0]
        # 输入法：替用户切到英文前的状态（输入法窗口，原来的转换模式）；None = 现在没替用户切
        self._ime_saved: tuple[int, int] | None = None
        self._ime_gen = 0
        # 过一会儿在输入线程上执行（由 InputWorker 设置）：defer(秒, 函数)
        self.defer = lambda delay, fn: None

    # ---------- 指针 ----------

    def _scale_at(self, x: int, y: int) -> float:
        """这块屏幕的缩放（125% = 1.25）：手机发来的是「点」，乘上它变成物理像素"""
        hmon = user32.MonitorFromPoint(wintypes.POINT(x, y), MONITOR_DEFAULTTONEAREST)
        now = time.monotonic()
        t, cached, scale = self._scale_cache
        if cached == hmon and now - t < 2:
            return scale
        dx, dy = wintypes.UINT(), wintypes.UINT()
        scale = 1.0
        if shcore.GetDpiForMonitor(hmon, 0, ctypes.byref(dx), ctypes.byref(dy)) == 0 and dx.value:
            scale = dx.value / 96
        self._scale_cache = (now, hmon, scale)
        return scale

    def _pointer(self) -> tuple[float, float]:
        ax, ay = _cursor()
        if self._pos and abs(self._pos[0] - ax) <= 1.5 and abs(self._pos[1] - ay) <= 1.5:
            return self._pos
        self._pos = (float(ax), float(ay))
        return self._pos

    def move(self, dx: float, dy: float) -> None:
        if not (dx or dy):
            return
        x0, y0 = self._pointer()
        s = self._scale_at(int(x0), int(y0))
        x, y = x0 + dx * s, y0 + dy * s
        # 不能移进显示器之间的空隙：落在空隙里就夹回当前这块屏幕
        if not user32.MonitorFromPoint(wintypes.POINT(int(x), int(y)), MONITOR_DEFAULTTONULL):
            hmon = user32.MonitorFromPoint(wintypes.POINT(int(x0), int(y0)), MONITOR_DEFAULTTONEAREST)
            left, top, right, bottom = _monitor_rect(hmon)
            x = min(max(x, left), right - 1)
            y = min(max(y, top), bottom - 1)
        self._pos = (x, y)
        self._move_to(int(round(x)), int(round(y)))

    @staticmethod
    def _move_to(x: int, y: int) -> None:
        vx, vy = user32.GetSystemMetrics(76), user32.GetSystemMetrics(77)
        vw, vh = max(user32.GetSystemMetrics(78), 1), max(user32.GetSystemMetrics(79), 1)
        # 绝对坐标是 0…65535 覆盖整个虚拟桌面；向上取整，换回像素时正好落在这个像素上
        nx = ((x - vx) * 65536 + vw - 1) // vw
        ny = ((y - vy) * 65536 + vh - 1) // vh
        _send(_mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK, nx, ny))

    def click(self, button: str, count: int) -> None:
        down, up = BUTTON_FLAGS.get(button, BUTTON_FLAGS["left"])
        # 双击由 Windows 自己按时间和位置判断，手机两下点得够快就是双击
        _send(_mouse(down))
        time.sleep(0.008)
        _send(_mouse(up))

    def button(self, button: str, down: bool) -> None:
        flags = BUTTON_FLAGS.get(button, BUTTON_FLAGS["left"])
        if down:
            if button in self._held_buttons:
                return
            self._held_buttons.add(button)
        else:
            self._held_buttons.discard(button)  # 没按着也照样发松开，防止卡住
        _send(_mouse(flags[0] if down else flags[1]))

    def release_all(self) -> None:
        for b in list(self._held_buttons):
            self.button(b, False)
        for combo in list(self._held):
            self.key_hold(combo, False)

    # ---------- 滚动 ----------

    def scroll(self, dx: float, dy: float, phase: str) -> None:
        """正数 = 内容向下 / 向右移动。Windows 没有手势阶段，手机发来的惯性也直接照着滚"""
        if phase == "began":
            self._scroll_rem = [0.0, 0.0]
        if not (dx or dy):
            return
        rx = self._scroll_rem[0] - dx * WHEEL_PER_POINT  # 横向滚轮：正数 = 内容向左
        ry = self._scroll_rem[1] + dy * WHEEL_PER_POINT  # 纵向滚轮：正数 = 内容向下
        ix, iy = int(rx), int(ry)
        self._scroll_rem = [rx - ix, ry - iy]
        if iy:
            _send(_mouse(MOUSEEVENTF_WHEEL, data=max(min(iy, 12000), -12000)))
        if ix:
            _send(_mouse(MOUSEEVENTF_HWHEEL, data=max(min(ix, 12000), -12000)))

    # ---------- 按键 ----------

    @staticmethod
    def _resolve(key: str, mods: list[str]) -> tuple[list[int], int | None, str | None] | None:
        """返回（修饰键、主键、要直接打出的字符）"""
        mod_vks = [MOD_VK[m] for m in MOD_ORDER if m in mods]
        name = key.lower() if len(key) > 1 else key
        if name in MODIFIER_KEYS:
            return mod_vks, MODIFIER_KEYS[name], None
        if name in KEY_VK:
            return mod_vks, KEY_VK[name], None
        if len(name) != 1:
            return None
        base = SHIFTED.get(name) or (name.lower() if name.lower() != name else None)
        if base and base in KEY_VK:
            if VK_LSHIFT not in mod_vks:
                mod_vks.append(VK_LSHIFT)
            return mod_vks, KEY_VK[base], None
        # 不在美式键盘上的字符（中文、é…）：没有修饰键时直接打出去
        return (mod_vks, None, name) if not mod_vks else None

    # 不经过输入法的键：带 Ctrl / Alt / Win 的组合，和功能键（回车、方向键…）
    _IME_SAFE = {VK_LCONTROL, VK_LMENU, VK_LWIN, VK_RCONTROL, VK_RMENU, VK_RWIN}

    def _needs_ascii(self, mod_vks: list[int], vk: int) -> bool:
        if any(m in self._IME_SAFE for m in mod_vks) or any(m in self._IME_SAFE for m in self._held_vks()):
            return False
        return 0x30 <= vk <= 0x5A or 0xBA <= vk <= 0xDE or vk == 0x20

    def _ascii_input(self) -> None:
        """前台窗口的输入法开着：临时关掉（0.6 秒后由 _restore_ime 打开）。
        微软拼音只改「转换模式」不管用（读回来变了，按键照样被拿去拼字），关掉输入法才行"""
        self._ime_gen += 1
        gen = self._ime_gen
        if self._ime_saved is None:
            ime = _ime_window()
            if ime and _ime_msg(ime, IMC_GETOPENSTATUS):
                mode = _ime_msg(ime, IMC_GETCONVERSIONMODE)
                _ime_msg(ime, IMC_SETOPENSTATUS, 0)
                self._ime_saved = (ime, mode if mode is not None else -1)
                time.sleep(0.02)
        if self._ime_saved is not None:
            self.defer(0.6, lambda: self._restore_ime(gen))

    def _restore_ime(self, gen: int) -> None:
        if gen != self._ime_gen or self._ime_saved is None:
            return  # 之后又按过键：等最后一次的
        ime, mode = self._ime_saved
        self._ime_saved = None
        _ime_msg(ime, IMC_SETOPENSTATUS, 1)
        if mode >= 0:
            _ime_msg(ime, IMC_SETCONVERSIONMODE, mode)  # 重新打开时模式会变（比如中文标点），照原样设回去

    def key(self, key: str, mods: list[str]) -> None:
        r = self._resolve(key, mods)
        if not r:
            log.info("不认识的按键：%r", key)
            return
        mod_vks, vk, char = r
        if char is not None:
            self.text(char, False)
            return
        if self._needs_ascii(mod_vks, vk):
            self._ascii_input()
        self._press(mod_vks, vk, True)
        self._press(mod_vks, vk, False)

    def key_hold(self, combo: tuple, down: bool) -> None:
        key, mods = combo[0], list(combo[1])
        if down:
            if combo in self._held:
                return
            r = self._resolve(key, mods)
            if not r or r[1] is None:
                return
            if self._needs_ascii(r[0], r[1]):
                self._ascii_input()
            # 先按再记：记下以后它自己的修饰键会被当成「已经按着」而跳过
            self._press(r[0], r[1], True)
            self._held[combo] = (r[0], r[1])
        else:
            held = self._held.pop(combo, None)
            if held is None:
                r = self._resolve(key, mods)  # 没记录也照样松开，防止卡键
                if not r or r[1] is None:
                    return
                held = (r[0], r[1])
            self._press(held[0], held[1], False)

    def _held_vks(self) -> set[int]:
        out: set[int] = set()
        for mods, vk in self._held.values():
            out.update(mods)
            if vk is not None:
                out.add(vk)
        return out

    def _press(self, mod_vks: list[int], vk: int, down: bool) -> None:
        """按下：先逐个按修饰键，再按主键；松开：反过来。已经被按住说话按着的修饰键不重复按 / 松"""
        mods = [m for m in mod_vks if m not in self._held_vks()]
        if down:
            for m in mods:
                _send(_key(m, False))
                time.sleep(0.008)
            if mods:
                time.sleep(0.004)
            _send(_key(vk, False))
            time.sleep(0.012)
        else:
            _send(_key(vk, True))
            time.sleep(0.006)
            for m in reversed(mods):
                _send(_key(m, True))
                time.sleep(0.006)

    # ---------- 文字 ----------

    def text(self, s: str, submit: bool) -> None:
        """直接发 Unicode 字符：不经过输入法，中文、表情都能打。换行按 Shift+回车（不会把消息发出去）"""
        lines = s.split("\n")
        for n, line in enumerate(lines):
            if n:
                self._press([VK_LSHIFT], 0x0D, True)
                self._press([VK_LSHIFT], 0x0D, False)
            units = list(line.encode("utf-16-le"))
            codes = [units[i] | units[i + 1] << 8 for i in range(0, len(units), 2)]
            for i in range(0, len(codes), 20):
                chunk = codes[i:i + 20]
                _send(*[e for c in chunk for e in (_unicode(c, False), _unicode(c, True))])
                time.sleep(0.008)
        if submit:
            if s:
                time.sleep(0.05)
            self._press([], 0x0D, True)
            self._press([], 0x0D, False)
