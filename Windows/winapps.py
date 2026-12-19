"""Windows 上的应用：正在运行的应用、图标、前台应用、切换和打开应用。

手机按 Mac 的 bundle id 认应用（快捷键布局、灵动岛都按它来）。Windows 没有 bundle id，
这里把常见应用的 exe 对应到 Mac 上同一个应用的 bundle id，这样手机上现成的布局直接能用；
不认识的应用用「win:exe 名」。
"""

from __future__ import annotations

import ctypes
import glob
import json
import logging
import os
import struct
import threading
import time
import winreg
import zlib
from ctypes import wintypes
from dataclasses import dataclass

log = logging.getLogger("remo.apps")

user32 = ctypes.WinDLL("user32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
gdi32 = ctypes.WinDLL("gdi32")
dwmapi = ctypes.WinDLL("dwmapi")
version = ctypes.WinDLL("version")

WNDENUMPROC = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
user32.EnumWindows.argtypes = [WNDENUMPROC, wintypes.LPARAM]
user32.EnumChildWindows.argtypes = [wintypes.HWND, WNDENUMPROC, wintypes.LPARAM]
user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
user32.GetWindowThreadProcessId.restype = wintypes.DWORD
user32.GetWindow.argtypes = [wintypes.HWND, wintypes.UINT]
user32.GetWindow.restype = wintypes.HWND
user32.GetAncestor.argtypes = [wintypes.HWND, wintypes.UINT]
user32.GetAncestor.restype = wintypes.HWND
user32.GetForegroundWindow.restype = wintypes.HWND
user32.GetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int]
user32.GetWindowTextLengthW.argtypes = [wintypes.HWND]
user32.GetClassNameW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
user32.IsWindowVisible.argtypes = [wintypes.HWND]
user32.IsIconic.argtypes = [wintypes.HWND]
user32.ShowWindow.argtypes = [wintypes.HWND, ctypes.c_int]
user32.SetForegroundWindow.argtypes = [wintypes.HWND]
user32.BringWindowToTop.argtypes = [wintypes.HWND]
user32.AttachThreadInput.argtypes = [wintypes.DWORD, wintypes.DWORD, wintypes.BOOL]
user32.PrivateExtractIconsW.argtypes = [wintypes.LPCWSTR, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                                        ctypes.POINTER(wintypes.HICON), ctypes.POINTER(wintypes.UINT),
                                        wintypes.UINT, wintypes.UINT]
user32.PrivateExtractIconsW.restype = wintypes.UINT
user32.DestroyIcon.argtypes = [wintypes.HICON]
user32.GetDC.argtypes = [wintypes.HWND]
user32.GetDC.restype = wintypes.HDC
user32.ReleaseDC.argtypes = [wintypes.HWND, wintypes.HDC]
kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
kernel32.OpenProcess.restype = wintypes.HANDLE
kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
kernel32.QueryFullProcessImageNameW.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.LPWSTR,
                                                ctypes.POINTER(wintypes.DWORD)]
kernel32.GetProcessTimes.argtypes = [wintypes.HANDLE] + [ctypes.POINTER(wintypes.FILETIME)] * 4
dwmapi.DwmGetWindowAttribute.argtypes = [wintypes.HWND, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD]
gdi32.GetObjectW.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p]
gdi32.GetDIBits.argtypes = [wintypes.HDC, wintypes.HBITMAP, wintypes.UINT, wintypes.UINT, ctypes.c_void_p,
                            ctypes.c_void_p, wintypes.UINT]
gdi32.DeleteObject.argtypes = [wintypes.HANDLE]
version.GetFileVersionInfoSizeW.argtypes = [wintypes.LPCWSTR, ctypes.POINTER(wintypes.DWORD)]
version.GetFileVersionInfoW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p]
version.VerQueryValueW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR, ctypes.POINTER(ctypes.c_void_p),
                                   ctypes.POINTER(wintypes.UINT)]

GWL_EXSTYLE = -20
WS_EX_TOOLWINDOW, WS_EX_APPWINDOW, WS_EX_NOACTIVATE = 0x80, 0x40000, 0x08000000
GW_OWNER = 4
GA_ROOTOWNER = 3
DWMWA_CLOAKED = 14
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
SW_RESTORE = 9

