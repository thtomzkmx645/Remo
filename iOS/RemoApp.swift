import SwiftUI
import os

let remoLog = Logger(subsystem: "app.remo.ios", category: "app")

/// 调试用：写到标准错误（不缓冲），真机上用 `devicectl device process launch --console` 能实时看到
@inline(__always) func diag(_ text: @autoclosure () -> String) {
    #if DEBUG
    let line = text()
    fputs("[diag] \(line)\n", stderr)
    DiagFile.shared.append(line)
    #endif
}

#if DEBUG
/// 调试版：诊断信息同时写进 App 自己的 Documents/diag.log，真机上可以用 devicectl 拷出来看
/// （真机的标准错误接不出来，系统日志又要管理员权限才能取）
final class DiagFile: @unchecked Sendable {
    static let shared = DiagFile()
    private let q = DispatchQueue(label: "diag.file")
    private var handle: FileHandle?
    private let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    private init() {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("diag.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)   // 每次启动清空
        handle = try? FileHandle(forWritingTo: url)
    }

    func append(_ line: String) {
        let stamp = fmt.string(from: Date())
        q.async { [handle] in
            handle?.write(Data("\(stamp) \(line)\n".utf8))
        }
    }
}
#endif

@main
struct RemoApp: App {
    @State private var store: Store
    @State private var link: MacLink
    @State private var pairingError: String?
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 灵动岛的按钮可能在 App 还没打开界面时就把它从后台唤起：数据和连接都用同一份
        let m = AppModel.shared
        _store = State(initialValue: m.store)
        _link = State(initialValue: m.link)
        IslandActions.handler = IslandController.shared
        IslandController.shared.setUp()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(link)
                .tint(.accentColor)
                .onOpenURL(perform: openPairingLink)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase != .inactive { IslandController.shared.sceneChanged(active: phase == .active) }
                    switch phase {
                    case .active: link.resume()
                    // 灵动岛正在用连接（在别的应用里说话）：先不断开，用完它自己会断
                    case .background: if !IslandController.shared.busy { link.suspend() }
                    default: break
                    }
                }
                .onChange(of: idleDisabled, initial: true) { _, v in
                    UIApplication.shared.isIdleTimerDisabled = v
                }
                .onChange(of: store.favorites) { _, _ in link.refreshApps() }
                // 灵动岛：连上的 Mac 装了 Antigravity / ChatGPT / Claude 之一才显示
                .onChange(of: link.apps) { _, _ in IslandController.shared.refresh() }
                .onChange(of: link.frontBundleID) { _, id in IslandController.shared.frontChanged(id) }
                .onChange(of: link.asks) { _, asks in IslandController.shared.asksChanged(asks) }
                #if DEBUG
                .task {
                    guard ProcessInfo.processInfo.arguments.contains("-fakeAsk") else { return }
                    try? await Task.sleep(for: .seconds(4))
                    link.injectFakeAsk()
                }
                #endif
                .onChange(of: store.settings, initial: true) { _, s in
                    Haptics.enabled = s.haptics
                    Haptics.strength = s.hapticStrength
                }
                .alert("没法配对", isPresented: .constant(pairingError != nil)) {
                    Button("好") { pairingError = nil }
                } message: {
                    Text(pairingError ?? "")
                }
        }
    }

    private var idleDisabled: Bool { store.settings.keepAwake && link.isConnected }

    /// 用系统相机扫 Mac 上的二维码，会通过 remo://pair?… 打开这里
    private func openPairingLink(_ url: URL) {
        remoLog.notice("收到链接：\(url.scheme ?? "", privacy: .public)://\(url.host ?? "", privacy: .public)")
        guard let info = PairingInfo(string: url.absoluteString) else {
            pairingError = "这个二维码不是 Remo 的配对码。"
            return
        }
        store.pair(info)
        store.tab = .home
        link.connect(info.macID)
    }
}

