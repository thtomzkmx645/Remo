import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct RemoWidgets: WidgetBundle {
    var body: some Widget {
        RemoIslandActivity()
        RemoVoiceControl()
    }
}

private typealias IslandState = RemoIslandAttributes.ContentState
private let accent = Color(red: 0.04, green: 0.52, blue: 1.0)

private extension IslandState {
    /// 要显示的「等你同意」：正在说话时先不打断
    var shownAsk: IslandAsk? { phase == .listening || phase == .connecting ? nil : ask }
}

// MARK: - 灵动岛 + 锁屏

struct RemoIslandActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RemoIslandAttributes.self) { context in
            LockScreenView(state: context.state, macName: context.attributes.macName)
                .padding(16)
                .activitySystemActionForegroundColor(accent)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    if let ask = s.shownAsk {
                        AskLabel(ask: ask).padding(.leading, 4)
                    } else {
                        TargetLabel(state: s).padding(.leading, 4)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if s.shownAsk == nil {
                        StatusText(state: s)
                            .font(.footnote.weight(.semibold))
                            .padding(.trailing, 4)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let ask = s.shownAsk {
                        AskControls(ask: ask, onDark: true).padding(.top, 2)
                    } else {
                        Controls(state: s, onDark: true).padding(.top, 6)
                    }
                }
            } compactLeading: {
                AppIcon(id: s.shownAsk?.app ?? s.target, size: 22)
            } compactTrailing: {
                CompactStatus(state: s)
            } minimal: {
                CompactStatus(state: s)
            }
            .keylineTint(s.phase == .listening ? .red : s.shownAsk != nil ? .orange : accent)
        }
    }
}

/// 锁屏、横幅
private struct LockScreenView: View {
    let state: IslandState
    let macName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let ask = state.shownAsk {
                AskLabel(ask: ask)
                AskControls(ask: ask, onDark: false)
            } else {
                HStack(spacing: 10) {
                    TargetLabel(state: state)
                    Spacer(minLength: 8)
                    StatusText(state: state)
                        .font(.footnote.weight(.semibold))
                }
                Controls(state: state, onDark: false)
            }
        }
    }
}

/// 哪个应用在等你同意
private struct AskLabel: View {
    let ask: IslandAsk

    var body: some View {
        HStack(spacing: 8) {
            AppIcon(id: ask.app, size: 30)
            VStack(alignment: .leading, spacing: 0) {
                Text(ask.appName).font(.subheadline.weight(.bold))
                Text("在等你同意").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
            }
            .lineLimit(1)
        }
    }
}

