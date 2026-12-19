import AppKit
import ApplicationServices
import Network
import os

private let log = Logger(subsystem: "app.remo.mac", category: "server")

/// 菜单栏里显示的已连接 iPhone
struct ConnectedDevice: Identifiable, Hashable {
    let id: UUID
    let name: String
    let since: Date
}

/// 一条 TCP 控制连接
private final class ClientSession {
    let id = UUID()
    let since = Date()
    let connection: FramedConnection<ServerMessage, ClientMessage>
    /// 收到 hello 之后才有
    var deviceName: String?
    /// 请求过应用列表才有；应用启动/退出时按它重发
    var favorites: [String]?
    /// 断开时要替它松开的鼠标键和组合键
    var heldButtons: Set<MouseButton> = []
    var heldKeys: Set<KeyCombo> = []
    /// 快速通道的累计值接收器：UDP 包和 TCP 上的 fastSync 栅栏共用它
    var receiver = FastReceiver()
    /// receiver 里的状态属于哪条 UDP 流（换新流时要清零）
    var receiverFlowID: UUID?
    /// 当前的 UDP 流（pong 里报它收到的包数）
    var currentFlowID: UUID?
    /// 正在按住说话，并且用的是手机麦克风
    var voicePhone = false
    /// 这次按住说话是什么时候按下的（等 Chatterfly 打完字时用）
    var voiceSince = Date.distantPast

    init(_ connection: FramedConnection<ServerMessage, ClientMessage>) {
        self.connection = connection
    }

    var hostKey: Data? { RemoServer.hostKey(of: connection.connection.endpoint) }
}

/// 一条 UDP + DTLS 快速通道
private final class FastSession {
    let id = UUID()
    let since = Date()
    let connection: NWConnection
    /// 属于哪条 TCP 控制连接（同一台设备里最新的那条）
    var ownerID: UUID?
    /// 没有控制连接时才用自己的接收器
    var receiver = FastReceiver()
    var packets = 0
    var ready = false

    init(_ connection: NWConnection) {
        self.connection = connection
    }
}

/// 监听 iPhone 的连接，把消息分发给输入注入、应用列表等。
/// 内部状态只在 `queue` 上访问；鼠标键盘事件统一在 `inputQueue` 上按顺序执行。
final class RemoServer {
    private let queue = DispatchQueue(label: "app.remo.server", qos: .userInteractive)
    private let inputQueue = DispatchQueue(label: "app.remo.input", qos: .userInteractive)
    private let injector: InputInjector
    private let phoneMic = PhoneMic()
    /// 只在主线程使用
    private let catalog = AppCatalog()

    private enum Channel: String { case tcp, udp }

    private var secret = Data()
    private var macID = ""
    private var serviceName = "Mac"
    private var modelName = "Mac"
    private var front: (bundleID: String, name: String)?

    private var tcpListener: NWListener?
    /// 有线（数据线）通道
    /// Claude / ChatGPT / Antigravity 在等你同意时告诉手机（灵动岛上直接点）
    private lazy var approvals: ApprovalWatcher = {
        let w = ApprovalWatcher()
        w.onChange = { [weak self] asks in
            guard let self else { return }
            self.queue.async {
                self.broadcast(.asks(asks))
                // 手机没连着（Remo 在后台被挂起）：用 Apple 推送直接更新灵动岛
                let online = self.sessions.values.contains { $0.deviceName != nil }
                self.pusher.asksChanged(asks, phoneOnline: online)
            }
        }
        return w
    }()

    /// 灵动岛推送（需要从菜单导入 APNs 密钥）
    let pusher = IslandPusher()

    private lazy var usb: UsbBridge = {
        let b = UsbBridge(queue: queue)
        b.secret = { [unowned self] in self.secret }
        b.onConnection = { [weak self] nw in self?.accept(nw) }
        return b
    }()
    private var udpListener: NWListener?
    private var generation: [Channel: Int] = [.tcp: 0, .udp: 0]
    private var udpPort: UInt16?
    private var sessions: [UUID: ClientSession] = [:]
    private var fastSessions: [UUID: FastSession] = [:]
    private var sweepTimer: DispatchSourceTimer?

