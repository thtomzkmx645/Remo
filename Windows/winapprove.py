"""盯着 Claude / Codex / ChatGPT / Antigravity：窗口里同时出现「允许 / 同意 / 运行」和「拒绝 / 不允许」这类按钮时，
就是它在等你同意。用 Windows 的 UI 自动化（和讲述人读屏用的是同一套）读窗口里的按钮，把问题和按钮发给手机；
手机上点哪个，这边就按哪个（Invoke，不用切窗口、不靠快捷键）。和 Mac 版 ApprovalWatcher.swift 一样。

这些应用都是 Chromium 做的：有读屏程序来问时才会建无障碍树，第一次扫会慢一点。
"""

from __future__ import annotations

import ctypes
import logging
import os
import re
import threading
import time
from ctypes import wintypes

import winapps

log = logging.getLogger("remo.approval")
user32 = ctypes.WinDLL("user32", use_last_error=True)

# 按钮标题去掉快捷键提示后，整个标题要等于其中一个（不用开头匹配：「Run in background」「No folder」不算）
POSITIVE = {"allow once", "allow for this chat", "allow always", "always allow", "allow",
            "approve for this session", "approve once", "approve", "accept all", "accept", "run", "run command",
            "yes", "yes, allow", "yes, proceed",
            "允许一次", "总是允许", "始终允许", "允许", "同意", "批准", "接受", "全部接受", "运行", "是"}
NEGATIVE = {"don't allow", "do not allow", "deny", "decline", "reject all", "reject", "no", "skip",
            "不允许", "拒绝", "全部拒绝", "跳过", "否"}

WATCHED = ("com.anthropic.claudefordesktop", "com.openai.codex", "com.openai.chat", "com.google.antigravity")

UIA_BUTTON = 50000
UIA_TEXT = 50020
UIA_NAME = 30005
UIA_CONTROL_TYPE = 30003
UIA_IS_ENABLED = 30010
UIA_INVOKE_PATTERN = 10000
TREE_DESCENDANTS = 4


def clean(t: str) -> str:
    """去掉快捷键提示（Ctrl+Enter、Esc、⌘↵ 之类）和多余空白"""
    s = t
    s = re.sub(r"\b(ctrl|alt|shift|win)\s*\+\s*\S+", " ", s, flags=re.I)
    for sym in ("⌘", "⇧", "⌥", "⌃", "↵", "⏎", "⎋", "Esc", "Enter", "Return"):
        s = s.replace(sym, " ")
    s = " ".join(s.replace("\n", " ").split())
    return s.strip(" .,:;!?()[]{}'\"-—…。，：；！？（）")