# exe 名（小写）→（Mac 上同一个应用的 bundle id，显示名）
KNOWN: dict[str, tuple[str, str]] = {
    "claude.exe": ("com.anthropic.claudefordesktop", "Claude"),
    "chatgpt.exe": ("com.openai.chat", "ChatGPT"),
    "antigravity.exe": ("com.google.antigravity", "Antigravity"),
    "code.exe": ("com.microsoft.VSCode", "VS Code"),
    "cursor.exe": ("com.todesktop.230313mzl4w4u92", "Cursor"),
    "warp.exe": ("dev.warp.Warp-Stable", "Warp"),
    "weixin.exe": ("com.tencent.xinWeChat", "微信"),
    "wechat.exe": ("com.tencent.xinWeChat", "微信"),
    "feishu.exe": ("com.bytedance.macos.feishu", "飞书"),
    "lark.exe": ("com.bytedance.macos.feishu", "飞书"),
    "douyin.exe": ("com.bytedance.douyin.desktop", "抖音"),
    "chrome.exe": ("com.google.Chrome", "Chrome"),
    "msedge.exe": ("com.microsoft.edgemac", "Edge"),
    "firefox.exe": ("org.mozilla.firefox", "Firefox"),
    "spotify.exe": ("com.spotify.client", "Spotify"),
    "qq.exe": ("com.tencent.qq", "QQ"),
    "explorer.exe": ("win:explorer", "文件资源管理器"),
    "windowsterminal.exe": ("win:windowsterminal", "终端"),
}

# 商店（MSIX）应用：安装目录名开头的包名 →（bundle id，显示名）。exe 名靠不住：Codex 的 exe 也叫 ChatGPT.exe
PACKAGED: dict[str, tuple[str, str]] = {
    "OpenAI.Codex": ("com.openai.codex", "Codex"),
    "OpenAI.ChatGPT-Desktop": ("com.openai.chat", "ChatGPT"),
    "Claude": ("com.anthropic.claudefordesktop", "Claude"),
}

# 没在运行时去哪找（%环境变量% 会展开，* 可以匹配版本号目录）
INSTALL_HINTS: dict[str, list[str]] = {
    "com.anthropic.claudefordesktop": [r"%LOCALAPPDATA%\AnthropicClaude\claude.exe",
                                       r"%LOCALAPPDATA%\Programs\Claude\Claude.exe"],
    "com.openai.chat": [r"%LOCALAPPDATA%\Programs\ChatGPT\ChatGPT.exe"],
    "com.google.antigravity": [r"%LOCALAPPDATA%\Programs\Antigravity\Antigravity.exe"],
    "com.microsoft.VSCode": [r"%LOCALAPPDATA%\Programs\Microsoft VS Code\Code.exe",
                             r"%ProgramFiles%\Microsoft VS Code\Code.exe"],
    "com.todesktop.230313mzl4w4u92": [r"%LOCALAPPDATA%\Programs\cursor\Cursor.exe"],
    "dev.warp.Warp-Stable": [r"%LOCALAPPDATA%\Programs\Warp\warp.exe", r"%ProgramFiles%\Warp\warp.exe"],
    "com.tencent.xinWeChat": [r"%ProgramFiles%\Tencent\Weixin\Weixin.exe",
                              r"%ProgramFiles(x86)%\Tencent\WeChat\WeChat.exe",
                              r"%ProgramFiles%\Tencent\WeChat\WeChat.exe"],
    "com.bytedance.macos.feishu": [r"%LOCALAPPDATA%\Feishu\Feishu.exe"],
    "com.bytedance.douyin.desktop": [r"%LOCALAPPDATA%\douyin\douyin.exe",
                                     r"%ProgramFiles%\douyin\douyin.exe", r"%ProgramFiles(x86)%\douyin\douyin.exe"],
    "com.google.Chrome": [r"%ProgramFiles%\Google\Chrome\Application\chrome.exe",
                          r"%LOCALAPPDATA%\Google\Chrome\Application\chrome.exe"],
    "com.microsoft.edgemac": [r"%ProgramFiles(x86)%\Microsoft\Edge\Application\msedge.exe"],
    "org.mozilla.firefox": [r"%ProgramFiles%\Mozilla Firefox\firefox.exe"],
    "win:explorer": [r"%WINDIR%\explorer.exe"],
}

# 不算「应用」的进程（系统界面、输入法候选框之类）
IGNORED_EXES = {"textinputhost.exe", "shellexperiencehost.exe", "startmenuexperiencehost.exe",
                "searchhost.exe", "lockapp.exe", "applicationframehost.exe", "systemsettingsbroker.exe"}