/// 竖屏：系统标签栏（液态玻璃），上方常驻「前台应用 + 发送 + 语音」条。
/// 横屏：隐藏标签栏，竖排的玻璃导航放在灵动岛的对面，并且挪进屏幕边上本来空着的那条（安全区）里，
/// 不再在灵动岛那边留一大块空白。手机转到另一边时，导航跟着换边。
/// 导航在所有页面（包括触控板页）都待在同一个位置：切页时它不动，只换内容。
/// 始终是同一个 TabView（在视图树里的位置不变），旋转时页面、弹窗、输入的内容都不会丢。
struct RootView: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @Environment(\.verticalSizeClass) private var vSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 横屏时灵动岛在左边（手机逆时针转）
    @State private var islandOnLeft = true
    @State private var insets = EdgeInsets()
    /// 横屏导航在窗口里的位置（触控板页要让出这块，并且把触控区铺到它下面）
    @State private var railFrame: CGRect?
    /// 导航和屏幕边、和页面之间的间距
    private static let railGap: CGFloat = 10
    /// 底部常驻条展开成的快捷面板
    @State private var panelOpen = false

    var body: some View {
        @Bindable var store = store
        let landscape = vSize == .compact
        let onTrackpad = store.tab == .trackpad
        // 正在用触控板：标签栏、常驻条、横屏导航都先收起
        let immersed = onTrackpad && store.trackpadImmersed
        // 导航和页面并排（页面不会被盖住），导航本身挪进屏幕边上空着的那条里。
        // 导航排在页面上层：触控板页的触控区会铺到导航下面
        HStack(spacing: 0) {
            if landscape && !islandOnLeft {
                rail($store.tab, edge: .leading, inset: insets.leading, hidden: immersed).zIndex(1)
            }
            VStack(spacing: 0) {
            // Mac 上的应用在等你同意：App 在前台时看不到自己的灵动岛，就放在页面上面（把页面往下推，不盖住）
            if let ask = link.asks.first {
                AskBanner(ask: ask, compact: landscape)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            TabView(selection: $store.tab) {
                Tab(AppTab.home.title, systemImage: AppTab.home.symbol, value: AppTab.home) { HomeView().hidesTabBar(landscape) }
                Tab(AppTab.trackpad.title, systemImage: AppTab.trackpad.symbol, value: AppTab.trackpad) {
                    // 竖屏：触控板就是普通的一页，标签栏照常在底部
                    // 横屏：这里只放背景，触控板盖在整个 TabView 上（见下面的 overlay），
                    // 免得隐藏起来的标签栏还占着底部的点击区域
                    Group {
                        if landscape { Color.pageBackground.ignoresSafeArea() } else { TrackpadView() }
                    }
                    .hidesTabBar(landscape || immersed)
                }
                Tab(AppTab.shortcuts.title, systemImage: AppTab.shortcuts.symbol, value: AppTab.shortcuts) { ShortcutsView().hidesTabBar(landscape) }
                Tab(AppTab.layouts.title, systemImage: AppTab.layouts.symbol, value: AppTab.layouts) { LayoutsView().hidesTabBar(landscape) }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
            // 常驻条（前台应用 + 发送 + 说话）在每个页面都一样，触控板页也不例外
            .modifier(BottomAccessory(enabled: !landscape && !immersed, open: openPanel))
            .overlay {
                if landscape && onTrackpad {
                    TrackpadView(rail: trackpadRail)
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                }
            }
            .animation(.smooth(duration: 0.3), value: onTrackpad)
            }
            .animation(.snappy, value: link.asks.first?.id)
            if landscape && islandOnLeft {
                rail($store.tab, edge: .trailing, inset: insets.trailing, hidden: immersed).zIndex(1)
            }
        }
        .background(Color.pageBackground.ignoresSafeArea())
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets = $0 }
        .background(IslandSideReader { islandOnLeft = $0 })
        // 像 Apple Music 的「正在播放」：从底下推上来一整页，往下拉收起。
        // 不用从常驻条放大的 zoom 转场：面板打开期间系统会重建常驻条，收起时找不到起点会直接闪退
        .sheet(isPresented: $panelOpen) {
            NowPanel()
                .presentationDragIndicator(.visible)
        }
    }

    /// 连着 Mac 时展开快捷面板；没连上就去主页看连接情况
    private func openPanel() {
        if link.isConnected {
            panelOpen = true
        } else {
            store.tab = .home
        }
        Haptics.tap()
    }
}

extension RootView {
    /// 导航离屏幕边 10、和页面之间留 10。屏幕边上那条安全区（横屏时约 60）本来空着：
    /// 用负的外边距让导航画进去，并排时只占「超出安全区」的那一点宽度。
    /// 正在用触控板时朝屏幕边缩小、淡出，但位置照旧占着，页面和触控区都不跟着变
    fileprivate func rail(_ tab: Binding<AppTab>, edge: Edge, inset: CGFloat, hidden: Bool) -> some View {
        GlassRail(tab: tab)
            .modifier(Recede(hidden: hidden, edge: edge, reduceMotion: reduceMotion))
            // 量的是布局位置，不受收起时的缩放、位移影响，触控区不会跟着变
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { railFrame = $0 }
            .onDisappear { railFrame = nil }
            .padding(edge == .trailing ? .leading : .trailing, Self.railGap)
            .padding(edge == .trailing ? .trailing : .leading, Self.railGap - inset)
    }

    /// 给横屏触控板页：导航在哪一边、在哪里、触控区要往那边多铺多少
    fileprivate var trackpadRail: TrackpadRail? {
        guard let railFrame else { return nil }
        return TrackpadRail(edge: islandOnLeft ? .trailing : .leading, frame: railFrame,
                            bleed: railFrame.width + Self.railGap * 2)
    }
}

/// 读灵动岛在哪一边：界面朝向 landscapeRight（Home 指示条在右）时灵动岛在左边。
/// 手机直接转 180° 时尺寸不变，SwiftUI 收不到变化，所以另外听设备转动的通知，等界面转完再读一次。
private struct IslandSideReader: UIViewRepresentable {
    var onChange: (Bool) -> Void

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ v: Probe, context: Context) { v.onChange = onChange; v.report() }

    final class Probe: UIView {
        var onChange: ((Bool) -> Void)?
        private var last: Bool?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            isUserInteractionEnabled = false
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            NotificationCenter.default.addObserver(self, selector: #selector(deviceTurned),
                                                   name: UIDevice.orientationDidChangeNotification, object: nil)
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        @objc private func deviceTurned() {
            for delay in [0.15, 0.45, 0.9] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.report() }
            }
        }

        func report() {
            guard let o = window?.windowScene?.effectiveGeometry.interfaceOrientation, o.isLandscape else { return }
            let left = o == .landscapeRight
            guard left != last else { return }
            last = left
            DispatchQueue.main.async { [weak self] in self?.onChange?(left) }
        }
    }
}

private extension View {
    /// 横屏时隐藏底部标签栏（导航换成侧边的玻璃导航）
    func hidesTabBar(_ hidden: Bool) -> some View {
        toolbarVisibility(hidden ? .hidden : .automatic, for: .tabBar)
    }
}

/// 标签栏上方的常驻条；横屏没有标签栏时关掉（iOS 26.1 起可以按需开关）
private struct BottomAccessory: ViewModifier {
    var enabled: Bool
    var open: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: enabled) { bar }
        } else {
            content.tabViewBottomAccessory { bar }
        }
    }

    private var bar: some View {
        NowBar(open: open)
    }
}
