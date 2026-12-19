import Foundation

/// iPhone 和 Mac 之间的消息格式。两端共用这一个文件。
///
/// 传输：TCP + TLS（预共享密钥），每条消息是「4 字节大端长度 + JSON」。
/// 配对：Mac 生成 32 字节随机密钥，放在二维码里；iPhone 扫码后存进钥匙串，
/// 之后两端都用它派生 TLS 预共享密钥，没有密钥的设备连不上。
enum Remo {
    /// 手机麦克风上传的采样率（16 位单声道 PCM）
    static let micSampleRate = 24_000
    static let serviceType = "_remo._tcp"
    /// 有线：手机上的 Remo 在本机这个端口监听，Mac 通过 usbmuxd（数据线）连过来
    static let usbPort: UInt16 = 47_830
    static let protocolVersion = 1
    /// Mac 优先监听这个端口，被占用时由系统分配
    static let preferredPort: UInt16 = 47_820
    static let pairScheme = "remo"
}

// MARK: - 按键

enum KeyMod: String, Codable, CaseIterable, Hashable, Sendable {
    case ctrl, opt, shift, cmd

    var symbol: String {
        switch self {
        case .ctrl: "⌃"
        case .opt: "⌥"
        case .shift: "⇧"
        case .cmd: "⌘"
        }
    }
}

/// 一个组合键。`key` 用小写名字：字母数字、标点本身，或 return / escape / tab / space /
/// delete / forwarddelete / up / down / left / right / home / end / pageup / pagedown / f1…f12
struct KeyCombo: Codable, Hashable, Sendable {
    var key: String
    var mods: [KeyMod] = []

    /// 按 ⌃⌥⇧⌘ 的顺序显示，例如 ⌘⇧[
    var display: String {
        let m = KeyMod.allCases.filter(mods.contains).map(\.symbol).joined()
        return m + KeyCombo.keySymbol(key)
    }

    static func keySymbol(_ key: String) -> String {
        switch key {
        case "return": "↵"
        case "escape": "Esc"
        case "tab": "⇥"
        case "space": "空格"
        case "delete": "⌫"
        case "forwarddelete": "⌦"
        case "up": "↑"
        case "down": "↓"
        case "left": "←"
        case "right": "→"
        case "home": "↖"
        case "end": "↘"
        case "pageup": "⇞"
        case "pagedown": "⇟"
        default: key.count == 1 ? key.uppercased() : key.uppercased()
        }
    }
}

// MARK: - 语音工具的快捷键

extension KeyCombo {
    /// 记号：按住说话时让 Mac 照语音工具（Chatterfly）自己设的快捷键按，而不是手机上设的键。
    /// 只在 Mac 的 MacInfo.voiceShortcut 不为空时发；Mac 按下时记住实际按的键，松开时照它松开
    static let voiceTool = KeyCombo(key: "voicetool")
}

/// Mac 上语音工具自己设的语音快捷键（目前读的是 Chatterfly 的设置），Mac 读出来告诉手机
struct VoiceShortcut: Codable, Hashable, Sendable {
    /// 语音工具的名字，界面上显示「跟随 Chatterfly」
    var tool: String
    /// 依次按下的键，修饰键在前。修饰键分左右：lcmd / rcmd / lopt / ropt / lshift / rshift / lctrl / rctrl / fn；
    /// 其余是 KeyCombo 的键名（c、space、return、f5…）
    var keys: [String]

    /// 例如「左⌥ + C」「右⌃ + 右⇧」
    var display: String { keys.map(Self.label).joined(separator: " + ") }

    static func label(_ key: String) -> String {
        switch key {
        case "lcmd": "左⌘"
        case "rcmd": "右⌘"
        case "lopt": "左⌥"
        case "ropt": "右⌥"
        case "lshift": "左⇧"
        case "rshift": "右⇧"
        case "lctrl": "左⌃"
        case "rctrl": "右⌃"
        case "fn": "fn"
        default: KeyCombo.keySymbol(key)
        }
    }

    static let modifierNames: Set<String> = ["lcmd", "rcmd", "lopt", "ropt", "lshift", "rshift", "lctrl", "rctrl", "fn"]
}