IGNORED_CLASSES = {"Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd"}


@dataclass
class App:
    bundle_id: str
    name: str
    path: str
    pid: int
    started: float
    windows: list[int]  # 从上到下（Z 顺序）


def _exe_path(pid: int) -> str | None:
    h = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
    if not h:
        return None
    try:
        buf = ctypes.create_unicode_buffer(32768)
        n = wintypes.DWORD(len(buf))
        if kernel32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(n)):
            return buf.value
        return None
    finally:
        kernel32.CloseHandle(h)


def _start_time(pid: int) -> float:
    h = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
    if not h:
        return 0.0
    try:
        c, e, k, u = (wintypes.FILETIME() for _ in range(4))
        if kernel32.GetProcessTimes(h, ctypes.byref(c), ctypes.byref(e), ctypes.byref(k), ctypes.byref(u)):
            return (c.dwHighDateTime << 32 | c.dwLowDateTime) / 1e7
        return 0.0
    finally:
        kernel32.CloseHandle(h)


def _pid(hwnd: int) -> int:
    pid = wintypes.DWORD()
    user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    return pid.value


def _class(hwnd: int) -> str:
    buf = ctypes.create_unicode_buffer(256)
    user32.GetClassNameW(hwnd, buf, 256)
    return buf.value


def _uwp_child_pid(hwnd: int) -> int | None:
    """商店应用的窗口外壳属于 ApplicationFrameHost，真正的进程在里面的 CoreWindow"""
    found: list[int] = []

    def cb(child, _):
        if _class(child) == "Windows.UI.Core.CoreWindow":
            found.append(_pid(child))
            return False
        return True

    user32.EnumChildWindows(hwnd, WNDENUMPROC(cb), 0)
    return found[0] if found else None


def _is_app_window(hwnd: int) -> bool:
    if not user32.IsWindowVisible(hwnd) or user32.GetWindow(hwnd, GW_OWNER):
        return False
    ex = user32.GetWindowLongW(hwnd, GWL_EXSTYLE)
    if ex & WS_EX_TOOLWINDOW and not ex & WS_EX_APPWINDOW:
        return False
    if ex & WS_EX_NOACTIVATE:
        return False
    if user32.GetWindowTextLengthW(hwnd) == 0 or _class(hwnd) in IGNORED_CLASSES:
        return False
    cloaked = wintypes.DWORD()
    dwmapi.DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, ctypes.byref(cloaked), 4)
    return not cloaked.value  # 别的虚拟桌面上的、后台挂起的商店应用窗口是「隐身」的


_desc_cache: dict[str, str] = {}


def _file_description(path: str) -> str | None:
    if path in _desc_cache:
        return _desc_cache[path] or None
    desc = ""
    try:
        size = version.GetFileVersionInfoSizeW(path, None)
        if size:
            buf = ctypes.create_string_buffer(size)
            if version.GetFileVersionInfoW(path, 0, size, buf):
                p, n = ctypes.c_void_p(), wintypes.UINT()
                langs = []
                if version.VerQueryValueW(buf, r"\VarFileInfo\Translation", ctypes.byref(p), ctypes.byref(n)) and n.value:
                    raw = ctypes.string_at(p.value, n.value)
                    langs = [struct.unpack_from("<HH", raw, i) for i in range(0, len(raw) - 3, 4)]
                for lang, cp in langs + [(0x0409, 0x04B0), (0x0804, 0x04B0)]:
                    q = rf"\StringFileInfo\{lang:04x}{cp:04x}\FileDescription"
                    if version.VerQueryValueW(buf, q, ctypes.byref(p), ctypes.byref(n)) and n.value > 1:
                        desc = ctypes.wstring_at(p.value, n.value - 1).strip()
                        if desc:
                            break
    except OSError:
        pass
    _desc_cache[path] = desc
    return desc or None


def package_dir(path: str) -> str | None:
    """商店应用的安装目录（C:\\Program Files\\WindowsApps\\包名_版本_架构__发布者），不是商店应用返回 None"""
    parts = os.path.normpath(path).split(os.sep)
    for i, part in enumerate(parts[:-1]):
        if part.lower() == "windowsapps" and i + 1 < len(parts) - 1:
            return os.sep.join(parts[:i + 2])
    return None


