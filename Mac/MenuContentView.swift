import AppKit
import SwiftUI

/// 菜单栏弹出面板
struct MenuContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            MenuDivider()
            devices
            MenuDivider()
            accessibility
            MenuDivider()
            push
            MenuDivider()
            MenuRow(title: "配对新 iPhone…", systemImage: "qrcode") {
                dismiss()
                openWindow(id: PairingView.windowID)
                NSApp.activate()
            }
            launchAtLogin
            MenuDivider()
            MenuRow(title: "退出 Remo", systemImage: "power", shortcut: "⌘Q") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(6)
        .frame(width: 300)
        .onAppear { model.refreshStatus() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("Remo").font(.headline)
                Text(statusLine).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Circle()
                .fill(model.devices.isEmpty ? Color.secondary.opacity(0.4) : .green)
                .frame(width: 8, height: 8)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var statusLine: String {
        if !model.devices.isEmpty { return "已连接 \(model.devices.count) 台 iPhone" }
        return model.port == nil ? "正在启动…" : "等待 iPhone 连接"
    }

    @ViewBuilder
    private var devices: some View {
        SectionTitle("iPhone")
        if model.devices.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "iphone.slash").frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text("没有已连接的 iPhone")
                    Text("在 iPhone 上打开 Remo 会自动连接").font(.caption)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        } else {
            ForEach(model.devices) { device in
                HStack(spacing: 8) {
                    Image(systemName: "iphone").frame(width: 18)
                    Text(device.name).lineLimit(1)
                    Spacer()
                    Text("已连接").font(.caption).foregroundStyle(.green)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
        }
    }

    @ViewBuilder
    private var accessibility: some View {
        SectionTitle("权限")
        if model.accessibilityGranted {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield.fill").foregroundStyle(.green).frame(width: 18)
                Text("辅助功能已开启")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(width: 18)
                    Text("需要辅助功能权限").fontWeight(.medium)
                }
                Text("在「隐私与安全性 › 辅助功能」里打开 Remo，才能控制鼠标和键盘。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 26)
                Button("打开系统设置…") {
                    dismiss()
                    model.openAccessibilitySettings()
                }
                .controlSize(.small)
                .padding(.leading, 26)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
    }

    /// 灵动岛推送：Remo 在手机后台时，Claude 等你同意也能推到灵动岛
    @ViewBuilder
    private var push: some View {
        SectionTitle("灵动岛推送")
        switch model.pushStatus {
        case .ready:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).frame(width: 18)
                Text("已接通")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            MenuRow(title: "发一条测试推送", systemImage: "bell.badge") { model.testPush() }
        case .waitingPhone:
            pushNote(icon: "iphone", tint: .secondary, title: "已导入密钥",
                     detail: "在 iPhone 上打开一次 Remo，它会把灵动岛的推送 token 交过来。")
        case .failed(let reason):
            pushNote(icon: "exclamationmark.triangle.fill", tint: .orange, title: "推送失败", detail: reason)
            MenuRow(title: "重新导入推送密钥…", systemImage: "key") { dismiss(); model.importPushKey() }
        case .noKey:
            pushNote(icon: "bell.slash", tint: .secondary, title: "还没接通",
                     detail: "Remo 在手机后台时，Claude 等你同意也能推到灵动岛。需要付费 Apple 开发者账号建的推送密钥（.p8）。")
            MenuRow(title: "导入推送密钥…", systemImage: "key") { dismiss(); model.importPushKey() }
        }
    }

    private func pushNote(icon: String, tint: Color, title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(tint).frame(width: 18)
                Text(title).fontWeight(.medium)
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 26)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private var launchAtLogin: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.badge.checkmark").frame(width: 18)
            Text("登录时启动")
            Spacer()
            Toggle("登录时启动", isOn: Binding(get: { model.launchAtLogin },
                                           set: { model.setLaunchAtLogin($0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}

/// 像菜单项一样的一行按钮：悬停高亮
private struct MenuRow: View {
    let title: String
    let systemImage: String
    var shortcut: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage).frame(width: 18)
                Text(title)
                Spacer()
                if let shortcut { Text(shortcut).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.09) : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .padding(.bottom, 2)
    }
}

private struct MenuDivider: View {
    var body: some View {
        Divider().padding(.horizontal, 8).padding(.vertical, 5)
    }
}