    /// 已连接设备变化（主线程回调）
    var onDevicesChanged: (([ConnectedDevice]) -> Void)?
    /// TCP 监听端口变化（主线程回调），nil 表示没在监听
    var onPortChanged: ((UInt16?) -> Void)?

    init() {
        injector = InputInjector(queue: inputQueue)
    }

    // MARK: - 对外接口（任意线程）

    func start(secret: Data, macID: String, serviceName: String, modelName: String) {
        queue.async {
            self.secret = secret
            self.macID = macID
            self.serviceName = serviceName
            self.modelName = modelName
            self.startListener(.tcp, preferred: true)
            self.startListener(.udp, preferred: true)
            self.startSweeping()
            self.usb.start()
            self.approvals.start()
            ChatterflyVoiceState.shared.start()
        }
    }

    /// 重置配对：换密钥、断开所有客户端、重启两个监听
    func reset(secret: Data) {
        queue.async {
            self.secret = secret
            for s in self.sessions.values { s.connection.cancel() }
            for f in self.fastSessions.values { f.connection.cancel() }
            self.startListener(.tcp, preferred: true)
            self.startListener(.udp, preferred: true)
        }
    }

    func setModelName(_ name: String) {
        queue.async { self.modelName = name }
    }

    func setFrontApp(bundleID: String, name: String) {
        queue.async {
            if let f = self.front, f.bundleID == bundleID, f.name == name { return }
            self.front = (bundleID, name)
            self.broadcast(.frontApp(bundleID: bundleID, name: name))
        }
    }

    func setAccessibility(granted: Bool) {
        queue.async { self.broadcast(.accessibility(granted: granted)) }
    }

    /// 有应用启动或退出：给请求过列表的客户端重发
    func appsChanged() {
        queue.async {
            for s in self.sessions.values where s.favorites != nil { self.sendApps(to: s) }
        }
    }

    // MARK: - 监听

    private func startListener(_ channel: Channel, preferred: Bool) {
        generation[channel, default: 0] += 1
        let gen = generation[channel]!
        switch channel {
        case .tcp: tcpListener?.cancel(); tcpListener = nil
        case .udp: udpListener?.cancel(); udpListener = nil
        }

        let params: NWParameters = channel == .tcp ? .remo(secret: secret) : .remoFast(secret: secret)
        // 重启后旧连接还在 TIME_WAIT 时也能绑回同一个端口
        params.allowLocalEndpointReuse = true
        let wanted = channel == .tcp ? Remo.preferredPort : Remo.preferredPort + 1

        let listener: NWListener
        do {
            if preferred, let port = NWEndpoint.Port(rawValue: wanted) {
                listener = try NWListener(using: params, on: port)
            } else {
                listener = try NWListener(using: params)
            }
        } catch {
            log.error("\(channel.rawValue, privacy: .public) 监听创建失败：\(error.localizedDescription, privacy: .public)")
            retryListener(channel, gen: gen, preferred: preferred)
            return
        }

        if channel == .tcp {
            listener.service = NWListener.Service(name: serviceName, type: Remo.serviceType,
                                                  txtRecord: NWTXTRecord(["id": macID]))
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, self.generation[channel] == gen else { return }
            switch state {
            case .ready:
                let port = listener?.port?.rawValue
                log.notice("\(channel.rawValue, privacy: .public) 监听端口 \(port ?? 0)")
                self.listenerPortChanged(channel, port)
            case .failed(let error):
                log.error("\(channel.rawValue, privacy: .public) 监听失败：\(error.localizedDescription, privacy: .public)")
                listener?.cancel()
                self.listenerPortChanged(channel, nil)
                self.retryListener(channel, gen: gen, preferred: preferred)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.generation[channel] == gen else { connection.cancel(); return }
            switch channel {
            case .tcp: self.accept(connection)
            case .udp: self.acceptFast(connection)
            }
        }
        switch channel {
        case .tcp: tcpListener = listener
        case .udp: udpListener = listener
        }
        listener.start(queue: queue)
    }

    /// 首选端口不行就换系统分配的端口；系统端口也失败就 3 秒后从头再试
    private func retryListener(_ channel: Channel, gen: Int, preferred: Bool) {
        if preferred {
            startListener(channel, preferred: false)
            return
        }
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.generation[channel] == gen else { return }
            self.startListener(channel, preferred: true)
        }
    }

