import AppKit
import ApplicationServices
import os

/// 盯着 Claude / ChatGPT / Antigravity：界面上同时出现「允许 / 同意 / 运行」和「拒绝 / 不允许」这类按钮时，
/// 就是它在等你同意。用辅助功能读窗口里的按钮（Remo 本来就有辅助功能权限），把问题和按钮发给手机，
/// 手机上（灵动岛）点哪个，这边就按哪个（AXPress，不用切窗口、不靠快捷键）。
final class ApprovalWatcher {
    var onChange: (([PendingAsk]) -> Void)?

    private let log = Logger(subsystem: "app.remo.mac", category: "approval")
    private let queue = DispatchQueue(label: "app.remo.approval", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var last: [PendingAsk] = []
    /// 按钮 id → 界面元素（按的时候用）
    private var elements: [String: AXUIElement] = [:]
    /// 已经打开了 Electron 辅助功能的进程
    private var enabled: Set<pid_t> = []
    #if DEBUG
    private var lastDump: [String: String] = [:]
    #endif

    static let watched = ["com.anthropic.claudefordesktop", "com.openai.codex", "com.openai.chat", "com.google.antigravity"]

    // 按钮标题去掉快捷键提示后，整个标题要等于其中一个（不用开头匹配：「Run in background」「No folder」不算）
    private static let positive: Set<String> = ["allow once", "allow for this chat", "allow always", "always allow", "allow",
                                                "approve for this session", "approve once", "approve", "accept all", "accept", "run", "run command",
                                                "yes", "yes, allow", "yes, proceed",
                                                "允许一次", "总是允许", "始终允许", "允许", "同意", "批准", "接受", "全部接受", "运行", "是"]
    private static let negative: Set<String> = ["don't allow", "do not allow", "deny", "decline", "reject all", "reject", "no", "skip",
                                                "不允许", "拒绝", "全部拒绝", "跳过", "否"]

    var current: [PendingAsk] { queue.sync { last } }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1.5, leeway: .milliseconds(300))
            t.setEventHandler { [weak self] in self?.scan() }
            t.resume()
            timer = t
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel(); timer = nil
            last = []
            elements = [:]
        }
    }

    /// 手机上点了某个按钮
    func press(buttonID: String) -> Bool {
        queue.sync {
            guard let el = elements[buttonID] else {
                log.notice("要按的按钮已经不在了：\(buttonID, privacy: .public)")
                return false
            }
            let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
            log.notice("按下：\(buttonID, privacy: .public)（结果 \(err.rawValue)）")
            // 按完马上再看一次，界面变了就尽快告诉手机
            queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.scan() }
            return err == .success
        }
    }

    // MARK: 扫描

    private struct Found {
        var title: String
        var element: AXUIElement
        var positive: Bool
    }

    private func scan() {
        guard AXIsProcessTrusted() else { return }
        var asks: [PendingAsk] = []
        var els: [String: AXUIElement] = [:]
        for id in Self.watched {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated })
            else { continue }
            let pid = app.processIdentifier
            let ax = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(ax, 0.3)
            if !enabled.contains(pid) {
                // Electron 应用默认不建辅助功能树，要先打开
                AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                enabled.insert(pid)
            }
            let started = Date()
            var budget = 20_000
            var buttons: [(String, AXUIElement)] = []
            for w in Self.children(ax, kAXWindowsAttribute) {
                collect(w, depth: 0, budget: &budget, into: &buttons)
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            #if DEBUG
            let dump = buttons.map(\.0).joined(separator: " | ")
            if lastDump[id] != dump {
                lastDump[id] = dump
                log.debug("扫描 \(id, privacy: .public)：\(20_000 - budget) 个元素，\(ms) ms，按钮 \(buttons.count) 个：\(String(dump.prefix(1500)))")
            }
            #endif
            if ms > 800 { log.notice("扫描 \(id, privacy: .public) 用了 \(ms) ms") }

            let found = buttons.compactMap { t, e -> Found? in
                let n = Self.normalize(t)
                if Self.negative.contains(n) { return Found(title: t, element: e, positive: false) }
                if Self.positive.contains(n) { return Found(title: t, element: e, positive: true) }
                return nil
            }
            guard found.contains(where: \.positive), found.contains(where: { !$0.positive }) else { continue }
            // 同一张卡片里的：从第一个「同意」往上找，找到同时包含「拒绝」的那一层
            let pos = found.first(where: \.positive)!
            // 「同意」和「拒绝」要在同一张小卡片里（往上 6 层以内碰头），否则只是界面上碰巧各有一个
            guard let card = Self.container(of: pos.element, containing: found.filter { !$0.positive }.map(\.element)) else { continue }
            let inCard = found.filter { Self.isDescendant($0.element, of: card) }
            let picked = Array((inCard.filter(\.positive).prefix(2) + inCard.filter { !$0.positive }.prefix(1)))
            let text = Self.text(in: card)
            let appName = app.localizedName ?? id
            let askID = "\(id)|\(text)|\(picked.map(\.title).joined(separator: ","))"
            var pb: [PendingButton] = []
            for f in picked {
                let bid = "\(id)#\(f.title)"
                els[bid] = f.element
                pb.append(PendingButton(id: bid, title: Self.clean(f.title), positive: f.positive))
            }
            asks.append(PendingAsk(id: askID, bundleID: id, appName: appName, text: text, buttons: pb))
        }
        elements = els
        if asks != last {
            last = asks
            if asks.isEmpty { log.notice("没有等你同意的了") }
            for a in asks {
                log.notice("\(a.appName, privacy: .public) 在等你同意：\(a.text, privacy: .public)（\(a.buttons.map(\.title).joined(separator: " / "), privacy: .public)）")
            }
            onChange?(asks)
        }
    }

    private func collect(_ e: AXUIElement, depth: Int, budget: inout Int, into out: inout [(String, AXUIElement)]) {
        guard budget > 0, depth < 90 else { return }
        budget -= 1
        let role = Self.string(e, kAXRoleAttribute)
        if role == kAXButtonRole as String {
            let t = Self.string(e, kAXTitleAttribute) ?? Self.string(e, kAXDescriptionAttribute) ?? ""
            if !t.isEmpty, Self.isEnabled(e) { out.append((t, e)) }
            return
        }
        for c in Self.children(e, kAXChildrenAttribute) {
            collect(c, depth: depth + 1, budget: &budget, into: &out)
        }
    }

    // MARK: 小工具

    private static func string(_ e: AXUIElement, _ attr: String) -> String? {
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (s?.isEmpty ?? true) ? nil : s
    }

    private static func children(_ e: AXUIElement, _ attr: String) -> [AXUIElement] {
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return [] }
        return (v as? [AXUIElement]) ?? []
    }

    private static func parent(_ e: AXUIElement) -> AXUIElement? {
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &v) == .success, let v else { return nil }
        return (v as! AXUIElement)
    }

    private static func isEnabled(_ e: AXUIElement) -> Bool {
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(e, kAXEnabledAttribute as CFString, &v) == .success else { return true }
        return (v as? Bool) ?? true
    }

    private static func isDescendant(_ e: AXUIElement, of ancestor: AXUIElement) -> Bool {
        var cur: AXUIElement? = e
        for _ in 0..<30 {
            guard let c = cur else { return false }
            if CFEqual(c, ancestor) { return true }
            cur = parent(c)
        }
        return false
    }

    /// 从 e 往上找，第一个同时包含 others 里任意一个的祖先（就是这张提示卡片）
    private static func container(of e: AXUIElement, containing others: [AXUIElement]) -> AXUIElement? {
        var cur = parent(e)
        for _ in 0..<6 {
            guard let c = cur else { return nil }
            if others.contains(where: { isDescendant($0, of: c) }) { return c }
            cur = parent(c)
        }
        return nil
    }

    /// 卡片里的文字，拼成一句（最多 120 个字）
    private static func text(in card: AXUIElement) -> String {
        var parts: [String] = []
        var budget = 400
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard budget > 0, depth < 20, parts.joined().count < 160 else { return }
            budget -= 1
            let role = string(e, kAXRoleAttribute)
            if role == kAXButtonRole as String { return }
            if role == kAXStaticTextRole as String, let v = string(e, kAXValueAttribute) ?? string(e, kAXDescriptionAttribute) {
                parts.append(v)
            }
            for c in children(e, kAXChildrenAttribute) { walk(c, depth + 1) }
        }
        walk(card, 0)
        let s = parts.joined(separator: " ").replacingOccurrences(of: "\n", with: " ")
        return String(s.prefix(120))
    }

    /// 去掉快捷键提示（⌘↵、Esc 之类）和多余空白，小写
    private static func normalize(_ t: String) -> String {
        clean(t).lowercased()
    }

    private static func clean(_ t: String) -> String {
        var s = t
        for sym in ["⌘", "⇧", "⌥", "⌃", "↵", "⏎", "⎋", "Esc", "Enter", "Return"] { s = s.replacingOccurrences(of: sym, with: " ") }
        s = s.replacingOccurrences(of: "\n", with: " ")
        return s.split(separator: " ").joined(separator: " ").trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
    }
}
