// Remo 命令行测试客户端：用配对链接连上 Mac，验证 TLS-PSK 控制通道和 DTLS-PSK 快速通道。
// 不发送任何移动/点击/按键/文字，不会影响 Mac 上正在用的应用。
//
// 编译：swiftc Shared/*.swift tools/remo-cli.swift -o build/remo-cli
// 用法：remo-cli <配对链接> [--host 主机] [--port 端口] [--wrong-secret] [--timeout 秒]
//                [--fav bundleID]… [--zero-packet]
//   --wrong-secret  用随机密钥连接，验证 Mac 会拒绝
//   --zero-packet   快速通道建立后：UDP 发 seq 1 的零位移包 → TCP 发 seq 2 的 fastSync 栅栏 → UDP 再发 seq 2 的包
//                   （不比栅栏新，应被丢掉但仍计数）→ 再 ping 一次，期望 fastReceived == 2。位移全是 0，指针不动。
//   --hold N        全部收到后再保持连接 N 秒（检查 Mac 不会误清理快速通道）
//   --fast-only P   不连 TCP，只对 UDP 端口 P 做 DTLS-PSK 握手（配合 --wrong-secret 验证快速通道也会拒绝）
// 退出码：0 全部收到；1 连接提前关闭；2 超时；3 握手失败（连接被拒绝）；64 参数错误
import Foundation
import Network

@main
struct RemoCLI {
    static func main() {
        var args = Array(CommandLine.arguments.dropFirst())
        var options = Client.Options()
        var urlString: String?
        while !args.isEmpty {
            let a = args.removeFirst()
            switch a {
            case "--host": options.host = args.isEmpty ? nil : args.removeFirst()
            case "--port": options.port = args.isEmpty ? nil : UInt16(args.removeFirst())
            case "--wrong-secret": options.wrongSecret = true
            case "--zero-packet": options.zeroPacket = true
            case "--hold": options.hold = args.isEmpty ? 0 : Double(args.removeFirst()) ?? 0
            case "--fast-only": options.fastOnly = args.isEmpty ? nil : UInt16(args.removeFirst())
            case "--timeout": options.timeout = args.isEmpty ? options.timeout : Double(args.removeFirst()) ?? options.timeout
            case "--fav": if !args.isEmpty { options.favorites.append(args.removeFirst()) }
            default: urlString = a
            }
        }
        guard let urlString, let info = PairingInfo(string: urlString) else {
            fputs("用法：remo-cli <remo://pair?...> [--host H] [--port P] [--wrong-secret] [--zero-packet] [--fav ID]…\n", stderr)
            exit(64)
        }
        if options.favorites.isEmpty { options.favorites = ["com.anthropic.claudefordesktop", "com.apple.Safari"] }
        Client(info: info, options: options).run()
        dispatchMain()
    }
}

/// 所有状态只在 queue 上访问
final class Client: @unchecked Sendable {
    struct Options {
        var host: String?
        var port: UInt16?
        var wrongSecret = false
        var zeroPacket = false
        var timeout = 10.0
        var favorites: [String] = []
        var fastOnly: UInt16?
        var hold = 0.0
    }

    let options: Options
    let host: String
    let port: UInt16
    let secret: Data
    let queue = DispatchQueue(label: "remo-cli")
    let started = Date()
    let framed: FramedConnection<ClientMessage, ServerMessage>
    var fast: NWConnection?
    var ready = false
    var got = Set<String>()
    var needed: Set<String> = ["welcome", "fastChannel", "frontApp", "apps", "pong", "fastReady"]
    let pingID = Int.random(in: 1...9999)
    var pingSent = Date()
    var done = false

