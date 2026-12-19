import SwiftUI
import UIKit

/// 触控板页：整屏都是触控区，按钮按用途分在上下两边，中间不放东西
/// - 顶部：切应用（蓝圈是 Mac 当前的前台应用）+「⋯」（指针速度、拖动锁定、收起按钮）
/// - 底部：键盘 + 一整条「左键 | 右键」，像笔记本触控板下沿的按键条；长按左键 = 拖动锁定
/// - 发送、按住说话：竖屏在系统常驻条里（每个页面都在同一个位置），横屏放在右下角
/// - 收起后只留「⋯」（横屏还留发送和说话），触控面积最大
/// - 手指在触控区上移动、滚动、拖动时，周围的按钮连同标签栏、常驻条、横屏导航一起收起，整屏都是触控区；
///   全部抬起约 0.55 秒后恢复（这段时间里再按下会继续保持收起，方便抬手再接着挪指针）
struct TrackpadView: View {
    /// 横屏时的侧边导航：触控区铺到导航下面，导航浮在触控区上
    var rail: TrackpadRail? = nil
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @Environment(\.verticalSizeClass) private var vSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealWork: DispatchWorkItem?
    @AppStorage("trackpad.compact") private var compact = false
    @State private var hint: String?
    @State private var hintWork: DispatchWorkItem?
    @State private var dragLock = false
    @State private var typing = false
    /// 浮在触控区上的按钮所占区域（窗口坐标）。触控区会把这些地方让出来，点按钮不会变成点 Mac
    @State private var shields: [String: CGRect] = [:]
    /// 进场动画：顶部从上方、底部从下方滑进来
    @State private var entered = false
    /// 底部安全区高度（竖屏含标签栏和常驻条）
    @State private var bottomInset: CGFloat = 0
    /// 收起时标签栏、常驻条让开，安全区变小；底部按钮条按收起前的高度垫着，
    /// 在它们离开、回来的过程中都原地不动，不会往下掉一截
    @State private var bottomHold: CGFloat?

    private var landscape: Bool { vSize == .compact }
    private var leftHanded: Bool { store.settings.leftHanded }
    private let rowHeight: CGFloat = 52
    /// 正在用触控板：周围的按钮先让开
    private var immersed: Bool { store.trackpadImmersed }
    /// 抬手后多久恢复
    private static let revealDelay: TimeInterval = 0.55