/// 问题 + 拒绝 / 同意：点了 Mac 那边直接按对应的按钮
private struct AskControls: View {
    let ask: IslandAsk
    var onDark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !ask.text.isEmpty {
                Text(ask.text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                ForEach(ask.choices, id: \.id) { c in
                    let main = c.id == ask.choices.last(where: \.positive)?.id
                    Button(intent: IslandAnswerIntent(choiceID: c.id, positive: c.positive)) {
                        Text(c.title)
                            .font(.subheadline.weight(.bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .foregroundStyle(main ? .white : c.positive ? accent : (onDark ? .white : .primary))
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(Capsule().fill(
                                main ? accent : c.positive ? accent.opacity(onDark ? 0.28 : 0.14)
                                     : (onDark ? Color.white.opacity(0.16) : Color.secondary.opacity(0.16))))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// 说的话会打到哪个应用
private struct TargetLabel: View {
    let state: IslandState

    var body: some View {
        HStack(spacing: 8) {
            AppIcon(id: state.target, size: 30)
            VStack(alignment: .leading, spacing: 0) {
                Text(IslandApps.entry(state.target)?.name ?? "Mac")
                    .font(.subheadline.weight(.bold))
                Text("Remo").font(.caption2).foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }
    }
}

private struct StatusText: View {
    let state: IslandState

    var body: some View {
        switch state.phase {
        case .listening:
            HStack(spacing: 5) {
                Circle().fill(.red).frame(width: 7, height: 7)
                if let since = state.since {
                    Text(timerInterval: since...since.addingTimeInterval(3600), countsDown: false)
                        .monospacedDigit()
                        .frame(maxWidth: 44, alignment: .trailing)
                } else {
                    Text("正在听")
                }
            }
            .foregroundStyle(.red)
        case .connecting:
            Text("正在连 Mac…").foregroundStyle(.secondary)
        case .done:
            Text(state.message ?? "说完了，可以发送").foregroundStyle(accent)
        case .failed:
            Text(state.message ?? "出了点问题").foregroundStyle(.orange)
        case .ready:
            Text(state.message ?? "点麦克风开始说").foregroundStyle(.secondary)
        }
    }
}

/// 下面一排：切应用 · 发送 · 说话
private struct Controls: View {
    let state: IslandState
    var onDark: Bool

    private var busy: Bool { state.phase == .listening || state.phase == .connecting }

    var body: some View {
        HStack(spacing: 10) {
            ForEach(state.apps, id: \.self) { id in
                Button(intent: IslandSwitchAppIntent(bundleID: id)) {
                    AppIcon(id: id, size: 34)
                        .padding(3)
                        .overlay {
                            if id == state.target {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(accent, lineWidth: 2)
                            }
                        }
                        .opacity(id == state.target ? 1 : 0.7)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切到 \(IslandApps.entry(id)?.name ?? id)")
            }
            Spacer(minLength: 4)
            let sendNow = state.phase == .done
            Button(intent: IslandSendIntent()) {
                Text("发送")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(sendNow || onDark ? .white : accent)
                    .padding(.horizontal, sendNow ? 22 : 16)
                    .frame(height: 44)
                    .background(Capsule().fill(sendNow ? accent : onDark ? Color.white.opacity(0.16) : accent.opacity(0.14)))
            }
            .buttonStyle(.plain)
            Button(intent: IslandVoiceIntent()) {
                Image(systemName: busy ? "stop.fill" : "mic.fill")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(busy ? Color.red : accent))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(busy ? "说完了" : "开始说话")
        }
    }
}

/// 收起时右边：待命是麦克风，听的时候是红色计时
private struct CompactStatus: View {
    let state: IslandState

    var body: some View {
        if state.shownAsk != nil {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
        } else {
            phaseIcon
        }
    }

    @ViewBuilder private var phaseIcon: some View {
        switch state.phase {
        case .listening:
            if let since = state.since {
                Text(timerInterval: since...since.addingTimeInterval(3600), countsDown: false)
                    .monospacedDigit()
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.red)
                    .frame(maxWidth: 36)
            } else {
                Image(systemName: "waveform").foregroundStyle(.red)
            }
        case .connecting:
            Image(systemName: "ellipsis").foregroundStyle(.secondary)
        case .done:
            Image(systemName: "arrow.up.circle.fill").foregroundStyle(accent)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .ready:
            Image(systemName: "mic.fill").foregroundStyle(accent)
        }
    }
}

private struct AppIcon: View {
    let id: String?
    var size: CGFloat

    var body: some View {
        if let e = IslandApps.entry(id) {
            Image(e.asset)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Image(systemName: "mic.fill")
                .font(.system(size: size * 0.5, weight: .bold))
                .foregroundStyle(accent)
                .frame(width: size, height: size)
        }
    }
}

// MARK: - 控制中心 / 操作按钮 / 锁屏按钮

/// 按一下开始说话、再按一下结束：可以放进控制中心，或者设到 iPhone 侧边的操作按钮上
struct RemoVoiceControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "app.remo.ios.voice") {
            ControlWidgetButton(action: IslandVoiceIntent()) {
                Label("Remo 说话", systemImage: "mic.fill")
            }
        }
        .displayName("Remo 说话")
        .description("对 Mac 说话：按一下开始，再按一下结束。")
    }
}