extension VoiceShortcut {
    /// 从 Chatterfly 设置里的一项（{ keyNames: ["LeftOption", "C"], type: 0 }）换过来。
    /// 认不出的键（比如大写锁定）返回 nil，手机就用自己设的键
    init?(chatterfly item: Any) {
        guard let dict = item as? [String: Any], let names = dict["keyNames"] as? [String], !names.isEmpty else { return nil }
        var mods: [String] = [], others: [String] = []
        for name in names {
            guard let key = Self.chatterflyKey(name) else { return nil }
            if Self.modifierNames.contains(key) {
                if !mods.contains(key) { mods.append(key) }
            } else {
                others.append(key)
            }
        }
        // 最多一个普通键（Chatterfly 的组合键也是这样）
        guard others.count <= 1, !(mods.isEmpty && others.isEmpty) else { return nil }
        tool = "Chatterfly"
        keys = mods + others
    }

    private static func chatterflyKey(_ name: String) -> String? {
        switch name {
        case "LeftCmd", "LeftCommand": return "lcmd"
        case "RightCmd", "RightCommand": return "rcmd"
        case "LeftOption", "LeftAlt": return "lopt"
        case "RightOption", "RightAlt": return "ropt"
        case "LeftShift": return "lshift"
        case "RightShift": return "rshift"
        case "LeftCtrl", "LeftControl": return "lctrl"
        case "RightCtrl", "RightControl": return "rctrl"
        case "Function", "Fn": return "fn"
        case "Space": return "space"
        case "Return", "Enter": return "return"
        case "Escape", "Esc": return "escape"
        case "Delete", "Backspace": return "delete"
        case "Tab": return "tab"
        default:
            let lower = name.lowercased()
            if name.count == 1 { return lower }
            // F1…F12
            if lower.hasPrefix("f"), let n = Int(lower.dropFirst()), (1...12).contains(n) { return lower }
            return nil
        }
    }
}

// MARK: - Windows

extension KeyCombo {
    /// 在 Windows 上对应的组合键。手机里的快捷键都按 Mac 的说法记，连 Windows 时发之前翻译一下：
    /// 返回值里 mods 的含义变成 ctrl = Ctrl、opt = Alt、shift = Shift、cmd = Win 键（Windows 服务端照着按）。
    var onWindows: KeyCombo {
        let m = Set(mods)
        let cmd = m.contains(.cmd), ctrl = m.contains(.ctrl), opt = m.contains(.opt), shift = m.contains(.shift)
        let sh: [KeyMod] = shift ? [.shift] : []
        func w(_ key: String, _ mods: [KeyMod]) -> KeyCombo { KeyCombo(key: key, mods: mods) }
        switch (key, cmd, ctrl, opt) {
        // 系统
        case ("tab", true, false, false): return w("tab", [.opt] + sh)                        // ⌘Tab → Alt+Tab
        case ("q", true, false, false) where !shift: return w("f4", [.opt])                  // 退出应用 → Alt+F4
        case ("space", true, false, false) where !shift: return w("s", [.cmd])               // 聚焦搜索 → Win+S
        case ("up", false, true, false) where !shift,
             ("down", false, true, false) where !shift: return w("tab", [.cmd])              // 调度中心 → 任务视图
        case ("left", false, true, false) where !shift,
             ("right", false, true, false) where !shift: return w(key, [.cmd, .ctrl])        // 切换桌面 → Win+Ctrl+←/→
        case ("3", true, false, false) where shift, ("4", true, false, false) where shift,
             ("5", true, false, false) where shift: return w("s", [.cmd, .shift])            // 截图 → Win+Shift+S
        case ("f", true, true, false) where !shift: return w("f11", [])                      // 全屏 → F11
        case ("m", true, false, false) where !shift: return w("down", [.cmd])                // 最小化 → Win+↓
        // 文字编辑（Mac 的系统习惯，Windows 上换成对应的键）
        case ("left", true, false, false): return w("home", sh)
        case ("right", true, false, false): return w("end", sh)
        case ("up", true, false, false): return w("home", [.ctrl] + sh)
        case ("down", true, false, false): return w("end", [.ctrl] + sh)
        case ("left", false, false, true), ("right", false, false, true): return w(key, [.ctrl] + sh)
        case ("delete", false, false, true), ("forwarddelete", false, false, true): return w(key, [.ctrl] + sh)
        default:
            // 其余：⌘ 和 ⌃ 都是 Ctrl（Electron 应用的 CmdOrCtrl 也是这么换的），⌥ 是 Alt
            var out: [KeyMod] = []
            if cmd || ctrl { out.append(.ctrl) }
            if opt { out.append(.opt) }
            if shift { out.append(.shift) }
            return w(key, out)
        }
    }