    var body: some View {
        ZStack {
            surface
                .ignoresSafeArea()
                .padding(rail?.edge == .leading ? .leading : .trailing, -(rail?.bleed ?? 0))
                .opacity(entered ? 1 : 0)
            // 用 GeometryReader 在同一次布局里读安全区，垫高和安全区变化同时生效，不会闪一帧
            GeometryReader { proxy in
                VStack(spacing: 0) {
                    topBar
                        .modifier(SlideIn(on: entered, dy: -28, anchor: .top))
                        .modifier(Recede(hidden: immersed, edge: .top, reduceMotion: reduceMotion))
                    status
                        .opacity(entered ? 1 : 0)
                    Spacer(minLength: 0)
                    bottom
                        .modifier(SlideIn(on: entered, dy: 44, anchor: .bottom))
                        .modifier(Recede(hidden: immersed && !typing, edge: .bottom, reduceMotion: reduceMotion))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 12)
                .padding(.top, landscape ? 8 : 4)
                .padding(.bottom, (landscape ? 6 : 10) + lift(proxy.safeAreaInsets.bottom))
            }
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomChanged($0) }
        }
        .animation(.snappy(duration: 0.28), value: compact)
        .animation(.snappy, value: hint)
        .animation(.snappy, value: typing)
        .animation(.snappy, value: dragLock)
        // 在触控区上滑动时，系统的边缘手势（通知中心、控制中心、回主屏幕）要多划一下才出来
        .defersSystemGestures(on: .all)
        .persistentSystemOverlays(.hidden)
        .onChange(of: link.isConnected) { _, on in
            if !on { dragLock = false; reveal(animated: true) }
        }
        .onAppear {
            entered = false
            withAnimation(.spring(duration: 0.5, bounce: 0.22).delay(0.06)) { entered = true }
        }
        .onDisappear {
            entered = false
            if dragLock { link.send(.button(button: .left, down: false)); dragLock = false }
            typing = false
            reveal(animated: false)
            bottomHold = nil
        }
    }

    // MARK: 触控区（铺满整屏）

    private var surface: some View {
        ZStack {
            Color.cardBackground
            DotGrid()
            TrackpadSurface(link: link, settings: store.settings.trackpad, haptics: store.settings.haptics,
                            dragLocked: dragLock, onDragLockEnded: { dragLock = false }, onHint: showHint,
                            shielded: activeShields, onPhase: touchPhase)
            if !link.isConnected {
                VStack(spacing: 10) {
                    MascotView(mood: link.mood).frame(width: 110)
                    Text("还没连上 Mac").font(.headline)
                    Text("去「主页」连接").font(.subheadline).foregroundStyle(.secondary)
                }
                .allowsHitTesting(false)
            }
        }
    }

    // MARK: 顶部：切应用 + ⋯

    private var topBar: some View {
        let ids = compact ? [] : link.visibleFavorites(store.favorites)
        return HStack(spacing: 8) {
            if leftHanded { more; Spacer(minLength: 0) }
            if !ids.isEmpty { appStrip(ids) }
            if !leftHanded { Spacer(minLength: 0); more }
        }
    }

    private var more: some View {
        MoreMenu(compact: compact, dragLock: dragLock, connected: link.isConnected,
                 toggleCompact: toggleCompact, toggleDragLock: toggleDragLock)
            .shield("more", $shields)
    }

    /// 切应用：先按原尺寸排，排不下就缩小图标，实在太多才变成可以左右滑（不会露出半个图标）
    private func appStrip(_ ids: [String]) -> some View {
        ViewThatFits(in: .horizontal) {
            appRow(ids, icon: 34, spacing: 9)
            appRow(ids, icon: 30, spacing: 7)
            appRow(ids, icon: 28, spacing: 6)
            appRow(ids, icon: 26, spacing: 5)
            ScrollView(.horizontal) { appRow(ids, icon: 26, spacing: 5) }
                .scrollIndicators(.hidden)
                .clipShape(.capsule)
        }
        .frame(height: 48)
        .glassEffect(.regular, in: .capsule)
        .disabled(!link.isConnected)
        .shield("apps", $shields)
    }

    private func appRow(_ ids: [String], icon: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(ids, id: \.self) { id in
                Button { link.send(.activateApp(bundleID: id)) } label: {
                    AppIconView(bundleID: id, size: icon, ringed: link.frontBundleID == id)
                }
                .buttonStyle(PressableStyle())
                .accessibilityLabel("切换到 \(link.appName(id))")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 48)
    }

    // MARK: 状态（不接触摸，手指可以直接在上面滑）

    private var status: some View {
        VStack(spacing: 6) {
            if dragLock {
                Label("拖动锁定中 · 轻点结束", systemImage: "hand.draw.fill")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .glassEffect(.regular.tint(.accentColor), in: .capsule)
                    .transition(.blurReplace)
            }
            if let hint {
                Text(hint)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .glassEffect(.regular, in: .capsule)
                    .transition(.blurReplace)
            } else if link.isConnected, !dragLock, !immersed {
                Text(caption)
                    .font(.caption2).foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .transition(.opacity)
            }
        }
        .padding(.top, 8)
        .allowsHitTesting(false)
    }

    /// 竖屏的线路和延迟在下面的常驻条里；横屏没有常驻条，写在这一行最前面
    private var caption: String {
        let gestures = store.settings.trackpad.summary
        guard landscape, let route = link.route else { return gestures }
        let net = [route, link.latencyMs.map { "\($0) ms" }].compactMap { $0 }.joined(separator: " ")
        return "\(net)  ·  \(gestures)"
    }

    // MARK: 底部

    @ViewBuilder private var bottom: some View {
        if typing {
            DirectKeyboardBar(typing: $typing)
                .shield("keyboard", $shields)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if landscape {
            HStack(spacing: 8) {
                if leftHanded {
                    output; Spacer(minLength: 8); if !compact { pointer }
                } else {
                    if !compact { pointer }; Spacer(minLength: 8); output
                }
            }
        } else if !compact {
            pointer
        }
    }

    /// 鼠标这一组：键盘 + 左右键条（左手模式键盘挪到右边，左键还是在左边）
    private var pointer: some View {
        HStack(spacing: 8) {
            if leftHanded { clickBar; keyboardButton } else { keyboardButton; clickBar }
        }
    }

    /// 横屏没有系统常驻条：发送和说话放在右下角（左手模式在左下角）
    private var output: some View {
        HStack(spacing: 8) {
            if leftHanded { mic; sendButton } else { sendButton; mic }
        }
    }

    /// 一整条按键：左半边左键、右半边右键，中间一道细线
    private var clickBar: some View {
        HStack(spacing: 0) {
            ClickKey(title: dragLock ? "拖动中" : "左键", locked: dragLock,
                     onTap: { dragLock ? toggleDragLock() : click(.left) },
                     onLongPress: { if !dragLock { toggleDragLock() } })
            Capsule().fill(Color.primary.opacity(0.14)).frame(width: 1.5, height: 22)
            ClickKey(title: "右键", locked: false, onTap: { click(.right) }, onLongPress: nil)
        }
        .frame(height: rowHeight)
        .frame(maxWidth: landscape ? 240 : .infinity)
        .glassEffect(.regular, in: .capsule)
        .opacity(link.isConnected ? 1 : 0.5)
        .allowsHitTesting(link.isConnected)
        .shield("clicks", $shields)
    }

    private var keyboardButton: some View {
        Button { typing.toggle() } label: {
            Image(systemName: "keyboard")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: rowHeight, height: rowHeight)
                .glassEffect(.regular, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(PressableStyle())
        .disabled(!link.isConnected)
        .accessibilityLabel("键盘：直接输入到 Mac")
        .shield("kbd", $shields)
    }

    /// 发送：用前台应用布局里的主按钮（蓝色那个，比如 Claude 的「发送 ↵」），没有就按回车
    private var sendButton: some View {
        let sc = store.profile(for: link.frontBundleID).shortcuts.first(where: \.prominent)
        return Button {
            diag("按钮：发送")
            link.send(sc?.action.message ?? .key(KeyCombo(key: "return")))
            Haptics.tap()
        } label: {
            VStack(spacing: 0) {
                Text(sc?.title ?? "发送").font(.subheadline.weight(.bold))
                Text(sc?.action.badge ?? "↵").font(.caption2.weight(.semibold)).opacity(0.85)
            }
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .frame(width: 88, height: rowHeight)
            .glassEffect(.regular.tint(.accentColor), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(PressableStyle())
        .disabled(!link.isConnected)
        .accessibilityLabel(sc.map { "\($0.title)（\($0.action.badge)）" } ?? "发送（回车）")
        .shield("send", $shields)
    }

    private var mic: some View {
        VoiceButton(style: .circle(rowHeight)).shield("mic", $shields)
    }

    // MARK: 触控时收起周围的按钮

    /// 收起时让出按钮区域；横屏导航浮在触控区上，平时也要让出来
    private var activeShields: [CGRect] {
        guard !immersed else { return [] }
        var rects = Array(shields.values)
        if let frame = rail?.frame { rects.append(frame) }
        return rects
    }

    private func touchPhase(_ phase: TrackpadTouchPhase) {
        switch phase {
        case .began:
            // 抬手后很快又按下（接着挪指针）：保持收起
            revealWork?.cancel()
        case .engaged:
            revealWork?.cancel()
            guard link.isConnected, !immersed else { return }
            if bottomHold == nil { bottomHold = bottomInset }
            withAnimation(TrackpadMotion.recede(reduceMotion)) { store.trackpadImmersed = true }
        case .ended:
            guard immersed else { return }
            revealWork?.cancel()
            let work = DispatchWorkItem { reveal(animated: true) }
            revealWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealDelay, execute: work)
        }
    }

    private func reveal(animated: Bool) {
        revealWork?.cancel()
        revealWork = nil
        guard store.trackpadImmersed else { return }
        if animated {
            withAnimation(TrackpadMotion.reveal(reduceMotion)) { store.trackpadImmersed = false }
        } else {
            store.trackpadImmersed = false
        }
        // 兜底：标签栏一直没回来（比如中途转了屏），就不再垫着
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard !store.trackpadImmersed, bottomHold != nil else { return }
            withAnimation(.smooth(duration: 0.3)) { bottomHold = nil }
        }
    }

    /// 安全区比收起前小了多少，底部按钮条就垫高多少
    private func lift(_ inset: CGFloat) -> CGFloat {
        guard let bottomHold else { return 0 }
        return max(0, bottomHold - inset)
    }

    private func bottomChanged(_ inset: CGFloat) {
        bottomInset = inset
        // 标签栏、常驻条已经回来了，不用再垫
        if !immersed, let hold = bottomHold, inset >= hold - 0.5 { bottomHold = nil }
    }

    // MARK: 动作

    private func click(_ b: MouseButton) {
        diag("按钮：点击 \(b)")
        link.send(.click(button: b, count: 1))
        Haptics.tap()
    }

    private func toggleDragLock() {
        guard link.isConnected else { return }
        dragLock.toggle()
        link.send(.button(button: .left, down: dragLock))
        Haptics.tap()
        showHint(dragLock ? "已按住左键，拖完轻点一下松开" : "已松开左键")
    }

    private func toggleCompact() {
        diag("收起开关：\(compact) → \(!compact)")
        compact.toggle()
        Haptics.tap()
        showHint(compact ? "已收起按钮，触控区最大" : "已显示全部按钮")
    }

    private func showHint(_ text: String) {
        hint = text
        hintWork?.cancel()
        let w = DispatchWorkItem { hint = nil }
        hintWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }
}

private extension View {
    /// 把这块按钮的区域报给触控区，让触控区别接这里的触摸；按钮消失时撤掉
    func shield(_ id: String, _ shields: Binding<[String: CGRect]>) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { shields.wrappedValue[id] = $0 }
            .onDisappear { shields.wrappedValue[id] = nil }
    }
}

