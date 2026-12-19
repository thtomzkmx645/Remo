import Foundation
import Observation
import Security

/// 配对过的 Mac（密钥单独存在钥匙串里）
struct PairedMac: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var host: String?
    var port: UInt16?
    var model: String?
    /// nil = Mac，"windows" = Windows（连上后从 welcome 里记下来）
    var platform: String?
}

enum AppTab: String, Hashable, CaseIterable {
    case home, trackpad, shortcuts, layouts

    var title: String {
        switch self {
        case .home: "主页"
        case .trackpad: "触控板"
        case .shortcuts: "快捷键"
        case .layouts: "布局"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house.fill"
        case .trackpad: "rectangle.and.hand.point.up.left.fill"
        case .shortcuts: "square.grid.2x2.fill"
        case .layouts: "slider.horizontal.3"
        }
    }
}

enum LayoutsSection: String, CaseIterable, Hashable {
    case shortcuts = "快捷键面板"
    case gestures = "触控板手势"
    case dock = "应用坞"
}

struct TrackpadSettings: Codable, Hashable {
    var pointerSpeed = 1.2      // 0.4 … 3
    var acceleration = 0.6      // 0 … 1.5
    var scrollSpeed = 1.0       // 0.3 … 3
    var naturalScroll = true
    var tapToClick = true
    var momentum = true
    /// 手势跟着 Mac 的触控板设置走（每次连上都同步一次）
    var followMac = true
    /// 双指轻点 = 右键
    var secondaryClick = true
    /// 三指拖移：三指一起移动 = 按住左键拖
    var threeFingerDrag = true
    /// 左右滑切换桌面 / 全屏应用：3、4 指，0 = 关
    var spacesFingers = 4
    /// 上滑调度中心、下滑应用窗口：3、4 指，0 = 关
    var missionFingers = 4
    /// 双指捏合 = 放大缩小（⌘+ / ⌘−）
    var pinchZoom = true

    init() {}

    /// 开了三指拖移，三指就不能再用来滑动（和 Mac 一样，这时自动改成四指）
    var effectiveSpacesFingers: Int { threeFingerDrag && spacesFingers == 3 ? 4 : spacesFingers }
    var effectiveMissionFingers: Int { threeFingerDrag && missionFingers == 3 ? 4 : missionFingers }

    mutating func apply(_ p: MacTrackpadPrefs) {
        naturalScroll = p.naturalScroll
        secondaryClick = p.secondaryClick
        threeFingerDrag = p.threeFingerDrag
        spacesFingers = p.spacesFingers
        missionFingers = p.missionFingers
        pinchZoom = p.pinchZoom
    }
}

extension TrackpadSettings {
    /// 缺字段时用默认值（老版本存的设置照样能读）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TrackpadSettings()
        pointerSpeed = try c.decodeIfPresent(Double.self, forKey: .pointerSpeed) ?? d.pointerSpeed
        acceleration = try c.decodeIfPresent(Double.self, forKey: .acceleration) ?? d.acceleration
        scrollSpeed = try c.decodeIfPresent(Double.self, forKey: .scrollSpeed) ?? d.scrollSpeed
        naturalScroll = try c.decodeIfPresent(Bool.self, forKey: .naturalScroll) ?? d.naturalScroll
        tapToClick = try c.decodeIfPresent(Bool.self, forKey: .tapToClick) ?? d.tapToClick
        momentum = try c.decodeIfPresent(Bool.self, forKey: .momentum) ?? d.momentum
        followMac = try c.decodeIfPresent(Bool.self, forKey: .followMac) ?? d.followMac
        secondaryClick = try c.decodeIfPresent(Bool.self, forKey: .secondaryClick) ?? d.secondaryClick
        threeFingerDrag = try c.decodeIfPresent(Bool.self, forKey: .threeFingerDrag) ?? d.threeFingerDrag
        spacesFingers = try c.decodeIfPresent(Int.self, forKey: .spacesFingers) ?? d.spacesFingers
        missionFingers = try c.decodeIfPresent(Int.self, forKey: .missionFingers) ?? d.missionFingers
        pinchZoom = try c.decodeIfPresent(Bool.self, forKey: .pinchZoom) ?? d.pinchZoom
    }

    /// 触控板页顶部的一句话提示
    var summary: String {
        var parts = ["轻点单击", secondaryClick ? "双指滚动/右键" : "双指滚动"]
        if threeFingerDrag { parts.append("三指拖移") }
        switch effectiveSpacesFingers {
        case 3: parts.append("三指切桌面")
        case 4: parts.append("四指切桌面")
        default: break
        }
        return parts.joined(separator: " · ")
    }
}

