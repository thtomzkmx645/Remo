"""Remo 的 Windows 服务端：让 iPhone 上的 Remo 遥控这台 Windows 电脑。

和 Mac 版说同一种话（见 Shared/RemoProtocol.swift），手机分不出连的是 Mac 还是 Windows：
- 传输：TCP + TLS 1.2（预共享密钥，PSK-AES128-GCM-SHA256），每条消息是「4 字节大端长度 + JSON」。
- 配对：电脑生成 32 字节随机密钥，放在二维码里；两端都用 HMAC-SHA256(密钥, "remo-psk-v1") 当 TLS 预共享密钥。
- 发现：Bonjour（_remo._tcp，TXT 记录 id = 这台电脑的固定 ID）。

手机发来的组合键已经按 Windows 的说法翻译好（cmd = Win 键），这里照着按。
- 手机麦克风：winaudio.py（VB-CABLE 虚拟声卡）；语音工具在不在录音、字打完没有：winvoice.py
- 「等你同意」提示：winapprove.py（UI 自动化）
- 有线：winusb.py（Apple 设备服务，和 Mac 的 usbmuxd 一样）
还没有：快速通道（UDP）。局域网里 TCP 本来就只有几毫秒，手机没收到快速通道端口就一直走 TCP。

运行：pythonw remo_win.py（登录后由计划任务自动启动）。再运行一次会打开配对窗口。
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import ctypes
import hashlib
import hmac
import json
import logging
import logging.handlers
import os
import queue
import secrets
import socket
import ssl
import sys
import threading
import time
import urllib.parse
import uuid
from ctypes import wintypes

APP_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, APP_DIR)
# COM 用多线程套间：声音设备、UI 自动化都在各自的后台线程里用（comtypes 导入时按这个初始化）
sys.coinit_flags = 0

# 先声明按显示器 DPI 感知：坐标都是物理像素，窗口也不会被系统拉伸发糊
try:
    ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
except (AttributeError, OSError):
    pass

import winapps  # noqa: E402
import winput  # noqa: E402

SERVICE_TYPE = "_remo._tcp.local."
PREFERRED_PORT = 47820
PROTOCOL_VERSION = 1
STATE_DIR = os.path.join(os.environ.get("LOCALAPPDATA", APP_DIR), "Remo")
CONFIG_FILE = os.path.join(STATE_DIR, "config.json")
LOG_FILE = os.path.join(STATE_DIR, "remo.log")

log = logging.getLogger("remo")
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
user32 = ctypes.WinDLL("user32", use_last_error=True)


# ---------------------------------------------------------------- 配置和密钥

class DATA_BLOB(ctypes.Structure):
    _fields_ = [("cbData", wintypes.DWORD), ("pbData", ctypes.POINTER(ctypes.c_char))]


def _dpapi(data: bytes, protect: bool) -> bytes:
    """用 Windows 的 DPAPI 加密 / 解密：只有这个 Windows 账户能解开"""
    crypt32 = ctypes.WinDLL("crypt32")
    buf = ctypes.create_string_buffer(data, len(data))
    src = DATA_BLOB(len(data), ctypes.cast(buf, ctypes.POINTER(ctypes.c_char)))
    out = DATA_BLOB()
    fn = crypt32.CryptProtectData if protect else crypt32.CryptUnprotectData
    if not fn(ctypes.byref(src), None, None, None, None, 0, ctypes.byref(out)):
        raise OSError(ctypes.get_last_error(), "DPAPI 失败")
    try:
        return ctypes.string_at(out.pbData, out.cbData)
    finally:
        kernel32.LocalFree(out.pbData)


class Config:
    def __init__(self) -> None:
        os.makedirs(STATE_DIR, exist_ok=True)
        try:
            with open(CONFIG_FILE, encoding="utf-8") as f:
                self.data = json.load(f)
        except (OSError, ValueError):
            self.data = {}
        self.data.setdefault("id", str(uuid.uuid4()).upper())
        self.secret = self._load_secret() or self.reset_secret()
        self.save()

    def _load_secret(self) -> bytes | None:
        blob = self.data.get("secret")
        if not blob:
            return None
        try:
            s = _dpapi(base64.b64decode(blob), protect=False)
            return s if len(s) == 32 else None
        except (OSError, ValueError):
            log.warning("配对密钥解不开，重新生成")
            return None

    def reset_secret(self) -> bytes:
        """生成新密钥，之前配对过的手机全部失效"""
        self.secret = secrets.token_bytes(32)
        self.data["secret"] = base64.b64encode(_dpapi(self.secret, protect=True)).decode()
        self.data["paired_once"] = False
        self.save()
        return self.secret

    def save(self) -> None:
        tmp = CONFIG_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.data, f, ensure_ascii=False, indent=1)
        os.replace(tmp, CONFIG_FILE)

    @property
    def machine_id(self) -> str:
        return self.data["id"]


def computer_name() -> str:
    return socket.gethostname() or os.environ.get("COMPUTERNAME", "Windows")


def model_name() -> str:
    return "Windows 11" if sys.getwindowsversion().build >= 22000 else "Windows 10"


def primary_ipv4() -> str | None:
    """连局域网用的那个地址（有默认路由的网卡）。不会真的发包"""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))
        ip = s.getsockname()[0]
        return None if ip.startswith("127.") else ip
    except OSError:
        return None
    finally:
        s.close()


def pairing_url(cfg: Config, port: int | None) -> str:
    """remo://pair?id=…&n=…&k=…&h=…&p=…（和 Mac 版二维码一样）"""
    q = [("id", cfg.machine_id), ("n", computer_name()),
         ("k", base64.urlsafe_b64encode(cfg.secret).decode().rstrip("="))]
    ip = primary_ipv4()
    if ip:
        q.append(("h", ip))
    if port:
        q.append(("p", str(port)))
    return "remo://pair?" + urllib.parse.urlencode(q, quote_via=urllib.parse.quote)