/// 右上角「⋯」：不常用的放这里（指针速度、拖动锁定、收起按钮）
private struct MoreMenu: View {
    @Environment(Store.self) private var store
    var compact: Bool
    var dragLock: Bool
    var connected: Bool
    var toggleCompact: () -> Void
    var toggleDragLock: () -> Void
    private static let presets: [Double] = [0.6, 0.8, 1.0, 1.2, 1.5, 2.0, 2.5]

    var body: some View {
        let current = store.settings.trackpad.pointerSpeed
        Menu {
            Menu {
                ForEach(Self.presets, id: \.self) { v in
                    Button {
                        store.settings.trackpad.pointerSpeed = v
                    } label: {
                        if abs(v - current) < 0.05 { Label(String(format: "%.1f×", v), systemImage: "checkmark") }
                        else { Text(String(format: "%.1f×", v)) }
                    }
                }
            } label: {
                Label(String(format: "指针速度 %.1f×", current), systemImage: "speedometer")
            }
            // 菜单里第二个 Text 会显示成小字说明
            Button(action: toggleDragLock) {
                Label(dragLock ? "松开拖动锁定" : "拖动锁定", systemImage: "hand.draw")
                Text("也可以长按左键")
            }
            .disabled(!connected)
            Button(action: toggleCompact) {
                Label(compact ? "显示按钮" : "收起按钮",
                      systemImage: compact ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                Text(compact ? "切应用、键盘和左右键" : "触控区最大")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 48, height: 48)
                .glassEffect(.regular, in: .circle)
                .contentShape(.circle)
        }
        .accessibilityLabel("更多：指针速度、拖动锁定、收起按钮")
    }
}

/// 按键条里的一个键：轻点 = 点击；给了 onLongPress 的，按住 0.45 秒触发长按（之后松手不再点击）
private struct ClickKey: View {
    let title: String
    let locked: Bool
    var onTap: () -> Void
    var onLongPress: (() -> Void)?
    @State private var pressed = false
    @State private var longFired = false
    @State private var longWork: DispatchWorkItem?

