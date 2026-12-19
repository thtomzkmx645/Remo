import AVFoundation
import SwiftUI

// MARK: - 颜色与卡片

extension Color {
    static let pageBackground = Color(.systemGroupedBackground)
    static let cardBackground = Color(.secondarySystemGroupedBackground)
}

struct CardModifier: ViewModifier {
    var radius: CGFloat = 26
    func body(content: Content) -> some View {
        content.background(Color.cardBackground, in: .rect(cornerRadius: radius, style: .continuous))
    }
}

extension View {
    func card(_ radius: CGFloat = 26) -> some View { modifier(CardModifier(radius: radius)) }
}

/// 按下去会轻微缩小的按钮样式
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

// MARK: - 形象「小遥」

enum MascotMood: String { case happy, listen, sleep, oops }

struct MascotView: View {
    var mood: MascotMood = .happy
    var body: some View {
        Image("mascot-\(mood.rawValue)")
            .resizable()
            .scaledToFit()
            .accessibilityLabel(label)
    }

    private var label: String {
        switch mood {
        case .happy: "小遥：已连接"
        case .listen: "小遥：正在听"
        case .sleep: "小遥：休眠中"
        case .oops: "小遥：连接失败"
        }
    }
}

extension MacLink {
    var mood: MascotMood {
        switch phase {
        case .connected: .happy
        case .connecting: .listen
        case .failed: .oops
        case .idle: .sleep
        }
    }
}

// MARK: - 应用图标

struct AppIconView: View {
    @Environment(MacLink.self) private var link
    var bundleID: String?
    var size: CGFloat = 52
    var ringed = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.235, style: .continuous)
        Group {
            if let id = bundleID, let img = link.icons[id] {
                Image(uiImage: img).resizable().interpolation(.high)
            } else if let id = bundleID {
                // 只在设置列表里会用到：应用名首字 + 按 bundleID 固定的颜色
                let hue = Self.hue(for: id)
                shape.fill(LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.95),
                                                   Color(hue: hue, saturation: 0.7, brightness: 0.78)],
                                          startPoint: .top, endPoint: .bottom))
                    .overlay(Text(String(link.appName(id).prefix(1)).uppercased())
                        .font(.system(size: size * 0.46, weight: .bold, design: .rounded))
                        .foregroundStyle(.white))
            } else {
                shape.fill(Color.accentColor.opacity(0.14))
                    .overlay(Image(systemName: "laptopcomputer").font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(Color.accentColor))
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .animation(.smooth, value: bundleID.flatMap { link.icons[$0] } != nil)
        .padding(ringed ? 3 : 0)
        .overlay {
            if ringed {
                RoundedRectangle(cornerRadius: size * 0.235 + 3, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2.5)
            }
        }
    }
}

extension AppIconView {
    /// 稳定的哈希（String.hashValue 每次启动都会变）
    static func hue(for id: String) -> Double {
        var h: UInt32 = 5381
        for b in id.utf8 { h = (h &<< 5) &+ h &+ UInt32(b) }
        return Double(h % 360) / 360
    }
}

extension MacLink {
    /// 应用名：优先用 Mac 发来的名字
    /// 应用名：常用应用用简短的中文名（「VS Code」「微信」），其余用 Mac 发来的名字
    func appName(_ bundleID: String) -> String {
        if let p = DefaultProfiles.all.first(where: { $0.bundleID == bundleID }) { return p.name }
        switch bundleID {
        case "com.tencent.xinWeChat": return "微信"
        case "com.bytedance.macos.feishu": return "飞书"
        default: break
        }
        if let a = apps.first(where: { $0.bundleID == bundleID }) { return a.name }
        return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
    }
}

// MARK: - 按住说话

/// 按住说话时手指往哪边滑了（像微信）：原地松开输入，左滑取消，右滑等字打完再发送
enum VoiceIntent: Equatable {
    case insert, cancel, send
}

