import CryptoKit
import Foundation
import Network

/// 快速通道：指针移动和滚动走 UDP + DTLS（同一个配对密钥）。
///
/// 为什么要两条通道：TCP 丢一个包，后面所有包都要等重传（队头阻塞），Wi‑Fi 偶尔丢包时
/// 指针会卡一下。移动/滚动改走 UDP，丢包不等待；每个包带「累计位移」，Mac 用累计值减去
/// 上次收到的累计值得到这次的位移，所以丢包只会让两帧合成一帧，位移不会丢。
/// 点击、按键、文字等必须可靠送达的消息仍然走 TCP。
///
/// 包格式（小端，共 26 字节）：
///   0  2B  魔数 "RF"
///   2  1B  类型：1 = 移动，2 = 滚动
///   3  1B  保留
///   4  4B  序号 UInt32（每种类型单独递增）
///   8  8B  累计 x（Float64）
///   16 8B  累计 y（Float64）
///   24 2B  保留
/// 累计值从快速通道建立时的 0 开始。滚动只在手指拖动（changed）和惯性（momentum）时走这里，
/// began / ended / momentumEnded 这些阶段仍然走 TCP。惯性包的类型是 3。
///
/// 类型 4 是探测包：手机每 25 毫秒发一个（x 是发出时手机的时钟，秒），Mac 原样弹回。
/// 一是测快速通道真实的往返延迟；二是让两边的 Wi‑Fi 网卡一直有数据、不进省电睡眠——
/// 网卡睡着时发给它的包要在路由器里等它醒来，延迟会突然多出几十毫秒。
enum FastKind: UInt8, Sendable { case move = 1, scroll = 2, momentum = 3, probe = 4 }

struct FastPacket: Equatable, Sendable {
    var kind: FastKind
    var seq: UInt32
    var x: Double
    var y: Double

    static let size = 26

    var data: Data {
        var d = Data(count: Self.size)
        d[0] = 0x52; d[1] = 0x46
        d[2] = kind.rawValue
        d.withUnsafeMutableBytes { p in
            p.storeBytes(of: seq.littleEndian, toByteOffset: 4, as: UInt32.self)
            p.storeBytes(of: x.bitPattern.littleEndian, toByteOffset: 8, as: UInt64.self)
            p.storeBytes(of: y.bitPattern.littleEndian, toByteOffset: 16, as: UInt64.self)
        }
        return d
    }

    init(kind: FastKind, seq: UInt32, x: Double, y: Double) {
        self.kind = kind; self.seq = seq; self.x = x; self.y = y
    }

    init?(_ d: Data) {
        guard d.count >= Self.size else { return nil }
        let b = [UInt8](d.prefix(Self.size))
        guard b[0] == 0x52, b[1] == 0x46, let k = FastKind(rawValue: b[2]) else { return nil }
        func u32(_ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[o + $1]) << (8 * $1) } }
        func u64(_ o: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(b[o + $1]) << (8 * $1) } }
        kind = k
        seq = u32(4)
        x = Double(bitPattern: u64(8))
        y = Double(bitPattern: u64(16))
    }
}

/// Mac 端：按类型记住最后一个累计值，算出增量；乱序的旧包直接丢掉
struct FastReceiver {
    private var last: [FastKind: (seq: UInt32, x: Double, y: Double)] = [:]

    /// 返回这个包带来的位移；过期或重复的包返回 nil
    mutating func delta(for p: FastPacket) -> (dx: Double, dy: Double)? {
        let prev = last[p.kind] ?? (0, 0, 0)
        // 序号回绕按有符号差判断
        guard last[p.kind] == nil || Int32(bitPattern: p.seq &- prev.seq) > 0 else { return nil }
        last[p.kind] = (p.seq, p.x, p.y)
        return (p.x - prev.x, p.y - prev.y)
    }
}

extension NWParameters {
    /// UDP + DTLS 预共享密钥，密钥和 TCP 通道相同
    static func remoFast(secret: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let key = SymmetricKey(data: secret)
        let psk = Data(HMAC<SHA256>.authenticationCode(for: Data("remo-psk-v1".utf8), using: key))
        let identity = Data("remo".utf8)
        sec_protocol_options_add_pre_shared_key(
            tls.securityProtocolOptions,
            psk.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData,
            identity.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(
            tls.securityProtocolOptions,
            tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .DTLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .DTLSv12)

        let p = NWParameters(dtls: tls, udp: NWProtocolUDP.Options())
        p.includePeerToPeer = true
        p.serviceClass = .interactiveVoice
        return p
    }
}
