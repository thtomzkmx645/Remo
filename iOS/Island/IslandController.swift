import ActivityKit
import UIKit

/// App 里唯一的一份数据和连接：界面、灵动岛按钮（App 在后台时由系统唤起）用的都是它
@MainActor
final class AppModel {
    static let shared = AppModel()
    let store: Store
    let link: MacLink

    private init() {
        store = Store()
        link = MacLink(store: store)
    }
}

/// 灵动岛：连上的 Mac 装了 Antigravity / ChatGPT / Claude 之一时，常驻一个「Remo 待命」的实时活动。
/// 在别的应用里（比如刷抖音）点灵动岛的麦克风：
/// 1. 先打开手机麦克风——系统会让抖音这类正在放声音的应用暂停，Remo 也因此能在后台一直跑
/// 2. 连上 Mac（App 退到后台时连接已经断了），把目标应用切到前台，按下语音键
/// 3. 再点一下结束；可以点「发送」，也可以切到另外两个应用
@MainActor
final class IslandController: IslandActionHandling {
    static let shared = IslandController()
    typealias State = RemoIslandAttributes.ContentState

    private var store: Store { AppModel.shared.store }
    private var link: MacLink { AppModel.shared.link }

    private var activity: Activity<RemoIslandAttributes>?
    private var state = State()
    /// 每次开始 / 结束说话加一：异步等待回来时用它判断这一次是不是已经过时了
    private var session = 0
    private var watchdog: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    /// 灵动岛正在用连接：App 退到后台时先别断开（结束后自己断）
    private(set) var busy = false

    private static let appsKey = "island.apps"

    // MARK: 推送（Remo 在后台被挂起、连不上时，Mac 用 Apple 推送直接更新灵动岛）

    private var activityToken: String?
    private var startToken: String?
    private var tokenTask: Task<Void, Never>?
    private var watchedActivityID: String?
    /// 这一版代码开的实时活动的 id（能推送就带推送）。以前的版本开的要换掉
    private static let pushActivityKey = "island.pushActivity"

    /// App 启动时调一次
    func setUp() {
        link.onWelcome = { [weak self] in self?.reportPush() }
        // 远程开启用的 token：灵动岛被关掉、或者开满 8 小时被系统结束后，Mac 靠它重新开一个
        Task { [weak self] in
            for await data in Activity<RemoIslandAttributes>.pushToStartTokenUpdates {
                guard let self else { return }
                let hex = data.hexString
                guard hex != self.startToken else { continue }
                self.startToken = hex
                diag("灵动岛：拿到远程开启 token")
                self.reportPush(wake: true)
            }
        }
        // Mac 用推送开了一个新的：接管它，把它的 token 交给 Mac（系统会为此在后台唤醒 Remo）
        Task { [weak self] in
            for await a in Activity<RemoIslandAttributes>.activityUpdates {
                guard let self, a.id != self.activity?.id, a.activityState == .active else { continue }
                diag("灵动岛：Mac 推送开了一个新的实时活动")
                self.activity = a
                self.state = a.content.state
                UserDefaults.standard.set(a.id, forKey: Self.pushActivityKey)
                self.watchToken(a)
            }
        }
    }

    /// App 回到前台 / 退到后台
    func sceneChanged(active: Bool) {
        syncFromActivity()
        reportPush()
    }

    private func watchToken(_ a: Activity<RemoIslandAttributes>) {
        guard watchedActivityID != a.id else { return }
        watchedActivityID = a.id
        activityToken = a.pushToken?.hexString
        tokenTask?.cancel()
        tokenTask = Task { [weak self] in
            for await data in a.pushTokenUpdates {
                guard let self, !Task.isCancelled else { return }
                let hex = data.hexString
                guard hex != self.activityToken || self.reportedToken != hex else { continue }
                self.activityToken = hex
                diag("灵动岛：拿到推送 token")
                self.reportPush(wake: true)
            }
        }
    }

    private var reportedToken: String?

    private func pushInfo() -> IslandPushInfo {
        IslandPushInfo(bundleID: Bundle.main.bundleIdentifier ?? "app.remo.ios",
                       activityToken: liveActivity() != nil ? activityToken : nil,
                       startToken: startToken,
                       state: try? JSONEncoder().encode(state),
                       foreground: UIApplication.shared.applicationState == .active)
    }

