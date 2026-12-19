"""有线：iPhone 用数据线连着这台电脑时，不走 Wi‑Fi，直接走数据线（延迟约 1 毫秒，不受 Wi‑Fi 影响）。

靠的是 Apple 的设备服务（Apple Mobile Device Service：装「Apple 设备」App 或 iTunes 时一起装的），
它在 127.0.0.1:27015 监听，协议和 Mac 上的 usbmuxd 一样：16 字节头 + plist。和 Mac 版 UsbBridge.swift 一样：

方向和 Wi‑Fi 相反：手机上的 Remo（在前台时）在本机 47830 端口等着，电脑通过数据线连过去。
连通以后电脑当 TLS 客户端（同一个配对密钥），之后的消息和 Wi‑Fi 完全一样，手机先打招呼。
手机没开 Remo 时会一直被拒绝：每 1.5 秒再试一次，失败多了放慢到 3 秒。
手机上当前选的是另一台电脑时，密钥对不上，握手会失败，也是过一会儿再试。
"""

from __future__ import annotations

import asyncio
import logging
import plistlib
import socket
import ssl
import time

log = logging.getLogger("remo.usb")

MUXD = ("127.0.0.1", 27015)
PHONE_PORT = 47830   # Remo.usbPort


class UsbBridge:
    def __init__(self, loop: asyncio.AbstractEventLoop, make_context, run_session) -> None:
        """make_context() → TLS 客户端上下文；run_session(reader, writer, peer) 跑一条普通会话直到断开"""
        self.loop = loop
        self.make_context = make_context
        self.run_session = run_session
        self.devices: set[int] = set()
        self.busy: set[int] = set()
        self.failures: dict[int, int] = {}
        self.told: set[int] = set()   # 已经在日志里说过「握手没成功」的设备（插一次只说一次）
        self.tag = 0

    def start(self) -> None:
        self.loop.call_soon_threadsafe(lambda: self.loop.create_task(self._listen_forever()))

    # ----- usbmuxd 消息

    def _frame(self, fields: dict) -> bytes:
        d = dict(fields, ClientVersionString="remo", ProgName="Remo")
        body = plistlib.dumps(d, fmt=plistlib.FMT_XML)
        self.tag += 1
        head = b"".join(v.to_bytes(4, "little") for v in (16 + len(body), 1, 8, self.tag))
        return head + body

    @staticmethod
    async def _read(reader: asyncio.StreamReader) -> dict | None:
        try:
            head = await reader.readexactly(16)
        except (asyncio.IncompleteReadError, OSError):
            return None
        n = int.from_bytes(head[:4], "little") - 16
        if not 0 < n < 1 << 20:
            return None
        try:
            return plistlib.loads(await reader.readexactly(n))
        except (asyncio.IncompleteReadError, OSError, plistlib.InvalidFileException, ValueError):
            return None

    # ----- 盯着插拔

    async def _listen_forever(self) -> None:
        warned = False
        while True:
            try:
                reader, writer = await asyncio.open_connection(*MUXD)
            except OSError:
                if not warned:
                    log.info("没有 Apple 设备服务（装「Apple 设备」或 iTunes 才有），有线连接用不了")
                    warned = True
                await asyncio.sleep(10)
                continue
            if warned:
                log.info("Apple 设备服务可以用了")
            warned = False
            try:
                writer.write(self._frame({"MessageType": "Listen"}))
                await writer.drain()
                while (msg := await self._read(reader)) is not None:
                    self._event(msg)
            except OSError:
                pass
            finally:
                writer.close()
                self.devices.clear()
            await asyncio.sleep(3)

    def _event(self, msg: dict) -> None:
        kind = msg.get("MessageType")
        dev = msg.get("DeviceID")
        if kind == "Attached" and isinstance(dev, int):
            if (msg.get("Properties") or {}).get("ConnectionType") != "USB" or dev in self.devices:
                return
            self.devices.add(dev)
            self.failures[dev] = 0
            log.info("iPhone 插上了数据线（设备 %s）", dev)
            self.loop.create_task(self._connect(dev))
        elif kind == "Detached" and dev in self.devices:
            self.devices.discard(dev)
            self.failures.pop(dev, None)
            self.told.discard(dev)
            log.info("iPhone 拔掉了数据线（设备 %s）", dev)

    def _retry(self, dev: int) -> None:
        if dev in self.devices:
            delay = 1.5 if self.failures.get(dev, 0) < 20 else 3
            self.loop.call_later(delay, lambda: self.loop.create_task(self._connect(dev)))

    # ----- 连到手机

    async def _connect(self, dev: int) -> None:
        if dev not in self.devices or dev in self.busy:
            return
        self.busy.add(dev)
        writer = None
        began = None
        try:
            reader, writer = await asyncio.open_connection(*MUXD)
            try:  # 光标移动是一连串很小的包，不能攒着发
                writer.get_extra_info("socket").setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass
            port = ((PHONE_PORT & 0xFF) << 8) | (PHONE_PORT >> 8)   # 要网络字节序
            writer.write(self._frame({"MessageType": "Connect", "DeviceID": dev, "PortNumber": port}))
            await writer.drain()
            msg = await asyncio.wait_for(self._read(reader), 5)
            if not msg or msg.get("Number") != 0:
                # 手机上的 Remo 没在监听（没开或在后台）
                self.failures[dev] = self.failures.get(dev, 0) + 1
                return
            # 隧道通了：在这条连接上做 TLS 握手（电脑是客户端）
            await asyncio.wait_for(writer.start_tls(self.make_context()), 5)
            began = time.monotonic()
            self.told.discard(dev)
            log.info("有线：已连上（设备 %s）", dev)
            await self.run_session(reader, writer, "数据线")
        except (OSError, ssl.SSLError, asyncio.TimeoutError) as e:
            self.failures[dev] = self.failures.get(dev, 0) + 1
            if began is None and dev not in self.told:
                # 隧道通了但握手失败：多半是手机上选的是另一台电脑（密钥对不上）
                self.told.add(dev)
                log.info("有线：手机上的 Remo 开着，但握手没成功（手机上选的可能是另一台电脑）：%s", type(e).__name__)
        finally:
            if writer:
                writer.close()
            self.busy.discard(dev)
            if began is not None:
                # 连上又马上断（比如密钥对不上）算失败，重试慢一点
                if time.monotonic() - began < 3:
                    self.failures[dev] = self.failures.get(dev, 0) + 1
                else:
                    self.failures[dev] = 0
                log.info("有线：连接结束（设备 %s）", dev)
            self._retry(dev)