# ---------------------------------------------------------------- 输入线程

class InputWorker(threading.Thread):
    """鼠标键盘事件统一在这一个线程上按顺序执行（中间有等待，不能卡住网络）"""

    def __init__(self) -> None:
        super().__init__(name="input", daemon=True)
        self.q: queue.Queue = queue.Queue()
        self.injector = winput.Injector()
        self.injector.defer = lambda delay, fn: threading.Timer(delay, self.submit, (fn,)).start()

    def submit(self, fn, *args) -> None:
        self.q.put((fn, args))

    def run(self) -> None:
        # 让这个线程有自己的消息队列（切前台窗口时要用 AttachThreadInput）
        msg = wintypes.MSG()
        user32.PeekMessageW(ctypes.byref(msg), None, 0, 0, 0)
        while True:
            fn, args = self.q.get()
            try:
                fn(*args)
            except Exception:
                log.exception("输入出错")


# ---------------------------------------------------------------- 一条手机连接

def combo_of(body) -> tuple[str, tuple[str, ...]]:
    c = body.get("_0") if isinstance(body, dict) and "_0" in body else body
    return str(c.get("key", "")), tuple(c.get("mods", []))


class Session:
    def __init__(self, server: "Server", reader: asyncio.StreamReader, writer: asyncio.StreamWriter,
                 peer: str | None = None) -> None:
        self.server = server
        self.reader = reader
        self.writer = writer
        self.device: str | None = None
        self.favorites: list[str] | None = None
        self.held_buttons: set[str] = set()
        self.held_keys: set[tuple] = set()
        self.voice_combo: tuple | None = None
        self.voice_phone = False
        self.since = time.time()
        addr = writer.get_extra_info("peername")
        self.peer = peer or (addr[0] if addr else "?")

    def send(self, obj: dict) -> None:
        if self.writer.is_closing():
            return
        body = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode()
        self.writer.write(len(body).to_bytes(4, "big") + body)

    async def run(self) -> None:
        try:
            while True:
                # 手机每隔一两秒发一次心跳；半分钟什么都没收到就当断了
                head = await asyncio.wait_for(self.reader.readexactly(4), timeout=30)
                n = int.from_bytes(head, "big")
                if not 0 < n < 16 << 20:
                    break
                body = await self.reader.readexactly(n)
                try:
                    msg = json.loads(body)
                except ValueError:
                    continue
                if isinstance(msg, dict) and len(msg) == 1:
                    kind, payload = next(iter(msg.items()))
                    try:
                        self.handle(kind, payload if isinstance(payload, dict) else {})
                    except Exception:
                        log.exception("处理 %s 出错", kind)
                await self.writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError, TimeoutError, ssl.SSLError, OSError):
            pass
        finally:
            self.close()

    def close(self) -> None:
        if self in self.server.sessions:
            self.server.sessions.discard(self)
            if self.device:
                log.info("手机断开：%s", self.device)
            # 替它松开还按着的键和鼠标键，免得卡住
            inj, worker = self.server.input.injector, self.server.input
            for b in self.held_buttons:
                worker.submit(inj.button, b, False)
            for k in self.held_keys:
                worker.submit(inj.key_hold, k, False)
            if self.voice_phone and self.server.mic:
                self.voice_phone = False
                self.server.mic.end()
            self.server.devices_changed()
        try:
            self.writer.close()
        except Exception:
            pass

    def handle(self, kind: str, b: dict) -> None:
        srv, worker = self.server, self.server.input
        inj = worker.injector
        if kind == "hello":
            first = self.device is None
            self.device = b.get("device") or "iPhone"
            if b.get("version") != PROTOCOL_VERSION:
                log.info("手机协议版本 %s，本机 %s", b.get("version"), PROTOCOL_VERSION)
            self.send({"welcome": {"_0": {
                "id": srv.cfg.machine_id, "name": computer_name(), "model": model_name(),
                "accessibilityGranted": True, "phoneMic": bool(srv.mic and srv.mic.available),
                "voiceEnd": True, "platform": "windows",
            }}})
            if srv.front:
                self.send({"frontApp": {"bundleID": srv.front[0], "name": srv.front[1]}})
            self.send({"asks": {"_0": srv.approvals.current if srv.approvals else []}})
            if first:
                log.info("手机已连接：%s（%s）", self.device, self.peer)
                srv.devices_changed(new_device=self.device)
        elif kind == "move":
            worker.submit(inj.move, float(b.get("dx", 0)), float(b.get("dy", 0)))
        elif kind == "scroll":
            worker.submit(inj.scroll, float(b.get("dx", 0)), float(b.get("dy", 0)), b.get("phase", "changed"))
        elif kind == "click":
            worker.submit(inj.click, b.get("button", "left"), int(b.get("count", 1)))
        elif kind == "button":
            btn, down = b.get("button", "left"), bool(b.get("down"))
            (self.held_buttons.add if down else self.held_buttons.discard)(btn)
            worker.submit(inj.button, btn, down)
        elif kind == "key":
            key, mods = combo_of(b)
            worker.submit(inj.key, key, list(mods))
        elif kind == "keyHold":
            combo, down = combo_of(b), bool(b.get("down"))
            (self.held_keys.add if down else self.held_keys.discard)(combo)
            worker.submit(inj.key_hold, combo, down)
        elif kind == "text":
            worker.submit(inj.text, str(b.get("_0", "")), bool(b.get("submit")))
        elif kind == "activateApp":
            bid = str(b.get("bundleID", ""))
            worker.submit(srv.activate, bid)
        elif kind == "cycleApp":
            worker.submit(srv.cycle, bool(b.get("forward", True)))
        elif kind == "requestApps":
            self.favorites = [str(x) for x in b.get("favorites", [])]
            srv.send_apps(self)
        elif kind == "ping":
            self.send({"pong": {"id": b.get("id", 0), "fastReceived": 0}})
        elif kind == "voice":
            combo = combo_of(b)
            if b.get("down"):
                self._voice_down(combo, bool(b.get("phoneMic")))
            else:
                self._voice_up(combo, "insert")
        elif kind == "voiceEnd":
            self._voice_up(combo_of(b), str(b.get("end", "insert")))
        elif kind == "audio":
            if self.voice_phone and srv.mic:
                srv.mic.push(base64.b64decode(b.get("_0", "")))
        elif kind == "answer":
            if srv.approvals:
                srv.loop.run_in_executor(None, srv.approvals.press, str(b.get("buttonID", "")))
        # fastSync / island：Windows 上没有快速通道和推送，忽略

    # ----- 按住说话（和 Mac 版一样：用手机麦克风时先让声音流进虚拟麦克风、系统切换生效，再按语音工具的热键）

    def _voice_down(self, combo: tuple, want_phone: bool) -> None:
        srv, worker = self.server, self.server.input
        inj = worker.injector
        self.voice_combo = combo
        self.held_keys.add(combo)
        fut = srv.mic.begin() if want_phone and srv.mic else None
        self.voice_phone = fut is not None   # 先当能用，声音先往里送；开不了时 PhoneMic 会丢掉

        def press():
            settle = None
            if fut is not None:
                try:
                    settle = fut.result(timeout=3)
                except Exception:
                    settle = None
                if settle is None:
                    self.voice_phone = False
            use = settle is not None
            log.info("说话：%s（手机要求用手机麦克风：%s）", "用手机麦克风" if use else "用电脑自己的麦克风", want_phone)
            srv.loop.call_soon_threadsafe(self.send, {"voiceStatus": {"phoneMic": use}})
            if srv.voice:
                srv.voice.begin(use)
            if settle:
                time.sleep(settle)
            inj.key_hold(combo, True)
        worker.submit(press)

    def _voice_up(self, combo: tuple, end: str) -> None:
        srv, worker = self.server, self.server.input
        inj = worker.injector
        self.held_keys.discard(combo)
        self.voice_combo = None
        used, self.voice_phone = self.voice_phone, False
        mic, mon = srv.mic, srv.voice

        if end == "cancel":
            def cancel():
                # 语音工具这次录过音（它在忙）才按 Esc 取消；它没在忙就不按，免得 Esc 落到前台应用里
                busy = mon.busy() if mon else False
                inj.key_hold(combo, False)
                if used and mic:
                    mic.cancel()
                if busy:
                    time.sleep(0.05)
                    inj.key("escape", [])
                    log.info("说话：取消了这次（按了 Esc）")
                else:
                    log.info("说话：要取消，但没看到语音工具在录音，没按 Esc")
            worker.submit(cancel)
            return

        def release():
            # 缓冲里还没放完的声音放完再松键，免得最后一个字被截掉
            if used and mic:
                time.sleep(min(0.8, mic.pending_seconds() + 0.05))
            inj.key_hold(combo, False)
            if used and mic:
                mic.end()
            if end != "awaitText":
                if mon:
                    mon.stop()
                return

            def done(typed: bool) -> None:
                srv.loop.call_soon_threadsafe(self.send, {"voiceDone": {"typed": typed}})
            if mon:
                mon.when_done(done)
            else:
                threading.Timer(0.8, done, (False,)).start()
        worker.submit(release)


