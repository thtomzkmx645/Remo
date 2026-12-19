import AppKit
import Carbon.HIToolbox
import CoreGraphics
import os

private let log = Logger(subsystem: "app.remo.mac", category: "input")

/// 把 iPhone 发来的指针 / 滚动 / 按键 / 文字转成 CGEvent。
/// 所有方法只能在同一个串行队列（RemoServer 的输入队列）上调用。
final class InputInjector {
    private let queue: DispatchQueue
    private let source = CGEventSource(stateID: .hidSystemState)

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    // MARK: - 指针

    /// 精确（带小数）的指针位置；用户动了真鼠标时以系统位置为准
    private var pointer: CGPoint?
    private var heldButtons: Set<MouseButton> = []
    private var displays: [CGRect] = []
    private var displaysCheckedAt = Date.distantPast

    func move(dx: Double, dy: Double) {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return }
        let start = pointerLocation()
        let target = clampToDisplays(CGPoint(x: start.x + dx, y: start.y + dy), from: start)
        pointer = target

        let type: CGEventType, button: CGMouseButton
        if heldButtons.contains(.left) { (type, button) = (.leftMouseDragged, .left) }
        else if heldButtons.contains(.right) { (type, button) = (.rightMouseDragged, .right) }
        else if heldButtons.contains(.middle) { (type, button) = (.otherMouseDragged, .center) }
        else { (type, button) = (.mouseMoved, .left) }

