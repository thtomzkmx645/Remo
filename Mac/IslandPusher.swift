import CryptoKit
import Foundation
import os

/// 用 Apple 推送（APNs）直接更新 iPhone 上的灵动岛。
/// Remo 在手机后台会被系统挂起、和 Mac 断开，这时 Claude 等应用再弹「要你同意」，手机自己收不到；
/// Mac 就用手机交过来的实时活动 token 推一条更新过去（灵动岛没了就远程开一个）。
/// 需要一个 APNs 推送密钥（开发者网站 Keys 里建的 .p8），从菜单里导入，存在本机、只有自己能读。
final class IslandPusher {
    enum Status: Equatable {
        case noKey
        /// 有密钥了，还没拿到手机的 token（手机上打开一次 Remo 就有）
        case waitingPhone
        case ready
        case failed(String)
    }

    enum PushError: LocalizedError {
        case badFileName
        var errorDescription: String? {
            "文件名里找不到 Key ID。请直接用开发者网站下载的原文件（AuthKey_XXXXXXXXXX.p8），不要改名。"
        }
    }

    /// 状态变了（在主线程调用）
    var onStatus: ((Status) -> Void)?

    private let log = Logger(subsystem: "app.remo.mac", category: "push")
    private let queue = DispatchQueue(label: "app.remo.push", qos: .userInitiated)
    private let defaults = UserDefaults.standard
    private var info: IslandPushInfo?
    private var key: P256.Signing.PrivateKey?
    private var keyID: String?
    private var jwt: (token: String, made: Date)?
    /// 开发版 App 的 token 只能走测试环境，正式版走正式环境：先按记住的试，不对再换
    private var production: Bool
    private var lastAskID: String?
    private var lastError: String?

    private static let infoKey = "push.info"
    private static let keyIDKey = "push.keyID"
    private static let productionKey = "push.production"

