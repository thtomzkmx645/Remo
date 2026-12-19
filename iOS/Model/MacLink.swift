import AVFoundation
import Foundation
import Network
import Observation
import UIKit

/// 局域网里发现的 Mac（Bonjour）
struct DiscoveredMac: Identifiable, Hashable {
    var id: String          // macID（TXT 记录里的 id），没有就用服务名
    var name: String
    var endpoint: NWEndpoint
}

/// 与 Mac 的连接：发现、连接、断线重连、收发消息、快速通道
@Observable
final class MacLink {
    enum Phase: Equatable {
        case idle
        case connecting(String)
        case connected
        case failed(String)
    }

    var phase: Phase = .idle
    var mac: MacInfo?
    var connectedMacID: String?
    var apps: [AppInfo] = []
    var icons: [String: UIImage] = [:]
    var frontBundleID: String?
    var frontName: String?
    /// 快速通道的往返延迟：最近 1 秒的中位数
    var latencyMs: Int?
    /// 最近 5 秒里偶尔会到的延迟（95% 的包都比它快）
    var latencyWorstMs: Int?
    var accessibilityGranted = true
    var discovered: [DiscoveredMac] = []
    /// 移动/滚动是否走 UDP 快速通道
    var fastActive = false
    /// 当前链路：Wi‑Fi、点对点直连（AWDL）、有线
    var route: String?
    /// 按住说话：手机麦克风的实时音量（0…1）和这次是不是在用手机麦克风
    var micLevel: Float = 0
    var voiceUsesPhoneMic = false
    /// Mac 上 Claude / ChatGPT / Antigravity 正在等你同意的事
    var asks: [PendingAsk] = []
    @ObservationIgnored private var answered: [String: Date] = [:]
    /// 每次连上 Mac（收到 welcome）后调用：灵动岛借它把推送 token 交给 Mac
    @ObservationIgnored var onWelcome: (() -> Void)?

    #if DEBUG
    /// 模拟器里看界面用：启动参数带 -fakeAsk 时，连上几秒后塞一个假的「等你同意」（点按钮不会发出去）
    func injectFakeAsk() {
        asks = [PendingAsk(id: "fake", bundleID: "com.anthropic.claudefordesktop", appName: "Claude",
                           text: "Claude 想运行命令：git push origin main",
                           buttons: [PendingButton(id: "fake#allow", title: "Allow once", positive: true),
                                     PendingButton(id: "fake#always", title: "Always allow", positive: true),
                                     PendingButton(id: "fake#deny", title: "Deny", positive: false)])]
    }
    #endif

    /// 回答了某个「等你同意」：先从列表里拿掉，连着的话马上发给 Mac
    func markAnswered(_ askID: String?) {
        guard let askID else { return }
        answered[askID] = Date()
        asks.removeAll { $0.id == askID }
    }

    var isConnected: Bool { phase == .connected }
    var isConnecting: Bool { if case .connecting = phase { return true } else { return false } }

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let queue = DispatchQueue(label: "app.remo.link", qos: .userInteractive)
    @ObservationIgnored private var conn: FramedConnection<ClientMessage, ServerMessage>?
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var retryWork: DispatchWorkItem?
    @ObservationIgnored private var handshakeFailures = 0
    @ObservationIgnored private var pingTimer: Timer?
    @ObservationIgnored private var pingSent: [Int: Date] = [:]
    @ObservationIgnored private var pingID = 0
    // 探测包（只在 queue 上读写）
    @ObservationIgnored private var probeTimer: DispatchSourceTimer?
    @ObservationIgnored private var probeSeq: UInt32 = 0
    @ObservationIgnored private var probeRTTs: [Double] = []
    @ObservationIgnored private var probeCount = 0
    /// Mac 会弹回探测包（新版 Mac）：延迟就用探测包测的，不用 TCP 心跳
    @ObservationIgnored private var probeWorks = false
    /// 正在用点对点（AWDL）找 Mac
    @ObservationIgnored private var browserP2P = false
    // 有线：手机用数据线连着 Mac 时，Mac 通过 usbmuxd（Finder 同步 iPhone 用的同一个系统服务）
    // 连到手机上 Remo 在本机监听的端口。连上后切过去，Wi‑Fi 连接留作备用；拔线时直接切回 Wi‑Fi
    @ObservationIgnored private var usbListener: NWListener?
    @ObservationIgnored private var usbListenerMacID: String?
    @ObservationIgnored private var usbPending: FramedConnection<ClientMessage, ServerMessage>?
    /// 正在用的连接是数据线那条
    @ObservationIgnored private var primaryIsUSB = false
    /// 走有线时留着的 Wi‑Fi 连接：拔线时直接切过去，不用重新连
    @ObservationIgnored private var standby: FramedConnection<ClientMessage, ServerMessage>?
    @ObservationIgnored private var standbyRetry: DispatchWorkItem?
    @ObservationIgnored private var p2pFallback: DispatchWorkItem?
    @ObservationIgnored private var active = false