/// 按住时在 Mac 上按住语音键（设置里可改），松开即松开。
/// 按住时手指左滑到底松开 = 取消这次；右滑到底松开 = 等语音工具把字打完，再按发送。
struct VoiceButton: View {
    enum Style { case circle(CGFloat), tall }
    @Environment(MacLink.self) private var link
    @Environment(Store.self) private var store
    var style: Style = .circle(44)
    /// 按住期间手指滑到了哪（松开时 nil），外面用它画「取消 / 发送」的提示
    var onHold: ((VoiceIntent?) -> Void)? = nil
    @State private var pressed = false
    /// 这一下手势已经处理过按下（没授权麦克风时只弹授权，不要每挪一下都弹）
    @State private var touching = false
    @State private var dragX: CGFloat = 0
    @State private var intent: VoiceIntent = .insert
    /// 按下时发出去的键（松开时用同一个，中途改了设置也不会松错键）
    @State private var held: KeyCombo?

    /// 滑多远算「取消 / 发送」：底部条里的小按钮离屏幕右边很近，阈值小一点
    private var threshold: CGFloat {
        switch style {
        case .circle(let d): d < 50 ? 34 : 60
        case .tall: 56
        }
    }

    var body: some View {
        label
            .contentShape(.rect)
            .scaleEffect(pressed ? 0.93 : 1)
            .offset(x: pressed ? max(-16, min(16, dragX * 0.2)) : 0)
            .animation(.spring(response: 0.25, dampingFraction: 0.65), value: pressed)
            .animation(.snappy(duration: 0.2), value: intent)
            .sensoryFeedback(.impact(weight: .medium), trigger: pressed)
            .sensoryFeedback(.selection, trigger: intent)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if !touching {
                            touching = true
                            press()
                        }
                        guard pressed else { return }
                        dragX = v.translation.width
                        let now: VoiceIntent = dragX <= -threshold ? .cancel : dragX >= threshold ? .send : .insert
                        if now != intent {
                            intent = now
                            onHold?(now)
                        }
                    }
                    .onEnded { _ in
                        touching = false
                        release()
                    }
            )
            .onDisappear { release() }
            .accessibilityLabel("按住说话")
            .accessibilityHint("松开输入文字，左滑取消，右滑说完后发送")
            .accessibilityAddTraits(.isButton)
    }

    private func press() {
        guard !pressed else { return }
        // 第一次用手机麦克风：这一下只弹出麦克风授权，授权后再按
        if store.settings.usePhoneMic, link.macSupportsPhoneMic, MicStreamer.permission == .undetermined {
            AVAudioApplication.requestRecordPermission { _ in }
            return
        }
        pressed = true
        intent = .insert
        dragX = 0
        onHold?(.insert)
        let k = store.settings.voiceKey
        held = k
        link.voiceDown(k)
    }

    private func release() {
        guard pressed else { return }
        pressed = false
        let what = intent
        intent = .insert
        dragX = 0
        onHold?(nil)
        guard held != nil else { return }
        held = nil
        switch what {
        case .cancel:
            link.voiceUp(.cancel)
        case .send:
            sendWhenTyped()
        case .insert:
            if store.settings.submitAfterVoice { sendWhenTyped() } else { link.voiceUp() }
        }
    }

    /// 松开，等语音工具把字打进输入框，再按发送（前台应用布局里的主按钮，比如 Claude 的「发送 ↵」，没有就回车）
    private func sendWhenTyped() {
        let action = store.profile(for: link.frontBundleID).shortcuts.first(where: \.prominent)?.action.message
            ?? .key(KeyCombo(key: "return"))
        link.voiceUp(.awaitText) { proceed in
            guard proceed else { return }
            link.send(action)
            Haptics.tap()
        }
    }

    /// 用手机麦克风时，按钮后面跟着说话音量起伏的光晕
    private func levelHalo<S: Shape>(_ shape: S) -> some View {
        let level = CGFloat(pressed && link.voiceUsesPhoneMic ? link.micLevel : 0)
        return shape.fill(tint.opacity(0.28))
            .scaleEffect(1 + level * 0.45)
            .opacity(level > 0 ? 1 : 0)
            .animation(.easeOut(duration: 0.12), value: level)
    }

    private var tint: Color { pressed && intent == .cancel ? .red : .accentColor }

    private var symbol: String {
        guard pressed else { return "mic.fill" }
        switch intent {
        case .insert: return "waveform"
        case .cancel: return "xmark"
        case .send: return "arrow.up"
        }
    }

    @ViewBuilder private var label: some View {
        switch style {
        case .circle(let d):
            Image(systemName: symbol)
                .font(.system(size: d * 0.42, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.variableColor.iterative, isActive: pressed && intent == .insert && !link.voiceUsesPhoneMic)
                .foregroundStyle(.white)
                .frame(width: d, height: d)
                .glassEffect(.regular.tint(tint).interactive(), in: .circle)
                .background { levelHalo(Circle()) }
        case .tall:
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 26, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.variableColor.iterative, isActive: pressed && intent == .insert && !link.voiceUsesPhoneMic)
                Text(tallTitle).font(.headline)
                if pressed {
                    Group {
                        if intent == .insert {
                            Text("← 取消　　发送 →")
                        } else {
                            Text(link.voiceUsesPhoneMic ? "手机麦克风" : "Mac 麦克风")
                        }
                    }
                    .font(.caption2.weight(.semibold)).opacity(0.85)
                    .transition(.opacity)
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassEffect(.regular.tint(tint).interactive(), in: .rect(cornerRadius: 28, style: .continuous))
            .background { levelHalo(RoundedRectangle(cornerRadius: 28, style: .continuous)) }
        }
    }

    private var tallTitle: String {
        guard pressed else { return "按住说话" }
        switch intent {
        case .insert: return "松开输入"
        case .cancel: return "松开取消"
        case .send: return "松开发送"
        }
    }
}