    /// 把推送 token 和灵动岛现在的内容告诉 Mac。
    /// wake：系统在后台给了新 token、而这时没连着 Mac，就临时连一下送过去
    func reportPush(wake: Bool = false) {
        if link.isReady {
            let info = pushInfo()
            reportedToken = info.activityToken
            link.send(.island(info))
            return
        }
        guard wake, UIApplication.shared.applicationState != .active, link.mac != nil || store.pairedMacs.isEmpty == false else { return }
        Task {
            hold()
            if await connect() {
                let info = pushInfo()
                reportedToken = info.activityToken
                link.send(.island(info))
                diag("灵动岛：在后台把推送 token 交给了 Mac")
            }
            releaseLater()
        }
    }

    /// Remo 被挂起时 Mac 可能推送改过灵动岛：动手之前先以灵动岛上现在显示的为准
    private func syncFromActivity() {
        guard let a = liveActivity() else { return }
        let s = a.content.state
        if s != state, state.phase != .listening, state.phase != .connecting { state = s }
    }

    // MARK: 等你同意

    /// Mac 发来新的「等你同意」列表：有的话灵动岛换成拒绝 / 同意，没了就回到麦克风
    func asksChanged(_ asks: [PendingAsk]) {
        let pick = asks.first(where: { $0.bundleID == state.target }) ?? asks.first
        let ask = pick.map { IslandAsk(id: $0.id, app: $0.bundleID, appName: $0.appName,
                                       text: String($0.text.prefix(140)), choices: Self.choices(for: $0)) }
        guard ask != state.ask else { return }
        let isNew = ask != nil && ask?.id != state.ask?.id
        if ask != nil { ensureActivity() }
        var s = state
        s.ask = ask
        if let ask, isNew {
            diag("灵动岛：\(ask.appName) 在等你同意（\(ask.choices.map(\.title).joined(separator: " / "))）")
            push(s, alert: (ask.appName + " 在等你同意", ask.text.isEmpty ? "点开灵动岛选拒绝或同意" : ask.text))
        } else {
            push(s)
        }
    }

    func answer(_ choiceID: String, positive: Bool) async {
        syncFromActivity()
        hold()
        let askID = state.ask?.id ?? link.asks.first(where: { $0.buttons.contains { $0.id == choiceID } })?.id
        link.markAnswered(askID)
        var s = state
        s.ask = nil
        if s.phase != .listening, s.phase != .connecting {
            s.phase = .ready
            s.message = positive ? "已同意" : "已拒绝"
        }
        push(s)
        #if DEBUG
        if choiceID.hasPrefix("fake#") { diag("灵动岛：假的同意请求，不发给 Mac"); releaseLater(); return }
        #endif
        guard await connect() else { fail("连不上 Mac，没能\(positive ? "同意" : "拒绝")"); return }
        link.send(.answer(buttonID: choiceID))
        diag("灵动岛：\(positive ? "同意" : "拒绝")（\(choiceID)）")
        releaseLater()
    }

    static func choices(for a: PendingAsk) -> [IslandAsk.Choice] {
        a.displayButtons.map { .init(id: $0.id, title: $0.title, positive: $0.positive) }
    }

    // MARK: 待命（App 在前台、连上 Mac 后调用）

    /// 按 Mac 上装没装这三个应用，开始、更新或结束实时活动
    func refresh() {
        guard link.isConnected, !link.apps.isEmpty else { return }
        let installed = IslandApps.installed(in: link.apps.map(\.bundleID))
        UserDefaults.standard.set(installed, forKey: Self.appsKey)
        guard !installed.isEmpty else {
            diag("灵动岛：Mac 上没有 Antigravity / ChatGPT / Claude，不显示")
            end()
            return
        }
        var s = state
        s.apps = installed
        s.target = pickTarget(installed, current: s.target)
        if s.phase == .failed, !busy { s.phase = .ready; s.message = nil }
        if let a = liveActivity(), UserDefaults.standard.string(forKey: Self.pushActivityKey) != a.id {
            diag("灵动岛：以前开的实时活动不能推送，换一个")
            state = s
            restartActivity()
        } else if liveActivity() == nil {
            start(s)
        } else if s != state {
            push(s)
        }
    }

    /// Mac 的前台应用换了：是这三个之一就跟着换目标
    func frontChanged(_ id: String?) {
        guard let id, state.apps.contains(id), state.target != id,
              state.phase != .listening, state.phase != .connecting else { return }
        var s = state
        s.target = id
        push(s)
    }

    // MARK: 按钮

    func toggleVoice() async {
        syncFromActivity()
        switch state.phase {
        case .connecting, .listening: await stopVoice(thenSend: false)
        default: await startVoice()
        }
    }

    func send() async {
        syncFromActivity()
        // 还在说：先结束，等 Mac 把字打完再发
        if state.phase == .listening || state.phase == .connecting {
            await stopVoice(thenSend: true)
            return
        }
        await sendNow()
    }