    // 快速通道
    @ObservationIgnored private var fast: NWConnection?
    @ObservationIgnored private var fastPort: UInt16?
    @ObservationIgnored private var fastSeq: [FastKind: UInt32] = [:]
    @ObservationIgnored private var fastAcc: [FastKind: (x: Double, y: Double)] = [:]
    @ObservationIgnored private var fastSent = 0
    @ObservationIgnored private var fastCheck: (sent: Int, received: Int)?
    @ObservationIgnored private var fastStalls = 0
    @ObservationIgnored private var fastReopen: DispatchWorkItem?

    // 按住说话
    @ObservationIgnored private let mic = MicStreamer()
    @ObservationIgnored private var voiceCombo: KeyCombo?
    @ObservationIgnored private var voiceStreaming = false
    @ObservationIgnored private var voiceEndWork: DispatchWorkItem?
    /// 这次松开要怎么收尾（取消 / 直接松开 / 等字打完）
    @ObservationIgnored private var voiceEndMode: VoiceEnd = .insert
    /// 等 Mac 说「字打完了」以后要做的事（比如按发送）；参数为 false 表示被新的一次说话顶掉了，别再做
    @ObservationIgnored private var voiceDone: ((Bool) -> Void)?
    @ObservationIgnored private var voiceDoneTimeout: DispatchWorkItem?

    @ObservationIgnored private var iconsRefreshed: Set<String> = []

    init(store: Store) {
        self.store = store
        icons = IconCache.loadAll()
    }

    /// 收藏里真正能显示的应用：连上时以 Mac 的应用列表为准（Mac 上没装的不显示），
    /// 没连上时用本地缓存过图标的。拿不到图标的一律不显示，不放占位框。
    func visibleFavorites(_ favorites: [String]) -> [String] {
        if !apps.isEmpty {
            let onMac = Set(apps.map(\.bundleID))
            return favorites.filter { onMac.contains($0) && icons[$0] != nil }
        }
        return favorites.filter { icons[$0] != nil }
    }

    // MARK: 生命周期

    /// App 回到前台时调用
    func resume() {
        active = true
        startUSBListener()
        startBrowsing(p2p: false)
        scheduleP2PFallback()
        // 从控制中心、通知中心回来时连接可能还在建立，别打断它
        guard !isConnected, !isConnecting else { return }
        if let id = store.lastMacID ?? store.pairedMacs.first?.id { connect(id) }
    }

    /// App 进入后台时调用
    func suspend() {
        active = false
        stopUSBListener()
        disconnect(keepPhase: false)
        p2pFallback?.cancel(); p2pFallback = nil
        browser?.cancel(); browser = nil
    }

    // MARK: 发送

    /// 连着的是 Windows 版服务端
    var isWindows: Bool { mac?.isWindows ?? false }

    func send(_ message: ClientMessage) {
        guard ready, let conn else { return }
        // 快捷键都按 Mac 的说法记：连 Windows 时翻译成 Windows 的组合键再发（⌘C → Ctrl+C、⌘Tab → Alt+Tab…）
        let message = isWindows ? forWindows(message) : message
        // 点击和按键之前先让指针到位（快速通道的栅栏）
        switch message {
        case .click, .button: sendFence(.move)
        default: break
        }
        conn.send(message)
    }

    /// 组合键翻译成 Windows 的说法。语音键另外设过（「Windows 上的语音键」）就直接用那个
    private func forWindows(_ m: ClientMessage) -> ClientMessage {
        let voice = store.settings.windowsVoiceKey
        switch m {
        case .key(let c): return .key(c.onWindows)
        case .keyHold(let c, let down): return .keyHold(c.onWindows, down: down)
        case .voice(let c, let down, let phone): return .voice(voice ?? c.onWindows, down: down, phoneMic: phone)
        case .voiceEnd(let c, let end): return .voiceEnd(voice ?? c.onWindows, end: end)
        default: return m
        }
    }

    /// 顺带问一下灵动岛支持的三个应用装没装（Mac 只回装了的）
    func refreshApps() { send(.requestApps(favorites: store.favorites + IslandApps.candidateIDs)) }

    /// 指针移动：有快速通道就走 UDP，否则走 TCP
    func move(dx: Double, dy: Double) {
        if fastActive { sendFast(.move, dx, dy) } else { send(.move(dx: dx, dy: dy)) }
    }

    /// 滚动：拖动和惯性阶段走快速通道，开始/结束阶段走 TCP（必须送达），之前先发栅栏
    func scroll(dx: Double, dy: Double, phase: ScrollPhase) {
        switch phase {
        case .changed where fastActive: sendFast(.scroll, dx, dy)
        case .momentum where fastActive: sendFast(.momentum, dx, dy)
        default:
            switch phase {
            case .began, .ended: sendFence(.scroll)
            case .momentumEnded: sendFence(.momentum)
            default: break
            }
            send(.scroll(dx: dx, dy: dy, phase: phase))
        }
    }