    /// 界面上显示的样子：Mac 用 ⌃⌥⇧⌘ 符号；Windows 显示成 Ctrl+Shift+P（先翻译再显示）
    func display(windows: Bool) -> String {
        guard windows else { return display }
        let c = onWindows
        let names: [(KeyMod, String)] = [(.cmd, "Win"), (.ctrl, "Ctrl"), (.opt, "Alt"), (.shift, "Shift")]
        let parts = names.filter { c.mods.contains($0.0) }.map(\.1) + [Self.windowsKeyName(c.key)]
        return parts.joined(separator: "+")
    }

    /// 已经是 Windows 说法的组合键（⌘ = Win 键，不再翻译）怎么显示，比如「Windows 上的语音键」
    var windowsNativeLabel: String {
        let names: [(KeyMod, String)] = [(.cmd, "Win"), (.ctrl, "Ctrl"), (.opt, "Alt"), (.shift, "Shift")]
        let parts = names.filter { mods.contains($0.0) }.map(\.1) + [Self.windowsKeyName(key)]
        return parts.joined(separator: "+")
    }

    static func windowsKeyName(_ key: String) -> String {
        switch key {
        case "ctrl": "Ctrl"
        case "rctrl": "右 Ctrl"
        case "opt": "Alt"
        case "ropt": "右 Alt"
        case "shift": "Shift"
        case "rshift": "右 Shift"
        case "cmd": "Win"
        case "return": "Enter"
        case "escape": "Esc"
        case "tab": "Tab"
        case "space": "空格"
        case "delete": "⌫"
        case "forwarddelete": "Del"
        case "up": "↑"
        case "down": "↓"
        case "left": "←"
        case "right": "→"
        case "home": "Home"
        case "end": "End"
        case "pageup": "PgUp"
        case "pagedown": "PgDn"
        default: key.uppercased()
        }
    }
}

enum MouseButton: String, Codable, Sendable { case left, right, middle }

enum ScrollPhase: String, Codable, Sendable {
    /// 手指在屏幕上滚动
    case began, changed, ended
    /// 手指离开后的惯性
    case momentum, momentumEnded
}

// MARK: - iPhone → Mac

enum ClientMessage: Codable, Sendable {
    case hello(device: String, version: Int)
    /// 指针相对移动（单位：Mac 屏幕点）
    case move(dx: Double, dy: Double)
    /// 滚动（单位：像素，正数 = 内容向下/向右移动）
    case scroll(dx: Double, dy: Double, phase: ScrollPhase)
    /// 一次点击（按下 + 松开）。count 是这次点击在连击里的序号：单击 1，双击的第二下 2，三击的第三下 3。
    /// Mac 只发一对按下/松开，并把 clickState 设成 count。
    case click(button: MouseButton, count: Int)
    /// 按下/松开鼠标键（拖动用）
    case button(button: MouseButton, down: Bool)
    case key(KeyCombo)
    /// 按住/松开组合键（语音键之类）
    case keyHold(KeyCombo, down: Bool)
    /// 输入文字；submit 为 true 时最后再按一下回车
    case text(String, submit: Bool)
    case activateApp(bundleID: String)
    /// 切到上一个/下一个应用（三指左右滑）
    case cycleApp(forward: Bool)
    /// 请求应用列表；favorites 是 iPhone 上固定的应用，没在运行也要返回
    case requestApps(favorites: [String])
    case ping(id: Int)
    /// 快速通道的「栅栏」：走 TCP，内容就是某种快速包（kind 同 FastKind 的原始值）的最新序号和累计值。
    /// iPhone 在点击、按下/松开鼠标键、滚动的 began/ended/momentumEnded 之前发它。
    /// Mac 把它当成一个快速包交给同一个 FastReceiver：补上 UDP 还没送到的位移，
    /// 之后序号不大于它的迟到 UDP 包会被丢掉。这样点击一定发生在指针到位之后，结束阶段之后也不会再冒出滚动。
    case fastSync(kind: UInt8, seq: UInt32, x: Double, y: Double)
    /// 按住说话：Mac 负责切麦克风、按热键。phoneMic 为 true 时手机会接着发 audio
    case voice(KeyCombo, down: Bool, phoneMic: Bool)
    /// 松开说话键（新版，Mac 的 MacInfo.voiceEnd 为 true 时用它代替 voice(down: false)）：
    /// 直接松开 / 取消这次 / 松开后等语音工具把字打完再回一个 voiceDone
    case voiceEnd(KeyCombo, end: VoiceEnd)
    /// 手机麦克风的一段声音：16 位小端、单声道、Remo.micSampleRate
    case audio(Data)
    /// 回答 Mac 上某个应用的「要你同意」：按下这个按钮（id 来自 PendingButton）
    case answer(buttonID: String)
    /// 灵动岛的推送 token 和现在显示的内容：手机连不上时（Remo 在后台被挂起），Mac 用 Apple 推送直接更新灵动岛
    case island(IslandPushInfo)
}