    func switchApp(_ bundleID: String) async {
        syncFromActivity()
        hold()
        var s = state
        s.target = bundleID
        if s.phase == .failed { s.phase = .ready }
        s.message = nil
        push(s)
        guard await connect() else { fail("连不上 Mac"); return }
        link.send(.activateApp(bundleID: bundleID))
        diag("灵动岛：切到 \(bundleID)")
        releaseLater()
    }

    // MARK: 说话

    private func startVoice() async {
        hold()
        session += 1
        let my = session
        ensureActivity()
        guard MicStreamer.permission == .granted else {
            fail("先打开 Remo 按一次说话，允许使用麦克风")
            return
        }
        // 先开麦克风：抖音等会暂停，Remo 在后台也不会被挂起
        if !link.islandMicStart() {
            // 系统要求录音时有实时活动：重新开一个再试一次
            diag("灵动岛：开麦克风失败（\(link.micError ?? "-")），重开实时活动再试")
            restartActivity()
            guard link.islandMicStart() else {
                fail(link.micError ?? "开不了麦克风")
                return
            }
        }
        update { $0.phase = .connecting; $0.message = nil; $0.since = nil }
        let ok = await connect()
        guard session == my, state.phase == .connecting else { return }
        guard ok else {
            link.islandMicStop()
            fail("连不上 Mac")
            return
        }
        guard link.macSupportsPhoneMic else {
            link.islandMicStop()
            fail("这台 Mac 没装虚拟麦克风，用不了手机麦克风")
            return
        }
        // 说的话要打进目标应用：不在前台就先切过去
        if let t = state.target, link.frontBundleID != t {
            link.send(.activateApp(bundleID: t))
            try? await Task.sleep(for: .milliseconds(450))
            guard session == my, state.phase == .connecting else { return }
        }
        link.islandVoiceDown(store.settings.voiceKey)
        update { $0.phase = .listening; $0.since = .now }
        startWatchdog(my)
        // Mac 会马上回复有没有切到手机麦克风：没切过去就停下来说清楚，别悄悄用 Mac 的麦克风
        try? await Task.sleep(for: .milliseconds(900))
        guard session == my, state.phase == .listening else { return }
        if !link.voiceUsesPhoneMic {
            link.voiceUp()
            fail("Mac 没能切到手机麦克风")
        }
    }

    private func stopVoice(thenSend: Bool) async {
        session += 1
        watchdog?.cancel()
        hold()
        let wasListening = state.phase == .listening
        if wasListening {
            let wantSend = thenSend || store.settings.submitAfterVoice
            update { $0.phase = .done; $0.message = nil; $0.since = nil }
            diag("灵动岛：说完了")
            if wantSend {
                // 0.25 秒后松开语音键、关麦克风（抖音可以接着放），然后等 Mac 说识别出来的字打完了
                // （Chatterfly 会告诉 Mac；别的语音工具按时间估）再发送
                let go = await withCheckedContinuation { c in
                    link.voiceUp(.awaitText) { c.resume(returning: $0) }
                }
                if go, state.phase == .done { await sendNow() }
                return
            }
            link.voiceUp()   // 0.25 秒后松开语音键、关麦克风（抖音可以接着放）
        } else {
            link.islandMicStop()
            update { $0.phase = .ready; $0.message = nil; $0.since = nil }
        }
        releaseLater()
    }

    private func sendNow() async {
        hold()
        guard await connect() else { fail("连不上 Mac"); return }
        let target = state.target ?? link.frontBundleID
        if let t = state.target, link.frontBundleID != t {
            link.send(.activateApp(bundleID: t))
            try? await Task.sleep(for: .milliseconds(350))
        }
        let sc = store.profile(for: target).shortcuts.first(where: \.prominent)
        link.send(sc?.action.message ?? .key(KeyCombo(key: "return")))
        diag("灵动岛：发送")
        update { $0.phase = .ready; $0.message = "已发送"; $0.since = nil }
        releaseLater()
    }