    private func listenerPortChanged(_ channel: Channel, _ port: UInt16?) {
        switch channel {
        case .tcp:
            DispatchQueue.main.async { self.onPortChanged?(port) }
        case .udp:
            let old = udpPort
            udpPort = port
            if let port, port != old { broadcast(.fastChannel(port: port)) }
        }
    }

    // MARK: - TCP 控制连接

    private func accept(_ nw: NWConnection) {
        let fc = FramedConnection<ServerMessage, ClientMessage>(nw, queue: queue)
        let session = ClientSession(fc)
        sessions[session.id] = session
        fc.onEvent = { [weak self, weak session] event in
            guard let self, let session else { return }
            switch event {
            case .ready:
                log.info("TLS 已建立：\(String(describing: nw.endpoint), privacy: .public)")
            case .message(let message):
                self.handle(message, from: session)
            case .closed(let error, _):
                self.drop(session, error: error)
            }
        }
        fc.start()
    }

    private func drop(_ session: ClientSession, error: Error?) {
        guard sessions.removeValue(forKey: session.id) != nil else { return }
        if let error {
            log.notice("连接断开：\(String(describing: session.connection.connection.endpoint), privacy: .public) \(error.localizedDescription, privacy: .public)")
        }
        // 替它松开还按着的键，免得卡住
        let buttons = session.heldButtons, keys = session.heldKeys
        if !buttons.isEmpty || !keys.isEmpty {
            let injector = self.injector
            inputQueue.async {
                for b in buttons { injector.button(b, down: false) }
                for k in keys { injector.keyHold(k, down: false) }
            }
        }
        if session.voicePhone {
            session.voicePhone = false
            phoneMic.end()
        }
        // 控制连接断了，它的快速通道也关掉（iPhone 重连后会按新的 fastChannel 重新开）
        for f in fastSessions.values where f.ownerID == session.id { f.connection.cancel() }
        if session.deviceName != nil { publishDevices() }
    }

    /// 读不到语音工具的快捷键时按的键（Chatterfly 默认的 ⌥C）
    private static let fallbackVoiceKeys = ["lopt", "c"]

