import SwiftUI

struct SettingsView: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @State private var showPairing = false

    /// 「6 ms · 偶尔 14 ms」：中位数 + 最近几秒里偶尔会到的延迟
    private var latencyText: String {
        guard let ms = link.latencyMs else { return "—" }
        if let worst = link.latencyWorstMs, worst > ms + 2 { return "\(ms) ms · 偶尔 \(worst) ms" }
        return "\(ms) ms"
    }

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                ForEach(store.pairedMacs) { mac in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mac.name)
                            Text(status(mac)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if link.connectedMacID == mac.id && link.isConnected {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Button("连接") { link.connect(mac.id) }.buttonStyle(.borderless)
                        }
                    }
                    .swipeActions {
                        Button("忘记", role: .destructive) {
                            if link.connectedMacID == mac.id { link.disconnect() }
                            store.forget(mac.id)
                        }
                    }
                }
                Button("添加 Mac", systemImage: "qrcode.viewfinder") { showPairing = true }
                if link.isConnected {
                    LabeledContent("延迟", value: latencyText)
                    LabeledContent("链路", value: link.route ?? "—")
                    LabeledContent("指针通道", value: link.fastActive ? "UDP 快速通道" : "TCP")
                }
            } header: {
                Text("连接")
            } footer: {
                Text("手机和 Mac 之间的数据全程加密，只有扫过二维码的设备能连上。同一个 Wi‑Fi 下走局域网；不在同一个网络时，会用苹果的点对点直连（和隔空投送同一种技术）。")
            }

            Section("触控板") {
                slider("指针速度", $store.settings.trackpad.pointerSpeed, 0.4...3, "%.1f×")
                slider("加速度", $store.settings.trackpad.acceleration, 0...1.5, "%.1f")
                slider("滚动速度", $store.settings.trackpad.scrollSpeed, 0.3...3, "%.1f×")
                Toggle("轻点单击", isOn: $store.settings.trackpad.tapToClick)
                Toggle("惯性滚动", isOn: $store.settings.trackpad.momentum)
                Toggle("手势和 Mac 的触控板一样", isOn: $store.settings.trackpad.followMac)
            }

            Section("触感") {
                Toggle("按键触感", isOn: $store.settings.haptics)
                if store.settings.haptics {
                    slider("触感强度", $store.settings.hapticStrength, 0...1, "%.0f", scale: 100, suffix: "%")
                }
            }

            Section {
                if hasWindows {
                    if hasMac || store.pairedMacs.isEmpty {
                        NavigationLink {
                            Form { KeyComboEditor(combo: $store.settings.voiceKey) }
                                .navigationTitle("Mac 上的语音键")
                        } label: {
                            LabeledContent("Mac 上的语音键", value: store.settings.voiceKey.display)
                        }
                    }
                    NavigationLink {
                        WindowsVoiceKeyView()
                    } label: {
                        LabeledContent("Windows 上的语音键", value: windowsVoiceLabel)
                    }
                } else {
                    NavigationLink {
                        Form { KeyComboEditor(combo: $store.settings.voiceKey) }
                            .navigationTitle("语音键")
                    } label: {
                        LabeledContent("语音键", value: store.settings.voiceKey.label)
                    }
                }
                Toggle("用手机麦克风", isOn: $store.settings.usePhoneMic)
                if store.settings.usePhoneMic, link.isConnected, !link.macSupportsPhoneMic {
                    Label("这台 Mac 没装虚拟麦克风驱动，会用 Mac 自己的麦克风", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                }
                Toggle("松开后自动发送", isOn: $store.settings.submitAfterVoice)
            } header: {
                Text("语音输入")
            } footer: {
                Text("按住「按住说话」时，Mac 上会一直按住这个键，松开就松开。把它设成 Mac 上语音输入工具的快捷键。\n打开「用手机麦克风」后，从手机按住说话时用 iPhone 收音，声音实时传给 Mac；在 Mac 上直接说话还是用 Mac 选的麦克风。")
            }

            Section("显示") {
                Toggle("连接时屏幕常亮", isOn: $store.settings.keepAwake)
                Toggle("左手模式（横屏导航放右边）", isOn: $store.settings.leftHanded)
                Toggle("显示小遥", isOn: $store.settings.showMascot)
            }

            Section("关于") {
                LabeledContent("版本", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")
                Button("恢复默认快捷键布局", role: .destructive) { store.profiles = DefaultProfiles.all }
            }
        }
        .navigationTitle("设置")
        .sheet(isPresented: $showPairing) { PairingView() }
    }

    private var hasWindows: Bool { store.pairedMacs.contains { $0.platform == "windows" } }
    private var hasMac: Bool { store.pairedMacs.contains { $0.platform != "windows" } }
    private var windowsVoiceLabel: String {
        store.settings.windowsVoiceKey?.windowsNativeLabel ?? store.settings.voiceKey.display(windows: true)
    }

    private func status(_ mac: PairedMac) -> String {
        if link.connectedMacID == mac.id && link.isConnected { return [mac.model, "正在使用"].compactMap { $0 }.joined(separator: " · ") }
        return link.discovered.contains { $0.id == mac.id } ? "在附近" : "不在附近"
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ fmt: String,
                        scale: Double = 1, suffix: String = "") -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: fmt, value.wrappedValue * scale) + suffix).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: value, in: range)
        }
    }
}