def app_user_model_id(path: str) -> str | None:
    """商店应用的启动 ID（包家族名!应用 ID）：用 shell:AppsFolder\\<ID> 打开，升级后也不变"""
    pkg = package_dir(path)
    if not pkg:
        return None
    fields = os.path.basename(pkg).split("_")
    if len(fields) < 5:
        return None
    try:
        import xml.etree.ElementTree as ET
        root = ET.parse(os.path.join(pkg, "AppxManifest.xml")).getroot()
    except (OSError, ET.ParseError):
        return None
    for el in root.iter():
        if el.tag.endswith("}Application") and el.get("Id"):
            exe = (el.get("Executable") or "").replace("/", os.sep).lower()
            if not exe or path.lower().endswith(exe):
                return f"{fields[0]}_{fields[-1]}!{el.get('Id')}"
    return None


def identify(path: str) -> tuple[str, str]:
    """exe 路径 →（bundle id，显示名）"""
    pkg = package_dir(path)
    if pkg:
        name = os.path.basename(pkg).split("_")[0]
        if name in PACKAGED:
            return PACKAGED[name]
    exe = os.path.basename(path).lower()
    if exe in KNOWN:
        return KNOWN[exe]
    stem = os.path.splitext(os.path.basename(path))[0]
    return "win:" + stem.lower(), _file_description(path) or stem