    private func handle(_ message: ClientMessage, from s: ClientSession) {
        let injector = self.injector
        switch message {
        case .hello(let device, let version):
            if version != Remo.protocolVersion {
                log.notice("客户端协议版本 \(version)，本机 \(Remo.protocolVersion)")
            }
            let isNew = s.deviceName == nil
            s.deviceName = device.isEmpty ? "iPhone" : device
            s.connection.send(.welcome(MacInfo(id: macID, name: MacIdentity.computerName, model: modelName,
                                               accessibilityGranted: AXIsProcessTrusted(),
                                               phoneMic: phoneMic.isAvailable,
                                               voiceEnd: true,
                                               trackpad: TrackpadPrefsReader.read(),
                                               voiceShortcut: ChatterflyShortcut.voice())))
            if let port = udpPort { s.connection.send(.fastChannel(port: port)) }
            if let f = front { s.connection.send(.frontApp(bundleID: f.bundleID, name: f.name)) }
            s.connection.send(.asks(approvals.current))
            if isNew { log.notice("iPhone 已连接：\(s.deviceName ?? "", privacy: .public)") }
            publishDevices()

        case .move(let dx, let dy):
            moveStats(.tcp)
            inputQueue.async { injector.move(dx: dx, dy: dy) }
        case .scroll(let dx, let dy, let phase):
            inputQueue.async { injector.scroll(dx: dx, dy: dy, phase: phase) }
        case .click(let button, let count):
            inputQueue.async { injector.click(button, count: count) }
        case .button(let button, let down):
            if down { s.heldButtons.insert(button) } else { s.heldButtons.remove(button) }
            inputQueue.async { injector.button(button, down: down) }
        case .key(let combo):
            inputQueue.async { injector.key(combo) }
        case .keyHold(let combo, let down):
            if down { s.heldKeys.insert(combo) } else { s.heldKeys.remove(combo) }
            inputQueue.async { injector.keyHold(combo, down: down) }
        case .text(let text, let submit):
            inputQueue.async { injector.text(text, submit: submit) }

        // 按住说话：用手机麦克风时，先让声音流进虚拟麦克风、系统切换生效，再按语音工具的热键
        case .voice(let combo, let down, let wantPhone):
            let mic = phoneMic
            if down {
                s.heldKeys.insert(combo)
                s.voiceSince = Date()
                let settle = wantPhone ? mic.begin() : nil
                let usePhone = settle != nil
                s.voicePhone = usePhone
                log.notice("说话：\(usePhone ? "用手机麦克风" : "用 Mac 自己的麦克风", privacy: .public)（手机要求用手机麦克风：\(wantPhone)）")
                s.connection.send(.voiceStatus(phoneMic: usePhone))
                // 手机让 Mac 照语音工具自己的快捷键按：按之前重新读一遍（在 Chatterfly 里改了也跟得上）
                let toolKeys = combo == .voiceTool ? (ChatterflyShortcut.voice()?.keys ?? Self.fallbackVoiceKeys) : nil
                if let toolKeys { log.notice("说话：按 Chatterfly 的语音键 \(VoiceShortcut(tool: "", keys: toolKeys).display, privacy: .public)") }
                inputQueue.async {
                    if let settle { Thread.sleep(forTimeInterval: settle) }
                    if let toolKeys {
                        if !injector.holdKeys(toolKeys, as: combo, down: true) {
                            injector.holdKeys(Self.fallbackVoiceKeys, as: combo, down: true)
                        }
                    } else {
                        injector.keyHold(combo, down: true)
                    }
                }
            } else {
                s.heldKeys.remove(combo)
                let usedPhone = s.voicePhone
                s.voicePhone = false
                inputQueue.async {
                    // 缓冲里还没放完的声音放完再松键，免得最后一个字被截掉
                    if usedPhone { Thread.sleep(forTimeInterval: min(0.8, mic.pendingSeconds() + 0.05)) }
                    injector.keyHold(combo, down: false)
                    if usedPhone { mic.end() }
                }
            }
        // 松开说话键（新版）：取消 / 直接松开 / 松开后等字打完告诉手机
        case .voiceEnd(let combo, let end):
            s.heldKeys.remove(combo)
            let mic = phoneMic
            let usedPhone = s.voicePhone
            s.voicePhone = false
            let since = s.voiceSince
            let chatterfly = ChatterflyVoiceState.shared
            if end == .cancel {
                inputQueue.async {
                    injector.keyHold(combo, down: false)
                    if usedPhone { mic.cancel() }
                    // Chatterfly 还在录 / 识别：按一下 Esc 取消（它忙的时候会吞掉 Esc，前台应用收不到）。
                    // 它不忙就不按，免得 Esc 落到前台应用里（比如打断 Claude 正在写的回答）
                    if chatterfly.active {
                        injector.key(KeyCombo(key: "escape"))
                        log.notice("说话：取消了这次")
                    } else {
                        log.notice("说话：要取消，但 Chatterfly 没在忙，没按 Esc")
                    }
                }
                break
            }
            inputQueue.async {
                if usedPhone { Thread.sleep(forTimeInterval: min(0.8, mic.pendingSeconds() + 0.05)) }
                injector.keyHold(combo, down: false)
                if usedPhone { mic.end() }
                guard end == .awaitText else { return }
                chatterfly.whenDone(since: since) { [weak self] typed in
                    log.notice("说话：\(typed ? "Chatterfly 打完字了" : "没等到 Chatterfly 的信号，按时间算打完了", privacy: .public)")
                    self?.queue.async { s.connection.send(.voiceDone(typed: typed)) }
                }
            }
        case .audio(let pcm):
            if s.voicePhone { phoneMic.push(pcm) }
        case .island(let info):
            pusher.update(info)
        case .answer(let buttonID):
            let w = approvals
            DispatchQueue.global(qos: .userInitiated).async { _ = w.press(buttonID: buttonID) }

        // 切应用也走输入队列：等应用真正到前台再处理后面的按键
        case .activateApp(let bundleID):
            inputQueue.async {
                if onMainSync({ AppCatalog.activate(bundleID: bundleID) }) {
                    Self.waitForFront { $0 == bundleID }
                }
            }
        case .cycleApp(let forward):
            inputQueue.async {
                if let target = onMainSync({ AppCatalog.cycle(forward: forward)?.bundleIdentifier }) {
                    Self.waitForFront { $0 == target }
                }
            }

        case .requestApps(let favorites):
            s.favorites = favorites
            sendApps(to: s)
        case .ping(let id):
            let received = s.currentFlowID.flatMap { fastSessions[$0]?.packets } ?? 0
            s.connection.send(.pong(id: id, fastReceived: received))

        // 栅栏：和 UDP 包走同一个接收器，补上还没到的位移，之后更旧的 UDP 包会被丢掉
        case .fastSync(let kind, let seq, let x, let y):
            guard let kind = FastKind(rawValue: kind) else { return }
            if let d = s.receiver.delta(for: FastPacket(kind: kind, seq: seq, x: x, y: y)) {
                injectFast(kind, d)
            }
        }
    }

