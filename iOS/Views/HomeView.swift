import SwiftUI

struct HomeView: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @Environment(\.verticalSizeClass) private var vSize
    @State private var offset: CGFloat = 0
    @State private var showPairing = false
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if vSize == .compact { landscape } else { portrait }
            }
            .background(Color.pageBackground)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: String.self) { _ in SettingsView() }
            .sheet(isPresented: $showPairing) { PairingView() }
        }
    }

    // MARK: 竖屏：顶部大卡片，向上滑动时逐渐变矮（不是整块滑走）

    private var portrait: some View {
        let t = (offset / 150).clamped()
        return ZStack(alignment: .top) {
            ScrollView {
                VStack(spacing: 22) { sections }
                    .padding(.horizontal, 16)
                    .padding(.top, 206)
                    .padding(.bottom, 24)
            }
            .onScrollGeometryChange(for: CGFloat.self) { g in
                g.contentOffset.y + g.contentInsets.top
            } action: { _, y in
                offset = y
            }
            .scrollEdgeEffectStyle(.soft, for: .top)

            HomeHeader(t: t, showPairing: $showPairing)
                .padding(.horizontal, 16)
        }
    }

    // MARK: 横屏：左边连接状态和常用，右边应用坞

    private var landscape: some View {
        HStack(alignment: .top, spacing: 12) {
            ScrollView {
                VStack(spacing: 10) {
                    HeroCard(t: 0, compact: true, showPairing: $showPairing)
                    QuickRow()
                    MacList(showPairing: $showPairing)
                }
                .padding(.vertical, 12)
            }
            .frame(width: 300)
            ScrollView {
                VStack(spacing: 10) {
                    AccessibilityWarning()
                    AppDock(columns: 4)
                }
                .padding(.vertical, 12)
            }
        }
        .padding(.trailing, 12)
        .scrollIndicators(.hidden)
    }

    @ViewBuilder private var sections: some View {
        AccessibilityWarning()
        AppDock(columns: 4)
        QuickRow(showTitle: true)
        MacList(showPairing: $showPairing, showTitle: true)
        if store.settings.showMascot { TipCard() }
    }
}

// MARK: - 顶部

private struct HomeHeader: View {
    var t: CGFloat
    @Binding var showPairing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: lerp(8, 0, t)) {
            VStack(alignment: .leading, spacing: 0) {
                Text(greeting).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Text("Remo").font(.system(size: 34, weight: .bold))
            }
            .frame(height: lerp(58, 0, t), alignment: .bottomLeading)
            .opacity(Double(1 - t * 1.8))
            .clipped()
            HeroCard(t: t, compact: false, showPairing: $showPairing)
        }
    }

    private var greeting: String {
        switch Calendar.current.component(.hour, from: .now) {
        case 5..<11: "早上好"
        case 11..<14: "中午好"
        case 14..<18: "下午好"
        default: "晚上好"
        }
    }
}

/// 连接卡片。t = 0 是展开的大卡片，t = 1 是收起后的玻璃胶囊
private struct HeroCard: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    var t: CGFloat
    var compact: Bool
    @Binding var showPairing: Bool

    var body: some View {
        let height = compact ? 104 : lerp(128, 58, t)
        let radius = compact ? 26 : lerp(28, 29, t)
        HStack(spacing: lerp(10, 8, t)) {
            MascotView(mood: link.mood)
                .frame(width: compact ? 78 : lerp(100, 40, t))
            VStack(alignment: .leading, spacing: 1) {
                statusLine
                Text(title)
                    .font(.system(size: compact ? 18 : lerp(20, 16, t), weight: .bold))
                    .lineLimit(1)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(height: compact ? nil : lerp(16, 0, t), alignment: .top)
                    .opacity(compact ? 1 : Double(1 - t * 2))
                    .clipped()
            }
            Spacer(minLength: 0)
            if store.pairedMacs.isEmpty {
                Button("添加 Mac") { showPairing = true }
                    .buttonStyle(.glassProminent)
            } else {
                NavigationLink(value: "settings") {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("设置")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .frame(height: height)
        .background {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color.cardBackground)
                .opacity(compact ? 1 : Double(1 - t))
        }
        .glassEffect(.regular, in: .rect(cornerRadius: radius, style: .continuous))
        .contentShape(.rect)
        .onTapGesture {
            if case .failed = link.phase, let id = store.lastMacID { link.connect(id) }
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch link.phase {
        case .connected:
            Label("已连接", systemImage: "circle.fill").labelStyle(StatusLabel(color: .green))
        case .connecting:
            Label("连接中", systemImage: "circle.fill").labelStyle(StatusLabel(color: .orange))
        case .failed:
            Label("未连接 · 点一下重试", systemImage: "circle.fill").labelStyle(StatusLabel(color: .red))
        case .idle:
            Label(store.pairedMacs.isEmpty ? "还没有配对" : "未连接", systemImage: "circle.fill").labelStyle(StatusLabel(color: .secondary))
        }
    }

    private var title: String {
        if let m = link.mac, link.isConnected { return m.model.isEmpty ? m.name : m.model }
        // 没连上时也用型号（「MacBook Air」），和连上时一致、也不会被截断
        guard let paired = store.pairedMacs.first(where: { $0.id == store.lastMacID }) else { return "连接你的 Mac" }
        return paired.model?.isEmpty == false ? paired.model! : paired.name
    }

    private var detail: String {
        if link.isConnected {
            var parts = [link.mac?.name ?? "Mac"]
            if let ms = link.latencyMs { parts.append("\(ms) ms") }
            parts.append(link.route.map { "已加密 · \($0)" } ?? "已加密")
            return parts.joined(separator: " · ")
        }
        if case .failed(let why) = link.phase { return why }
        return store.pairedMacs.isEmpty ? "在 Mac 上打开 Remo，扫码配对" : "确认 Mac 上的 Remo 正在运行"
    }
}

private struct StatusLabel: LabelStyle {
    var color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 7)).foregroundStyle(color)
            configuration.title.font(.caption.weight(.bold)).foregroundStyle(color == .secondary ? Color.secondary : color)
        }
    }
}