    init(info: PairingInfo, options: Options) {
        self.options = options
        if options.zeroPacket { needed.insert("fastCount") }
        host = options.host ?? info.host ?? "127.0.0.1"
        port = options.port ?? info.port ?? Remo.preferredPort
        if options.wrongSecret {
            secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            print("使用随机（错误）密钥")
        } else {
            secret = info.secret
        }
        print("连接 \(host):\(port)  Mac=\(info.name)  id=\(info.macID)")
        let tcp = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                               using: .remo(secret: secret))
        framed = FramedConnection(tcp, queue: queue)
    }

    func t() -> String { String(format: "[%5.0f ms]", Date().timeIntervalSince(started) * 1000) }

    func run() {
        if let fastPort = options.fastOnly {
            openFast(fastPort)
            queue.asyncAfter(deadline: .now() + options.timeout) { [self] in
                print("\(t()) 超时：快速通道 DTLS 握手没有完成（被拒绝）")
                exit(3)
            }
            return
        }
        framed.onEvent = { [self] event in handle(event) }
        framed.start()
        queue.asyncAfter(deadline: .now() + options.timeout) { [self] in
            guard !done else { return }
            print("\(t()) 超时，已收到 \(got.sorted())，缺少 \(needed.subtracting(got).sorted())")
            exit(ready ? 2 : 3)
        }
    }

    func check() {
        guard !done, needed.isSubset(of: got) else { return }
        done = true
        print("\(t()) 全部收到：\(needed.sorted().joined(separator: ", "))")
        queue.asyncAfter(deadline: .now() + options.hold) { [self] in
            if options.hold > 0 {
                let alive: Bool
                if case .ready = fast?.state { alive = true } else { alive = false }
                print("\(t()) 保持 \(Int(options.hold)) 秒后：控制连接正常，快速通道 \(alive ? "ready" : "已断开")")
            }
            fast?.cancel()
            framed.cancel()
            exit(0)
        }
    }

    func handle(_ event: FramedConnection<ClientMessage, ServerMessage>.Event) {
        switch event {
        case .ready:
            ready = true
            print("\(t()) TLS-PSK 握手成功")
            framed.send(.hello(device: "remo-cli", version: Remo.protocolVersion))
            framed.send(.requestApps(favorites: options.favorites))
            pingSent = Date()
            framed.send(.ping(id: pingID))
        case .message(let m):
            switch m {
            case .welcome(let mac):
                print("\(t()) welcome  id=\(mac.id) name=\(mac.name) model=\(mac.model) accessibility=\(mac.accessibilityGranted)")
                got.insert("welcome")
            case .fastChannel(let p):
                print("\(t()) fastChannel  port=\(p)")
                got.insert("fastChannel")
                openFast(p)
            case .frontApp(let id, let name):
                print("\(t()) frontApp  \(name) (\(id))")
                got.insert("frontApp")
            case .apps(let apps):
                print("\(t()) apps  共 \(apps.count) 个")
                for a in apps {
                    let fav = options.favorites.contains(a.bundleID) ? "*" : " "
                    print("    \(fav) \(a.running ? "运行中" : "未运行") \(a.name) (\(a.bundleID)) icon=\(a.icon?.count ?? 0)B")
                }
                got.insert("apps")
            case .accessibility(let g):
                print("\(t()) accessibility  granted=\(g)")
            case .pong(let id, let fastReceived):
                let rtt = Date().timeIntervalSince(pingSent) * 1000
                if id == pingID {
                    print("\(t()) pong  id=\(id) 匹配 fastReceived=\(fastReceived) rtt=\(String(format: "%.1f", rtt)) ms")
                    got.insert("pong")
                } else if id == pingID + 1 {
                    let ok = fastReceived == 2
                    print("\(t()) pong#2  fastReceived=\(fastReceived)（期望 2：两个 UDP 包，栅栏不计）\(ok ? "符合" : "不符")")
                    if ok { got.insert("fastCount") }
                } else {
                    print("\(t()) pong  id=\(id) 不匹配")
                }
            case .voiceStatus(let phone):
                print("\(t()) voiceStatus  phoneMic=\(phone)")
            case .voiceDone(let typed):
                print("\(t()) voiceDone  typed=\(typed)")
            case .asks(let asks):
                print("\(t()) asks  共 \(asks.count) 个")
            }
            check()
        case .closed(let error, let wasReady):
            if !wasReady {
                print("\(t()) 握手失败（连接被拒绝）：\(error.map { "\($0)" } ?? "无错误信息")")
                exit(3)
            }
            print("\(t()) 连接关闭：\(error.map { "\($0)" } ?? "正常关闭")，已收到 \(got.sorted())")
            exit(1)
        }
    }

    /// 发一个累计位移为 (0,0) 的移动包：增量为 0，Mac 不会移动指针
    func sendFast(_ c: NWConnection, seq: UInt32, then: @escaping @Sendable () -> Void) {
        let p = FastPacket(kind: .move, seq: seq, x: 0, y: 0)
        c.send(content: p.data, completion: .contentProcessed { [self] error in
            print("\(t()) 已发送 UDP 零位移包 seq \(seq) \(error.map { "失败：\($0)" } ?? "OK")")
            then()
        })
    }

    func openFast(_ fastPort: UInt16) {
        // 和 iPhone 一样：连 TCP 连接实际的对端地址，不再解析主机名（否则会对多个地址竞速）
        var fastHost = NWEndpoint.Host(host)
        if case .hostPort(let h, _)? = framed.connection.currentPath?.remoteEndpoint { fastHost = h }
        let c = NWConnection(host: fastHost, port: NWEndpoint.Port(rawValue: fastPort)!,
                             using: .remoFast(secret: secret))
        fast = c
        c.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                print("\(t()) 快速通道 DTLS-PSK 握手成功 \(fastHost):\(fastPort)")
                if options.fastOnly != nil { c.cancel(); exit(0) }
                guard options.zeroPacket else { got.insert("fastReady"); check(); return }
                sendFast(c, seq: 1) { [self] in
                    queue.asyncAfter(deadline: .now() + 0.2) { [self] in
                        framed.send(.fastSync(kind: FastKind.move.rawValue, seq: 2, x: 0, y: 0))
                        print("\(t()) 已发送 TCP 栅栏 fastSync(move, seq 2)")
                        queue.asyncAfter(deadline: .now() + 0.1) { [self] in
                            sendFast(c, seq: 2) { [self] in
                                queue.asyncAfter(deadline: .now() + 0.3) { [self] in
                                    got.insert("fastReady")
                                    pingSent = Date()
                                    framed.send(.ping(id: pingID + 1))
                                }
                            }
                        }
                    }
                }
            case .waiting(let e):
                print("\(t()) 快速通道 waiting：\(e)")
            case .failed(let e):
                print("\(t()) 快速通道失败：\(e)")
                exit(options.fastOnly != nil ? 3 : 1)
            default:
                break
            }
        }
        c.start(queue: queue)
    }
}