    /// 最多等 0.5 秒，直到前台应用满足条件
    private static func waitForFront(_ ok: (String?) -> Bool) {
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline {
            if ok(onMainSync({ NSWorkspace.shared.frontmostApplication?.bundleIdentifier })) {
                usleep(40_000)   // 让窗口真正接住键盘焦点
                return
            }
            usleep(25_000)
        }
    }

    private func sendApps(to s: ClientSession) {
        let favorites = s.favorites ?? []
        let id = s.id
        DispatchQueue.main.async {
            let apps = self.catalog.apps(favorites: favorites)
            self.queue.async { self.sessions[id]?.connection.send(.apps(apps)) }
        }
    }

    private func broadcast(_ message: ServerMessage) {
        for s in sessions.values where s.deviceName != nil { s.connection.send(message) }
    }

    private func publishDevices() {
        // 同一部 iPhone 可能同时有两条连接（插着线时，Wi‑Fi 那条留着备用）：只显示一次
        var seen = Set<String>()
        let list = sessions.values
            .compactMap { s in s.deviceName.map { ConnectedDevice(id: s.id, name: $0, since: s.since) } }
            .sorted { $0.since < $1.since }
            .filter { seen.insert($0.name).inserted }
        DispatchQueue.main.async { self.onDevicesChanged?(list) }
    }

    // MARK: - UDP 快速通道