    // MARK: 按住说话

    /// Mac 能不能用手机麦克风（装了虚拟麦克风驱动）
    var macSupportsPhoneMic: Bool { mac?.phoneMic == true }

    /// Mac 读到的语音工具快捷键（Chatterfly 的设置）
    var voiceShortcut: VoiceShortcut? { mac?.voiceShortcut }

    /// 按住说话时发给 Mac 的键：跟随语音工具、并且 Mac 读到了它的快捷键，就让 Mac 照那个按；否则用自己设的
    var voiceKeyToSend: KeyCombo {
        if store.settings.voiceFollowsTool, voiceShortcut != nil { return .voiceTool }
        return store.settings.voiceKey
    }

    /// 按下说话键。能用手机麦克风就先开始录音，Mac 收到后切麦克风、按热键。
    func voiceDown(_ combo: KeyCombo) {
        finishVoice()   // 上一次还在收尾就立刻结束
        guard ready else { return }
        voiceCombo = combo
        var phone = false
        if store.settings.usePhoneMic, macSupportsPhoneMic, MicStreamer.permission == .granted {
            mic.onChunk = { [weak self] data, level in
                DispatchQueue.main.async {
                    guard let self, self.voiceStreaming else { return }
                    self.send(.audio(data))
                    self.micLevel = level
                }
            }
            phone = mic.start()
        }
        diag("说话（App 里）：\(phone ? "手机麦克风" : "Mac 麦克风")（开关：\(store.settings.usePhoneMic)，Mac 支持：\(macSupportsPhoneMic)，权限：\(MicStreamer.permission == .granted)\(phone ? "" : "，" + (mic.lastError ?? "")))")
        voiceStreaming = phone
        voiceUsesPhoneMic = phone
        send(.voice(combo, down: true, phoneMic: phone))
    }

    /// Mac 认不认识 voiceEnd（取消、等字打完再发送）
    var macSupportsVoiceEnd: Bool { mac?.voiceEnd == true }