# ---------------------------------------------------------------- 服务

class Server:
    def __init__(self, cfg: Config) -> None:
        self.cfg = cfg
        self.input = InputWorker()
        self.catalog = winapps.AppCatalog(STATE_DIR)
        self.sessions: set[Session] = set()
        self.front: tuple[str, str] | None = None
        self.port: int | None = None
        self.loop = asyncio.new_event_loop()
        self.on_devices = None  # 回调（任意线程）：(设备名列表, 新连上的设备名或 None)
        self._zc = None
        self._zc_info = None
        self._ip = None
        self._running_ids: tuple = ()
        self._server: asyncio.AbstractServer | None = None
        # 第二阶段的功能：哪个出问题都不影响其他的
        self.mic = self.voice = self.approvals = self.usb = None
        try:
            import winaudio
            self.mic = winaudio.PhoneMic(STATE_DIR)
        except Exception:
            log.exception("手机麦克风用不了")
        try:
            import winvoice
            self.voice = winvoice.VoiceMonitor(self.mic)
        except Exception:
            log.exception("语音监视用不了")
        try:
            import winapprove
            # 调试用：config.json 里的 approval_extra_apps 也一起盯（比如测试窗口的 "win:powershell"）
            winapprove.WATCHED = winapprove.WATCHED + tuple(cfg.data.get("approval_extra_apps", []))
            self.approvals = winapprove.ApprovalWatcher(self.catalog)
            self.approvals.on_change = lambda asks: self.loop.call_soon_threadsafe(
                self.broadcast, {"asks": {"_0": asks}})
        except Exception:
            log.exception("「等你同意」提示用不了")

    # ----- TLS

    def _psk(self, identity: str | None) -> bytes:
        if identity != "remo":
            return b""
        return hmac.new(self.cfg.secret, b"remo-psk-v1", hashlib.sha256).digest()

    def _ssl_context(self) -> ssl.SSLContext:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
        ctx.set_ciphers("PSK-AES128-GCM-SHA256")
        ctx.set_psk_server_callback(self._psk)
        return ctx

    def _client_context(self) -> ssl.SSLContext:
        """有线时电脑是 TLS 客户端（手机在数据线那头监听），密钥一样"""
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
        ctx.set_ciphers("PSK-AES128-GCM-SHA256")
        psk = self._psk("remo")
        ctx.set_psk_client_callback(lambda _hint: ("remo", psk))
        return ctx

    # ----- 启动

    def start(self) -> None:
        self.input.start()
        if self.approvals:
            self.approvals.start()
        threading.Thread(target=self._run_loop, name="net", daemon=True).start()
        threading.Thread(target=self._watch, name="watch", daemon=True).start()

    def _run_loop(self) -> None:
        asyncio.set_event_loop(self.loop)
        self.loop.run_until_complete(self._listen())
        self.loop.run_forever()

    async def _listen(self) -> None:
        ctx = self._ssl_context()
        for port in (PREFERRED_PORT, 0):
            try:
                self._server = await asyncio.start_server(self._accept, host=None, port=port, ssl=ctx,
                                                          ssl_handshake_timeout=10)
                break
            except OSError as e:
                log.warning("端口 %s 用不了：%s", port, e)
        if not self._server:
            log.error("监听失败")
            return
        self.port = self._server.sockets[0].getsockname()[1]
        self.cfg.data["port"] = self.port
        self.cfg.save()
        log.info("监听端口 %s", self.port)
        # zeroconf 的同步接口不能在事件循环线程里调（会等自己，卡死）
        threading.Thread(target=self._advertise, name="bonjour", daemon=True).start()
        try:
            import winusb
            self.usb = winusb.UsbBridge(self.loop, self._client_context, self.run_session)
            self.usb.start()
        except Exception:
            log.exception("有线连接用不了")

    async def _accept(self, reader, writer) -> None:
        sock = writer.get_extra_info("socket")
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
            for opt, val in (("TCP_KEEPIDLE", 5), ("TCP_KEEPINTVL", 2), ("TCP_KEEPCNT", 3)):
                if hasattr(socket, opt):
                    sock.setsockopt(socket.IPPROTO_TCP, getattr(socket, opt), val)
        except OSError:
            pass
        await self.run_session(reader, writer)

    async def run_session(self, reader, writer, peer: str | None = None) -> None:
        s = Session(self, reader, writer, peer)
        self.sessions.add(s)
        await s.run()

    # ----- Bonjour

    def _advertise(self) -> None:
        """在局域网里报上自己（_remo._tcp），手机按 TXT 记录里的 id 认出这台电脑"""
        ip = primary_ipv4()
        if not ip or not self.port:
            return
        try:
            from zeroconf import ServiceInfo, Zeroconf
            if self._zc and self._ip == ip:
                return
            if self._zc:
                self._zc.unregister_all_services()
                self._zc.close()
            name = computer_name()
            info = ServiceInfo(SERVICE_TYPE, f"{name}.{SERVICE_TYPE}", addresses=[socket.inet_aton(ip)],
                               port=self.port, properties={"id": self.cfg.machine_id},
                               server=f"{name.lower()}-remo.local.")
            zc = Zeroconf(interfaces=[ip])
            zc.register_service(info, allow_name_change=True)
            self._zc, self._zc_info, self._ip = zc, info, ip
            log.info("Bonjour 已发布：%s %s:%s", name, ip, self.port)
        except Exception:
            log.exception("Bonjour 发布失败（手机还可以用二维码里的地址直连）")

    # ----- 应用

    def activate(self, bundle_id: str) -> None:
        """在输入线程上执行：等应用真正到前台，后面的按键才发给它"""
        if self.catalog.activate(bundle_id):
            winapps.wait_for_front(self.catalog, bundle_id)

    def cycle(self, forward: bool) -> None:
        target = self.catalog.cycle(forward)
        if target:
            winapps.wait_for_front(self.catalog, target)

    def send_apps(self, s: Session) -> None:
        favorites = s.favorites or []

        def work():
            try:
                t = time.monotonic()
                apps = self.catalog.apps(favorites)
                self._running_ids = tuple(a.bundle_id for a in self.catalog.running())  # 免得监视线程马上又发一遍
                log.info("应用列表：%d 个，用了 %.0f ms", len(apps), (time.monotonic() - t) * 1000)
            except Exception:
                log.exception("取应用列表出错")
                return
            self.loop.call_soon_threadsafe(lambda: s.send({"apps": {"_0": apps}}))

        self.loop.run_in_executor(None, work)

    def broadcast(self, obj: dict) -> None:
        for s in list(self.sessions):
            if s.device:
                s.send(obj)

    def _watch(self) -> None:
        """每 0.25 秒看一次前台应用；每 2 秒看一次有没有应用开了 / 关了；每 30 秒看一次 IP 变没变"""
        tick = 0
        while True:
            time.sleep(0.25)
            tick += 1
            try:
                f = self.catalog.front()
                if f and f != self.front:
                    self.front = f
                    msg = {"frontApp": {"bundleID": f[0], "name": f[1]}}
                    self.loop.call_soon_threadsafe(self.broadcast, msg)
                if tick % 8 == 0 and any(s.favorites is not None for s in self.sessions):
                    ids = tuple(a.bundle_id for a in self.catalog.running())
                    if ids != self._running_ids:
                        self._running_ids = ids
                        for s in list(self.sessions):
                            if s.favorites is not None:
                                self.loop.call_soon_threadsafe(self.send_apps, s)
                if tick % 120 == 0:
                    self._advertise()
            except Exception:
                log.exception("监视前台应用出错")
                time.sleep(2)

    # ----- 设备 / 配对

    def devices(self) -> list[str]:
        seen, out = set(), []
        for s in sorted(self.sessions, key=lambda s: s.since):
            if s.device and s.device not in seen:
                seen.add(s.device)
                out.append(s.device)
        return out

    def devices_changed(self, new_device: str | None = None) -> None:
        if new_device and not self.cfg.data.get("paired_once"):
            self.cfg.data["paired_once"] = True
            self.cfg.save()
        if self.on_devices:
            self.on_devices(self.devices(), new_device)

    def reset_pairing(self) -> None:
        self.cfg.reset_secret()

        def drop():
            for s in list(self.sessions):
                s.close()
        self.loop.call_soon_threadsafe(drop)
        log.info("已重置配对")

    def shutdown(self) -> None:
        if self.mic:
            self.mic.shutdown()   # 系统录音设备换回去
        if self._zc:
            try:
                self._zc.unregister_all_services()
                self._zc.close()
            except Exception:
                pass


