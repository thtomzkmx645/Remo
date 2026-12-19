// Remo 演示电脑：假装成一台 Mac（或 Windows 电脑），让 iPhone 上的 Remo 连上来看界面、截图、开发。
// 它不控制任何东西：收到的移动、点击、按键、文字只计个数，不会碰这台电脑的鼠标和键盘。
//
// 编译：swiftc -O Shared/*.swift tools/remo-demo.swift -o build/remo-demo
// 用法：build/remo-demo [--name 名字] [--windows] [--ask] [--front bundleID] [--port 端口] [--state 目录]
//   启动后打印配对链接：模拟器里运行 xcrun simctl openurl booted '<链接>'；真机把链接粘贴到 Remo 的配对页
//   --windows  假装成 Windows 电脑（手机上的快捷键会显示成 Ctrl+C 的样子）
//   --ask      连上后显示一条「等你同意」（Claude 想运行 git status）。运行中 kill -USR1 <pid> 可以再显示 / 收起
//   --front    电脑前台的应用（默认 Claude）
//   --port     固定端口（默认由系统分配；模拟器找不到 Bonjour 时，固定了端口重启后也能连回来）
//   --state    配对密钥和 ID 存在哪（默认 build/demo/<名字>）。换个目录就是另一台电脑
import AppKit
import Foundation
import Network

@main
struct RemoDemo {
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        var o = DemoOptions()
        var args = Array(CommandLine.arguments.dropFirst())
        func value() -> String {
            guard !args.isEmpty else { fail("缺少参数值") }
            return args.removeFirst()
        }
        while !args.isEmpty {
            switch args.removeFirst() {
            case "--name": o.name = value()
            case "--windows": o.windows = true
            case "--ask": o.ask = true
            case "--front": o.front = value()
            case "--port": o.port = UInt16(value()) ?? 0
            case "--state": o.state = value()
            case "-h", "--help":
                print("用法：remo-demo [--name 名字] [--windows] [--ask] [--front bundleID] [--port 端口] [--state 目录]")
                exit(0)
            case let a: fail("不认识的参数：\(a)")
            }
        }
        if o.windows, o.name == DemoOptions().name { o.name = "Windows 台式机" }
        signal(SIGUSR1, SIG_IGN)
        let demo = DemoComputer(o)
        demo.start()
        dispatchMain()
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        exit(64)
    }
}

struct DemoOptions {
    var name = "我的 MacBook Pro"
    var windows = false
    var ask = false
    var front = "com.anthropic.claudefordesktop"
    var port: UInt16 = 0
    var state: String?
}

final class DemoComputer: @unchecked Sendable {
    private typealias Conn = FramedConnection<ServerMessage, ClientMessage>