        guard let e = CGEvent(mouseEventSource: source, mouseType: type,
                              mouseCursorPosition: target, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventDeltaX, value: Int64((target.x - start.x).rounded()))
        e.setIntegerValueField(.mouseEventDeltaY, value: Int64((target.y - start.y).rounded()))
        applyHeldFlags(e)
        e.post(tap: .cghidEventTap)
    }

    /// 一次点击：一对按下/松开，clickState = count（iPhone 自己数连击）
    func click(_ button: MouseButton, count: Int) {
        let state = max(count, 1)
        let at = pointerLocation()
        postButton(button, down: true, at: at, clickState: state)
        usleep(8_000)
        postButton(button, down: false, at: at, clickState: state)
    }

    func button(_ button: MouseButton, down: Bool) {
        if down {
            guard !heldButtons.contains(button) else { return }
            heldButtons.insert(button)
        } else {
            heldButtons.remove(button)   // 没按着也照样发松开，防止卡键
        }
        postButton(button, down: down, at: pointerLocation(), clickState: 1)
    }

    private func postButton(_ button: MouseButton, down: Bool, at point: CGPoint, clickState: Int) {
        let type: CGEventType, cg: CGMouseButton
        switch button {
        case .left: (type, cg) = (down ? .leftMouseDown : .leftMouseUp, .left)
        case .right: (type, cg) = (down ? .rightMouseDown : .rightMouseUp, .right)
        case .middle: (type, cg) = (down ? .otherMouseDown : .otherMouseUp, .center)
        }
        guard let e = CGEvent(mouseEventSource: source, mouseType: type,
                              mouseCursorPosition: point, mouseButton: cg) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        applyHeldFlags(e)
        e.post(tap: .cghidEventTap)
    }

    private func pointerLocation() -> CGPoint {
        let actual = CGEvent(source: nil)?.location ?? .zero
        if let p = pointer, abs(p.x - actual.x) <= 1.5, abs(p.y - actual.y) <= 1.5 { return p }
        pointer = actual
        return actual
    }

    /// 限制在所有活动显示器的并集里（不是并集的外接矩形，显示器之间的空隙也不能进）
    private func clampToDisplays(_ p: CGPoint, from prev: CGPoint) -> CGPoint {
        if Date().timeIntervalSince(displaysCheckedAt) > 1 {
            displays = Self.activeDisplayBounds()
            displaysCheckedAt = Date()
        }
        if displays.isEmpty { displays = [CGDisplayBounds(CGMainDisplayID())] }
        if displays.contains(where: { $0.contains(p) }) { return p }
        let d = displays.first(where: { $0.contains(prev) })
            ?? displays.min(by: { distance(p, $0) < distance(p, $1) })!
        return CGPoint(x: min(max(p.x, d.minX), d.maxX - 1), y: min(max(p.y, d.minY), d.maxY - 1))
    }

    private func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return dx * dx + dy * dy
    }

    private static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    // MARK: - 滚动

    private var scrollRemainder = (x: 0.0, y: 0.0)
    /// 手指拖动的滚动手势是否开着（began 之后、ended 之前）
    private var gestureOpen = false
    private var inMomentum = false
    /// 这次手势的惯性已经结束，之后迟到的惯性包都丢掉
    private var momentumFinished = false

    /// 正数 = 内容向下/向右移动（和 wheel1/wheel2 同号）。
    /// UDP 的 changed/momentum 可能比 TCP 的 began/ended 先到，所以阶段不完全按顺序来也要处理好。
    func scroll(dx: Double, dy: Double, phase: ScrollPhase) {
        guard dx.isFinite, dy.isFinite else { return }
        switch phase {
        case .began, .changed:
            if gestureOpen {
                // 已经开着（包括 UDP 的 changed 先到、隐式开过手势）：began 也当 changed
                let (x, y) = takeScroll(dx, dy)
                if x != 0 || y != 0 { postScroll(x, y, scrollPhase: 2, momentumPhase: 0) }
            } else {
                beginGesture(dx, dy)
            }
        case .ended:
            if !gestureOpen {
                guard dx != 0 || dy != 0 else { return }
                beginGesture(dx, dy)   // 没开过手势却带位移：补一个 began
                postScroll(0, 0, scrollPhase: 4, momentumPhase: 0)
            } else {
                let (x, y) = takeScroll(dx, dy)
                postScroll(x, y, scrollPhase: 4, momentumPhase: 0)   // 位移为 0 也要发，手势才会结束
            }
            gestureOpen = false
        case .momentum:
            guard !momentumFinished else { return }
            if gestureOpen {
                // 惯性包比 TCP 的 ended 先到：先替它结束手势，之后到的 ended 会被忽略
                postScroll(0, 0, scrollPhase: 4, momentumPhase: 0)
                gestureOpen = false
            }
            let (x, y) = takeScroll(dx, dy)
            if !inMomentum {
                inMomentum = true
                postScroll(x, y, scrollPhase: 0, momentumPhase: 1)
            } else if x != 0 || y != 0 {
                postScroll(x, y, scrollPhase: 0, momentumPhase: 2)
            }
        case .momentumEnded:
            if inMomentum {
                let (x, y) = takeScroll(dx, dy)
                postScroll(x, y, scrollPhase: 0, momentumPhase: 3)
            }
            inMomentum = false
            momentumFinished = true
        }
    }

    private func beginGesture(_ dx: Double, _ dy: Double) {
        if inMomentum { postScroll(0, 0, scrollPhase: 0, momentumPhase: 3) }
        inMomentum = false
        momentumFinished = false
        gestureOpen = true
        scrollRemainder = (0, 0)
        let (x, y) = takeScroll(dx, dy)
        postScroll(x, y, scrollPhase: 1, momentumPhase: 0)
    }

    /// 取整数像素，小数部分留到下一次
    private func takeScroll(_ dx: Double, _ dy: Double) -> (Int32, Int32) {
        let tx = scrollRemainder.x + dx, ty = scrollRemainder.y + dy
        let ix = tx.rounded(.towardZero), iy = ty.rounded(.towardZero)
        scrollRemainder = (tx - ix, ty - iy)
        return (Int32(clamping: Int64(max(min(ix, 1e6), -1e6))), Int32(clamping: Int64(max(min(iy, 1e6), -1e6))))
    }

    private func postScroll(_ x: Int32, _ y: Int32, scrollPhase: Int64, momentumPhase: Int64) {
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                              wheel1: y, wheel2: x, wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
        e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        applyHeldFlags(e)
        e.post(tap: .cghidEventTap)
    }

    // MARK: - 按键

    /// 一个修饰键：通用标志位 + 区分左右的设备位 + 真实键码
    private struct Modifier: Hashable {
        let flag: UInt64
        let device: UInt64
        let code: CGKeyCode
        var flags: CGEventFlags { CGEventFlags(rawValue: flag | device) }
    }

    private enum Target {
        case key(CGKeyCode, extra: CGEventFlags)
        case modifier(Modifier)
        case character(String)
    }

    private struct Resolved {
        var mods: [Modifier]
        var target: Target
    }

    private static let cmd = Modifier(flag: CGEventFlags.maskCommand.rawValue, device: 0x08, code: CGKeyCode(kVK_Command))
    private static let shift = Modifier(flag: CGEventFlags.maskShift.rawValue, device: 0x02, code: CGKeyCode(kVK_Shift))
    private static let opt = Modifier(flag: CGEventFlags.maskAlternate.rawValue, device: 0x20, code: CGKeyCode(kVK_Option))
    private static let ctrl = Modifier(flag: CGEventFlags.maskControl.rawValue, device: 0x01, code: CGKeyCode(kVK_Control))

    private static func modifier(_ m: KeyMod) -> Modifier {
        switch m {
        case .ctrl: ctrl
        case .opt: opt
        case .shift: shift
        case .cmd: cmd
        }
    }

    /// 单独按住修饰键（按住说话之类）用的键名
    private static let modifierKeys: [String: Modifier] = [
        "cmd": cmd, "command": cmd, "shift": shift, "opt": opt, "option": opt, "alt": opt,
        "ctrl": ctrl, "control": ctrl,
        "fn": Modifier(flag: CGEventFlags.maskSecondaryFn.rawValue, device: 0, code: CGKeyCode(kVK_Function)),
        "rcmd": Modifier(flag: CGEventFlags.maskCommand.rawValue, device: 0x10, code: CGKeyCode(kVK_RightCommand)),
        "rshift": Modifier(flag: CGEventFlags.maskShift.rawValue, device: 0x04, code: CGKeyCode(kVK_RightShift)),
        "ropt": Modifier(flag: CGEventFlags.maskAlternate.rawValue, device: 0x40, code: CGKeyCode(kVK_RightOption)),
        "rctrl": Modifier(flag: CGEventFlags.maskControl.rawValue, device: 0x2000, code: CGKeyCode(kVK_RightControl)),
        "lcmd": cmd, "lshift": shift, "lopt": opt, "lctrl": ctrl,
    ]

    /// 键名 → ANSI 键码
    static let keyCodes: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "/": kVK_ANSI_Slash,
        ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
        "return": kVK_Return, "enter": kVK_Return, "escape": kVK_Escape, "esc": kVK_Escape,
        "tab": kVK_Tab, "space": kVK_Space, " ": kVK_Space,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
    ]

    /// 需要 ⇧ 才能打出的符号 → 对应的基础键
    private static let shiftedSymbols: [String: String] = [
        "~": "`", "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
        "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";",
        "\"": "'", "<": ",", ">": ".", "?": "/",
    ]

    /// 真键盘上这些键会带 fn（方向键还带 numericPad）标志，照着发
    private static func extraFlags(_ name: String) -> CGEventFlags {
        switch name {
        case "up", "down", "left", "right": [.maskNumericPad, .maskSecondaryFn]
        case "home", "end", "pageup", "pagedown", "forwarddelete": .maskSecondaryFn
        case _ where name.count >= 2 && name.hasPrefix("f") && Int(name.dropFirst()) != nil: .maskSecondaryFn
        default: []
        }
    }

    private func resolve(_ combo: KeyCombo) -> Resolved? {
        var mods = KeyMod.allCases.filter(combo.mods.contains).map(Self.modifier)   // ⌃⌥⇧⌘ 顺序
        let name = combo.key.count > 1 ? combo.key.lowercased() : combo.key
        if let m = Self.modifierKeys[name] { return Resolved(mods: mods, target: .modifier(m)) }
        if let code = Self.keyCodes[name] {
            return Resolved(mods: mods, target: .key(CGKeyCode(code), extra: Self.extraFlags(name)))
        }
        guard name.count == 1 else { return nil }
        // 大写字母、!@# 之类：基础键 + ⇧
        let base = Self.shiftedSymbols[name] ?? (name.lowercased() != name ? name.lowercased() : nil)
        if let base, let code = Self.keyCodes[base] {
            if !mods.contains(Self.shift) { mods.insert(Self.shift, at: mods.firstIndex(of: Self.cmd) ?? mods.endIndex) }
            return Resolved(mods: mods, target: .key(CGKeyCode(code), extra: []))
        }
        // 其他字符（中文、é…）没有键码，没有修饰键时直接当文字打出去
        return mods.isEmpty ? Resolved(mods: [], target: .character(name)) : nil
    }

    /// keyHold 按住中的组合
    private var held: [KeyCombo: Resolved] = [:]

    private func heldFlags() -> CGEventFlags {
        var f = CGEventFlags()
        for r in held.values {
            for m in r.mods { f.formUnion(m.flags) }
            if case .modifier(let m) = r.target { f.formUnion(m.flags) }
        }
        return f
    }

    private func applyHeldFlags(_ e: CGEvent) {
        if !held.isEmpty { e.flags = heldFlags() }
    }

    func key(_ combo: KeyCombo) {
        guard let r = resolve(combo) else {
            log.notice("未知按键：\(combo.key, privacy: .public)")
            return
        }
        if case .modifier = r.target { press(r, down: true); press(r, down: false); return }
        withASCIIInput {
            press(r, down: true)
            press(r, down: false)
        }
    }

    func keyHold(_ combo: KeyCombo, down: Bool) {
        if down {
            guard held[combo] == nil, let r = resolve(combo) else { return }
            if case .modifier = r.target { press(r, down: true) } else { withASCIIInput { press(r, down: true) } }
            held[combo] = r
        } else {
            // 没记录也照样松开，防止卡键
            guard let r = held.removeValue(forKey: combo) ?? resolve(combo) else { return }
            if case .modifier = r.target { press(r, down: false) } else { withASCIIInput { press(r, down: false) } }
        }
    }

    /// 按住 / 松开一组键（语音工具自己的快捷键，见 VoiceShortcut）：修饰键分左右，按顺序按下，松开时反过来。
    /// combo 只是记号：按下时记住实际按的键，之后用 keyHold(combo, down: false) 也能照它松开（断线时会这样）。
    /// 返回 false 表示有认不出的键，什么都没按
    @discardableResult
    func holdKeys(_ keys: [String], as combo: KeyCombo, down: Bool) -> Bool {
        guard down else { keyHold(combo, down: false); return true }
        guard held[combo] == nil else { return true }
        var mods: [Modifier] = []
        var target: Target?
        for name in keys {
            if let m = Self.modifierKeys[name] {
                mods.append(m)
            } else if target == nil, let code = Self.keyCodes[name] {
                target = .key(CGKeyCode(code), extra: Self.extraFlags(name))
            } else {
                log.notice("语音键里有认不出的键：\(name, privacy: .public)")
                return false
            }
        }
        // 只有修饰键（比如「右⌃ + 右⇧」「fn」）：最后一个当主键
        if target == nil, let last = mods.popLast() { target = .modifier(last) }
        guard let target else { return false }
        let r = Resolved(mods: mods, target: target)
        if case .modifier = target { press(r, down: true) } else { withASCIIInput { press(r, down: true) } }
        held[combo] = r
        return true
    }

    /// 按下：先逐个按修饰键（flagsChanged），再按主键；松开：反过来。
    /// 已经被 keyHold 按住的修饰键不重复按/松。
    private func press(_ r: Resolved, down: Bool) {
        let base = heldFlags()
        var mods = r.mods.filter { !base.contains($0.flags) }
        var flags = base
        for m in mods { flags.formUnion(m.flags) }

        if down {
            var f = base
            for m in mods {
                f.formUnion(m.flags)
                postFlagsChanged(m.code, flags: f)
                usleep(8_000)
            }
            switch r.target {
            case .key(let code, let extra):
                if !mods.isEmpty { usleep(4_000) }
                postKey(code, down: true, flags: flags.union(extra))
                usleep(12_000)
            case .modifier(let m):
                postFlagsChanged(m.code, flags: flags.union(m.flags))
                usleep(8_000)
            case .character(let s):
                postUnicode(s)
            }
        } else {
            switch r.target {
            case .key(let code, let extra):
                postKey(code, down: false, flags: flags.union(extra))
                usleep(6_000)
            case .modifier(let m):
                postFlagsChanged(m.code, flags: flags)
                usleep(6_000)
            case .character:
                break
            }
            while let m = mods.popLast() {
                var f = base
                for rest in mods { f.formUnion(rest.flags) }
                postFlagsChanged(m.code, flags: f)
                usleep(6_000)
            }
        }
    }

    private func postFlagsChanged(_ code: CGKeyCode, flags: CGEventFlags) {
        guard let e = CGEvent(source: source) else { return }
        e.type = .flagsChanged
        e.setIntegerValueField(.keyboardEventKeycode, value: Int64(code))
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }

    private func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }

    // MARK: - 文字

    func text(_ s: String, submit: Bool) {
        guard !s.isEmpty || submit else { return }
        withASCIIInput {
            for chunk in Self.chunks(s) {
                postUnicode(chunk)
                usleep(8_000)
            }
            if submit {
                if !s.isEmpty { usleep(50_000) }
                let ret = CGKeyCode(kVK_Return)
                postKey(ret, down: true, flags: [])
                usleep(10_000)
                postKey(ret, down: false, flags: [])
            }
        }
    }

    private func postUnicode(_ s: String) {
        var units = Array(s.utf16)
        guard !units.isEmpty else { return }
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
            e.flags = []
            e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            e.post(tap: .cghidEventTap)
        }
    }

    /// 切成每段不超过 max 个 UTF-16 单元，不拆开字符（超长的单个字符按标量拆）
    static func chunks(_ s: String, max: Int = 20) -> [String] {
        var out: [String] = []
        var cur = ""
        var n = 0
        func add(_ piece: String, _ len: Int) {
            if n + len > max, !cur.isEmpty { out.append(cur); cur = ""; n = 0 }
            cur += piece; n += len
        }
        for ch in s {
            let len = ch.utf16.count
            if len <= max { add(String(ch), len); continue }
            for scalar in ch.unicodeScalars { add(String(scalar), scalar.utf16.count) }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    // MARK: - 输入法

    /// 切换前的输入法；nil 表示当前没有替用户切换
    private var savedInputSource: TISInputSource?
    private var restoreWork: DispatchWorkItem?

    /// 中文输入法会把按键拿去做候选词，发键前临时切到 ABC。
    /// 最后一次按键 0.6 秒后才切回去，连续按键不会来回切，目标应用也有时间先处理完事件。
    private func withASCIIInput(_ body: () -> Void) {
        restoreWork?.cancel()
        restoreWork = nil
        if savedInputSource == nil, let previous = onMainSync({ Self.switchToASCII() }) {
            savedInputSource = previous
            usleep(30_000)
        }
        body()
        guard savedInputSource != nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.restoreInputSource() }
        restoreWork = work
        queue.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func restoreInputSource() {
        guard let s = savedInputSource else { return }
        savedInputSource = nil
        restoreWork = nil
        onMainSync { _ = TISSelectInputSource(s) }
    }

    /// 当前不是键盘布局（即输入法）时切到 ABC，返回切换前的输入法。必须在主线程调用：
    /// TIS 接口在后台线程调用会被系统断言直接终止进程。
    private static func switchToASCII() -> TISInputSource? {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        if let p = TISGetInputSourceProperty(current, kTISPropertyInputSourceID) {
            let id = Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
            if id.hasPrefix("com.apple.keylayout.") { return nil }
        }
        for target in ["com.apple.keylayout.ABC", "com.apple.keylayout.US"] {
            let filter = [kTISPropertyInputSourceID as String: target] as CFDictionary
            guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
                  let ascii = list.first else { continue }
            if TISSelectInputSource(ascii) == noErr { return current }
        }
        log.notice("找不到 ABC / US 键盘布局，按原输入法发送")
        return nil
    }
}

/// 在主线程同步执行（调用方不能是主线程正在等待的队列）
func onMainSync<T>(_ body: () -> T) -> T {
    Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
}
