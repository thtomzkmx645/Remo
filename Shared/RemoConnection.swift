import CryptoKit
import Foundation
import Network
import Security

extension NWParameters {
    /// TCP + TLS 预共享密钥。两端用同一个配对密钥，才能完成握手。
    /// peerToPeer：要不要允许点对点直连（AWDL）。同一个 Wi‑Fi 下别开：它会让网卡时不时跳去别的信道，延迟忽高忽低
    static func remo(secret: Data, peerToPeer: Bool = true) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 5

        let tls = NWProtocolTLS.Options()
        let key = SymmetricKey(data: secret)
        let psk = Data(HMAC<SHA256>.authenticationCode(for: Data("remo-psk-v1".utf8), using: key))
        let identity = Data("remo".utf8)
        sec_protocol_options_add_pre_shared_key(
            tls.securityProtocolOptions,
            psk.dispatchData as __DispatchData,
            identity.dispatchData as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(
            tls.securityProtocolOptions,
            tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)

        let p = NWParameters(tls: tls, tcp: tcp)
        p.includePeerToPeer = peerToPeer
        // 「语音」优先级：Wi‑Fi 上走最高优先的队列（WMM 语音），路由器忙的时候先发
        p.serviceClass = .interactiveVoice
        return p
    }
}

private extension Data {
    var dispatchData: DispatchData { withUnsafeBytes { DispatchData(bytes: $0) } }
}

/// 一条已建立的连接：按「4 字节长度 + JSON」收发消息。
/// `Out` 是本端发出的消息类型，`In` 是收到的类型。所有回调都在 `queue` 上执行。
final class FramedConnection<Out: Encodable, In: Decodable>: @unchecked Sendable {
    enum Event { case ready, message(In), closed(Error?, wasReady: Bool) }

    let connection: NWConnection
    let queue: DispatchQueue
    var onEvent: ((Event) -> Void)?
    private let lock = NSLock()
    private var _closed = false
    private var closed: Bool { lock.lock(); defer { lock.unlock() }; return _closed }
    private var wasReady = false
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.wasReady = true
                self.onEvent?(.ready)
                self.receiveHeader()
            case .failed(let e):
                self.finish(e)
            case .waiting(let e):
                // TLS 握手失败（密钥不对）或网络不通：不再等待，直接报错让上层处理
                self.finish(e)
            case .cancelled:
                self.finish(nil)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ message: Out) {
        guard !closed, let body = try? encoder.encode(message) else { return }
        var len = UInt32(body.count).bigEndian
        var frame = Data(bytes: &len, count: 4)
        frame.append(body)
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            if let error { self?.finish(error) }
        })
    }

    func cancel() {
        guard !closed else { return }
        connection.cancel()
    }

    private func finish(_ error: Error?) {
        lock.lock()
        if _closed { lock.unlock(); return }
        _closed = true
        lock.unlock()
        connection.cancel()
        queue.async { [self] in
            onEvent?(.closed(error, wasReady: wasReady))
            onEvent = nil
        }
    }

    private func receiveHeader() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error { return self.finish(error) }
            guard let data, data.count == 4 else { return self.finish(nil) }
            let len = data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
            guard len > 0, len < 16 << 20 else { return self.finish(nil) }
            self.receiveBody(Int(len))
            _ = isComplete
        }
    }

    private func receiveBody(_ len: Int) {
        connection.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] data, _, _, error in
            guard let self else { return }
            if let error { return self.finish(error) }
            guard let data, data.count == len else { return self.finish(nil) }
            if let msg = try? self.decoder.decode(In.self, from: data) {
                self.onEvent?(.message(msg))
            }
            if !self.closed { self.receiveHeader() }
        }
    }
}