class AppCatalog:
    def __init__(self, state_dir: str) -> None:
        self._lock = threading.Lock()
        self._seen_file = os.path.join(state_dir, "seen_apps.json")
        try:
            with open(self._seen_file, encoding="utf-8") as f:
                self._seen: dict[str, str] = json.load(f)
        except (OSError, ValueError):
            self._seen = {}
        self._icons: dict[str, bytes | None] = {}
        self._own_pid = os.getpid()

    # ---------- 运行中的应用 ----------

    def running(self) -> list[App]:
        """有普通窗口的应用，按启动先后排（循环切换时顺序稳定，和 Mac 版一致）"""
        apps: dict[str, App] = {}
        order: list[int] = []

        def cb(hwnd, _):
            order.append(hwnd)
            return True

        user32.EnumWindows(WNDENUMPROC(cb), 0)
        for hwnd in order:  # EnumWindows 是从上到下的顺序
            if not _is_app_window(hwnd):
                continue
            pid = _pid(hwnd)
            path = _exe_path(pid)
            if path and os.path.basename(path).lower() == "applicationframehost.exe":
                pid = _uwp_child_pid(hwnd) or pid
                path = _exe_path(pid)
            if not path or pid == self._own_pid or os.path.basename(path).lower() in IGNORED_EXES:
                continue
            bid, name = identify(path)
            if bid in apps:
                apps[bid].windows.append(hwnd)
                continue
            apps[bid] = App(bid, name, path, pid, _start_time(pid), [hwnd])
        self._remember(apps.values())
        return sorted(apps.values(), key=lambda a: a.started)

    def _remember(self, apps) -> None:
        changed = False
        with self._lock:
            for a in apps:
                if self._seen.get(a.bundle_id) != a.path:
                    self._seen[a.bundle_id] = a.path
                    changed = True
                    if package_dir(a.path) and (aumid := app_user_model_id(a.path)):
                        self._seen["aumid:" + a.bundle_id] = aumid
            if changed:
                try:
                    with open(self._seen_file, "w", encoding="utf-8") as f:
                        json.dump(self._seen, f, ensure_ascii=False, indent=1)
                except OSError:
                    pass

    def installed_path(self, bundle_id: str) -> str | None:
        """没在运行的应用装在哪：先看以前见过的位置，再看常见安装位置，最后查注册表的 App Paths"""
        with self._lock:
            p = self._seen.get(bundle_id)
        if p and os.path.isfile(p):
            return p
        for hint in INSTALL_HINTS.get(bundle_id, []):
            for cand in sorted(glob.glob(os.path.expandvars(hint)), reverse=True):
                if os.path.isfile(cand):
                    return cand
        exes = [exe for exe, (bid, _) in KNOWN.items() if bid == bundle_id]
        if bundle_id.startswith("win:"):
            exes.append(bundle_id[4:] + ".exe")
        for exe in exes:
            for root in (winreg.HKEY_CURRENT_USER, winreg.HKEY_LOCAL_MACHINE):
                try:
                    with winreg.OpenKey(root, rf"Software\Microsoft\Windows\CurrentVersion\App Paths\{exe}") as k:
                        val = os.path.expandvars(winreg.QueryValue(k, None).strip('"'))
                        if os.path.isfile(val):
                            return val
                except OSError:
                    continue
        return None

    def apps(self, favorites: list[str]) -> list[dict]:
        """固定的应用在前（装了的才列，标上在不在运行），后面是其他正在运行的应用"""
        running = {a.bundle_id: a for a in self.running()}
        out, seen = [], set()
        for bid in favorites:
            if bid in seen:
                continue
            seen.add(bid)
            if bid in running:
                a = running[bid]
                out.append(self._info(bid, a.name, a.path, True))
            elif path := self.installed_path(bid):
                out.append(self._info(bid, identify(path)[1], path, False))
        for bid, a in running.items():
            if bid not in seen:
                seen.add(bid)
                out.append(self._info(bid, a.name, a.path, True))
        return out

    def _info(self, bid: str, name: str, path: str, running: bool) -> dict:
        d = {"bundleID": bid, "name": name, "running": running}
        icon = self.icon(path)
        if icon:
            import base64
            d["icon"] = base64.b64encode(icon).decode()
        return d

    # ---------- 前台、切换、打开 ----------

    def front(self) -> tuple[str, str] | None:
        hwnd = user32.GetForegroundWindow()
        if not hwnd:
            return None
        root = user32.GetAncestor(hwnd, GA_ROOTOWNER) or hwnd
        if _class(root) in IGNORED_CLASSES:
            return KNOWN["explorer.exe"]  # 桌面、任务栏：当成文件资源管理器（Mac 上是访达）
        pid = _pid(root)
        path = _exe_path(pid)
        if path and os.path.basename(path).lower() == "applicationframehost.exe":
            path = _exe_path(_uwp_child_pid(root) or pid)
        if not path or pid == self._own_pid:
            return None
        if os.path.basename(path).lower() in IGNORED_EXES:
            return None
        return identify(path)

    def activate(self, bundle_id: str) -> bool:
        for a in self.running():
            if a.bundle_id == bundle_id:
                return bring_to_front(a.windows[0])
        with self._lock:
            aumid = self._seen.get("aumid:" + bundle_id)
        path = self.installed_path(bundle_id)
        if not path and not aumid:
            log.info("找不到应用 %s", bundle_id)
            return False
        try:
            # 商店应用的 exe 不能直接运行，要从「应用」文件夹打开
            os.startfile("shell:AppsFolder\\" + aumid if aumid else path)
            log.info("打开 %s", aumid or os.path.basename(path))
            return True
        except OSError as e:
            log.warning("打开 %s 失败：%s", path, e)
            return False

    def cycle(self, forward: bool) -> str | None:
        apps = self.running()
        if not apps:
            return None
        front = self.front()
        ids = [a.bundle_id for a in apps]
        if front and front[0] in ids:
            if len(apps) < 2:
                return None
            i = ids.index(front[0])
            target = apps[(i + (1 if forward else -1)) % len(apps)]
        else:
            target = apps[0] if forward else apps[-1]
        bring_to_front(target.windows[0])
        return target.bundle_id

    # ---------- 图标 ----------

    def icon(self, path: str) -> bytes | None:
        """128×128 PNG，按路径缓存"""
        if path in self._icons:
            return self._icons[path]
        png = None
        try:
            png = _extract_icon_png(path, 128)
        except Exception as e:  # 取不到图标不影响别的
            log.debug("取图标失败 %s：%s", path, e)
        self._icons[path] = png
        return png


def wait_for_front(catalog: AppCatalog, bundle_id: str, timeout: float = 0.5) -> None:
    """最多等 timeout 秒，直到这个应用到前台（后面的按键要发给它）"""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        f = catalog.front()
        if f and f[0] == bundle_id:
            time.sleep(0.04)  # 让窗口真正接住键盘焦点
            return
        time.sleep(0.025)


