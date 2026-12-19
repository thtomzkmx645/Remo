import ActivityKit
import AppIntents
import Foundation

// App 和小组件扩展共用：灵动岛（实时活动）的数据、支持的应用、按钮背后的操作。
// 按钮的操作都在 App 里执行（LiveActivityIntent），小组件扩展只负责画界面。

/// 灵动岛里能切换、能对着说话的应用：只有这三个。Mac 上一个都没装就不显示灵动岛
enum IslandApps {
    struct Entry: Hashable {
        /// 同一个应用可能有不同的包名（ChatGPT 新版桌面端用的是 com.openai.codex）
        let ids: [String]
        let name: String
        /// 小组件扩展里的图标
        let asset: String
    }

    static let all: [Entry] = [
        Entry(ids: ["com.google.antigravity"], name: "Antigravity", asset: "app-antigravity"),
        Entry(ids: ["com.openai.chat", "com.openai.codex"], name: "ChatGPT", asset: "app-chatgpt"),
        Entry(ids: ["com.anthropic.claudefordesktop"], name: "Claude", asset: "app-claude"),
    ]

    static var candidateIDs: [String] { all.flatMap(\.ids) }

    static func entry(_ id: String?) -> Entry? {
        guard let id else { return nil }
        return all.first { $0.ids.contains(id) }
    }

    /// Mac 上装了的那几个（每个应用取实际装的那个包名），按上面的顺序
    static func installed(in ids: [String]) -> [String] {
        let have = Set(ids)
        return all.compactMap { e in e.ids.first(where: have.contains) }
    }
}

/// Claude 等应用在 Mac 上弹出的「要你同意」：问题和几个按钮
struct IslandAsk: Codable, Hashable {
    struct Choice: Codable, Hashable {
        /// Mac 那边认这个 id 去按对应的按钮
        var id: String
        var title: String
        var positive: Bool
    }

    var id: String
    /// 哪个应用在问（包名）
    var app: String
    var appName: String
    var text: String
    /// 拒绝的在前，同意的在后
    var choices: [Choice]
}

struct RemoIslandAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable, Hashable {
            /// 待命：点麦克风开始说
            case ready
            /// 已经开了麦克风，正在连 Mac
            case connecting
            /// 正在听
            case listening
            /// 说完了，可以发送
            case done
            case failed
        }

        var phase: Phase = .ready
        /// 说的话打到哪个应用里
        var target: String?
        /// Mac 上装了的那几个
        var apps: [String] = []
        /// 开始听的时间（显示计时）
        var since: Date?
        /// 一句提示：已发送、连不上等
        var message: String?
        /// Mac 上的应用正在等你同意（有的话灵动岛先显示它，而不是麦克风）
        var ask: IslandAsk?
    }

    var macName: String
}

// MARK: - 按钮背后的操作

/// App 启动时把自己登记进来；小组件扩展里没有登记，也不会在那里执行
@MainActor protocol IslandActionHandling: AnyObject {
    func toggleVoice() async
    func send() async
    func switchApp(_ bundleID: String) async
    func answer(_ choiceID: String, positive: Bool) async
}

@MainActor enum IslandActions {
    static var handler: (any IslandActionHandling)?
}

/// 开始 / 结束说话：灵动岛、锁屏、控制中心、操作按钮都可以用
struct IslandVoiceIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Remo 说话"
    static let description = IntentDescription("对 Mac 说话：按一下开始，再按一下结束。说话时会暂停手机上正在放的声音。")

    @MainActor
    func perform() async throws -> some IntentResult {
        await IslandActions.handler?.toggleVoice()
        return .result()
    }
}

/// 发送：按目标应用的「发送」键（Claude、Antigravity、ChatGPT 都是回车）
struct IslandSendIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Remo 发送"
    static let description = IntentDescription("在 Mac 上按下当前应用的发送键。")

    @MainActor
    func perform() async throws -> some IntentResult {
        await IslandActions.handler?.send()
        return .result()
    }
}

/// 回答 Mac 上的「要你同意」（只在灵动岛里用）：Mac 直接按下对应的按钮
struct IslandAnswerIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Remo 回答"
    static let isDiscoverable = false

    @Parameter(title: "按钮") var choiceID: String
    @Parameter(title: "同意") var positive: Bool

    init() {}
    init(choiceID: String, positive: Bool) {
        self.choiceID = choiceID
        self.positive = positive
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        await IslandActions.handler?.answer(choiceID, positive: positive)
        return .result()
    }
}

/// 切到另一个应用（只在灵动岛里用）
struct IslandSwitchAppIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Remo 切换应用"
    static let isDiscoverable = false

    @Parameter(title: "应用") var bundleID: String

    init() {}
    init(bundleID: String) { self.bundleID = bundleID }

    @MainActor
    func perform() async throws -> some IntentResult {
        await IslandActions.handler?.switchApp(bundleID)
        return .result()
    }
}