    var body: some View {
        HStack(spacing: 6) {
            if locked { Image(systemName: "hand.draw.fill") }
            Text(title)
        }
        .font(.subheadline.weight(.bold))
        .foregroundStyle(locked ? Color.accentColor : Color.primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if pressed || locked {
                Capsule().fill(Color.accentColor.opacity(locked ? 0.16 : 0.10)).padding(4)
            }
        }
        .scaleEffect(pressed ? 0.97 : 1)
        .animation(.snappy(duration: 0.15), value: pressed)
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !pressed else { return }
                    pressed = true
                    longFired = false
                    if let onLongPress {
                        let w = DispatchWorkItem { longFired = true; onLongPress() }
                        longWork = w
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
                    }
                }
                .onEnded { v in
                    longWork?.cancel()
                    longWork = nil
                    pressed = false
                    // 手指滑出去太远就算取消
                    if !longFired, abs(v.translation.width) < 40, abs(v.translation.height) < 40 { onTap() }
                }
        )
        .accessibilityElement()
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onTap() }
    }
}

// MARK: - 直接打字到 Mac

/// 弹出键盘，每输入一个字就发到 Mac；中文拼音在选好字之后才发
struct DirectKeyboardBar: View {
    @Binding var typing: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard").foregroundStyle(.secondary)
            DirectKeyboardField()
                .frame(height: 36)
            Button("完成") { typing = false }
                .font(.subheadline.weight(.bold))
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .glassEffect(.regular, in: .capsule)
    }
}