/// 松开说话键时要怎么收尾（像微信：松开输入、左滑取消、右滑发送）
enum VoiceEnd: String, Codable, Hashable, Sendable {
    /// 松开，语音工具照常把字打进去
    case insert
    /// 松开，等语音工具把字打完回 voiceDone（手机收到后再按发送）
    case awaitText
    /// 取消这次：不要打字
    case cancel
}

struct IslandPushInfo: Codable, Hashable, Sendable {
    /// 手机 App 的包名（推送的 topic）
    var bundleID: String
    /// 现在这个实时活动的推送 token（十六进制），用来更新它
    var activityToken: String?
    /// 远程开一个新的实时活动用的 token（灵动岛被关掉、或者开满 8 小时被系统结束之后）
    var startToken: String?
    /// 灵动岛现在显示的内容（RemoIslandAttributes.ContentState 的 JSON）
    var state: Data?
    /// 这台手机上 Remo 是不是正在前台
    var foreground: Bool
}

// MARK: - Mac → iPhone

struct MacInfo: Codable, Hashable, Sendable {
    var id: String
    var name: String
    var model: String
    /// Mac 端是否已获得「辅助功能」权限（没有的话按键和鼠标都发不出去）
    var accessibilityGranted: Bool
    /// Mac 上有没有可用的虚拟麦克风（能不能用手机麦克风说话）
    var phoneMic: Bool? = nil
    /// 认不认识 voiceEnd（左滑取消 / 右滑等字打完再发送）
    var voiceEnd: Bool? = nil
    /// Mac 自己的触控板设置，手机照着来
    var trackpad: MacTrackpadPrefs? = nil
    /// 电脑的系统：nil = Mac，"windows" = Windows 版服务端（组合键要翻译，见 KeyCombo.onWindows）
    var platform: String? = nil
    /// Mac 上语音工具（Chatterfly）自己设的语音快捷键。不为空时手机可以发 KeyCombo.voiceTool，
    /// 由 Mac 照这个按（每次按下前 Mac 会重新读一遍，在 Chatterfly 里改了也跟得上）
    var voiceShortcut: VoiceShortcut? = nil

    var isWindows: Bool { platform == "windows" }
}

/// Mac「系统设置 → 触控板」里的手势设置
struct MacTrackpadPrefs: Codable, Hashable, Sendable {
    /// 有没有触控板（自带的或妙控板）。没有的话手机用自己的设置
    var hasTrackpad: Bool
    /// 双指点按为右键
    var secondaryClick: Bool
    var naturalScroll: Bool
    /// 三指拖移
    var threeFingerDrag: Bool
    /// 左右滑切换桌面 / 全屏应用用几根手指（0 = 关）
    var spacesFingers: Int
    /// 上滑调度中心、下滑应用窗口用几根手指（0 = 关）
    var missionFingers: Int
    /// 双指捏合缩放
    var pinchZoom: Bool
}

struct AppInfo: Codable, Hashable, Identifiable, Sendable {
    var bundleID: String
    var name: String
    /// 128×128 PNG
    var icon: Data?
    var running: Bool
    var id: String { bundleID }
}

