import SwiftUI

struct ShortcutsView: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @Environment(\.verticalSizeClass) private var vSize
    @State private var draft = ""

    private var profile: Profile { store.currentProfile(front: link.frontBundleID) }

    var body: some View {
        Group {
            if vSize == .compact { landscape } else { portrait }
        }
        .background(Color.pageBackground)
        .disabled(!link.isConnected)
    }

    // MARK: 竖屏

    private var portrait: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("快捷键").font(.system(size: 30, weight: .bold))
                    Spacer()
                    ProfileMenu(current: profile)
                }
                .padding(.horizontal, 4)
                AppChips()
                grid(columns: 3)
                ComposeBar(draft: $draft)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: 横屏：左边按键网格，右边大语音键

    private var landscape: some View {
        HStack(spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Text("快捷键").font(.title2.bold())
                        AppChips()
                        ProfileMenu(current: profile)
                    }
                    grid(columns: 4)
                    ComposeBar(draft: $draft)
                }
                .padding(.vertical, 12)
            }
            VStack(spacing: 8) {
                VoiceButton(style: .tall)
                Button {
                    link.send(.key(KeyCombo(key: "escape")))
                    Haptics.tap()
                } label: {
                    Text("停止").font(.headline).frame(maxWidth: .infinity).frame(height: 52)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .frame(width: 150)
            .padding(.vertical, 12)
        }
        .padding(.trailing, 8)
    }

    private func grid(columns: Int) -> some View {
        ShortcutGrid(profile: profile, columns: columns)
    }
}

extension Store {
    /// 现在用的布局：手动选了就用选的，否则跟随 Mac 前台应用
    func currentProfile(front: String?) -> Profile {
        if let id = pinnedProfileID, let p = profiles.first(where: { $0.id == id }) { return p }
        return profile(for: front)
    }
}

/// 一个布局的全部快捷键（快捷键页和底部展开的面板共用）
struct ShortcutGrid: View {
    var profile: Profile
    var columns: Int
    var tileHeight: CGFloat = 76

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
            ForEach(profile.shortcuts) { s in
                ShortcutTile(shortcut: s, height: tileHeight)
            }
        }
        .animation(.snappy, value: profile.id)
    }
}

/// 一个快捷键按钮
struct ShortcutTile: View {
    @Environment(MacLink.self) private var link
    var shortcut: Shortcut
    var height: CGFloat = 76

    var body: some View {
        Button {
            link.send(shortcut.action.message)
            Haptics.tap()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Text(shortcut.title)
                    .font(.system(size: 15, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Text(shortcut.action.badge)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(shortcut.prominent ? Color.white.opacity(0.22) : Color(.tertiarySystemFill),
                                in: .rect(cornerRadius: 7, style: .continuous))
            }
            .foregroundStyle(shortcut.prominent ? Color.white : Color.primary)
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
            .background(shortcut.prominent ? Color.accentColor : Color.cardBackground,
                        in: .rect(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .accessibilityHint(shortcut.action.badge)
    }
}

/// 顶部应用图标：点一下把 Mac 切过去，布局也会跟着切
struct AppChips: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link

    var body: some View {
        let ids = link.visibleFavorites(store.favorites)
        if !ids.isEmpty {
        ScrollView(.horizontal) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(ids, id: \.self) { id in
                        let front = link.frontBundleID == id
                        Button {
                            store.pinnedProfileID = nil
                            link.send(.activateApp(bundleID: id))
                            Haptics.tap()
                        } label: {
                            HStack(spacing: 7) {
                                AppIconView(bundleID: id, size: 30)
                                if front {
                                    Text(link.appName(id)).font(.subheadline.weight(.bold)).foregroundStyle(.white)
                                }
                            }
                            .padding(.leading, 4)
                            .padding(.trailing, front ? 12 : 4)
                            .frame(height: 38)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(front ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: .capsule)
                        .accessibilityLabel("切换到 \(link.appName(id))")
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .scrollIndicators(.hidden)
        .animation(.snappy, value: link.frontBundleID)
        }
    }
}

/// 选择布局：默认跟随 Mac 前台应用
struct ProfileMenu: View {
    @Environment(Store.self) private var store
    var current: Profile

    var body: some View {
        Menu {
            Button {
                store.pinnedProfileID = nil
            } label: {
                Label("跟随前台应用", systemImage: store.pinnedProfileID == nil ? "checkmark" : "arrow.triangle.2.circlepath")
            }
            Divider()
            ForEach(store.profiles) { p in
                Button {
                    store.pinnedProfileID = p.id
                } label: {
                    if store.pinnedProfileID == p.id { Label(p.name, systemImage: "checkmark") } else { Text(p.name) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(current.name)
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.bold))
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12).frame(height: 34)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .tint(.primary)
    }
}

/// 打字发到 Mac
struct ComposeBar: View {
    @Environment(MacLink.self) private var link
    @Binding var draft: String

    var body: some View {
        HStack(spacing: 8) {
            TextField("打字，直接发到 Mac 输入框…", text: $draft)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .card(23)
                .submitLabel(.send)
                .onSubmit(send)
            Button(action: send) {
                Image(systemName: "arrow.up").font(.system(size: 17, weight: .bold))
                    .frame(width: 46, height: 46)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .disabled(draft.isEmpty)
            .accessibilityLabel("发送")
        }
    }

    private func send() {
        guard !draft.isEmpty else { return }
        link.send(.text(draft, submit: true))
        draft = ""
        Haptics.tap()
    }
}