    static var keyURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Remo", isDirectory: true)
            .appendingPathComponent("apns-key.p8")
    }

    init() {
        production = defaults.bool(forKey: Self.productionKey)
        if let d = defaults.data(forKey: Self.infoKey) { info = try? JSONDecoder().decode(IslandPushInfo.self, from: d) }
        keyID = defaults.string(forKey: Self.keyIDKey)
        if keyID != nil, let pem = try? String(contentsOf: Self.keyURL, encoding: .utf8) {
            key = try? P256.Signing.PrivateKey(pemRepresentation: pem)
        }
    }

    var status: Status { queue.sync { currentStatus() } }

    private func currentStatus() -> Status {
        guard key != nil, keyID != nil else { return .noKey }
        if let lastError { return .failed(lastError) }
        guard info?.activityToken != nil || info?.startToken != nil else { return .waitingPhone }
        return .ready
    }

    private func publish() {
        let s = currentStatus()
        DispatchQueue.main.async { [weak self] in self?.onStatus?(s) }
    }

    private var teamID: String? {
        (Bundle.main.object(forInfoDictionaryKey: "RemoTeamID") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: 密钥

    /// 导入开发者网站下载的 AuthKey_<KeyID>.p8：校验能用，再存一份到本机（权限 600）
    func importKey(from url: URL) throws {
        let name = url.lastPathComponent
        guard name.hasPrefix("AuthKey_"), name.hasSuffix(".p8") else { throw PushError.badFileName }
        let id = String(name.dropFirst("AuthKey_".count).dropLast(".p8".count))
        guard id.count == 10, id.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { throw PushError.badFileName }
        let pem = try String(contentsOf: url, encoding: .utf8)
        let k = try P256.Signing.PrivateKey(pemRepresentation: pem)
        let fm = FileManager.default
        try fm.createDirectory(at: Self.keyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(pem.utf8).write(to: Self.keyURL, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.keyURL.path)
        defaults.set(id, forKey: Self.keyIDKey)
        queue.sync {
            key = k
            keyID = id
            jwt = nil
            lastError = nil
        }
        log.notice("导入了推送密钥（Key ID \(id, privacy: .public)）")
        publish()
        test()
    }

    // MARK: 手机交来的 token

    func update(_ new: IslandPushInfo) {
        queue.async { [self] in
            var merged = new
            // 这次没带远程开启 token（系统还没给）：沿用以前的
            if merged.startToken == nil { merged.startToken = info?.startToken }
            if new.activityToken != nil, new.activityToken != info?.activityToken { log.notice("拿到灵动岛的推送 token") }
            if new.startToken != nil, new.startToken != info?.startToken { log.notice("拿到远程开启灵动岛的 token") }
            info = merged
            save()
            publish()
        }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(info) { defaults.set(d, forKey: Self.infoKey) }
    }

    // MARK: 等你同意

    /// Mac 上「等你同意」的列表变了。手机连着时它自己会更新灵动岛，Mac 只在手机断开时推送
    func asksChanged(_ asks: [PendingAsk], phoneOnline: Bool) {
        queue.async { [self] in
            let ask = pick(asks)
            guard ask?.id != lastAskID else { return }
            lastAskID = ask?.id
            guard !phoneOnline, key != nil, info != nil else { return }
            send(ask: ask, alert: ask != nil)
        }
    }

    /// 导入密钥后、或从菜单点「测试」：推一条提示到灵动岛，过几秒再还原
    func test() {
        queue.async { [self] in
            guard let token = info?.activityToken else {
                log.notice("测试推送：还没有灵动岛的 token，等手机上打开一次 Remo")
                return
            }
            var state = baseState()
            state["message"] = "Mac 推送已接通"
            post(token: token, event: "update", state: state, alert: ("Remo", "Mac 可以直接推送到灵动岛了")) { [weak self] ok in
                guard ok, let self else { return }
                self.queue.asyncAfter(deadline: .now() + 8) {
                    if let t = self.info?.activityToken { self.post(token: t, event: "update", state: self.baseState(), alert: nil) }
                }
            }
        }
    }

    private func pick(_ asks: [PendingAsk]) -> PendingAsk? {
        let target = baseState()["target"] as? String
        return asks.first(where: { $0.bundleID == target }) ?? asks.first
    }

    /// 手机上次报告的灵动岛内容；手机断开了，就不可能还在听
    private func baseState() -> [String: Any] {
        var s = info?.state.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        if s["apps"] == nil { s["apps"] = [String]() }
        let phase = s["phase"] as? String ?? "ready"
        if phase == "listening" || phase == "connecting" || s["phase"] == nil { s["phase"] = "ready" }
        s.removeValue(forKey: "since")
        s.removeValue(forKey: "message")
        return s
    }

    private func send(ask: PendingAsk?, alert: Bool) {
        var state = baseState()
        if let ask {
            state["ask"] = [
                "id": ask.id, "app": ask.bundleID, "appName": ask.appName, "text": String(ask.text.prefix(140)),
                "choices": ask.displayButtons.map { ["id": $0.id, "title": $0.title, "positive": $0.positive] as [String: Any] },
            ] as [String: Any]
            if (state["apps"] as? [String])?.isEmpty ?? true { state["apps"] = [ask.bundleID] }
        } else {
            state.removeValue(forKey: "ask")
        }
        // 记下来：下次在这个基础上改
        info?.state = try? JSONSerialization.data(withJSONObject: state)
        save()
        let banner = ask.map { ("\($0.appName) 在等你同意", $0.text.isEmpty ? "点开灵动岛选拒绝或同意" : String($0.text.prefix(140))) }
        if let token = info?.activityToken {
            post(token: token, event: "update", state: state, alert: alert ? banner : nil) { [weak self] ok in
                // 灵动岛已经没了（被关掉、开满 8 小时）：有要你同意的事就远程开一个
                guard !ok, let self, ask != nil, self.info?.activityToken == nil, let st = self.info?.startToken else { return }
                self.post(token: st, event: "start", state: state, alert: banner)
            }
        } else if ask != nil, let st = info?.startToken {
            post(token: st, event: "start", state: state, alert: banner)
        }
    }

    // MARK: 发给 APNs

    private func post(token: String, event: String, state: [String: Any], alert: (String, String)?,
                      retried: Bool = false, done: ((Bool) -> Void)? = nil) {
        guard let jwt = providerToken(), let topic = info?.bundleID else {
            log.error("推送：没有密钥或团队 ID")
            done?(false)
            return
        }
        var aps: [String: Any] = ["timestamp": Int(Date().timeIntervalSince1970), "event": event, "content-state": state]
        if let alert { aps["alert"] = ["title": alert.0, "body": alert.1, "sound": "default"] }
        if event == "start" {
            aps["attributes-type"] = "RemoIslandAttributes"
            aps["attributes"] = ["macName": MacIdentity.computerName]
            if aps["alert"] == nil { aps["alert"] = ["title": "Remo", "body": "灵动岛已开启"] }
        }
        guard let body = try? JSONSerialization.data(withJSONObject: ["aps": aps]) else { done?(false); return }
        let host = production ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        guard let url = URL(string: "https://\(host)/3/device/\(token)") else { done?(false); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.timeoutInterval = 15
        req.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        req.setValue("liveactivity", forHTTPHeaderField: "apns-push-type")
        req.setValue("\(topic).push-type.liveactivity", forHTTPHeaderField: "apns-topic")
        req.setValue("10", forHTTPHeaderField: "apns-priority")
        let started = Date()
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            self.queue.async {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let reason = json?["reason"] as? String ?? err?.localizedDescription ?? "HTTP \(code)"
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                if code == 200 {
                    self.log.notice("推送（\(event, privacy: .public)）成功，\(ms) ms")
                    if self.lastError != nil { self.lastError = nil; self.publish() }
                    done?(true)
                    return
                }
                // token 和环境对不上：换一个环境再试一次，并记住
                if code == 400, reason == "BadDeviceToken", !retried {
                    self.production.toggle()
                    self.defaults.set(self.production, forKey: Self.productionKey)
                    self.log.notice("推送：换到\(self.production ? "正式" : "测试", privacy: .public)环境再试")
                    self.post(token: token, event: event, state: state, alert: alert, retried: true, done: done)
                    return
                }
                if code == 403, reason == "ExpiredProviderToken", !retried {
                    self.jwt = nil
                    self.post(token: token, event: event, state: state, alert: alert, retried: true, done: done)
                    return
                }
                self.log.error("推送（\(event, privacy: .public)）失败：\(code) \(reason, privacy: .public)")
                if code == 410 || reason == "BadDeviceToken" || reason == "Unregistered" {
                    // 这个 token 不能用了：实时活动没了，或者远程开启 token 换了
                    if event == "start" { self.info?.startToken = nil } else { self.info?.activityToken = nil }
                    self.save()
                } else {
                    self.lastError = Self.describe(reason)
                }
                self.publish()
                done?(false)
            }
        }.resume()
    }

    /// APNs 的签名令牌：ES256 的 JWT，45 分钟换一次（Apple 要求 20～60 分钟之间）
    private func providerToken() -> String? {
        if let j = jwt, Date().timeIntervalSince(j.made) < 45 * 60 { return j.token }
        guard let key, let keyID, let teamID else { return nil }
        guard let header = try? JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID]),
              let claims = try? JSONSerialization.data(withJSONObject: ["iss": teamID, "iat": Int(Date().timeIntervalSince1970)] as [String: Any])
        else { return nil }
        let input = "\(Self.base64URL(header)).\(Self.base64URL(claims))"
        guard let sig = try? key.signature(for: Data(input.utf8)) else { return nil }
        let token = "\(input).\(Self.base64URL(sig.rawRepresentation))"
        jwt = (token, Date())
        return token
    }

    private static func base64URL(_ d: Data) -> String {
        d.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func describe(_ reason: String) -> String {
        switch reason {
        case "InvalidProviderToken": "密钥不对（Key ID、团队或密钥本身）"
        case "TopicDisallowed", "BadTopic": "这个密钥不能推送给 Remo（建密钥时要勾 APNs）"
        case "MissingProviderToken", "BadCertificate", "BadCertificateEnvironment": "密钥没被接受"
        case "TooManyRequests": "推送太频繁，稍后再试"
        default: reason
        }
    }
}