struct AppSettings: Codable, Hashable {
    var trackpad = TrackpadSettings()
    var haptics = true
    var hapticStrength = 0.6
    var keepAwake = true
    var leftHanded = false
    var showMascot = true
    /// 按住说话时照 Mac 上语音工具（Chatterfly）自己设的快捷键按（Mac 读出来告诉手机）。
    /// 读不到时（没装 Chatterfly、连的是 Windows）用下面的 voiceKey
    var voiceFollowsTool = true
    /// 按住说话时在 Mac 上按住的键（默认 ⌥C，对应 Mac 上的语音输入工具）
    var voiceKey = KeyCombo(key: "c", mods: [.opt])
    /// 连 Windows 时按住的键，用 Windows 的说法（⌘ = Win 键，发过去不再翻译）。nil = 把 voiceKey 翻译过去
    var windowsVoiceKey: KeyCombo? = nil
    var submitAfterVoice = false
    /// 按住说话时用 iPhone 的麦克风（Mac 上要有虚拟麦克风驱动）
    var usePhoneMic = true
}

extension AppSettings {
    /// 缺字段时用默认值：以后加设置项，老用户的设置也不会被清空
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        trackpad = try c.decodeIfPresent(TrackpadSettings.self, forKey: .trackpad) ?? d.trackpad
        haptics = try c.decodeIfPresent(Bool.self, forKey: .haptics) ?? d.haptics
        hapticStrength = try c.decodeIfPresent(Double.self, forKey: .hapticStrength) ?? d.hapticStrength
        keepAwake = try c.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? d.keepAwake
        leftHanded = try c.decodeIfPresent(Bool.self, forKey: .leftHanded) ?? d.leftHanded
        showMascot = try c.decodeIfPresent(Bool.self, forKey: .showMascot) ?? d.showMascot
        voiceKey = try c.decodeIfPresent(KeyCombo.self, forKey: .voiceKey) ?? d.voiceKey
        // 以前自己改过语音键的（比如用别的语音工具），升级后照旧用自己设的
        voiceFollowsTool = try c.decodeIfPresent(Bool.self, forKey: .voiceFollowsTool) ?? (voiceKey == d.voiceKey)
        windowsVoiceKey = try c.decodeIfPresent(KeyCombo.self, forKey: .windowsVoiceKey)
        submitAfterVoice = try c.decodeIfPresent(Bool.self, forKey: .submitAfterVoice) ?? d.submitAfterVoice
        usePhoneMic = try c.decodeIfPresent(Bool.self, forKey: .usePhoneMic) ?? d.usePhoneMic
    }
}

@Observable
final class Store {
    var settings: AppSettings { didSet { save(settings, "settings") } }
    var profiles: [Profile] { didSet { save(profiles, "profiles") } }
    var favorites: [String] { didSet { save(favorites, "favorites") } }
    var pairedMacs: [PairedMac] { didSet { save(pairedMacs, "pairedMacs") } }
    var lastMacID: String? { didSet { UserDefaults.standard.set(lastMacID, forKey: "lastMacID") } }

    var tab: AppTab = .home
    /// 触控板正在使用中：触控板页的按钮、标签栏、常驻条和横屏导航暂时收起（不保存）
    var trackpadImmersed = false
    var layoutsSection: LayoutsSection = .shortcuts
    /// 「快捷键」页手动选的布局；nil 表示跟随 Mac 前台应用
    var pinnedProfileID: String?

    init() {
        settings = Store.load("settings") ?? AppSettings()
        profiles = Store.load("profiles") ?? DefaultProfiles.all
        favorites = Store.load("favorites") ?? DefaultProfiles.favorites
        pairedMacs = Store.load("pairedMacs") ?? []
        lastMacID = UserDefaults.standard.string(forKey: "lastMacID")
    }

    // MARK: 布局

    func profile(for bundleID: String?) -> Profile {
        if let bundleID, let p = profiles.first(where: { $0.bundleID == bundleID }) { return p }
        return profiles.first(where: \.isGeneric) ?? DefaultProfiles.all[0]
    }

    func update(_ profile: Profile) {
        if let i = profiles.firstIndex(where: { $0.id == profile.id }) { profiles[i] = profile } else { profiles.append(profile) }
    }

    func removeProfile(_ id: String) {
        guard !id.isEmpty else { return }   // 通用布局不能删
        profiles.removeAll { $0.id == id }
    }

    // MARK: 配对

    func pair(_ info: PairingInfo) {
        Keychain.set(info.secret, for: info.macID)
        var mac = pairedMacs.first(where: { $0.id == info.macID }) ?? PairedMac(id: info.macID, name: info.name)
        mac.name = info.name
        mac.host = info.host
        mac.port = info.port
        pairedMacs.removeAll { $0.id == info.macID }
        pairedMacs.insert(mac, at: 0)
        lastMacID = info.macID
    }

    func forget(_ id: String) {
        Keychain.delete(id)
        pairedMacs.removeAll { $0.id == id }
        if lastMacID == id { lastMacID = pairedMacs.first?.id }
    }

    func secret(for id: String) -> Data? { Keychain.get(id) }

    // MARK: 存储

    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let d = try? JSONEncoder().encode(value) { UserDefaults.standard.set(d, forKey: key) }
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        guard let d = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
}

/// 配对密钥存钥匙串，只在本机解锁后可读，不随 iCloud 同步
enum Keychain {
    private static let service = "app.remo.pairing"

    static func set(_ data: Data, for account: String) {
        delete(account)
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        SecItemAdd(q as CFDictionary, nil)
    }

    static func get(_ account: String) -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    static func delete(_ account: String) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
    }
}