    private let o: DemoOptions
    private let queue = DispatchQueue(label: "remo.demo")
    private let id: String
    private let secret: Data
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: Conn] = [:]
    private var front: String
    private var askShown: Bool
    private var counts: [String: Int] = [:]
    private var signalSource: DispatchSourceSignal?
    /// 假装「正在运行」的应用，顺序就是三指切换的顺序
    private let running = [
        "com.anthropic.claudefordesktop", "com.openai.codex", "com.apple.Safari", "com.microsoft.VSCode",
        "com.apple.dt.Xcode", "com.apple.Notes", "com.apple.Music", "com.apple.Terminal",
    ]
    private let names = [
        "com.anthropic.claudefordesktop": "Claude", "com.openai.codex": "Codex", "com.openai.chat": "ChatGPT",
        "com.google.antigravity": "Antigravity", "com.microsoft.VSCode": "VS Code", "com.apple.dt.Xcode": "Xcode",
        "dev.warp.Warp-Stable": "Warp", "com.apple.Notes": "备忘录", "com.apple.Music": "音乐", "com.apple.Terminal": "终端",
    ]
    /// 应用图标（128×128 PNG），启动时在主线程上准备好
    private var icons: [String: Data] = [:]
    private var displayNames: [String: String] = [:]
    private var tried: Set<String> = []

    init(_ o: DemoOptions) {
        self.o = o
        front = o.front
        askShown = o.ask
        let dir = URL(fileURLWithPath: o.state ?? "build/demo/\(o.name)")
        let file = dir.appendingPathComponent("pairing.json")
        struct Saved: Codable { var id: String; var secret: Data }
        if let data = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Saved.self, from: data) {
            id = s.id; secret = s.secret
        } else {
            id = UUID().uuidString
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { fatalError("生成密钥失败") }
            secret = Data(bytes)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(Saved(id: id, secret: secret)).write(to: file, options: .atomic)
            chmod(file.path, 0o600)
        }
    }

    func start() {
        for b in Set(running + [front]) { loadIcon(b) }
        let params = NWParameters.remo(secret: secret)
        let port = o.port == 0 ? nil : NWEndpoint.Port(rawValue: o.port)
        guard let l = try? (port.map { try NWListener(using: params, on: $0) } ?? NWListener(using: params)) else { RemoDemo.fail("监听失败") }
        l.service = NWListener.Service(name: o.name, type: Remo.serviceType, txtRecord: NWTXTRecord(["id": id]))
        l.newConnectionHandler = { [weak self] nw in self?.accept(nw) }
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let port = l.port?.rawValue
                let url = PairingInfo(macID: self.id, name: self.o.name, secret: self.secret, host: "127.0.0.1", port: port).url
                print("演示电脑「\(self.o.name)」\(self.o.windows ? "（Windows）" : "")在端口 \(port.map(String.init) ?? "?") 等手机连上")
                print("配对链接（含密钥，只给自己的手机或模拟器用）：\n\(url.absoluteString)")
            case .failed(let e):
                RemoDemo.fail("监听出错：\(e)")
            default: break
            }
        }
        listener = l
        l.start(queue: queue)

        let s = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: queue)
        s.setEventHandler { [weak self] in
            guard let self else { return }
            self.askShown.toggle()
            print(self.askShown ? "显示「等你同意」" : "收起「等你同意」")
            self.broadcast(.asks(self.asks))
        }
        s.resume()
        signalSource = s
    }

    // MARK: 连接

    private func accept(_ nw: NWConnection) {
        let c = Conn(nw, queue: queue)
        let key = ObjectIdentifier(c)
        sessions[key] = c
        c.onEvent = { [weak self, weak c] event in
            guard let self, let c else { return }
            switch event {
            case .ready: break
            case .message(let m): self.handle(m, from: c)
            case .closed:
                self.sessions[key] = nil
                let summary = self.counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "，")
                print("手机断开了。收到过（都没执行）：\(summary.isEmpty ? "无" : summary)")
            }
        }
        c.start()
    }

    private func handle(_ m: ClientMessage, from c: Conn) {
        switch m {
        case .hello(let device, _):
            print("手机已连接：\(device)")
            c.send(.welcome(MacInfo(id: id, name: o.name, model: o.windows ? "Windows 11" : "MacBook Pro",
                                    accessibilityGranted: true, phoneMic: true, voiceEnd: true,
                                    trackpad: o.windows ? nil : MacTrackpadPrefs(hasTrackpad: true, secondaryClick: true,
                                        naturalScroll: true, threeFingerDrag: true, spacesFingers: 4, missionFingers: 4,
                                        pinchZoom: true),
                                    platform: o.windows ? "windows" : nil,
                                    // 演示：假装 Mac 上装了 Chatterfly，语音键是它默认的 ⌥C
                                    voiceShortcut: o.windows ? nil : VoiceShortcut(tool: "Chatterfly", keys: ["lopt", "c"]))))
            c.send(.frontApp(bundleID: front, name: name(front)))
            c.send(.asks(asks))
        case .requestApps(let favorites):
            var list = favorites.filter { !running.contains($0) }.map { app($0, running: false) }
            list += running.map { app($0, running: true) }
            c.send(.apps(list))
        case .activateApp(let b):
            count("切换应用")
            setFront(b)
        case .cycleApp(let forward):
            count("三指切换")
            let i = running.firstIndex(of: front) ?? 0
            setFront(running[(i + (forward ? 1 : running.count - 1)) % running.count])
        case .ping(let pid):
            c.send(.pong(id: pid, fastReceived: 0))
        case .voice(let combo, let down, let phoneMic):
            if down {
                count(combo == .voiceTool ? "按住说话（照 Chatterfly 的键）" : "按住说话（\(combo.display)）")
                c.send(.voiceStatus(phoneMic: phoneMic))
            }
        case .voiceEnd(_, let end):
            if end == .awaitText {
                queue.asyncAfter(deadline: .now() + 0.8) { c.send(.voiceDone(typed: true)) }
            }
        case .answer(let button):
            print("手机上按了：\(button)")
            askShown = false
            broadcast(.asks(asks))
        case .move: count("移动")
        case .scroll: count("滚动")
        case .click: count("点击")
        case .button: count("按下/松开鼠标键")
        case .key: count("按键")
        case .keyHold: count("按住键")
        case .text: count("文字")
        case .audio: count("声音片段")
        case .fastSync, .island: break
        }
    }

    private var asks: [PendingAsk] {
        guard askShown else { return [] }
        return [PendingAsk(id: "demo-ask", bundleID: "com.anthropic.claudefordesktop", appName: "Claude",
                           text: "Claude 想运行一条命令：git status",
                           buttons: [PendingButton(id: "allow-once", title: "Allow once", positive: true),
                                     PendingButton(id: "always", title: "Always allow", positive: true),
                                     PendingButton(id: "deny", title: "Deny", positive: false)])]
    }

    private func setFront(_ b: String) {
        front = b
        broadcast(.frontApp(bundleID: b, name: name(b)))
    }

    private func broadcast(_ m: ServerMessage) {
        for c in sessions.values { c.send(m) }
    }

    private func count(_ what: String) { counts[what, default: 0] += 1 }

    // MARK: 应用

    private func name(_ b: String) -> String { names[b] ?? displayNames[b] ?? b }

    private func app(_ b: String, running: Bool) -> AppInfo {
        loadIcon(b)
        return AppInfo(bundleID: b, name: name(b), icon: icons[b], running: running)
    }

    /// 图标取这台电脑上装着的应用的；没装的就没有图标（手机上显示首字母）
    private func loadIcon(_ b: String) {
        guard tried.insert(b).inserted, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) else { return }
        displayNames[b] = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        let image = NSWorkspace.shared.icon(forFile: url.path)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: 128, height: 128))
        NSGraphicsContext.restoreGraphicsState()
        icons[b] = rep.representation(using: .png, properties: [:])
    }
}
