import SwiftUI

struct LayoutsView: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @Environment(\.verticalSizeClass) private var vSize
    @State private var selectedID: String?
    @State private var editing: EditingShortcut?
    @State private var addingProfile = false

    private var selected: Profile {
        let id = selectedID ?? link.frontBundleID ?? DefaultProfiles.claude
        return store.profiles.first { $0.id == id } ?? store.profile(for: nil)
    }

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            VStack(spacing: 0) {
                Picker("编辑内容", selection: $store.layoutsSection) {
                    ForEach(LayoutsSection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

                switch store.layoutsSection {
                case .shortcuts: shortcutsSection
                case .gestures: GesturesList()
                case .dock: DockEditor()
                }
            }
            .background(Color.pageBackground)
            .navigationTitle("布局")
            .navigationBarTitleDisplayMode(vSize == .compact ? .inline : .large)
            .toolbar {
                if store.layoutsSection == .shortcuts {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("给某个应用新建布局", systemImage: "plus.square.on.square") { addingProfile = true }
                            Button("在「\(selected.name)」里加一个键", systemImage: "plus") {
                                editing = EditingShortcut(profileID: selected.id, shortcut: Shortcut(title: "", action: .key(KeyCombo(key: "return"))))
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("新建")
                    }
                }
            }
            .sheet(item: $editing) { e in
                let name = store.profiles.first { $0.id == e.profileID }?.name ?? ""
                ShortcutEditor(shortcut: e.shortcut, profileName: name) { saved in
                    guard var p = store.profiles.first(where: { $0.id == e.profileID }) else { return }
                    if let i = p.shortcuts.firstIndex(where: { $0.id == saved.id }) { p.shortcuts[i] = saved } else { p.shortcuts.append(saved) }
                    store.update(p)
                } onDelete: { id in
                    guard var p = store.profiles.first(where: { $0.id == e.profileID }) else { return }
                    p.shortcuts.removeAll { $0.id == id }
                    store.update(p)
                }
            }
            .sheet(isPresented: $addingProfile) {
                NewProfileSheet { p in
                    store.update(p)
                    selectedID = p.id
                }
            }
        }
    }

    // MARK: 快捷键面板：竖屏上下排列，横屏左右分栏

    @ViewBuilder private var shortcutsSection: some View {
        if vSize == .compact {
            HStack(spacing: 0) {
                List(selection: Binding(get: { selected.id }, set: { selectedID = $0 })) {
                    ForEach(store.profiles) { p in profileRow(p).tag(p.id) }
                }
                .frame(width: 240)
                shortcutList
            }
        } else {
            VStack(spacing: 0) {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(store.profiles) { p in
                            Button { selectedID = p.id } label: { profileRow(p) }
                                .buttonStyle(.plain)
                                .padding(.horizontal, 10).frame(height: 56)
                                .background(p.id == selected.id ? Color.cardBackground : .clear, in: .rect(cornerRadius: 18, style: .continuous))
                                .overlay {
                                    if p.id == selected.id {
                                        RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2)
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.hidden)
                shortcutList
            }
        }
    }

    private func profileRow(_ p: Profile) -> some View {
        HStack(spacing: 10) {
            if p.isGeneric {
                Image(systemName: "square.grid.2x2").font(.title3).frame(width: 34, height: 34)
                    .background(.quaternary, in: .rect(cornerRadius: 9, style: .continuous))
            } else {
                AppIconView(bundleID: p.bundleID, size: 34)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(p.name).font(.subheadline.weight(.bold)).lineLimit(1)
                Text(link.frontBundleID == p.bundleID ? "正在使用" : "\(p.shortcuts.count) 个键")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(link.frontBundleID == p.bundleID ? Color.accentColor : .secondary)
            }
        }
    }

    private var shortcutList: some View {
        List {
            Section {
                ForEach(selected.shortcuts) { s in
                    Button {
                        // 开始编辑就固定住当前布局，不再跟着 Mac 前台应用跳
                        selectedID = selected.id
                        editing = EditingShortcut(profileID: selected.id, shortcut: s)
                    } label: {
                        HStack(spacing: 10) {
                            if s.prominent {
                                Image(systemName: "star.fill").font(.caption).foregroundStyle(Color.accentColor).frame(width: 18)
                            } else {
                                Color.clear.frame(width: 18)
                            }
                            Text(s.title).foregroundStyle(.primary)
                            Spacer()
                            Text(s.action.badge)
                                .font(.system(.caption, design: .rounded).weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
                .onMove { from, to in
                    selectedID = selected.id
                    var p = selected
                    p.shortcuts.move(fromOffsets: from, toOffset: to)
                    store.update(p)
                }
                .onDelete { idx in
                    selectedID = selected.id
                    var p = selected
                    p.shortcuts.remove(atOffsets: idx)
                    store.update(p)
                }
            } header: {
                Text(selected.isGeneric ? "没有专属布局的应用都用「通用」" : "Mac 切到 \(selected.name) 时自动使用")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("点一行修改，左滑删除，按住拖动排序。前三个会出现在主页的「常用」里。")
                    if !selected.isGeneric {
                        Button("删除这个布局", role: .destructive) {
                            store.removeProfile(selected.id)
                            selectedID = nil
                        }
                        .font(.footnote.weight(.semibold))
                    }
                }
            }
        }
        .environment(\.editMode, .constant(.inactive))
    }
}

private struct EditingShortcut: Identifiable {
    var profileID: String
    var shortcut: Shortcut
    var id: UUID { shortcut.id }
}

// MARK: - 触控板手势

private struct GesturesList: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link

    var body: some View {
        @Bindable var store = store
        let t = store.settings.trackpad
        let macPrefs = link.mac?.trackpad
        // 正在跟随一台有触控板的 Mac
        let synced = t.followMac && macPrefs?.hasTrackpad == true
        List {
            Section {
                Toggle(isOn: $store.settings.trackpad.followMac) {
                    label("laptopcomputer", "和 Mac 的触控板一样", followDetail(t, macPrefs))
                }
                .onChange(of: store.settings.trackpad.followMac) { _, on in
                    if on, let p = macPrefs, p.hasTrackpad { store.settings.trackpad.apply(p) }
                }
            } footer: {
                if synced {
                    Text("下面的手势和 Mac 上一样；在 Mac 的「系统设置 → 触控板」里改了，手机下次连上会跟着变。在这里改任何一项，就变成手机单独设置。")
                }
            }
            Section("一指") {
                row("hand.point.up.left", "移动", "移动指针")
                Toggle(isOn: $store.settings.trackpad.tapToClick) { label("hand.tap", "轻点", "左键单击，连点就是双击") }
                row("hand.draw", "按住半秒再移动", "拖动（选文字、拖窗口）")
            }
            Section("两指") {
                row("arrow.up.and.down", "移动", "滚动")
                Toggle(isOn: local(\.secondaryClick)) { label("hand.tap", "轻点", "右键") }
                Toggle(isOn: local(\.pinchZoom)) { label("arrow.up.left.and.arrow.down.right", "捏合", "放大缩小（⌘+ / ⌘−）") }
                Toggle(isOn: local(\.naturalScroll)) { label("arrow.up.arrow.down", "自然滚动", "内容跟着手指走") }
                Toggle(isOn: $store.settings.trackpad.momentum) { label("wind", "松手后继续滚", "惯性滚动") }
            }
            Section("三指 / 四指") {
                Toggle(isOn: local(\.threeFingerDrag)) { label("hand.draw", "三指拖移", "三指一起移动就是按住左键拖：拖窗口、选文字") }
                fingerPicker("rectangle.split.3x1", "左右滑", "切换桌面和全屏应用", \.spacesFingers, t.threeFingerDrag)
                fingerPicker("rectangle.3.group", "上滑 / 下滑", "调度中心 / 当前应用的所有窗口", \.missionFingers, t.threeFingerDrag)
            }
        }
    }

    private func followDetail(_ t: TrackpadSettings, _ p: MacTrackpadPrefs?) -> String {
        guard t.followMac else { return "关着：用下面在手机上的设置" }
        guard let p else {
            if link.isWindows { return "Windows 不同步触控板设置，用下面在手机上的设置" }
            return link.isConnected ? "这台 Mac 的 Remo 版本太旧，读不到设置" : "连上 Mac 后自动同步"
        }
        guard p.hasTrackpad else { return "这台 Mac 没有触控板，用下面在手机上的设置" }
        return "已同步「\(link.mac?.name ?? "电脑")」的设置"
    }

    /// 在手机上改了某项手势：不再跟随 Mac（不然下次连上又被改回去）
    private func local<T>(_ kp: WritableKeyPath<TrackpadSettings, T>) -> Binding<T> {
        Binding(get: { store.settings.trackpad[keyPath: kp] },
                set: {
                    store.settings.trackpad[keyPath: kp] = $0
                    store.settings.trackpad.followMac = false
                })
    }

    private func fingerPicker(_ symbol: String, _ title: String, _ detail: String,
                              _ kp: WritableKeyPath<TrackpadSettings, Int>, _ threeDrag: Bool) -> some View {
        Picker(selection: local(kp)) {
            if !threeDrag { Text("三指").tag(3) }
            Text("四指").tag(4)
            Text("关").tag(0)
        } label: {
            label(symbol, title, detail)
        }
        .onChange(of: threeDrag) { _, on in
            // 三指拖移占用了三指：三指滑动改成四指（和 Mac 一样）
            if on, store.settings.trackpad[keyPath: kp] == 3 { store.settings.trackpad[keyPath: kp] = 4 }
        }
    }

    private func label(_ symbol: String, _ title: String, _ detail: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(Color.accentColor)
        }
    }

    private func row(_ symbol: String, _ title: String, _ detail: String) -> some View {
        label(symbol, title, detail)
    }
}

// MARK: - 应用坞

private struct DockEditor: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link

    var body: some View {
        @Bindable var store = store
        List {
            Section {
                ForEach(store.favorites, id: \.self) { id in
                    HStack(spacing: 12) {
                        AppIconView(bundleID: id, size: 34)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(link.appName(id))
                            if !link.apps.isEmpty, !link.apps.contains(where: { $0.bundleID == id }) {
                                Text("这台 Mac 上没有，不会显示").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onMove { store.favorites.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { store.favorites.remove(atOffsets: $0) }
            } header: {
                Text("主页和触控板上的应用图标")
            } footer: {
                Text("按住拖动排序，左滑移除。点图标会让 Mac 切到这个应用，没打开的会自动打开。")
            }
            let others = link.apps.filter { !store.favorites.contains($0.bundleID) }
            if !others.isEmpty {
                Section("Mac 上正在运行") {
                    ForEach(others) { app in
                        Button {
                            store.favorites.append(app.bundleID)
                        } label: {
                            HStack(spacing: 12) {
                                AppIconView(bundleID: app.bundleID, size: 34)
                                Text(app.name).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "plus.circle.fill").foregroundStyle(.green).font(.title3)
                            }
                        }
                    }
                }
            } else if !link.isConnected {
                Section { Text("连上 Mac 后，这里会列出 Mac 上正在运行的应用，点一下就能加进来。").foregroundStyle(.secondary) }
            }
        }
    }
}

// MARK: - 新建布局

private struct NewProfileSheet: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @Environment(\.dismiss) private var dismiss
    var onCreate: (Profile) -> Void

    var body: some View {
        NavigationStack {
            List {
                let candidates = link.apps.filter { a in !store.profiles.contains { $0.bundleID == a.bundleID } }
                if candidates.isEmpty {
                    Text(link.isConnected ? "Mac 上打开的应用都已经有布局了。" : "先连上 Mac，才能选择应用。")
                        .foregroundStyle(.secondary)
                }
                ForEach(candidates) { app in
                    Button {
                        // 以通用布局为起点
                        onCreate(Profile(bundleID: app.bundleID, name: app.name, shortcuts: store.profile(for: nil).shortcuts.map {
                            var s = $0; s.id = UUID(); return s
                        }))
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            AppIconView(bundleID: app.bundleID, size: 34)
                            Text(app.name).foregroundStyle(.primary)
                        }
                    }
                }
            }
            .navigationTitle("给哪个应用建布局")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - 编辑一个快捷键

struct ShortcutEditor: View {
    @Environment(MacLink.self) private var link
    @Environment(\.dismiss) private var dismiss
    @State var shortcut: Shortcut
    var profileName: String
    var onSave: (Shortcut) -> Void
    var onDelete: (UUID) -> Void

    private enum Kind: String, CaseIterable { case key = "组合键", text = "输入文字" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("按钮上显示的名字", text: $shortcut.title)
                    Toggle("设为主按钮（蓝色）", isOn: $shortcut.prominent)
                }
                Section {
                    Picker("类型", selection: kind) {
                        ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    switch shortcut.action {
                    case .key:
                        KeyComboEditor(combo: comboBinding)
                    case .text(let s, let submit):
                        TextField("比如 /compact", text: Binding(get: { s }, set: { shortcut.action = .text($0, submit: submit) }))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Toggle("输入后按回车", isOn: Binding(get: { submit }, set: { shortcut.action = .text(s, submit: $0) }))
                    }
                } header: {
                    Text("按下去做什么")
                }
                Section {
                    Button("在 Mac 上试一下", systemImage: "play.fill") { link.send(shortcut.action.message) }
                        .disabled(!link.isConnected)
                    if !shortcut.title.isEmpty {
                        Button("删除这个键", systemImage: "trash", role: .destructive) {
                            onDelete(shortcut.id); dismiss()
                        }
                    }
                }
            }
            .navigationTitle(profileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { onSave(shortcut); dismiss() }
                        .disabled(shortcut.title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private var kind: Binding<Kind> {
        Binding {
            if case .text = shortcut.action { return .text } else { return .key }
        } set: { k in
            switch k {
            case .key: if case .text = shortcut.action { shortcut.action = .key(KeyCombo(key: "return")) }
            case .text: if case .key = shortcut.action { shortcut.action = .text("", submit: true) }
            }
        }
    }

    private var comboBinding: Binding<KeyCombo> {
        Binding {
            if case .key(let k) = shortcut.action { return k }
            return KeyCombo(key: "return")
        } set: { shortcut.action = .key($0) }
    }
}

/// 选修饰键 + 主键
struct KeyComboEditor: View {
    @Binding var combo: KeyCombo
    @State private var custom = ""

    static let specialKeys: [(String, String)] = [
        ("return", "回车 ↵"), ("escape", "Esc"), ("tab", "Tab ⇥"), ("space", "空格"), ("delete", "删除 ⌫"),
        ("forwarddelete", "向前删除 ⌦"), ("up", "↑"), ("down", "↓"), ("left", "←"), ("right", "→"),
        ("home", "Home"), ("end", "End"), ("pageup", "Page Up"), ("pagedown", "Page Down"),
    ] + (1...12).map { ("f\($0)", "F\($0)") }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(KeyMod.allCases, id: \.self) { m in
                let on = combo.mods.contains(m)
                Button {
                    if on { combo.mods.removeAll { $0 == m } } else { combo.mods.append(m) }
                } label: {
                    Text(m.symbol).font(.title3.weight(.semibold))
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .foregroundStyle(on ? Color.white : Color.primary)
                        .background(on ? Color.accentColor : Color(.tertiarySystemFill), in: .rect(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        Picker("主键", selection: $combo.key) {
            ForEach(Self.specialKeys, id: \.0) { Text($0.1).tag($0.0) }
            if !Self.specialKeys.contains(where: { $0.0 == combo.key }) {
                Text(combo.key.uppercased()).tag(combo.key)
            }
        }
        TextField("或者输入一个字母、数字、符号", text: $custom)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onChange(of: custom) { _, v in
                guard let c = v.last else { return }
                combo.key = String(c).lowercased()
                custom = ""
            }
        LabeledContent("效果", value: combo.label)
    }
}
