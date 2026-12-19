import AppKit
import os

private let log = Logger(subsystem: "app.remo.mac", category: "apps")

/// 应用列表、图标、激活和切换。全部在主线程使用。
final class AppCatalog {
    private var iconCache: [String: Data] = [:]

    /// 固定的应用在前（只要已安装的，标上是否在运行），后面是其他正在运行的普通应用
    func apps(favorites: [String]) -> [AppInfo] {
        dispatchPrecondition(condition: .onQueue(.main))
        var seen = Set<String>()
        var out: [AppInfo] = []
        for id in favorites where seen.insert(id).inserted {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first { !$0.isTerminated }
            out.append(AppInfo(bundleID: id, name: running?.localizedName ?? Self.displayName(url),
                               icon: icon(id, url), running: running != nil))
        }
        for app in Self.regularApps() {
            guard let id = app.bundleIdentifier, seen.insert(id).inserted, let url = app.bundleURL else { continue }
            out.append(AppInfo(bundleID: id, name: app.localizedName ?? Self.displayName(url),
                               icon: icon(id, url), running: true))
        }
        return out
    }

    /// 正在运行、在程序坞里显示的应用，按启动顺序（和程序坞一致，循环切换时顺序稳定）
    static func regularApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.bundleIdentifier != nil }
            .sorted { ($0.launchDate ?? .distantFuture) < ($1.launchDate ?? .distantFuture) }
    }

    /// 返回 false 表示没找到这个应用
    @discardableResult
    static func activate(bundleID: String) -> Bool {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated }) {
            activate(app)
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            open(url)
        } else {
            log.notice("找不到应用 \(bundleID, privacy: .public)")
            return false
        }
        return true
    }

    /// 切到下一个/上一个普通应用（相对当前前台应用），返回目标应用；没得切时返回 nil
    @discardableResult
    static func cycle(forward: Bool) -> NSRunningApplication? {
        let apps = regularApps()
        guard !apps.isEmpty else { return nil }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let next: NSRunningApplication
        if let i = apps.firstIndex(where: { $0.processIdentifier == front }) {
            guard apps.count > 1 else { return nil }
            next = apps[(i + (forward ? 1 : apps.count - 1)) % apps.count]
        } else {
            next = forward ? apps[0] : apps[apps.count - 1]
        }
        activate(next)
        return next
    }

    /// 后台应用发起的激活请求系统可能不理（macOS 14 起的协作式激活），
    /// 0.25 秒后还没到前台就改用 LaunchServices 打开（和点程序坞图标一样）
    private static func activate(_ app: NSRunningApplication) {
        if app.isHidden { app.unhide() }
        app.activate(options: [.activateAllWindows])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier,
                  !app.isTerminated, let url = app.bundleURL else { return }
            open(url)
        }
    }

    private static func open(_ url: URL) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, error in
            if let error { log.error("打开 \(url.path, privacy: .public) 失败：\(error.localizedDescription, privacy: .public)") }
        }
    }

    private static func displayName(_ url: URL) -> String {
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    /// 128×128 PNG，按 bundle id 缓存
    private func icon(_ bundleID: String, _ url: URL) -> Data? {
        if let d = iconCache[bundleID] { return d }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        let px = 128
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = NSSize(width: px, height: px)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: px, height: px), from: .zero, operation: .copy, fraction: 1)
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let png = rep.representation(using: .png, properties: [:])
        iconCache[bundleID] = png
        return png
    }
}