enum ServerMessage: Codable, Sendable {
    case welcome(MacInfo)
    case apps([AppInfo])
    case frontApp(bundleID: String, name: String)
    case accessibility(granted: Bool)
    /// fastReceived：这台 iPhone 的快速通道到目前为止收到的包数（没有快速通道就是 0）。
    /// iPhone 用它判断快速通道是不是还活着，不通就退回 TCP。
    case pong(id: Int, fastReceived: Int)
    /// 快速通道（UDP + DTLS）的端口，在 welcome 之后发。iPhone 用 TCP 连接的对端地址 + 这个端口连过去，
    /// 之后移动和滚动走快速通道（见 FastChannel.swift）。
    case fastChannel(port: UInt16)
    /// 这次按住说话实际用的是不是手机麦克风（虚拟麦克风不可用时 Mac 会退回用自己的麦克风）
    case voiceStatus(phoneMic: Bool)
    /// 回应 voiceEnd(.awaitText)：语音工具把字打进去了（typed 为 false 表示没等到它的信号，按时间估的）
    case voiceDone(typed: Bool)
    /// Claude / ChatGPT / Antigravity 正在等你同意的事（空数组 = 没有了）。连上时发一次，之后有变化就发
    case asks([PendingAsk])
}

/// Mac 上某个应用在等你同意（比如 Claude 要运行一条命令）
struct PendingAsk: Codable, Hashable, Sendable {
    var id: String
    var bundleID: String
    var appName: String
    /// 提示卡片里的文字（可能为空）
    var text: String
    /// 同意的在前，拒绝的在后
    var buttons: [PendingButton]
}

struct PendingButton: Codable, Hashable, Sendable {
    var id: String
    var title: String
    var positive: Bool
}

extension PendingAsk {
    /// 灵动岛和 App 里显示的按钮：拒绝在左，Mac 上排第一个的「同意」（一般是只允许这一次）放最右边当主按钮，
    /// 英文按钮名换成短的中文
    var displayButtons: [PendingButton] {
        let neg = buttons.filter { !$0.positive }
        let pos = buttons.filter(\.positive)
        return (neg + pos.reversed()).map { PendingButton(id: $0.id, title: Self.shortTitle($0.title), positive: $0.positive) }
    }

    static func shortTitle(_ t: String) -> String {
        let n = t.lowercased()
        let map: [(String, String)] = [
            ("allow once", "允许一次"), ("approve once", "允许一次"), ("always allow", "总是允许"), ("allow always", "总是允许"),
            ("allow for this chat", "这次对话都允许"), ("approve for this session", "这次都允许"),
            ("don't allow", "拒绝"), ("do not allow", "拒绝"), ("deny", "拒绝"), ("decline", "拒绝"), ("reject all", "全部拒绝"),
            ("reject", "拒绝"), ("skip", "跳过"), ("accept all", "全部接受"), ("accept", "接受"), ("approve", "允许"),
            ("allow", "允许"), ("run", "运行"), ("yes", "允许"), ("no", "拒绝"),
        ]
        for (k, v) in map where n.hasPrefix(k) { return v }
        return t
    }
}

// MARK: - 配对信息（二维码内容）

struct PairingInfo: Codable, Hashable, Sendable {
    /// Mac 的固定 ID（Bonjour TXT 记录里的 id 也是它）
    var macID: String
    var name: String
    /// 32 字节随机密钥
    var secret: Data
    /// 直连用的主机名和端口（Bonjour 找不到时用）
    var host: String?
    var port: UInt16?

    /// remo://pair?id=…&n=…&k=…&h=…&p=…
    var url: URL {
        var c = URLComponents()
        c.scheme = Remo.pairScheme
        c.host = "pair"
        var q = [
            URLQueryItem(name: "id", value: macID),
            URLQueryItem(name: "n", value: name),
            URLQueryItem(name: "k", value: secret.base64URLEncoded),
        ]
        if let host { q.append(URLQueryItem(name: "h", value: host)) }
        if let port { q.append(URLQueryItem(name: "p", value: String(port))) }
        c.queryItems = q
        return c.url!
    }

    init(macID: String, name: String, secret: Data, host: String? = nil, port: UInt16? = nil) {
        self.macID = macID; self.name = name; self.secret = secret; self.host = host; self.port = port
    }

    init?(string: String) {
        guard let c = URLComponents(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == Remo.pairScheme, c.host == "pair" else { return nil }
        func v(_ n: String) -> String? { c.queryItems?.first { $0.name == n }?.value }
        guard let id = v("id"), let k = v("k"), let secret = Data(base64URLEncoded: k), secret.count >= 16 else { return nil }
        self.init(macID: id, name: v("n") ?? "Mac", secret: secret, host: v("h"), port: v("p").flatMap(UInt16.init))
    }
}

extension Data {
    var base64URLEncoded: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }
}
