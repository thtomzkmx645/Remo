import Foundation
import Network
import os

private let log = Logger(subsystem: "app.remo.mac", category: "usb")

/// 有线通道：iPhone 用数据线连着这台 Mac 时，通过 usbmuxd（Finder 同步 iPhone、投屏软件用的同一个系统服务）
/// 直接连到手机上 Remo 监听的本机端口（Remo.usbPort）。延迟约 1 毫秒，而且不受 Wi‑Fi 影响。
///
/// 方向和 Wi‑Fi 相反：手机监听、Mac 主动连。为了让加密和消息跟 Wi‑Fi 完全一样，
/// Mac 这边在本机开一个一次性的中转端口：
///   TLS 客户端（交给 RemoServer 当作普通会话）⇄ 中转端口 ⇄ usbmuxd 隧道 ⇄ 手机上的 Remo（TLS 服务端，同一个配对密钥）
///
/// 手机上的 Remo 只在前台时监听；没连上就每隔 1.5 秒再试，所以手机打开 Remo 后一两秒内就会走上有线。
final class UsbBridge: @unchecked Sendable {
    /// 新的 TLS 连接（还没 start）：交给 RemoServer.accept
    var onConnection: ((NWConnection) -> Void)?
    /// 当前的配对密钥
    var secret: () -> Data = { Data() }

    private let queue: DispatchQueue
    private var listenConn: NWConnection?
    /// 插着线的 iPhone（usbmuxd 的设备号）
    private var devices: Set<Int> = []
    /// 正在连或已经连上的设备
    private var busy: Set<Int> = []
    /// 每台设备连续失败的次数（用来放慢重试）
    private var failures: [Int: Int] = [:]
    private var tag: UInt32 = 1

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    // MARK: 监听设备插拔

    func start() {
        queue.async { self.listen() }
    }