// MARK: - 底部常驻条（标签栏上方）

/// 标签栏上方的常驻条，像 Apple Music 的迷你播放器：
/// 左边（图标 + 应用名 + 线路延迟）点一下或往上滑，展开成快捷面板（NowPanel）；右边是发送和按住说话
struct NowBar: View {
    @Environment(MacLink.self) private var link
    @Environment(Store.self) private var store
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    /// 展开快捷面板
    var open: () -> Void = {}
    /// 按住右边说话键时手指滑到了哪（左边的文字换成「左滑取消 · 右滑发送」的提示）
    @State private var hold: VoiceIntent?

    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    AppIconView(bundleID: link.frontBundleID, size: placement == .inline ? 24 : 30)
                    if let hold {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(hold == .cancel ? "松开取消" : hold == .send ? "松开后发送" : "正在说话…")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(hold == .cancel ? Color.red : hold == .send ? Color.accentColor : Color.primary)
                            if placement != .inline {
                                Text("← 左滑取消 · 右滑发送 →").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(1)
                        .transition(.opacity)
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(NowStatus.title(link, store)).font(.subheadline.weight(.semibold)).lineLimit(1)
                            if placement != .inline {
                                Text(NowStatus.subtitle(link, store)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .transition(.opacity)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            // 往上滑也能展开（只在左边这块，免得按住说话时手指一挪就弹出来）
            .simultaneousGesture(DragGesture(minimumDistance: 10).onEnded { v in
                if v.translation.height < -14, abs(v.translation.height) > abs(v.translation.width) { open() }
            })
            .accessibilityHint(link.isConnected ? "展开快捷面板" : "打开主页查看连接")
            Group {
                sendButton
                VoiceButton(style: .circle(placement == .inline ? 30 : 36)) { hold = $0 }
            }
            .disabled(!link.isConnected)
            .opacity(link.isConnected ? 1 : 0.5)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .animation(.snappy(duration: 0.2), value: hold)
    }

    /// 发送：用前台应用布局里的主按钮（比如 Claude 的「发送 ↵」），没有就按回车
    private var sendButton: some View {
        let sc = store.profile(for: link.frontBundleID).shortcuts.first(where: \.prominent)
        return Button {
            link.send(sc?.action.message ?? .key(KeyCombo(key: "return")))
            Haptics.tap()
        } label: {
            if placement == .inline {
                Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold))
                    .frame(width: 34, height: 34)
            } else {
                Text(sc?.title ?? "发送")
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(Color.accentColor.opacity(0.14), in: .capsule)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sc.map { "\($0.title)（\($0.action.badge)）" } ?? "回车发送")
    }
}

// MARK: - 横屏导航（灵动岛对面）

/// 竖排的液态玻璃导航，手感照着系统标签栏做：
/// - 轻点切页；按住后选中块放大成「镜片」跟着手指上下走，经过的图标放大，每换一项轻震一下，松手切到手指下的那页
/// - 底下是系统的可交互玻璃（.interactive()），按上去有真实的玻璃反馈
/// 整条导航是一个手势，按钮之间的空隙也能按、也能滑
struct GlassRail: View {
    @Binding var tab: AppTab
    /// 手指的位置（导航自己的坐标）；没按着时是 nil
    @State private var fingerY: CGFloat?
    /// 手指下面那一项
    @State private var hover: AppTab?

    private let tabs = AppTab.allCases
    private let itemW: CGFloat = 56
    private let itemH: CGFloat = 54
    private let gap: CGFloat = 4
    private let pad: CGFloat = 5
    private var step: CGFloat { itemH + gap }

    var body: some View {
        let pressing = fingerY != nil
        let selected = CGFloat(tabs.firstIndex(of: tab) ?? 0)
        let maxY = CGFloat(tabs.count - 1) * step
        // 按着：选中块的中心跟着手指；松手：停在选中的那一项
        let lensY = fingerY.map { min(max($0 - pad - itemH / 2, 0), maxY) } ?? selected * step

        ZStack(alignment: .top) {
            lens(pressing: pressing)
                .offset(y: lensY)
            VStack(spacing: gap) {
                ForEach(tabs, id: \.self) { t in item(t, pressing: pressing) }
            }
        }
        .padding(pad)
        .contentShape(.capsule)
        .glassEffect(.regular.interactive(), in: .capsule)
        .gesture(drag)
        // 跟手时用很快的弹簧（几乎不拖尾），松手回到选中项时带一点回弹
        .animation(pressing ? .interactiveSpring(response: 0.16, dampingFraction: 0.86)
                            : .spring(response: 0.42, dampingFraction: 0.68), value: lensY)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: pressing)
        .sensoryFeedback(.selection, trigger: hover)
    }

    /// 选中块：平时是淡淡的主题色；按住时变成一块浮起来的液态玻璃镜片，比导航略宽、会探出边缘，和系统标签栏一样
    @ViewBuilder private func lens(pressing: Bool) -> some View {
        if pressing {
            Capsule()
                .fill(Color.accentColor.opacity(0.06))
                .frame(width: itemW, height: itemH)
                .glassEffect(.clear.interactive(), in: .capsule)
                .shadow(color: .black.opacity(0.18), radius: 12, y: 5)
                .scaleEffect(1.22)
                .allowsHitTesting(false)
                .transition(.scale(scale: 0.82).combined(with: .opacity))
        } else {
            Capsule()
                .fill(Color.accentColor.opacity(0.14))
                .frame(width: itemW, height: itemH)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    private func item(_ t: AppTab, pressing: Bool) -> some View {
        let lit = (hover ?? tab) == t
        return VStack(spacing: 3) {
            Image(systemName: t.symbol).font(.system(size: 18, weight: .semibold))
            Text(t.title).font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(lit ? Color.accentColor : Color.primary)
        .scaleEffect(pressing && lit ? 1.14 : 1)
        .frame(width: itemW, height: itemH)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(tab == t ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { select(t) }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                fingerY = v.location.y
                let t = tabAt(v.location.y)
                if hover != t { hover = t }
            }
            .onEnded { v in
                let t = tabAt(v.location.y)
                fingerY = nil
                hover = nil
                select(t)
            }
    }

    private func tabAt(_ y: CGFloat) -> AppTab {
        let i = Int(((y - pad) / step).rounded(.down))
        return tabs[min(max(i, 0), tabs.count - 1)]
    }

    private func select(_ t: AppTab) {
        guard t != tab else { return }
        withAnimation(.snappy) { tab = t }
    }
}

// MARK: - 小工具

extension CGFloat {
    func clamped(_ lo: CGFloat = 0, _ hi: CGFloat = 1) -> CGFloat { Swift.min(Swift.max(self, lo), hi) }
}

func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

/// 点阵背景（触控板表面）
struct DotGrid: View {
    var body: some View {
        Canvas { ctx, size in
            let step: CGFloat = 22
            var y = step / 2
            while y < size.height {
                var x = step / 2
                while x < size.width {
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 1.2, y: y - 1.2, width: 2.4, height: 2.4)), with: .color(.secondary.opacity(0.35)))
                    x += step
                }
                y += step
            }
        }
        .allowsHitTesting(false)
    }
}

/// 触感反馈（设置里可关）
enum Haptics {
    static var enabled = true
    static var strength: CGFloat = 0.6
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)

