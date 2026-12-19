import Foundation
import os
import Security
import SystemConfiguration

private let log = Logger(subsystem: "app.remo.mac", category: "pairing")

/// 配对相关的持久数据：Mac 固定 ID（UserDefaults）、32 字节密钥（钥匙串）、上次监听的端口。
enum PairingStore {
    private static let defaults = UserDefaults.standard
    private static let keychainService = "app.remo.mac.pairing"
    private static let keychainAccount = "pairing-secret"

    static var macID: String {
        if let id = defaults.string(forKey: "macID") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "macID")
        return id
    }

    /// 实际监听的 TCP 端口（`--print-pairing-url` 从这里读）
    static var lastPort: UInt16? {
        get { (defaults.object(forKey: "listenPort") as? Int).flatMap { UInt16(exactly: $0) } }
        set { defaults.set(newValue.map { Int($0) }, forKey: "listenPort") }
    }

    static func loadOrCreateSecret() -> Data {
        if let s = readSecret() { return s }
        return resetSecret()
    }

    /// 生成新密钥并写入钥匙串，之前配对过的 iPhone 全部失效
    @discardableResult
    static func resetSecret() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            log.error("SecRandomCopyBytes 失败，改用 SystemRandomNumberGenerator")
            var rng = SystemRandomNumberGenerator()
            bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        }
        let secret = Data(bytes)
        writeSecret(secret)
        return secret
    }

    static func pairingInfo(secret: Data, port: UInt16?) -> PairingInfo {
        PairingInfo(macID: macID, name: MacIdentity.computerName, secret: secret,
                    host: MacIdentity.localHostName, port: port)
    }

    // MARK: - 钥匙串

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService,
         kSecAttrAccount as String: keychainAccount]
    }

    private static func readSecret() -> Data? {
        var q = baseQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data, data.count == 32 else {
            if status != errSecItemNotFound { log.error("读取配对密钥失败：\(status)") }
            return nil
        }
        return data
    }

    private static func writeSecret(_ secret: Data) {
        SecItemDelete(baseQuery as CFDictionary)
        var q = baseQuery
        q[kSecValueData as String] = secret
        q[kSecAttrLabel as String] = "Remo 配对密钥"
        let status = SecItemAdd(q as CFDictionary, nil)
        if status != errSecSuccess { log.error("保存配对密钥失败：\(status)") }
    }
}

/// 这台 Mac 的名字、主机名和机型
enum MacIdentity {
    /// 「电脑名称」，例如「宋的 MacBook Pro」
    static var computerName: String {
        if let n = SCDynamicStoreCopyComputerName(nil, nil) as String?, !n.isEmpty { return n }
        return Host.current().localizedName ?? "Mac"
    }

    /// 例如 Songs-MacBook-Pro.local
    static var localHostName: String {
        if let n = SCDynamicStoreCopyLocalHostName(nil) as String?, !n.isEmpty { return n + ".local" }
        return ProcessInfo.processInfo.hostName
    }

    /// 机型友好名（MacBook Pro / Mac mini …）。先用上次缓存的值，没有就按 hw.model 猜。
    static var cachedModelName: String {
        UserDefaults.standard.string(forKey: "modelName") ?? guessModelName()
    }

    /// 在后台跑一次 system_profiler 拿到准确的机型名，缓存后回调（主线程）
    static func refreshModelName(_ done: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            p.arguments = ["-json", "SPHardwareDataType"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let hw = (obj["SPHardwareDataType"] as? [[String: Any]])?.first,
                  let name = hw["machine_name"] as? String, !name.isEmpty else { return }
            UserDefaults.standard.set(name, forKey: "modelName")
            DispatchQueue.main.async { done(name) }
        }
    }

    private static func guessModelName() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        let id = String(cString: buf)
        let table = [("MacBookPro", "MacBook Pro"), ("MacBookAir", "MacBook Air"), ("MacBook", "MacBook"),
                     ("Macmini", "Mac mini"), ("iMac", "iMac"), ("MacPro", "Mac Pro")]
        return table.first { id.hasPrefix($0.0) }?.1 ?? "Mac"
    }
}