// MARK: - 切换到应用

struct AppDock: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    var columns: Int

    var body: some View {
        let ids = link.visibleFavorites(store.favorites)
        if !ids.isEmpty {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("切换到应用").font(.headline)
                Spacer()
                Button("编辑") { store.layoutsSection = .dock; store.tab = .layouts }
                    .font(.subheadline.weight(.semibold))
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns), spacing: 14) {
                ForEach(ids, id: \.self) { id in
                    Button {
                        link.send(.activateApp(bundleID: id))
                    } label: {
                        VStack(spacing: 6) {
                            AppIconView(bundleID: id, size: 52, ringed: link.frontBundleID == id)
                            Text(link.appName(id))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(link.frontBundleID == id ? Color.accentColor : .primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                    .buttonStyle(PressableStyle())
                    .sensoryFeedback(.selection, trigger: link.frontBundleID == id)
                    .contextMenu {
                        Button("从应用坞移除", systemImage: "minus.circle", role: .destructive) {
                            store.favorites.removeAll { $0 == id }
                        }
                    }
                    .accessibilityLabel("切换到 \(link.appName(id))")
                }
            }
            .disabled(!link.isConnected)
            Text("蓝圈是 Mac 当前的前台应用。点一下切过去，长按可以移除。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .card()
        .transition(.opacity.combined(with: .scale(scale: 0.98)))
        }
    }
}

// MARK: - 常用快捷键（当前布局的前三个）

private struct QuickRow: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    var showTitle = false

    var body: some View {
        let profile = store.profile(for: link.frontBundleID)
        VStack(alignment: .leading, spacing: 10) {
            if showTitle {
                Text("常用（\(profile.name)）").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            }
            HStack(spacing: 8) {
                ForEach(profile.shortcuts.prefix(3)) { s in
                    ShortcutTile(shortcut: s, height: 64)
                }
            }
        }
    }
}

// MARK: - 我的 Mac

private struct MacList: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @Binding var showPairing: Bool
    var showTitle = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showTitle {
                Text("我的 Mac").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            }
            VStack(spacing: 0) {
                ForEach(store.pairedMacs) { mac in
                    row(mac)
                    Divider().padding(.leading, 50)
                }
                Button { showPairing = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "qrcode.viewfinder").font(.title3).frame(width: 26)
                        Text("添加新的 Mac").font(.body.weight(.semibold))
                        Spacer()
                    }
                    .padding(.horizontal, 14).frame(height: 54)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            .card(22)
        }
    }

    private func row(_ mac: PairedMac) -> some View {
        let current = link.connectedMacID == mac.id && link.isConnected
        let nearby = link.discovered.contains { $0.id == mac.id }
        return HStack(spacing: 12) {
            Image(systemName: mac.platform == "windows" ? "pc" : "laptopcomputer").font(.title3).frame(width: 26).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(mac.name).font(.body.weight(.semibold)).lineLimit(1)
                Text(current ? "正在使用" : nearby ? "在附近 · 可以连接" : "不在附近")
                    .font(.caption).foregroundStyle(current ? Color.green : .secondary)
            }
            Spacer()
            if !current {
                Button("连接") { link.connect(mac.id) }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14).frame(height: 60)
        .contextMenu {
            Button("忘记这台 Mac", systemImage: "trash", role: .destructive) {
                if link.connectedMacID == mac.id { link.disconnect() }
                store.forget(mac.id)
            }
        }
    }
}

// MARK: - 提示

private struct AccessibilityWarning: View {
    @Environment(MacLink.self) private var link

    var body: some View {
        if link.isConnected && !link.accessibilityGranted {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Mac 还没给 Remo 授权").font(.headline)
                    Text("在 Mac 上打开 系统设置 › 隐私与安全性 › 辅助功能，打开 Remo。授权前，点击和按键都发不过去。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
        }
    }
}

private struct TipCard: View {
    @State private var index = Int.random(in: 0..<TipCard.tips.count)
    static let tips = [
        "双指轻点就是右键，三指一起滑就能拖窗口、选文字。",
        "手指按住不动半秒再移动，就能拖动窗口或选中文字。",
        "用系统相机扫 Mac 上的二维码，也能直接配对。",
        "横过来用，触控板会变得更大。",
        "在「布局」里可以给每个应用配一套自己的快捷键。",
    ]

    var body: some View {
        HStack(spacing: 12) {
            MascotView(mood: .happy).frame(width: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text("小遥的小提示").font(.subheadline.weight(.bold))
                Text(Self.tips[index]).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .card()
        .onTapGesture { index = (index + 1) % Self.tips.count }
    }
}