struct DirectKeyboardField: UIViewRepresentable {
    @Environment(MacLink.self) private var link

    func makeUIView(context: Context) -> DirectTextField {
        let f = DirectTextField()
        f.placeholder = "直接输入到 Mac…"
        f.autocorrectionType = .no
        f.autocapitalizationType = .none
        f.spellCheckingType = .no
        f.smartQuotesType = .no
        f.smartDashesType = .no
        f.returnKeyType = .send
        f.font = .preferredFont(forTextStyle: .body)
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.delegate = context.coordinator
        DispatchQueue.main.async { f.becomeFirstResponder() }
        return f
    }

    func updateUIView(_ f: DirectTextField, context: Context) {
        let link = link
        context.coordinator.link = link
        f.onDeleteWhenEmpty = { link.send(.key(KeyCombo(key: "delete"))) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var link: MacLink?

        @objc func changed(_ f: UITextField) {
            // 拼音还在选字（有标记文本）时先不发
            guard f.markedTextRange == nil, let s = f.text, !s.isEmpty else { return }
            link?.send(.text(s, submit: false))
            f.text = ""
        }

        func textFieldShouldReturn(_ f: UITextField) -> Bool {
            link?.send(.key(KeyCombo(key: "return")))
            return false
        }
    }
}

final class DirectTextField: UITextField {
    var onDeleteWhenEmpty: () -> Void = {}

    override func deleteBackward() {
        if (text ?? "").isEmpty { onDeleteWhenEmpty() }
        super.deleteBackward()
    }
}

/// 横屏侧边导航在哪一边、在窗口里的位置
struct TrackpadRail: Equatable {
    var edge: HorizontalEdge
    var frame: CGRect
    /// 页面边缘到屏幕边缘的距离（导航宽度加两侧间距），触控区往这边多铺这么多
    var bleed: CGFloat
}

/// 触控时收起、抬手后恢复的动画：收起快而干脆，恢复带一点回弹
enum TrackpadMotion {
    static func recede(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.18) : .smooth(duration: 0.26)
    }
    static func reveal(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.22) : .spring(duration: 0.46, bounce: 0.16)
    }
}

/// 收起：朝所在的屏幕边缩小、移开并淡出；关闭「减弱动态效果」时只淡出
struct Recede: ViewModifier {
    var hidden: Bool
    var edge: Edge
    var reduceMotion: Bool

    func body(content: Content) -> some View {
        let move = hidden && !reduceMotion
        content
            .scaleEffect(move ? 0.86 : 1, anchor: anchor)
            .offset(x: move ? shift.width : 0, y: move ? shift.height : 0)
            .opacity(hidden ? 0 : 1)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
    }

    private var anchor: UnitPoint {
        switch edge {
        case .top: .top
        case .bottom: .bottom
        case .leading: .leading
        case .trailing: .trailing
        }
    }

    private var shift: CGSize {
        switch edge {
        case .top: CGSize(width: 0, height: -12)
        case .bottom: CGSize(width: 0, height: 12)
        case .leading: CGSize(width: -12, height: 0)
        case .trailing: CGSize(width: 12, height: 0)
        }
    }
}

/// 进场：从上方 / 下方滑进来，同时淡入、略微放大
private struct SlideIn: ViewModifier {
    var on: Bool
    var dy: CGFloat
    var anchor: UnitPoint
    func body(content: Content) -> some View {
        content
            .offset(y: on ? 0 : dy)
            .opacity(on ? 1 : 0)
            .scaleEffect(on ? 1 : 0.96, anchor: anchor)
    }
}