def bring_to_front(hwnd: int) -> bool:
    """后台程序不能随便抢前台（Windows 的前台锁）：先直接试，不行就临时挂到前台窗口的输入队列上再试"""
    if user32.IsIconic(hwnd):
        user32.ShowWindow(hwnd, SW_RESTORE)
    if user32.GetForegroundWindow() == hwnd:
        return True
    if user32.SetForegroundWindow(hwnd) and user32.GetForegroundWindow() == hwnd:
        return True
    fg = user32.GetForegroundWindow()
    me = kernel32.GetCurrentThreadId()
    other = user32.GetWindowThreadProcessId(fg, None) if fg else 0
    attached = bool(other and other != me and user32.AttachThreadInput(me, other, True))
    try:
        user32.BringWindowToTop(hwnd)
        user32.SetForegroundWindow(hwnd)
    finally:
        if attached:
            user32.AttachThreadInput(me, other, False)
    if user32.GetForegroundWindow() == hwnd:
        return True
    # 最后一招：按一下 Alt 解开前台锁（和 AutoHotkey 一样）
    from winput import _key, _send, VK_LMENU
    _send(_key(VK_LMENU, False))
    user32.SetForegroundWindow(hwnd)
    _send(_key(VK_LMENU, True))
    ok = user32.GetForegroundWindow() == hwnd
    if not ok:
        log.info("没能把窗口切到前台")
    return ok


# ---------- 图标转 PNG ----------

class ICONINFO(ctypes.Structure):
    _fields_ = [("fIcon", wintypes.BOOL), ("xHotspot", wintypes.DWORD), ("yHotspot", wintypes.DWORD),
                ("hbmMask", wintypes.HBITMAP), ("hbmColor", wintypes.HBITMAP)]


class BITMAP(ctypes.Structure):
    _fields_ = [("bmType", wintypes.LONG), ("bmWidth", wintypes.LONG), ("bmHeight", wintypes.LONG),
                ("bmWidthBytes", wintypes.LONG), ("bmPlanes", wintypes.WORD), ("bmBitsPixel", wintypes.WORD),
                ("bmBits", ctypes.c_void_p)]


class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [("biSize", wintypes.DWORD), ("biWidth", wintypes.LONG), ("biHeight", wintypes.LONG),
                ("biPlanes", wintypes.WORD), ("biBitCount", wintypes.WORD), ("biCompression", wintypes.DWORD),
                ("biSizeImage", wintypes.DWORD), ("biXPelsPerMeter", wintypes.LONG),
                ("biYPelsPerMeter", wintypes.LONG), ("biClrUsed", wintypes.DWORD), ("biClrImportant", wintypes.DWORD)]


user32.GetIconInfo.argtypes = [wintypes.HICON, ctypes.POINTER(ICONINFO)]


def _bitmap_bgra(hdc, hbm, w: int, h: int) -> bytes:
    bih = BITMAPINFOHEADER(biSize=ctypes.sizeof(BITMAPINFOHEADER), biWidth=w, biHeight=-h,
                           biPlanes=1, biBitCount=32, biCompression=0)
    buf = ctypes.create_string_buffer(w * h * 4)
    gdi32.GetDIBits(hdc, hbm, 0, h, buf, ctypes.byref(bih), 0)
    return buf.raw


def _extract_icon_png(path: str, size: int) -> bytes | None:
    hicon = wintypes.HICON()
    icon_id = wintypes.UINT()
    n = user32.PrivateExtractIconsW(path, 0, size, size, ctypes.byref(hicon), ctypes.byref(icon_id), 1, 0)
    if n in (0, 0xFFFFFFFF) or not hicon:
        return None
    info = ICONINFO()
    try:
        if not user32.GetIconInfo(hicon, ctypes.byref(info)) or not info.hbmColor:
            return None
        bm = BITMAP()
        gdi32.GetObjectW(info.hbmColor, ctypes.sizeof(BITMAP), ctypes.byref(bm))
        w, h = bm.bmWidth, bm.bmHeight
        hdc = user32.GetDC(None)
        try:
            color = bytearray(_bitmap_bgra(hdc, info.hbmColor, w, h))
            if not any(color[3::4]):
                # 老式图标没有透明通道：用掩码图（白 = 透明）补上
                mask = _bitmap_bgra(hdc, info.hbmMask, w, h)
                for i in range(0, len(color), 4):
                    color[i + 3] = 0 if mask[i] else 255
        finally:
            user32.ReleaseDC(None, hdc)
        return _png_rgba(w, h, color)
    finally:
        if info.hbmColor:
            gdi32.DeleteObject(info.hbmColor)
        if info.hbmMask:
            gdi32.DeleteObject(info.hbmMask)
        user32.DestroyIcon(hicon)


def _png_rgba(w: int, h: int, bgra: bytearray) -> bytes:
    rows = bytearray()
    for y in range(h):
        row = bgra[y * w * 4:(y + 1) * w * 4]
        row[0::4], row[2::4] = row[2::4], row[0::4]  # BGRA → RGBA
        rows += b"\x00" + row

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b""))