    static func tap() { if enabled { light.impactOccurred(intensity: 0.4 + strength * 0.6) } }
    static func press() { if enabled { medium.impactOccurred(intensity: 0.4 + strength * 0.6) } }
}

// MARK: - 等你同意

/// Mac 上的 Claude / ChatGPT / Antigravity 在等你同意（比如要运行一条命令）。
/// App 在前台时显示在页面最上面；在别的应用里时由灵动岛显示（见 IslandController）
struct AskBanner: View {
    let ask: PendingAsk
    /// 横屏：一行放下（问题在左，按钮在右），少占高度
    var compact = false

    var body: some View {
        Group {
            if compact {
                HStack(spacing: 14) {
                    header(lines: 1)
                    buttons.frame(maxWidth: 380)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    header(lines: 3)
                    buttons
                }
            }
        }
        .padding(compact ? 10 : 14)
        .background(.background, in: .rect(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.orange.opacity(0.45), lineWidth: 1.5))
        .shadow(color: .black.opacity(0.08), radius: 10, y: 3)
        .padding(.horizontal, compact ? 0 : 12)
        .padding(.top, compact ? 4 : 6)
        .padding(.bottom, 6)
    }

    private func header(lines: Int) -> some View {
        HStack(alignment: .top, spacing: 10) {
            AppIconView(bundleID: ask.bundleID, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(ask.appName).font(.subheadline.weight(.bold))
                    Text("在等你同意").font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                }
                if !ask.text.isEmpty {
                    Text(ask.text).font(.footnote).foregroundStyle(.secondary).lineLimit(lines)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var buttons: some View {
        let choices = IslandController.choices(for: ask)
        let main = choices.last(where: \.positive)?.id
        return HStack(spacing: 8) {
            ForEach(choices, id: \.id) { c in
                let label = Text(c.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .minimumScaleFactor(0.8).frame(maxWidth: .infinity).frame(height: 30)
                let act = { Task { await IslandController.shared.answer(c.id, positive: c.positive) } }
                if c.id == main {
                    Button { _ = act() } label: { label }.buttonStyle(.glassProminent)
                } else {
                    Button { _ = act() } label: { label }.buttonStyle(.glass)
                        .tint(c.positive ? .accentColor : .primary)
                }
            }
        }
    }
}