class ApprovalWatcher:
    def __init__(self, catalog: winapps.AppCatalog) -> None:
        self.catalog = catalog
        self.on_change = None           # 回调（监视线程）：(asks 列表)
        self.current: list[dict] = []
        self._elements: dict[str, object] = {}
        self._lock = threading.Lock()
        self._wake = threading.Event()
        self._press_q: list[tuple[str, threading.Event, list]] = []
        self._slow: dict[str, float] = {}   # 扫得慢的应用：下次什么时候再扫
        self._uia = None

    def start(self) -> None:
        threading.Thread(target=self._run, name="approval", daemon=True).start()

    # ----- 对外

    def press(self, button_id: str, timeout: float = 3) -> bool:
        """手机上点了某个按钮（任意线程）：交给监视线程去按（UI 自动化对象只能在建它的线程里用）"""
        done, result = threading.Event(), []
        with self._lock:
            self._press_q.append((button_id, done, result))
        self._wake.set()
        done.wait(timeout)
        return bool(result and result[0])

    # ----- 监视线程

    def _run(self) -> None:
        import comtypes
        import comtypes.client
        comtypes.CoInitializeEx(comtypes.COINIT_MULTITHREADED)
        try:
            comtypes.client.GetModule("UIAutomationCore.dll")
            from comtypes.gen import UIAutomationClient as UIA
            self.UIA = UIA
            self._uia = comtypes.client.CreateObject(UIA.CUIAutomation8, interface=UIA.IUIAutomation2)
            # 应用卡住时别把我们也拖住
            self._uia.ConnectionTimeout = 1500
            self._uia.TransactionTimeout = 2000
            cr = self._uia.CreateCacheRequest()
            for p in (UIA_NAME, UIA_IS_ENABLED, UIA_CONTROL_TYPE):
                cr.AddProperty(p)
            self._cache = cr
            self._buttons = self._uia.CreatePropertyCondition(UIA_CONTROL_TYPE, UIA_BUTTON)
            self._texts = self._uia.CreatePropertyCondition(UIA_CONTROL_TYPE, UIA_TEXT)
        except Exception:
            log.exception("UI 自动化用不了，「等你同意」提示不可用")
            return
        log.info("开始盯「等你同意」")
        while True:
            self._wake.wait(1.5)
            self._wake.clear()
            self._do_presses()
            try:
                self._scan()
            except Exception:
                log.exception("扫描出错")
                time.sleep(3)
            self._do_presses()

    def _do_presses(self) -> None:
        with self._lock:
            q, self._press_q = self._press_q, []
        for bid, done, result in q:
            el = self._elements.get(bid)
            ok = False
            if el is None:
                log.info("要按的按钮已经不在了：%s", bid)
            else:
                try:
                    pat = el.GetCurrentPattern(UIA_INVOKE_PATTERN).QueryInterface(self.UIA.IUIAutomationInvokePattern)
                    pat.Invoke()
                    ok = True
                    log.info("按下：%s", bid)
                except Exception as e:
                    log.info("按 %s 失败：%s", bid, e)
            result.append(ok)
            done.set()
            if ok:
                time.sleep(0.4)   # 按完马上再看一次，界面变了就尽快告诉手机
                self._wake.set()

    def _windows(self) -> dict[str, list[tuple[int, str]]]:
        """被盯的应用的顶层窗口：bundle id → [(窗口, 显示名)]"""
        out: dict[str, list[tuple[int, str]]] = {}
        for a in self.catalog.running():
            if a.bundle_id in WATCHED:
                out.setdefault(a.bundle_id, []).extend((h, a.name) for h in a.windows)
        return out

    def _scan(self) -> None:
        asks: list[dict] = []
        elements: dict[str, object] = {}
        now = time.monotonic()
        for bid, wins in self._windows().items():
            if self._slow.get(bid, 0) > now:
                # 上次扫得太慢：这次先跳过，沿用上次的结果
                asks += [a for a in self.current if a["bundleID"] == bid]
                elements.update({k: v for k, v in self._elements.items() if k.startswith(bid + "#")})
                continue
            started = time.monotonic()
            for hwnd, app_name in wins:
                ask = self._scan_window(bid, app_name, hwnd, elements)
                if ask:
                    asks.append(ask)
                    break
            ms = (time.monotonic() - started) * 1000
            if ms > 800:
                log.info("扫描 %s 用了 %.0f ms", bid, ms)
                self._slow[bid] = now + min(ms / 1000 * 3, 10)
        self._elements = elements
        if asks != self.current:
            self.current = asks
            if not asks:
                log.info("没有等你同意的了")
            for a in asks:
                log.info("%s 在等你同意（%s）", a["appName"], " / ".join(b["title"] for b in a["buttons"]))
            if self.on_change:
                self.on_change(asks)

    def _scan_window(self, bid: str, app_name: str, hwnd: int, elements: dict) -> dict | None:
        try:
            root = self._uia.ElementFromHandle(hwnd)
            arr = root.FindAllBuildCache(TREE_DESCENDANTS, self._buttons, self._cache)
        except Exception:
            return None
        found = []  # (标题, 元素, 是不是同意)
        for i in range(arr.Length if arr else 0):
            el = arr.GetElement(i)
            try:
                title = el.CachedName or ""
                if not title or not el.CachedIsEnabled:
                    continue
            except Exception:
                continue
            n = clean(title).lower()
            if n in NEGATIVE:
                found.append((title, el, False))
            elif n in POSITIVE:
                found.append((title, el, True))
        pos = [f for f in found if f[2]]
        neg = [f for f in found if not f[2]]
        if not pos or not neg:
            return None
        # 「同意」和「拒绝」要在同一张小卡片里（往上 6 层以内碰头），否则只是界面上碰巧各有一个
        card = self._container(pos[0][1], [f[1] for f in neg])
        if card is None:
            return None
        card_rid = self._rid(card)
        in_card = [f for f in found if card_rid in self._ancestor_rids(f[1], 12)]
        picked = [f for f in in_card if f[2]][:2] + [f for f in in_card if not f[2]][:1]
        text = self._text(card, {f[0] for f in found})
        buttons = []
        for title, el, positive in picked:
            button_id = f"{bid}#{title}"
            elements[button_id] = el
            buttons.append({"id": button_id, "title": clean(title), "positive": positive})
        ask_id = f"{bid}|{text}|{','.join(f[0] for f in picked)}"
        return {"id": ask_id, "bundleID": bid, "appName": app_name, "text": text, "buttons": buttons}

    # ----- 树上找卡片

    def _rid(self, el) -> tuple:
        try:
            return tuple(el.GetRuntimeId())
        except Exception:
            return ()

    def _ancestor_rids(self, el, depth: int) -> set:
        out = set()
        walker = self._uia.ControlViewWalker
        cur = el
        for _ in range(depth):
            try:
                cur = walker.GetParentElement(cur)
            except Exception:
                break
            if not cur:
                break
            out.add(self._rid(cur))
        return out

    def _container(self, el, others: list):
        """从 el 往上找，第一个同时包含 others 里任意一个的祖先（就是这张提示卡片）"""
        other_anc = set()
        for o in others:
            other_anc |= self._ancestor_rids(o, 12)
        walker = self._uia.ControlViewWalker
        cur = el
        for _ in range(6):
            try:
                cur = walker.GetParentElement(cur)
            except Exception:
                return None
            if not cur:
                return None
            if self._rid(cur) in other_anc:
                return cur
        return None

    def _text(self, card, button_titles: set) -> str:
        """卡片里的文字，拼成一句（最多 120 个字）"""
        try:
            arr = card.FindAllBuildCache(TREE_DESCENDANTS, self._texts, self._cache)
        except Exception:
            return ""
        parts = []
        for i in range(min(arr.Length if arr else 0, 60)):
            try:
                t = (arr.GetElement(i).CachedName or "").strip()
            except Exception:
                continue
            if t and t not in button_titles:
                parts.append(t)
            if sum(len(p) for p in parts) > 160:
                break
        return " ".join(parts).replace("\n", " ")[:120]
