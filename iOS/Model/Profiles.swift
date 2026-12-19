import Foundation
import Observation

/// 按键标签按哪种电脑显示：连着 Windows 时显示 Ctrl+Shift+P，Mac 显示 ⇧⌘P。
/// MacLink 在连上 / 换电脑时更新；界面读它，变了会自动刷新
@Observable
final class KeyStyle {
    static let shared = KeyStyle()
    var windows = false
}

extension KeyCombo {
    /// 界面上显示的样子：跟着当前这台电脑
    var label: String { display(windows: KeyStyle.shared.windows) }
}

/// 快捷键按下去做什么
enum ShortcutAction: Codable, Hashable {
    case key(KeyCombo)
    /// 输入一段文字；submit 为 true 时最后按回车
    case text(String, submit: Bool)

    var badge: String {
        switch self {
        case .key(let k): k.label
        case .text(let s, _): s
        }
    }

    var message: ClientMessage {
        switch self {
        case .key(let k): .key(k)
        case .text(let s, let submit): .text(s, submit: submit)
        }
    }
}

struct Shortcut: Codable, Hashable, Identifiable {
    var id = UUID()
    var title: String
    var action: ShortcutAction
    /// 主按钮（蓝色），比如「发送」
    var prominent = false
}

/// 一个应用的快捷键布局。`bundleID` 为空的是「通用」布局，没有专属布局的应用都用它。
struct Profile: Codable, Hashable, Identifiable {
    var bundleID: String
    var name: String
    var shortcuts: [Shortcut]
    var id: String { bundleID }
    var isGeneric: Bool { bundleID.isEmpty }
}

private func k(_ key: String, _ mods: KeyMod...) -> ShortcutAction { .key(KeyCombo(key: key, mods: mods)) }
private func s(_ title: String, _ action: ShortcutAction, prominent: Bool = false) -> Shortcut {
    Shortcut(title: title, action: action, prominent: prominent)
}

enum DefaultProfiles {
    static let claude = "com.anthropic.claudefordesktop"

    /// 默认固定在「切换到应用」里的应用
    static let favorites = [
        claude, "com.google.antigravity", "com.bytedance.douyin.desktop", "com.apple.Safari",
        "dev.warp.Warp-Stable", "com.microsoft.VSCode", "com.tencent.xinWeChat", "com.bytedance.macos.feishu",
    ]

    static let all: [Profile] = [
        Profile(bundleID: "", name: "通用", shortcuts: [
            s("回车", k("return"), prominent: true), s("Esc", k("escape")), s("复制", k("c", .cmd)), s("粘贴", k("v", .cmd)),
            s("撤销", k("z", .cmd)), s("全选", k("a", .cmd)), s("切换应用", k("tab", .cmd)), s("关闭窗口", k("w", .cmd)),
            s("聚焦搜索", k("space", .cmd)), s("调度中心", k("up", .ctrl)), s("截图", k("4", .cmd, .shift)), s("退出应用", k("q", .cmd)),
        ]),
        Profile(bundleID: claude, name: "Claude", shortcuts: [
            s("发送", k("return"), prominent: true), s("停止", k("escape")), s("允许一次", k("return", .cmd)), s("总是允许", k("return", .cmd, .shift)),
            s("压缩对话", .text("/compact", submit: true)), s("命令面板", k("k", .cmd)), s("上一个会话", k("[", .cmd, .shift)), s("下一个会话", k("]", .cmd, .shift)),
            s("权限模式", k("m", .cmd, .shift)), s("模型菜单", k("i", .cmd, .shift)), s("思考强度", k("e", .cmd, .shift)), s("侧边栏", k("b", .cmd)),
            s("改动面板", k("d", .cmd, .shift)), s("斜杠命令", .text("/", submit: false)), s("删一个词", k("delete", .opt)), s("清空输入", k("a", .cmd)),
        ]),
        Profile(bundleID: "com.google.antigravity", name: "Antigravity", shortcuts: [
            s("发送", k("return"), prominent: true), s("停止", k("escape")), s("接受", k("return", .cmd)), s("拒绝", k("delete", .cmd)),
            s("新对话", k("l", .cmd, .shift)), s("命令面板", k("p", .cmd, .shift)), s("快速打开", k("p", .cmd)), s("侧边栏", k("b", .cmd)),
            s("终端", k("`", .ctrl)), s("保存", k("s", .cmd)), s("查找", k("f", .cmd)), s("撤销", k("z", .cmd)),
        ]),
        Profile(bundleID: "com.bytedance.douyin.desktop", name: "抖音", shortcuts: [
            s("下一个", k("down"), prominent: true), s("上一个", k("up")), s("暂停", k("space")), s("点赞", k("z")),
            s("评论", k("x")), s("收藏", k("c")), s("博主作品", k("f")), s("快进", k("right")),
            s("快退", k("left")), s("退出", k("escape")),
        ]),
        Profile(bundleID: "com.apple.Safari", name: "Safari", shortcuts: [
            s("新标签页", k("t", .cmd), prominent: true), s("刷新", k("r", .cmd)), s("后退", k("[", .cmd)), s("前进", k("]", .cmd)),
            s("页内查找", k("f", .cmd)), s("地址栏", k("l", .cmd)), s("关闭标签", k("w", .cmd)), s("全屏", k("f", .cmd, .ctrl)),
            s("下一个标签", k("]", .cmd, .shift)), s("上一个标签", k("[", .cmd, .shift)), s("向下翻页", k("space")), s("回到顶部", k("up", .cmd)),
        ]),
        Profile(bundleID: "dev.warp.Warp-Stable", name: "Warp", shortcuts: [
            s("回车", k("return"), prominent: true), s("中断", k("c", .ctrl)), s("新标签", k("t", .cmd)), s("清屏", k("k", .cmd)),
            s("上一条", k("up")), s("下一条", k("down")), s("上一个标签", k("[", .cmd, .shift)), s("下一个标签", k("]", .cmd, .shift)),
            s("切换会话", .text("/resume", submit: true)), s("模型菜单", .text("/model", submit: true)), s("命令菜单", .text("/", submit: false)), s("Esc", k("escape")),
        ]),
        Profile(bundleID: "com.microsoft.VSCode", name: "VS Code", shortcuts: [
            s("保存", k("s", .cmd), prominent: true), s("快速打开", k("p", .cmd)), s("命令面板", k("p", .cmd, .shift)), s("侧边栏", k("b", .cmd)),
            s("终端", k("`", .ctrl)), s("查找", k("f", .cmd)), s("全局搜索", k("f", .cmd, .shift)), s("注释", k("/", .cmd)),
            s("撤销", k("z", .cmd)), s("格式化", k("f", .opt, .shift)), s("跳到定义", k("f12")), s("关闭", k("w", .cmd)),
        ]),
    ]
}
