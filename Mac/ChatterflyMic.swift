import Foundation
import os

private let log = Logger(subsystem: "app.remo.mac", category: "mic")

/// 腾讯的 Chatterfly 输入法（语音输入）自己记着用哪个麦克风，不跟系统默认输入走：
/// 它的设置里固定成了 Mac 自带麦克风，Remo 只切系统麦克风时它照样听 Mac 的。
/// 所以从手机说话时，用它自己设置窗口改麦克风时发的那条通知让它换到手机（虚拟麦克风），
/// 说完再换回原来的（它收到后自己会存盘，下次录音就用新的）。
enum ChatterflyMic {
    private static let notification = Notification.Name("com.tencent.yuanbao.speech.ipc.microphoneChanged")
    /// 换之前它用的是哪个麦克风（存下来，Remo 中途退出 / 崩溃后下次启动也能换回去）
    private static let savedKey = "chatterfly.originalMic"
    private static let fallbackUID = "BuiltInMicrophoneDevice"

    static var installed: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "/Library/Input Methods/Chatterfly.app")
            || fm.fileExists(atPath: NSHomeDirectory() + "/Library/Input Methods/Chatterfly.app")
    }

    /// 它现在选的麦克风（读它的设置文件；它改了以后一两秒内才会存盘，只用来记原来的值）
    static func currentUID() -> String? {
        preferences()?["kSGSpeechAudioInputDeviceUID"] as? String
    }

    /// 它当前登录用户的设置（UserPreferences.plist）。只读设置项，不碰词库和输入记录
    static func preferences() -> [String: Any]? {
        let base = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/Chatterfly/InputMethod")
        let fm = FileManager.default
        var files: [URL] = []
        if let users = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) {
            for dir in users where dir.lastPathComponent.hasSuffix(".users") {
                for u in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                    files.append(u.appendingPathComponent("UserPreferences.plist"))
                }
            }
        }
        // 最近改过的那个是当前登录的用户
        let newest = files
            .compactMap { f -> (URL, Date)? in
                guard let d = (try? fm.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date else { return nil }
                return (f, d)
            }
            .max { $0.1 < $1.1 }?.0
        guard let newest, let data = try? Data(contentsOf: newest) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    /// 让它改用 uid 这个麦克风。返回 false 表示没装 Chatterfly
    @discardableResult
    static func switchTo(_ uid: String) -> Bool {
        guard installed else { return false }
        let defaults = UserDefaults.standard
        if defaults.string(forKey: savedKey) == nil {
            // 记下原来的；读到的已经是要换的那个（上次没换回去），就当原来是 Mac 自带麦克风
            let cur = currentUID()
            defaults.set(cur == nil || cur == uid ? fallbackUID : cur!, forKey: savedKey)
        }
        post(uid)
        log.notice("Chatterfly 的麦克风临时换到手机")
        return true
    }

    /// 换回原来的麦克风
    static func restore() {
        let defaults = UserDefaults.standard
        guard let original = defaults.string(forKey: savedKey) else { return }
        defaults.removeObject(forKey: savedKey)
        post(original)
        log.notice("Chatterfly 的麦克风已换回原来的（\(original, privacy: .public)）")
    }

    /// Remo 启动时：上次换了没换回去（中途退出、崩溃）就换回去
    static func recoverIfNeeded() {
        guard installed else { return }
        if UserDefaults.standard.string(forKey: savedKey) != nil {
            restore()
        } else if currentUID() == PhoneMic.recordUID {
            post(fallbackUID)
            log.notice("Chatterfly 还在用手机麦克风，换回 Mac 自带麦克风")
        }
    }

    private static func post(_ uid: String) {
        let payload: [String: Any] = ["deviceUID": uid, "requestID": UUID().uuidString]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        DistributedNotificationCenter.default().postNotificationName(
            notification, object: nil, userInfo: ["p": json], deliverImmediately: true)
    }
}

/// Chatterfly 是不是正在录音 / 识别：它每次在「闲」和「忙」之间切换都会广播 voiceActiveState。
/// 从忙变回闲，说明这次说的字已经打进输入框了；它忙的时候还会吞掉 Esc（按 Esc 就是取消这次）。
final class ChatterflyVoiceState: NSObject, @unchecked Sendable {
    static let shared = ChatterflyVoiceState()
    private static let name = Notification.Name("com.tencent.yuanbao.speech.ipc.voiceActiveState")

    private let lock = NSLock()
    private var isActive = false
    private var changed = Date.distantPast
    private let queue = DispatchQueue(label: "app.remo.chatterfly")

    /// 现在忙不忙
    var active: Bool { lock.withLock { isActive } }

    func start() {
        // Remo 在后台也要马上收到（默认在后台会攒着不发）
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(received(_:)), name: Self.name,
                                                            object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func received(_ n: Notification) {
        guard let json = n.userInfo?["p"] as? String, let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = obj["voiceActive"] as? Bool else { return }
        lock.withLock { isActive = value; changed = Date() }
        log.debug("Chatterfly \(value ? "开始忙" : "闲下来了", privacy: .public)")
    }

    /// 松开说话键以后，等 Chatterfly 把字打完：since（按下的时刻）之后它变化过、现在又闲了，就算打完。
    /// 它一直没动静（不是用它在说话）就等 fallback 秒；最多等 timeout 秒。done 的参数：是不是等到了它的信号
    func whenDone(since: Date, fallback: TimeInterval = 0.8, timeout: TimeInterval = 10,
                  _ done: @escaping @Sendable (Bool) -> Void) {
        let start = Date()
        func check() {
            let (busy, at) = lock.withLock { (isActive, changed) }
            let waited = Date().timeIntervalSince(start)
            if !busy, at >= since {
                // 闲下来以后字可能还在往输入框里落，再等一下
                queue.asyncAfter(deadline: .now() + 0.15) { done(true) }
                return
            }
            if (!busy && waited >= fallback) || waited >= timeout {
                done(false)
                return
            }
            queue.asyncAfter(deadline: .now() + 0.03, execute: check)
        }
        queue.async(execute: check)
    }
}

/// Chatterfly 的语音输入快捷键（它的设置里叫 YBSpeechShortcut_voice，比如「左⌥ + C」「右⌃ + 右⇧」）。
/// 手机按住说话时 Mac 照它按住，松开时松开（Chatterfly 的每种快捷键都支持按住说话、松开结束），
/// 这样不用在手机上另外设语音键，换了 Mac、在 Chatterfly 里改了快捷键都跟得上
enum ChatterflyShortcut {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: VoiceShortcut?

    /// 读一遍它现在的设置；没装、读不到或认不出时返回上次读到的（都没有就是 nil）
    static func voice() -> VoiceShortcut? {
        guard ChatterflyMic.installed else { return nil }
        let fresh = ChatterflyMic.preferences()?["YBSpeechShortcut_voice"].flatMap { VoiceShortcut(chatterfly: $0) }
        lock.lock(); defer { lock.unlock() }
        if let fresh {
            if fresh != last { log.notice("Chatterfly 的语音键：\(fresh.display, privacy: .public)") }
            last = fresh
        }
        return last
    }
}
