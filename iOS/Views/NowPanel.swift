import SwiftUI

/// 底部常驻条展开后的面板，照着 Apple Music 的「正在播放」做：
/// - 上面：前台应用（大图标）+ 线路、延迟、Mac 名字，右边选布局
/// - 中间：切应用、这个应用的全部快捷键、打字发到 Mac
/// - 底下：一排大按钮「停止 / 按住说话 / 发送」
/// 从底下推上来，往下拉收起。在哪个页面都能打开，不用切到快捷键页。
struct NowPanel: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @Environment(\.verticalSizeClass) private var vSize
    @State private var draft = ""
    /// 按住中间说话键时手指滑到了哪：两边的「停止 / 发送」变成「取消 / 发送」的落点
    @State private var hold: VoiceIntent? = NowPanel.demoHold

    /// 截图用：启动参数 -demoHold insert / cancel / send 直接画出按住说话时的样子（不会真的按键）
    private static var demoHold: VoiceIntent? {
        #if DEBUG
        let args = CommandLine.arguments
        switch args.firstIndex(of: "-demoHold").flatMap({ $0 + 1 < args.count ? args[$0 + 1] : nil }) {
        case "insert": return .insert
        case "cancel": return .cancel
        case "send": return .send
        default: return nil
        }
        #else
        return nil
        #endif
    }

    private var profile: Profile { store.currentProfile(front: link.frontBundleID) }
    /// 「发送」用前台应用布局里的主按钮（比如 Claude 的「发送 ↵」），没有就按回车
    private var sendShortcut: Shortcut? {
        store.profile(for: link.frontBundleID).shortcuts.first(where: \.prominent)
    }

    var body: some View {
        Group {
            if vSize == .compact { landscape } else { portrait }
        }
        .background(Color.pageBackground.ignoresSafeArea())
        .animation(.snappy, value: link.asks.first?.id)
        .animation(.snappy, value: link.frontBundleID)
    }

    // MARK: 竖屏

    private var portrait: some View {
        VStack(spacing: 0) {
            header(iconSize: 62)
                .padding(.horizontal, 20)
                .padding(.top, 26)
                .padding(.bottom, 10)
            if let ask = link.asks.first {
                AskBanner(ask: ask)
                    .padding(.horizontal, 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    AppChips()
                    ShortcutGrid(profile: profile, columns: 3)
                    ComposeBar(draft: $draft)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .disabled(!link.isConnected)
            transport
                .padding(.top, 8)
                .padding(.bottom, 8)
        }
    }

    // MARK: 横屏：左边快捷键，右边大语音键

    private var landscape: some View {
        HStack(spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    header(iconSize: 44)
                    if let ask = link.asks.first {
                        AskBanner(ask: ask, compact: true)
                    }
                    AppChips()
                    ShortcutGrid(profile: profile, columns: 4, tileHeight: 66)
                    ComposeBar(draft: $draft)
                }
                .padding(.vertical, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            VStack(spacing: 8) {
                VoiceButton(style: .tall)
                HStack(spacing: 8) {
                    capsuleButton("停止", prominent: false, action: stop)
                    capsuleButton(sendShortcut?.title ?? "发送", prominent: true, action: send)
                }
            }
            .frame(width: 170)
            .padding(.vertical, 16)
            .disabled(!link.isConnected)
        }
        .padding(.horizontal, 20)
    }

    // MARK: 部件

    private func header(iconSize: CGFloat) -> some View {
        HStack(spacing: 14) {
            AppIconView(bundleID: link.frontBundleID, size: iconSize)
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                .id(link.frontBundleID)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            VStack(alignment: .leading, spacing: 3) {
                Text(NowStatus.title(link, store))
                    .font(iconSize > 50 ? .title2.weight(.bold) : .title3.weight(.bold))
                    .lineLimit(1)
                Text(NowStatus.subtitle(link, store))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            ProfileMenu(current: profile)
                .disabled(!link.isConnected)
        }
    }

    /// 底下一排：停止 / 按住说话 / 发送（像 Apple Music 的「上一首 / 播放 / 下一首」）。
    /// 按住中间说话时像微信：手指滑到左边松开 = 取消，滑到右边松开 = 等字打完再发送
    private var transport: some View {
        HStack(alignment: .top, spacing: 0) {
            Group {
                if let hold {
                    target("取消", symbol: "xmark", color: .red, lit: hold == .cancel)
                } else {
                    sideButton("停止", symbol: "stop.fill", prominent: false, action: stop)
                }
            }
            .frame(maxWidth: .infinity)
            VStack(spacing: 8) {
                VoiceButton(style: .circle(84)) { hold = $0 }
                Text(centerHint)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(hold == .cancel ? Color.red : hold == .send ? Color.accentColor : Color.secondary)
                    .contentTransition(.opacity)
            }
            .frame(maxWidth: .infinity)
            Group {
                if let hold {
                    target("发送", symbol: "arrow.up", color: .accentColor, lit: hold == .send)
                } else {
                    sideButton(sendShortcut?.title ?? "发送", symbol: "arrow.up", prominent: true, action: send)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 24)
        .disabled(!link.isConnected)
        .opacity(link.isConnected ? 1 : 0.5)
        .animation(.snappy(duration: 0.22), value: hold)
    }

    private var centerHint: String {
        switch hold {
        case nil: "按住说话"
        case .insert?: "松开输入 · 左右滑"
        case .cancel?: "松开取消"
        case .send?: "松开后发送"
        }
    }

    /// 按住说话时两边的落点：手指滑过来时放大、填色
    private func target(_ title: String, symbol: String, color: Color, lit: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(lit ? Color.white : color)
                .frame(width: 62, height: 62)
                .background(lit ? color : color.opacity(0.12), in: .circle)
                .scaleEffect(lit ? 1.15 : 1)
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(lit ? color : Color.secondary)
        }
        .padding(.top, 11)
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
        .accessibilityHidden(true)
    }

    private func sideButton(_ title: String, symbol: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        VStack(spacing: 8) {
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(prominent ? Color.white : Color.primary)
                    .frame(width: 62, height: 62)
            }
            .buttonStyle(.plain)
            .glassEffect(prominent ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: .circle)
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
        .padding(.top, 11)   // 和中间大按钮的中线对齐
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isButton)
    }

    private func capsuleButton(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .frame(maxWidth: .infinity).frame(height: 52)
        }
        .buttonStyle(.plain)
        .glassEffect(prominent ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: .capsule)
    }

    private func stop() {
        link.send(.key(KeyCombo(key: "escape")))
        Haptics.tap()
    }

    private func send() {
        link.send(sendShortcut?.action.message ?? .key(KeyCombo(key: "return")))
        Haptics.tap()
    }
}

/// 常驻条和展开面板共用的标题 / 副标题
enum NowStatus {
    @MainActor static func title(_ link: MacLink, _ store: Store) -> String {
        if link.isConnected { return link.frontName ?? "Mac" }
        if case .connecting = link.phase { return "正在连接…" }
        return store.pairedMacs.isEmpty ? "还没有配对 Mac" : "Mac 没有连上"
    }

    @MainActor static func subtitle(_ link: MacLink, _ store: Store) -> String {
        guard link.isConnected else {
            if store.pairedMacs.isEmpty { return "在主页点「添加 Mac」扫码配对" }
            let name = store.pairedMacs.first(where: { $0.id == store.lastMacID })?.name ?? "Mac"
            if case .connecting = link.phase { return name }
            return "\(name) · 自动重连中"
        }
        let name = link.mac?.name ?? "Mac"
        // 线路和延迟放前面，Mac 名字太长被截掉也不影响
        let net = [link.route, link.latencyMs.map { "\($0) ms" }].compactMap { $0 }.joined(separator: " ")
        return net.isEmpty ? name : "\(net) · \(name)"
    }
}
