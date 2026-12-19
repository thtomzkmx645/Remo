"""按住说话时，看电脑上的语音输入工具在干什么（Windows 上没有 Chatterfly 那样的广播，只能自己看）：

- 「在录音」：有程序正在用麦克风录音（Windows 的音频会话）。用手机麦克风时只看「Remo 手机麦克风」。
- 「字打完了」：录音停了以后，当前输入框里的文字变了、又停下来 0.3 秒不变。
  只在内存里比较文字的指纹，不记录、不外传内容。

whenDone 用来做「右滑：等字打完再发送」；busy 用来判断左滑取消时要不要按 Esc。
"""

from __future__ import annotations

import hashlib
import logging
import os
import queue
import threading
import time

import winaudio

log = logging.getLogger("remo.voice")

UIA_VALUE_PATTERN = 10002
UIA_TEXT_PATTERN = 10014


class VoiceMonitor:
    def __init__(self, mic: winaudio.PhoneMic | None) -> None:
        self.mic = mic
        self.q: queue.Queue = queue.Queue()
        self._uia = None
        threading.Thread(target=self._run, name="voice", daemon=True).start()

    # ----- 对外（任意线程）

    def begin(self, phone: bool) -> None:
        """按下说话键：记下输入框现在的样子，按住期间每 0.2 秒看一次有没有程序在录音"""
        self.q.put(lambda: self._begin(phone))

    def busy(self, timeout: float = 0.5) -> bool:
        """左滑取消时：这次按住期间语音工具录过音（或者现在还在录），说明它在忙，要按 Esc 取消"""
        box: list = []
        done = threading.Event()

        def check():
            box.append(self._saw or self._recording(self._phone))
            self._holding = False
            done.set()
        self.q.put(check)
        done.wait(timeout)
        return bool(box and box[0])

    def stop(self) -> None:
        """松开了、不用等字：不再看录音"""
        self.q.put(lambda: setattr(self, "_holding", False))

    def when_done(self, done) -> None:
        """松开以后等字打完：done(True) 等到了；done(False) 没等到，按时间算的"""
        def start():
            self._holding = False
            self._wait(self._phone, self._saw, done)
        self.q.put(start)

    # ----- voice 线程

    def _run(self) -> None:
        winaudio.com_init()
        try:
            import comtypes.client
            comtypes.client.GetModule("UIAutomationCore.dll")
            from comtypes.gen import UIAutomationClient as UIA
            self.UIA = UIA
            self._uia = comtypes.client.CreateObject(UIA.CUIAutomation8, interface=UIA.IUIAutomation2)
            self._uia.TransactionTimeout = 500
        except Exception:
            log.exception("UI 自动化用不了：等字打完只能按时间估")
        self._base = None
        self._holding = False
        self._phone = False
        self._saw = False
        last = 0.0
        while True:
            try:
                fn = self.q.get(timeout=0.2)
            except queue.Empty:
                fn = None
            try:
                if fn:
                    fn()
                if self._holding and time.monotonic() - last >= 0.2:
                    last = time.monotonic()
                    if self._recording(self._phone):
                        self._saw = True
            except Exception:
                log.exception("语音监视出错")

    def _recording(self, phone: bool) -> bool:
        me = os.getpid()
        try:
            if phone and self.mic and self.mic.record:
                ids = [self.mic.record.id]
            else:
                d = winaudio.default_endpoint(winaudio.E_CAPTURE, 0)
                ids = [d] if d else []
            return any(pid != me for i in ids for pid in winaudio.active_sessions(i))
        except Exception:
            return False

    def _fingerprint(self) -> str | None:
        """当前焦点输入框文字的指纹（取不到就是 None）"""
        if not self._uia:
            return None
        try:
            el = self._uia.GetFocusedElement()
        except Exception:
            return None
        text = None
        try:
            p = el.GetCurrentPattern(UIA_VALUE_PATTERN)
            if p:
                text = p.QueryInterface(self.UIA.IUIAutomationValuePattern).CurrentValue
        except Exception:
            text = None
        if text is None:
            try:
                p = el.GetCurrentPattern(UIA_TEXT_PATTERN)
                if p:
                    text = p.QueryInterface(self.UIA.IUIAutomationTextPattern).DocumentRange.GetText(20000)
            except Exception:
                text = None
        if text is None:
            return None
        return hashlib.blake2b(text.encode("utf-8", "ignore"), digest_size=8).hexdigest()

    def _begin(self, phone: bool) -> None:
        self._phone, self._saw, self._holding = phone, False, True
        self._base = self._fingerprint()

    def _wait(self, phone: bool, saw_recording: bool, done) -> None:
        start = time.monotonic()
        base = self._base if self._base is not None else self._fingerprint()
        rec_end = None
        last_fp, last_change = base, None
        while True:
            now = time.monotonic()
            if self._recording(phone):
                saw_recording, rec_end = True, None
            elif rec_end is None:
                rec_end = now
            fp = self._fingerprint()
            if fp != last_fp:
                last_fp, last_change = fp, now
            if rec_end is not None and last_change and fp != base and now - last_change >= 0.3:
                log.info("说话：字打完了（%.1f 秒）", now - start)
                done(True)
                return
            # 没看到录音（语音工具不是靠录音设备工作的，或者早就停了），又一直没字：按时间算
            if not saw_recording and not last_change and now - start >= 0.8:
                log.info("说话：没看到语音工具在录音，按时间算打完了")
                done(False)
                return
            if (rec_end is not None and now - rec_end >= 6) or now - start >= 15:
                log.info("说话：没等到字（%.1f 秒）", now - start)
                done(False)
                return
            time.sleep(0.1)