    /// 听的时候盯着连接：断了就停下来；最长 5 分钟
    private func startWatchdog(_ my: Int) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            let started = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.session == my, self.state.phase == .listening else { return }
                if !self.link.isReady {
                    self.link.islandMicStop()
                    self.fail("和 Mac 的连接断了")
                    return
                }
                if Date().timeIntervalSince(started) > 300 {
                    await self.stopVoice(thenSend: false)
                    return
                }
            }
        }
    }

    private func fail(_ message: String) {
        diag("灵动岛：\(message)")
        update { $0.phase = .failed; $0.message = message; $0.since = nil }
        releaseLater()
    }

    // MARK: 连接和后台

    private func connect() async -> Bool {
        if link.isReady { return true }
        link.resume()
        return await link.waitReady(timeout: 8)
    }

    /// 开始用连接：App 在后台也多跑一会儿
    private func hold() {
        busy = true
        idleTask?.cancel()
        idleTask = nil
        if bgTask == .invalid {
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "remo.island") { [weak self] in
                Task { @MainActor in self?.release() }
            }
        }
    }

    /// 用完了：留 20 秒（方便接着点发送、切应用），之后 App 还在后台就断开连接
    private func releaseLater() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, !Task.isCancelled else { return }
            self.release()
        }
    }

    private func release() {
        guard state.phase != .listening, state.phase != .connecting else { return }
        busy = false
        if UIApplication.shared.applicationState == .background { link.suspend() }
        if state.phase == .ready, state.message != nil { update { $0.message = nil } }
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    // MARK: 实时活动

    private func liveActivity() -> Activity<RemoIslandAttributes>? {
        if let a = activity, a.activityState == .active || a.activityState == .stale { return a }
        activity = Activity<RemoIslandAttributes>.activities.first { $0.activityState == .active }
        if let a = activity {
            state = a.content.state
            if UserDefaults.standard.string(forKey: Self.pushActivityKey) == a.id { watchToken(a) }
        }
        return activity
    }

    /// 结束现在的实时活动，马上用同样的内容再开一个
    private func restartActivity() {
        let old = Activity<RemoIslandAttributes>.activities
        activity = nil
        start(state)
        Task { for a in old where a.id != activity?.id { await a.end(nil, dismissalPolicy: .immediate) } }
    }

    private func start(_ s: State) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            diag("灵动岛：系统设置里关掉了实时活动")
            return
        }
        do {
            let attrs = RemoIslandAttributes(macName: link.mac?.name ?? "Mac")
            let content = ActivityContent(state: s, staleDate: nil)
            let a: Activity<RemoIslandAttributes>
            do {
                a = try Activity.request(attributes: attrs, content: content, pushType: .token)
            } catch {
                // 没有推送能力（免费开发者账号签的版本）：不带推送开，Remo 在前台或刚用过时照样能更新
                diag("灵动岛：这个版本不能用推送（\(error.localizedDescription)），先不带推送")
                a = try Activity.request(attributes: attrs, content: content)
            }
            activity = a
            state = s
            UserDefaults.standard.set(a.id, forKey: Self.pushActivityKey)
            watchToken(a)
            diag("灵动岛：已开始待命")
        } catch {
            diag("灵动岛：开不了实时活动：\(error)")
        }
    }

    /// 从控制中心、操作按钮开始说话时，灵动岛可能还没开：补开一个（录音时必须有实时活动）
    private func ensureActivity() {
        guard liveActivity() == nil else { return }
        var s = state
        if s.apps.isEmpty { s.apps = UserDefaults.standard.stringArray(forKey: Self.appsKey) ?? [] }
        s.target = pickTarget(s.apps, current: s.target)
        start(s)
    }

    private func end() {
        let all = Activity<RemoIslandAttributes>.activities
        activity = nil
        activityToken = nil
        watchedActivityID = nil
        tokenTask?.cancel()
        state = State()
        Task { for a in all { await a.end(nil, dismissalPolicy: .immediate) } }
    }

    private func update(_ change: (inout State) -> Void) {
        var s = state
        change(&s)
        push(s)
    }

    /// alert：灵动岛自己展开一下（带提示音），用在有新的「等你同意」时
    private func push(_ s: State, alert: (String, String)? = nil) {
        state = s
        if link.isReady { reportPush() }
        guard let a = liveActivity() else { return }
        let content = ActivityContent(state: s, staleDate: nil)
        Task {
            if let alert {
                await a.update(content, alertConfiguration: AlertConfiguration(
                    title: LocalizedStringResource(stringLiteral: alert.0),
                    body: LocalizedStringResource(stringLiteral: alert.1),
                    sound: .default))
            } else {
                await a.update(content)
            }
        }
    }

    /// 目标应用：Mac 前台是这三个之一就用它，否则保持原来的，再不行默认 Claude
    private func pickTarget(_ installed: [String], current: String?) -> String? {
        if let f = link.frontBundleID, installed.contains(f) { return f }
        if let c = current, installed.contains(c) { return c }
        return installed.first(where: { IslandApps.entry($0)?.name == "Claude" }) ?? installed.first
    }
}

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