/// 「Windows 上的语音键」：直接用 Windows 的键名（Win、Ctrl、Alt），可以只按住一个修饰键（比如右 Ctrl）
struct WindowsVoiceKeyView: View {
    @Environment(Store.self) private var store
    @State private var custom = ""

    private static let mods: [(KeyMod, String)] = [(.cmd, "Win"), (.ctrl, "Ctrl"), (.opt, "Alt"), (.shift, "Shift")]
    private static let keys: [(String, String)] = [
        ("rctrl", "右 Ctrl"), ("ropt", "右 Alt"), ("ctrl", "Ctrl"), ("opt", "Alt"), ("cmd", "Win"), ("shift", "Shift"),
    ] + KeyComboEditor.specialKeys

    var body: some View {
        @Bindable var store = store
        let own = Binding<Bool>(
            get: { store.settings.windowsVoiceKey != nil },
            set: { store.settings.windowsVoiceKey = $0 ? KeyCombo(key: "h", mods: [.cmd]) : nil })
        Form {
            Section {
                Toggle("单独设一个", isOn: own)
            } footer: {
                Text(own.wrappedValue ? "按住说话时，Windows 上会一直按住这个键，松开就松开。设成 Windows 上语音输入工具的快捷键。"
                     : "现在用的是 Mac 上的语音键翻译过去的：\(store.settings.voiceKey.display(windows: true))。")
            }
            if let combo = store.settings.windowsVoiceKey {
                Section {
                    HStack(spacing: 8) {
                        ForEach(Self.mods, id: \.0) { m, name in
                            let on = combo.mods.contains(m)
                            Button {
                                var c = combo
                                if on { c.mods.removeAll { $0 == m } } else { c.mods.append(m) }
                                store.settings.windowsVoiceKey = c
                            } label: {
                                Text(name).font(.callout.weight(.semibold))
                                    .frame(maxWidth: .infinity).frame(height: 40)
                                    .foregroundStyle(on ? Color.white : Color.primary)
                                    .background(on ? Color.accentColor : Color(.tertiarySystemFill),
                                                in: .rect(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    Picker("主键", selection: Binding(get: { combo.key }, set: { k in
                        var c = combo
                        c.key = k
                        store.settings.windowsVoiceKey = c
                    })) {
                        ForEach(Self.keys, id: \.0) { Text($0.1).tag($0.0) }
                        if !Self.keys.contains(where: { $0.0 == combo.key }) {
                            Text(combo.key.uppercased()).tag(combo.key)
                        }
                    }
                    TextField("或者输入一个字母、数字、符号", text: $custom)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: custom) { _, v in
                            guard let ch = v.last else { return }
                            var c = combo
                            c.key = String(ch).lowercased()
                            store.settings.windowsVoiceKey = c
                            custom = ""
                        }
                    LabeledContent("效果", value: combo.windowsNativeLabel)
                } footer: {
                    Text("只按住一个修饰键（比如按住右 Ctrl）：在「主键」里选它，上面的都不选。Windows 自带的语音输入是 Win+H。")
                }
            }
        }
        .navigationTitle("Windows 上的语音键")
    }
}