    private func acceptFast(_ connection: NWConnection) {
        let session = FastSession(connection)
        fastSessions[session.id] = session
        // 防止无主的旧通道越积越多
        if fastSessions.count > 16, let oldest = fastSessions.values.min(by: { $0.since < $1.since }) {
            oldest.connection.cancel()
        }
        connection.stateUpdateHandler = { [weak self, weak session] state in
            guard let self, let session else { return }
            switch state {
            case .ready:
                log.notice("快速通道已建立：\(String(describing: connection.endpoint), privacy: .public)")
                session.ready = true
                self.attach(session)
                self.receiveFast(session)
            case .failed(let error), .waiting(let error):
                log.notice("快速通道失败：\(String(describing: connection.endpoint), privacy: .public) \(error.localizedDescription, privacy: .public)")
                connection.cancel()
            case .cancelled:
                connection.stateUpdateHandler = nil
                self.fastSessions.removeValue(forKey: session.id)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// UDP 没有「断开」：定期清掉握手没完成的（密钥不对、多地址竞速输掉的）和没有控制连接的快速通道
    private func startSweeping() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Date()
            for f in self.fastSessions.values {
                let age = now.timeIntervalSince(f.since)
                let orphan = f.ownerID.flatMap { self.sessions[$0] } == nil
                if (!f.ready && age > 10) || (orphan && age > 30) {
                    log.notice("清理快速通道：\(String(describing: f.connection.endpoint), privacy: .public) \(f.ready ? "没有控制连接" : "握手未完成", privacy: .public)")
                    f.connection.cancel()
                }
            }
        }
        timer.resume()
        sweepTimer = timer
    }

    /// 新的 UDP 流就绪：挂到同一台设备最新的控制连接上。iPhone 每开一条新流计数都从 0 开始，
    /// 所以接收器之前属于别的流时要清零；之前只收到过栅栏（还没有流）就沿用。
    private func attach(_ flow: FastSession) {
        guard let key = Self.hostKey(of: flow.connection.endpoint),
              let owner = sessions.values
                .filter({ $0.deviceName != nil && $0.hostKey == key })
                .max(by: { $0.since < $1.since }) else { return }
        if let old = owner.currentFlowID, old != flow.id { fastSessions[old]?.connection.cancel() }
        if let prev = owner.receiverFlowID, prev != flow.id { owner.receiver = FastReceiver() }
        owner.receiverFlowID = flow.id
        owner.currentFlowID = flow.id
        flow.ownerID = owner.id
    }

    private func receiveFast(_ session: FastSession) {
        session.connection.receiveMessage { [weak self, weak session] data, _, _, error in
            guard let self, let session else { return }
            if let data, let packet = FastPacket(data), packet.kind == .probe {
                // 探测包原样弹回：手机用它测往返延迟，也让两边的 Wi‑Fi 网卡一直醒着
                session.connection.send(content: data, completion: .idempotent)
            } else if let data, let packet = FastPacket(data) {
                if session.packets == 0 {
                    log.notice("快速通道收到第一个包：kind=\(packet.kind.rawValue) seq=\(packet.seq)")
                }
                session.packets += 1
                let d: (dx: Double, dy: Double)?
                if let owner = session.ownerID.flatMap({ self.sessions[$0] }) {
                    d = owner.receiver.delta(for: packet)
                } else {
                    d = session.receiver.delta(for: packet)
                }
                if let d { self.injectFast(packet.kind, d) }
            }
            if let error {
                log.notice("快速通道接收出错：\(error.localizedDescription, privacy: .public)")
                session.connection.cancel()
                return
            }
            self.receiveFast(session)
        }
    }

    /// 对端地址的原始字节（不含网卡后缀，IPv4 映射的 IPv6 地址按 IPv4 算），用来把快速通道和控制连接对上
    /// 快速包（UDP 或栅栏）算出的增量交给输入队列；增量为 0 不发，免得凭空开一个滚动手势
    #if DEBUG
    private var moveCount = 0
    private var moveMaxGap: TimeInterval = 0
    private var moveLast: TimeInterval = 0
    private var moveWindow: TimeInterval = 0
    #endif

    /// 调试：每秒记一次光标移动的频率和最长间隔（看有没有一阵一阵的）
    @inline(__always) private func moveStats(_ channel: Channel) {
        #if DEBUG
        let now = ProcessInfo.processInfo.systemUptime
        if moveLast > 0, now - moveLast < 0.2 { moveMaxGap = max(moveMaxGap, now - moveLast) }
        moveLast = now
        moveCount += 1
        if moveWindow == 0 { moveWindow = now }
        if now - moveWindow >= 1 {
            let via = channel == .tcp ? "主连接" : "快速通道"
            log.info("光标（\(via, privacy: .public)）：\(self.moveCount) 次/秒，最长间隔 \(Int(self.moveMaxGap * 1000)) ms")
            moveCount = 0; moveMaxGap = 0; moveWindow = now
        }
        #endif
    }

    private func injectFast(_ kind: FastKind, _ d: (dx: Double, dy: Double)) {
        guard d.dx.isFinite, d.dy.isFinite, d.dx != 0 || d.dy != 0 else { return }
        let injector = self.injector
        switch kind {
        case .move:
            moveStats(.udp)
            inputQueue.async { injector.move(dx: d.dx, dy: d.dy) }
        case .scroll:
            inputQueue.async { injector.scroll(dx: d.dx, dy: d.dy, phase: .changed) }
        case .momentum:
            inputQueue.async { injector.scroll(dx: d.dx, dy: d.dy, phase: .momentum) }
        case .probe:
            break
        }
    }

    static func hostKey(of endpoint: NWEndpoint) -> Data? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): return a.rawValue
        case .ipv6(let a): return a.asIPv4?.rawValue ?? a.rawValue
        case .name(let name, _): return Data(name.utf8)
        @unknown default: return nil
        }
    }
}