    /// 松开说话键。用手机麦克风时再多录 0.25 秒，免得最后一个字被截掉（取消就不用了）。
    /// - end: .insert 直接松开；.cancel 取消这次，不打字；.awaitText 松开后等语音工具把字打完
    /// - whenDone: 只配 .awaitText —— 字打完了（或等不到，按时间算）调用它，参数 true；
    ///   被下一次说话顶掉时参数 false
    func voiceUp(_ end: VoiceEnd = .insert, whenDone: ((Bool) -> Void)? = nil) {
        guard voiceCombo != nil, voiceEndWork == nil else {
            whenDone?(true)
            return
        }
        voiceEndMode = end
        if let whenDone {
            completeVoiceDone(false)
            voiceDone = whenDone
        }
        guard voiceStreaming, end != .cancel else { finishVoice(); return }
        let w = DispatchWorkItem { [weak self] in self?.finishVoice() }
        voiceEndWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    // MARK: 灵动岛说话（App 在后台）

    var isReady: Bool { ready }
    /// 手机麦克风上一次开不了的原因
    var micError: String? { mic.lastError }

    func waitReady(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if ready { return true }
            if Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ready
    }

    /// 第一步：先开麦克风，并让其他应用暂停。还没连上 Mac、没按下语音键时，声音先丢掉
    func islandMicStart() -> Bool {
        finishVoice()
        mic.onChunk = { [weak self] data, level in
            DispatchQueue.main.async {
                guard let self, self.voiceStreaming else { return }
                self.send(.audio(data))
                self.micLevel = level
            }
        }
        return mic.start(interruptOthers: true)
    }

    /// 第二步：连上以后按下语音键，把手机麦克风的声音传给 Mac。
    /// 灵动岛一定用手机麦克风（人可能不在 Mac 旁边），不看「用手机麦克风」这个开关
    func islandVoiceDown(_ combo: KeyCombo) {
        guard ready else { return }
        voiceCombo = combo
        let phone = mic.running && macSupportsPhoneMic
        voiceStreaming = phone
        voiceUsesPhoneMic = phone
        diag("说话（灵动岛）：\(phone ? "手机麦克风" : "Mac 麦克风")（手机麦克风开着：\(mic.running)，Mac 支持：\(macSupportsPhoneMic)）")
        send(.voice(combo, down: true, phoneMic: phone))
    }

    /// 还没按下语音键就取消了：只关麦克风
    func islandMicStop() {
        guard voiceCombo == nil else { finishVoice(); return }
        voiceStreaming = false
        mic.stop()
        micLevel = 0
    }

    private func finishVoice() {
        voiceEndWork?.cancel(); voiceEndWork = nil
        guard let combo = voiceCombo else { return }
        voiceCombo = nil
        stopMic()
        let end = voiceEndMode
        voiceEndMode = .insert
        if macSupportsVoiceEnd {
            send(.voiceEnd(combo, end: end))
            if end == .cancel { diag("说话：取消了这次") }
            guard voiceDone != nil else { return }
            // Mac 最多等 10 秒，这边多留一点余量
            armVoiceDoneTimeout(12)
        } else {
            // 老版本的 Mac：只能直接松开；要等字打完就按时间估
            send(.voice(combo, down: false, phoneMic: voiceUsesPhoneMic))
            if voiceDone != nil { armVoiceDoneTimeout(0.9) }
        }
    }

    private func armVoiceDoneTimeout(_ seconds: TimeInterval) {
        voiceDoneTimeout?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.completeVoiceDone(true) }
        voiceDoneTimeout = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    private func completeVoiceDone(_ proceed: Bool) {
        voiceDoneTimeout?.cancel(); voiceDoneTimeout = nil
        let h = voiceDone
        voiceDone = nil
        h?(proceed)
    }

    private func stopMic() {
        mic.stop()   // 灵动岛说话时，就算不传声音，麦克风也开着（用来暂停其他应用、让 Remo 在后台继续跑）
        voiceStreaming = false
        micLevel = 0
    }

    // MARK: 快速通道

    private func sendFast(_ kind: FastKind, _ dx: Double, _ dy: Double) {
        guard let fast else { return }
        let seq = (fastSeq[kind] ?? 0) &+ 1
        var acc = fastAcc[kind] ?? (0, 0)
        acc.x += dx; acc.y += dy
        fastSeq[kind] = seq
        fastAcc[kind] = acc
        fastSent += 1
        fast.send(content: FastPacket(kind: kind, seq: seq, x: acc.x, y: acc.y).data, completion: .idempotent)
    }

    private func sendFence(_ kind: FastKind) {
        guard fastActive, let seq = fastSeq[kind], let acc = fastAcc[kind] else { return }
        conn?.send(.fastSync(kind: kind.rawValue, seq: seq, x: acc.x, y: acc.y))
    }

    private func openFastChannel(port: UInt16, macID: String) {
        closeFast()
        // 有线：数据线只通 TCP，光标移动直接走主连接（本来就不到 1 毫秒）
        guard !primaryIsUSB else { return }
        fastPort = port
        // 连到 TCP 实际的对端地址（带网卡后缀的地址会自动走同一块网卡：Wi‑Fi 或点对点直连）
        guard let path = conn?.connection.currentPath,
              case .hostPort(let host, _)? = path.remoteEndpoint,
              let p = NWEndpoint.Port(rawValue: port),
              let secret = store.secret(for: macID) else { return }
        let c = NWConnection(host: host, port: p, using: .remoFast(secret: secret))
        fast = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            DispatchQueue.main.async {
                guard let self, let c, self.fast === c else { return }
                switch state {
                case .ready:
                    self.fastActive = true
                    self.startProbing(c)
                case .failed, .cancelled, .waiting: self.fastFailed(macID: macID)
                default: break
                }
            }
        }
        c.viabilityUpdateHandler = { [weak self, weak c] viable in
            guard !viable else { return }
            DispatchQueue.main.async {
                guard let self, let c, self.fast === c else { return }
                self.fastFailed(macID: macID)
            }
        }
        c.start(queue: queue)
        // 密钥不对时 DTLS 握手不会报错，只会一直等：4 秒没好就放弃，先用 TCP
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak c] in
            guard let self, let c, self.fast === c, !self.fastActive else { return }
            self.fastFailed(macID: macID)
        }
    }

    /// 快速通道不通：退回 TCP，过一会儿再试
    private func fastFailed(macID: String) {
        closeFast()
        guard isConnected, let port = fastPort else { return }
        fastReopen?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.isConnected, self.fast == nil else { return }
            self.openFastChannel(port: port, macID: macID)
        }
        fastReopen = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
    }

    private func closeFast() {
        stopProbing()
        fast?.cancel()
        fast = nil
        fastActive = false
        fastSeq = [:]
        fastAcc = [:]
        fastSent = 0
        fastCheck = nil
        fastStalls = 0
    }

    /// 每次心跳回来检查一次：手机一直在发，Mac 却一个都没多收到，就当快速通道断了
    private func checkFast(received: Int, macID: String) {
        guard fastActive else { return }
        defer { fastCheck = (fastSent, received) }
        guard let last = fastCheck else { return }
        if fastSent - last.sent >= 10, received == last.received {
            fastStalls += 1
            if fastStalls >= 2 { fastFailed(macID: macID) }
        } else {
            fastStalls = 0
        }
    }

    private func describeRoute() {
        if primaryIsUSB { route = "有线"; return }
        guard let path = conn?.connection.currentPath else { route = nil; return }
        let name = path.remoteEndpoint?.interface?.name ?? path.availableInterfaces.first?.name ?? ""
        if name.hasPrefix("awdl") || name.hasPrefix("llw") { route = "点对点直连" }
        else if path.usesInterfaceType(.wiredEthernet) { route = "有线" }
        else if path.usesInterfaceType(.loopback) { route = "本机" }
        else { route = "Wi‑Fi" }
    }

    // MARK: 连接

    func connect(_ macID: String) {
        guard let paired = store.pairedMacs.first(where: { $0.id == macID }),
              let secret = store.secret(for: macID) else {
            phase = .failed("没有这台 Mac 的配对信息，请重新扫码")
            return
        }
        disconnect(keepPhase: true)
        if connectedMacID != macID {
            // 换了一台 Mac：清掉上一台的信息
            mac = nil; apps = []; frontBundleID = nil; frontName = nil
            handshakeFailures = 0
            retryCount = 0
        }
        store.lastMacID = macID
        connectedMacID = macID
        KeyStyle.shared.windows = paired.platform == "windows"
        phase = .connecting(paired.name)
        if active, usbListenerMacID != macID { startUSBListener() }

        guard let endpoint = endpoint(for: macID) else {
            phase = .failed("找不到这台 Mac：确认 Remo 在运行，并且和 iPhone 在同一个局域网")
            scheduleRetry(macID)
            return
        }

        let params = NWParameters.remo(secret: secret, peerToPeer: browserP2P)
        // 有线走数据线那条（usbmuxd）。这里不碰「有线网卡」：调试时 Xcode 临时建的 USB 网络一会儿就没了，连上去反而会断
        params.prohibitedInterfaceTypes = [.wiredEthernet]
        let c = FramedConnection<ClientMessage, ServerMessage>(NWConnection(to: endpoint, using: params), queue: queue)
        conn = c
        c.onEvent = { [weak self, weak c] event in
            DispatchQueue.main.async {
                guard let self, let c else { return }
                if self.conn === c {
                    self.handle(event, macID: macID)
                } else if self.standby === c, case .closed = event {
                    self.standbyLost(macID)
                }
            }
        }
        c.start()
    }

    /// 连这台 Mac 用的地址：优先用局域网里搜到的服务，其次用配对时记下的地址
    private func endpoint(for macID: String) -> NWEndpoint? {
        if let found = discovered.first(where: { $0.id == macID }) { return found.endpoint }
        if let paired = store.pairedMacs.first(where: { $0.id == macID }),
           let host = paired.host, let port = paired.port, let p = NWEndpoint.Port(rawValue: port) {
            return .hostPort(host: NWEndpoint.Host(host), port: p)
        }
        return nil
    }

    func disconnect(keepPhase: Bool = false) {
        dropUSBPending()
        dropStandby()
        primaryIsUSB = false
        finishVoice()
        retryWork?.cancel(); retryWork = nil
        fastReopen?.cancel(); fastReopen = nil
        closeFast()
        fastPort = nil
        route = nil
        pingTimer?.invalidate(); pingTimer = nil
        ready = false
        let c = conn
        conn = nil
        c?.cancel()
        latencyMs = nil
        if !keepPhase { phase = .idle }
    }

    private func handle(_ event: FramedConnection<ClientMessage, ServerMessage>.Event, macID: String) {
        switch event {
        case .ready:
            ready = true
            handshakeFailures = 0
            phase = .connected
            describeRoute()
            diag("已连接：\(route ?? "-")（\(conn.map { String(describing: $0.connection.currentPath?.remoteEndpoint) } ?? "")）")
            // 走的是 Wi‑Fi / 有线：关掉点对点搜索，免得网卡跳信道
            if route != "点对点直连" {
                p2pFallback?.cancel(); p2pFallback = nil
                if browserP2P { startBrowsing(p2p: false) }
            }
            conn?.send(.hello(device: UIDevice.current.name, version: Remo.protocolVersion))
            refreshApps()
            startPing()
            // 走的是有线：准备好一条 Wi‑Fi 备用
            if route == "有线", standby == nil { ensureStandby(macID) }
        case .message(let m):
            receive(m, macID: macID)
        case .closed(let error, let wasReady):
            let wasWired = route == "有线"
            primaryIsUSB = false
            // 连接断了：Mac 那边会替我们松开语音键，这里只停录音
            voiceEndWork?.cancel(); voiceEndWork = nil
            voiceCombo = nil
            stopMic()
            ready = false
            conn = nil
            fastReopen?.cancel(); fastReopen = nil
            closeFast()
            route = nil
            pingTimer?.invalidate(); pingTimer = nil
            latencyMs = nil
            // 有线断了（拔线）：马上换到备用的 Wi‑Fi 连接；没有备用就立即重连，不走重试的等待
            if wasWired, active {
                if promoteStandby(macID) { return }
                diag("有线断了：没有备用，马上重连")
                connect(macID)
                return
            }
            let name = store.pairedMacs.first(where: { $0.id == macID })?.name ?? "Mac"
            switch error as? NWError {
            case .tls? where !wasReady:
                // 握手阶段的 TLS 错误连续两次，才认为是密钥不对（Mac 上重置过配对）
                handshakeFailures += 1
                if handshakeFailures >= 2 {
                    phase = .failed("配对已失效（Mac 上重置过配对），请重新扫码")
                    return
                }
            case .dns(let code)? where code == -65570:
                phase = .failed("Remo 没有「本地网络」权限：打开 设置 › 隐私与安全性 › 本地网络，打开 Remo")
                scheduleRetry(macID, slow: true)
                return
            default:
                break
            }
            phase = .failed(wasReady ? "连接断开了，正在重连…" : "连不上「\(name)」，正在重试…")
            scheduleRetry(macID)
        }
    }

    private func receive(_ m: ServerMessage, macID: String) {
        switch m {
        case .welcome(let info):
            mac = info
            retryCount = 0
            defer { onWelcome?() }
            // 手势跟着这台 Mac 的触控板设置走（没有触控板的 Mac 就用手机上的设置）
            if store.settings.trackpad.followMac, let p = info.trackpad, p.hasTrackpad {
                var t = store.settings.trackpad
                t.apply(p)
                if t != store.settings.trackpad { store.settings.trackpad = t }
            }
            accessibilityGranted = info.accessibilityGranted
            KeyStyle.shared.windows = info.isWindows
            if let i = store.pairedMacs.firstIndex(where: { $0.id == macID }),
               store.pairedMacs[i].name != info.name || store.pairedMacs[i].model != info.model
                || store.pairedMacs[i].platform != info.platform {
                store.pairedMacs[i].name = info.name
                store.pairedMacs[i].model = info.model
                store.pairedMacs[i].platform = info.platform
            }
        case .apps(let list):
            apps = list
            // 每次启动刷新一次图标并写进缓存（应用更新换了图标也能跟上）
            for a in list where !iconsRefreshed.contains(a.bundleID) {
                guard let d = a.icon, let img = UIImage(data: d) else { continue }
                icons[a.bundleID] = img
                iconsRefreshed.insert(a.bundleID)
                IconCache.save(d, for: a.bundleID)
            }
        case .frontApp(let id, let name):
            frontBundleID = id
            frontName = name
        case .accessibility(let granted):
            accessibilityGranted = granted
        case .fastChannel(let port):
            openFastChannel(port: port, macID: macID)
        case .pong(let id, let fastReceived):
            if let t = pingSent.removeValue(forKey: id), !probeWorks {
                let ms = Date().timeIntervalSince(t) * 1000
                latencyMs = max(1, Int(ms.rounded()))
                diag(String(format: "延迟（%@）：%.2f ms", route ?? "-", ms))
            }
            checkFast(received: fastReceived, macID: macID)
        case .asks(let list):
            let now = Date()
            answered = answered.filter { now.timeIntervalSince($0.value) < 10 }
            // 刚在手机上回答过的：Mac 还没来得及刷新，别让它又冒出来
            asks = list.filter { answered[$0.id] == nil }
        case .voiceDone(let typed):
            if voiceDone != nil { diag("说话：\(typed ? "Mac 说字打完了" : "Mac 没等到语音工具的信号，按时间算打完了")") }
            completeVoiceDone(true)
        case .voiceStatus(let phone):
            // Mac 用不了虚拟麦克风时会退回用自己的麦克风：手机这边就别再录了
            if !phone, voiceStreaming { stopMic() }
            if voiceStreaming || voiceUsesPhoneMic { diag("Mac 回复：\(phone ? "已切到手机麦克风" : "用不了手机麦克风，用的是 Mac 自己的")") }
            voiceUsesPhoneMic = phone
        }
    }

    private func scheduleRetry(_ macID: String, slow: Bool = false) {
        guard active else { return }
        retryWork?.cancel()
        if !browserP2P, p2pFallback == nil { scheduleP2PFallback() }
        let delay = slow ? 10 : min(8, pow(2, Double(retryCount)))
        retryCount += 1
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.active, !self.isConnected, self.connectedMacID == macID else { return }
            self.connect(macID)
        }
        retryWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    // MARK: 有线（数据线）

    /// 在本机端口等 Mac 通过数据线连过来。用当前这台 Mac 的配对密钥做加密握手，
    /// 别的 App 或别的 Mac 就算连上这个端口也过不了握手
    private func startUSBListener() {
        stopUSBListener()
        guard active, let macID = store.lastMacID ?? store.pairedMacs.first?.id,
              let secret = store.secret(for: macID),
              let port = NWEndpoint.Port(rawValue: Remo.usbPort) else { return }
        let params = NWParameters.remo(secret: secret, peerToPeer: false)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { diag("有线：监听失败"); return }
        usbListener = l
        usbListenerMacID = macID
        l.newConnectionHandler = { [weak self] nw in
            DispatchQueue.main.async { self?.usbArrived(nw, macID: macID) }
        }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard case .failed(let e) = state else { return }
            DispatchQueue.main.async {
                guard let self, let l, self.usbListener === l else { return }
                diag("有线：监听出错 \(e)，2 秒后重来")
                self.usbListener = nil
                l.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.active, self.usbListener == nil else { return }
                    self.startUSBListener()
                }
            }
        }
        l.start(queue: queue)
    }

    private func stopUSBListener() {
        usbListener?.cancel()
        usbListener = nil
        usbListenerMacID = nil
        dropUSBPending()
    }

    private func dropUSBPending() {
        let c = usbPending
        usbPending = nil
        c?.cancel()
    }

    /// Mac 通过数据线连上来了：握手成功就切过去
    private func usbArrived(_ nw: NWConnection, macID: String) {
        guard active else { nw.cancel(); return }
        dropUSBPending()
        let c = FramedConnection<ClientMessage, ServerMessage>(nw, queue: queue)
        usbPending = c
        c.onEvent = { [weak self, weak c] event in
            DispatchQueue.main.async {
                guard let self, let c else { return }
                if self.conn === c { self.handle(event, macID: macID); return }
                guard self.usbPending === c else { return }
                switch event {
                case .ready:
                    self.usbPending = nil
                    self.adoptUSB(c, macID: macID)
                case .closed(let error, _):
                    diag("有线：握手没成功（\(error.map { String(describing: $0) } ?? "取消")）")
                    self.usbPending = nil
                case .message:
                    break
                }
            }
        }
        c.start()
    }

    private func adoptUSB(_ c: FramedConnection<ClientMessage, ServerMessage>, macID: String) {
        // 正在说话时不换线（Mac 1.5 秒后会再连）；连着另一台 Mac 时也不换
        guard active, voiceCombo == nil, connectedMacID == nil || connectedMacID == macID else {
            c.cancel()
            return
        }
        diag("有线：已切换到数据线，Wi‑Fi 连接留作备用")
        let wasWifi = conn != nil && !primaryIsUSB
        let old = detachPrimary()
        if let old, wasWifi {
            dropStandby()
            standby = old
        } else {
            old?.cancel()
        }
        if connectedMacID == nil {
            connectedMacID = macID
            store.lastMacID = macID
        }
        primaryIsUSB = true
        conn = c
        handle(.ready, macID: macID)
    }

    /// 把正在用的连接摘下来（不关），清掉跟它绑定的快速通道、心跳
    private func detachPrimary() -> FramedConnection<ClientMessage, ServerMessage>? {
        retryWork?.cancel(); retryWork = nil
        fastReopen?.cancel(); fastReopen = nil
        closeFast()
        fastPort = nil
        pingTimer?.invalidate(); pingTimer = nil
        ready = false
        route = nil
        latencyMs = nil
        primaryIsUSB = false
        let c = conn
        conn = nil
        return c
    }

    /// 拔线后换到备用的 Wi‑Fi 连接：再打一次招呼，Mac 会重发欢迎信息，快速通道也改走 Wi‑Fi
    private func promoteStandby(_ macID: String) -> Bool {
        standbyRetry?.cancel(); standbyRetry = nil
        guard let s = standby else { return false }
        standby = nil
        diag("有线断了：切到备用 Wi‑Fi")
        conn = s
        handle(.ready, macID: macID)
        return true
    }

    /// 走有线、但手上没有 Wi‑Fi 备用（比如一打开就直接连上了有线）：单独连一条 Wi‑Fi 留着。
    /// 它不打招呼，Mac 那边不会把它算成一台新设备
    private func ensureStandby(_ macID: String) {
        standbyRetry?.cancel(); standbyRetry = nil
        guard active, route == "有线", standby == nil,
              let secret = store.secret(for: macID), let endpoint = endpoint(for: macID) else { return }
        let params = NWParameters.remo(secret: secret, peerToPeer: false)
        params.prohibitedInterfaceTypes = [.wiredEthernet]
        let c = FramedConnection<ClientMessage, ServerMessage>(NWConnection(to: endpoint, using: params), queue: queue)
        standby = c
        c.onEvent = { [weak self, weak c] event in
            DispatchQueue.main.async {
                guard let self, let c else { return }
                if self.conn === c { self.handle(event, macID: macID); return }
                guard self.standby === c else { return }
                switch event {
                case .ready: diag("备用 Wi‑Fi：已就绪")
                case .closed: self.standbyLost(macID)
                case .message: break
                }
            }
        }
        c.start()
    }

    /// 备用连接断了（比如 Wi‑Fi 关了）：还在走有线的话，10 秒后再准备一条
    private func standbyLost(_ macID: String) {
        standby = nil
        diag("备用 Wi‑Fi：断开")
        guard active, route == "有线" else { return }
        standbyRetry?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.ensureStandby(macID) }
        standbyRetry = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: w)
    }

    private func dropStandby() {
        standbyRetry?.cancel(); standbyRetry = nil
        let s = standby
        standby = nil
        s?.cancel()
    }

    /// 4 秒后还没连上：可能不在同一个网络，打开点对点直连再找
    private func scheduleP2PFallback() {
        p2pFallback?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.p2pFallback = nil
            guard self.active, !self.isConnected else { return }
            self.startBrowsing(p2p: true)
        }
        p2pFallback = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: w)
    }

    // MARK: 探测包（测延迟 + 让 Wi‑Fi 网卡保持清醒）

    private func startProbing(_ c: NWConnection) {
        stopProbing()
        receiveProbe(c)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(25), leeway: .milliseconds(2))
        t.setEventHandler { [weak self, weak c] in
            guard let self, let c else { return }
            self.probeSeq &+= 1
            c.send(content: FastPacket(kind: .probe, seq: self.probeSeq, x: CACurrentMediaTime(), y: 0).data,
                   completion: .idempotent)
        }
        t.resume()
        probeTimer = t
    }

    private func stopProbing() {
        probeTimer?.cancel()
        probeTimer = nil
        probeWorks = false
        latencyWorstMs = nil
        queue.async { [weak self] in
            self?.probeRTTs.removeAll()
            self?.probeCount = 0
        }
    }

    private func receiveProbe(_ c: NWConnection) {
        c.receiveMessage { [weak self, weak c] data, _, _, error in
            guard let self, let c else { return }
            if let data, let p = FastPacket(data), p.kind == .probe {
                let ms = (CACurrentMediaTime() - p.x) * 1000
                if ms >= 0, ms < 3000 { self.recordProbe(ms) }
            }
            if error == nil { self.receiveProbe(c) }
        }
    }

    /// 在 queue 上：记下往返时间，每半秒更新一次显示
    private func recordProbe(_ ms: Double) {
        probeRTTs.append(ms)
        if probeRTTs.count > 200 { probeRTTs.removeFirst(probeRTTs.count - 200) }
        probeCount += 1
        guard probeCount % 20 == 0 else { return }
        let recent = probeRTTs.suffix(40).sorted()
        let all = probeRTTs.sorted()
        let median = recent[recent.count / 2]
        let p95 = all[min(all.count - 1, Int(Double(all.count) * 0.95))]
        DispatchQueue.main.async { [weak self] in
            guard let self, self.fastActive else { return }
            self.probeWorks = true
            self.latencyMs = max(1, Int(median.rounded()))
            self.latencyWorstMs = max(1, Int(p95.rounded()))
        }
    }

    private func startPing() {
        pingTimer?.invalidate()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.ready else { return }
            self.pingID += 1
            self.pingSent[self.pingID] = Date()
            if self.pingSent.count > 10 { self.pingSent.removeAll() }
            self.conn?.send(.ping(id: self.pingID))
        }
        RunLoop.main.add(t, forMode: .common)
        pingTimer = t
        t.fire()
    }

    // MARK: 发现

    /// 找 Mac。默认只在局域网里找；点对点（AWDL，和隔空投送同一种技术）会让 Wi‑Fi 网卡时不时
    /// 跳到别的信道去，延迟忽高忽低，所以只在局域网里找不到 Mac 时才打开（比如不在同一个网络）
    private func startBrowsing(p2p: Bool) {
        if browser != nil, browserP2P == p2p { return }
        browser?.cancel(); browser = nil
        browserP2P = p2p
        let params = NWParameters()
        params.includePeerToPeer = p2p
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Remo.serviceType, domain: nil), using: params)
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard case .failed = state else { return }
            DispatchQueue.main.async {
                guard let self, let b, self.browser === b else { return }
                // 浏览失败（比如网络切换）：过两秒重新开始
                b.cancel()
                self.browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.active else { return }
                    self.startBrowsing(p2p: self.browserP2P)
                }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let list: [DiscoveredMac] = results.compactMap { r in
                guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                var id = name
                if case .bonjour(let txt) = r.metadata, let v = txt["id"] { id = v }
                return DiscoveredMac(id: id, name: name, endpoint: r.endpoint)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.discovered = list
                // 之前因为找不到而失败的，一发现就立即重连
                if !self.isConnected, !self.isConnecting, case .failed = self.phase, let id = self.store.lastMacID,
                   list.contains(where: { $0.id == id }) {
                    self.connect(id)
                }
            }
        }
        b.start(queue: queue)
        browser = b
    }
}