# ---------------------------------------------------------------- 只运行一个

SHOW_EVENT = "Local\\RemoWindowsShowPairing"


def claim_single_instance() -> bool:
    kernel32.CreateMutexW.restype = wintypes.HANDLE
    kernel32.CreateMutexW(None, False, "Local\\RemoWindowsServer")
    if ctypes.get_last_error() == 183:  # ERROR_ALREADY_EXISTS：已经在运行，叫它打开配对窗口
        kernel32.OpenEventW.restype = wintypes.HANDLE
        h = kernel32.OpenEventW(0x0002, False, SHOW_EVENT)  # EVENT_MODIFY_STATE
        if h:
            kernel32.SetEvent(h)
            kernel32.CloseHandle(h)
        return False
    return True


def setup_logging(console: bool) -> None:
    os.makedirs(STATE_DIR, exist_ok=True)
    fmt = logging.Formatter("%(asctime)s %(levelname)s [%(name)s] %(message)s")
    fh = logging.handlers.RotatingFileHandler(LOG_FILE, maxBytes=1 << 20, backupCount=2, encoding="utf-8")
    fh.setFormatter(fmt)
    root = logging.getLogger()
    root.addHandler(fh)
    root.setLevel(logging.INFO)
    if console:
        sh = logging.StreamHandler()
        sh.setFormatter(fmt)
        root.addHandler(sh)
    logging.getLogger("zeroconf").setLevel(logging.WARNING)
    logging.getLogger("comtypes").setLevel(logging.WARNING)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--console", action="store_true", help="日志也打到终端")
    ap.add_argument("--print-pairing-url", action="store_true", help="打印配对链接后退出")
    ap.add_argument("--no-window", action="store_true", help="启动时不弹配对窗口")
    ap.add_argument("--setup-audio", action="store_true", help="（安装时，管理员）给虚拟声卡改名，换回被它占掉的默认设备")
    args = ap.parse_args()

    if args.setup_audio:
        import winaudio
        try:
            for line in winaudio.setup_devices():
                print(line)
        except Exception as e:
            print("设置虚拟声卡出错：", e)
        return

    if args.print_pairing_url:
        cfg = Config()
        print(pairing_url(cfg, cfg.data.get("port")))
        return

    setup_logging(args.console)
    if not claim_single_instance():
        return
    cfg = Config()
    server = Server(cfg)
    server.start()
    log.info("Remo 已启动（%s，%s）", computer_name(), model_name())

    import ui
    ui.run(server, cfg, show_pairing=not cfg.data.get("paired_once") and not args.no_window,
           show_event=SHOW_EVENT, pairing_url=lambda: pairing_url(cfg, server.port),
           describe=lambda: (computer_name(), primary_ipv4()))
    server.shutdown()


if __name__ == "__main__":
    main()