    private func listen() {
        listenConn?.cancel()
        let c = NWConnection(to: .unix(path: "/var/run/usbmuxd"), using: .tcp)
        listenConn = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c, self.listenConn === c else { return }
            switch state {
            case .ready:
                c.send(content: self.frame(["MessageType": "Listen"]), completion: .contentProcessed { _ in })
                self.readMessages(c)
            case .failed, .waiting:
                // usbmuxd 重启了之类：过几秒重新监听
                c.cancel()
                self.listenConn = nil
                self.devices.removeAll()
                self.queue.asyncAfter(deadline: .now() + 3) { self.listen() }
            default: break
            }
        }
        c.start(queue: queue)
    }

    private func readMessages(_ c: NWConnection) {
        readPlist(c) { [weak self, weak c] msg in
            guard let self, let c else { return }
            guard let msg else {
                if self.listenConn === c {
                    self.listenConn = nil
                    c.cancel()
                    self.queue.asyncAfter(deadline: .now() + 3) { self.listen() }
                }
                return
            }
            self.handleEvent(msg)
            self.readMessages(c)
        }
    }

    private func handleEvent(_ msg: [String: Any]) {
        switch msg["MessageType"] as? String {
        case "Attached":
            guard let id = msg["DeviceID"] as? Int,
                  let props = msg["Properties"] as? [String: Any],
                  props["ConnectionType"] as? String == "USB" else { return }
            guard devices.insert(id).inserted else { return }
            log.notice("iPhone 插上了数据线（设备 \(id)）")
            failures[id] = 0
            connect(id)
        case "Detached":
            guard let id = msg["DeviceID"] as? Int, devices.remove(id) != nil else { return }
            log.notice("iPhone 拔掉了数据线（设备 \(id)）")
            failures[id] = nil
        default:
            break
        }
    }

    // MARK: 连到手机

    private func scheduleConnect(_ id: Int) {
        guard devices.contains(id) else { return }
        let n = failures[id, default: 0]
        // 手机没开 Remo 时会一直被拒绝：前几次 1.5 秒，之后放慢到 3 秒
        let delay = n < 20 ? 1.5 : 3
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect(id) }
    }

    private func connect(_ id: Int) {
        guard devices.contains(id), !busy.contains(id) else { return }
        busy.insert(id)
        let tunnel = NWConnection(to: .unix(path: "/var/run/usbmuxd"), using: .tcp)
        var settled = false
        let fail: (String?) -> Void = { [weak self] why in
            guard let self, !settled else { return }
            settled = true
            tunnel.cancel()
            self.busy.remove(id)
            self.failures[id, default: 0] += 1
            if let why { log.info("有线：\(why, privacy: .public)") }
            self.scheduleConnect(id)
        }
        tunnel.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let port = Remo.usbPort
                tunnel.send(content: self.frame([
                    "MessageType": "Connect",
                    "DeviceID": id,
                    "PortNumber": Int((port & 0xFF) << 8 | port >> 8),   // usbmuxd 要网络字节序
                ]), completion: .contentProcessed { _ in })
                self.readPlist(tunnel) { msg in
                    guard let number = msg?["Number"] as? Int else { fail("usbmuxd 没有回应"); return }
                    guard number == 0 else { fail(nil); return }   // 手机上的 Remo 没在监听（没开或在后台）
                    settled = true
                    self.splice(tunnel, device: id)
                }
            case .failed(let e), .waiting(let e):
                fail("连 usbmuxd 失败：\(e)")
            default: break
            }
        }
        tunnel.start(queue: queue)
    }

    /// 隧道通了：开一个一次性的本机中转端口，让 TLS 客户端连上来，两边字节对转
    private func splice(_ tunnel: NWConnection, device id: Int) {
        // 必须关掉「攒包」（Nagle）：光标移动是一连串很小的包，攒一攒再发，到 Mac 就成了一阵一阵的
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let relay = try? NWListener(using: params) else {
            tunnel.cancel(); busy.remove(id); scheduleConnect(id); return
        }
        var finished = false
        var innerConn: NWConnection?
        let began = Date()
        let finish: () -> Void = { [weak self] in
            guard let self, !finished else { return }
            finished = true
            relay.cancel()
            tunnel.cancel()
            innerConn?.cancel()
            self.busy.remove(id)
            // 连上又马上断（比如手机上配的是另一台 Mac，密钥对不上）：算失败，重试慢一点
            if Date().timeIntervalSince(began) < 3 { self.failures[id, default: 0] += 1 } else { self.failures[id] = 0 }
            log.notice("有线：连接结束（设备 \(id)）")
            self.scheduleConnect(id)
        }
        // 5 秒内加密握手都没连上来：放弃这次
        queue.asyncAfter(deadline: .now() + 5) { if innerConn == nil { finish() } }
        relay.newConnectionHandler = { [weak self] inner in
            relay.newConnectionHandler = { $0.cancel() }   // 只接第一条
            relay.cancel()
            innerConn = inner
            inner.stateUpdateHandler = { state in
                switch state {
                case .failed, .cancelled: finish()
                default: break
                }
            }
            inner.start(queue: self?.queue ?? .main)
            self?.pump(from: inner, to: tunnel, done: finish)
            self?.pump(from: tunnel, to: inner, done: finish)
        }
        relay.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let port = relay.port else { finish(); return }
                // TLS 客户端：加密、消息和 Wi‑Fi 完全一样，手机用同一个配对密钥校验
                let tls = NWConnection(host: .ipv4(.loopback), port: port, using: .remo(secret: self.secret(), peerToPeer: false))
                log.notice("有线：隧道已通（设备 \(id)），开始加密握手")
                self.onConnection?(tls)
            case .failed:
                finish()
            default: break
            }
        }
        tunnel.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: finish()
            default: break
            }
        }
        relay.start(queue: queue)
    }

    private func pump(from a: NWConnection, to b: NWConnection, done: @escaping () -> Void) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            if let data, !data.isEmpty {
                b.send(content: data, completion: .contentProcessed { e in if e != nil { done() } })
            }
            if complete || error != nil { done(); return }
            self?.pump(from: a, to: b, done: done)
        }
    }

    // MARK: usbmuxd 消息（16 字节头 + plist）

    private func frame(_ fields: [String: Any]) -> Data {
        var d = fields
        d["ClientVersionString"] = "remo"
        d["ProgName"] = "Remo"
        let body = (try? PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0)) ?? Data()
        tag &+= 1
        var out = Data()
        for v in [UInt32(16 + body.count), 1, 8, tag] {
            var le = v.littleEndian
            out.append(Data(bytes: &le, count: 4))
        }
        return out + body
    }

    private func readPlist(_ c: NWConnection, _ done: @escaping ([String: Any]?) -> Void) {
        c.receive(minimumIncompleteLength: 16, maximumLength: 16) { head, _, _, error in
            guard let head, head.count == 16, error == nil else { done(nil); return }
            let total = head.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            let n = total - 16
            guard n > 0, n < 1 << 20 else { done(nil); return }
            c.receive(minimumIncompleteLength: n, maximumLength: n) { body, _, _, error in
                guard let body, error == nil,
                      let p = try? PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any]
                else { done(nil); return }
                done(p)
            }
        }
    }
}
