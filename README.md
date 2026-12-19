<p align="center">
  <img src="iOS/Assets.xcassets/mascot-happy.imageset/mascot-happy.png" width="150" alt="Remo">
</p>

<h1 align="center">Remo</h1>

<p align="center">用 iPhone 无线遥控 Mac：触控板、按应用切换的快捷键、语音输入，以及 Claude、Codex 等应用的权限确认。</p>

> [!IMPORTANT]
> - 目前仅支持 iPhone 与 Mac 之间互联。Windows 版正在开发中，详见 [Windows 版（开发中）](#windows-版开发中)；暂不支持 iPad 和 Android。
> - 语音识别依赖 Mac 上的 [Chatterfly](https://chatterfly.tencent.com/)（腾讯 AI 语音输入法），Remo 本身不做语音识别。详见 [配置语音输入](#5-配置语音输入)。

<p align="center">
  <img src="docs/screenshots/01-home.png" width="230" alt="主页">
  <img src="docs/screenshots/02-trackpad.png" width="230" alt="触控板">
  <img src="docs/screenshots/08-island.png" width="230" alt="灵动岛上的权限确认">
</p>

## 功能

- **触控板**：支持单指移动、轻点、按住拖动，双指滚动（带惯性）、右键和捏合缩放，三指拖移，以及切换桌面、调度中心等多指手势。手势默认与 Mac「系统设置 › 触控板」保持一致，支持竖屏和横屏。
- **快捷键面板**：根据 Mac 的前台应用自动切换对应的快捷键布局（内置 Claude、Codex、Antigravity、Safari、VS Code、Warp 等），所有按键均可自定义。支持直接向 Mac 当前输入框发送文字。
- **应用切换**：点击图标将对应应用切到前台；三指左右滑动切换上一个 / 下一个应用。
- **语音输入**：按住「按住说话」期间，Mac 上保持按下语音快捷键，由 Chatterfly 完成识别。语音快捷键自动读取 Chatterfly 的设置，也可手动指定。松开后输入文字，左滑取消，右滑则在文字输入完成后自动发送。可选用 iPhone 麦克风收音。
- **权限确认**：Claude、Codex、ChatGPT、Antigravity 请求权限（如运行命令）时，iPhone 和灵动岛上会显示对应按钮，可直接允许或拒绝，无需切换到 Mac。
- **灵动岛与控制中心**：Remo 在后台时，可在灵动岛上切换应用、发送和语音输入；控制中心可添加「对 Mac 说话」控件。
- **连接**：同一 Wi‑Fi 下通过局域网连接，没有共同网络时使用点对点直连（AWDL），连接数据线时自动切换到有线。所有连接均加密，仅限扫码配对过的设备。

## 截图

### iPhone

| 主页 | 触控板 | 触控板（横屏） |
| :---: | :---: | :---: |
| <img src="docs/screenshots/01-home.png" width="240"> | <img src="docs/screenshots/02-trackpad.png" width="240"> | <img src="docs/screenshots/03-trackpad-landscape.png" width="360"> |
| 应用切换、常用快捷键、已配对的 Mac | 全屏触控区，顶部为应用坞 | 导航栏移至侧边 |

| 快捷键 | 控制面板 | 布局：快捷键 |
| :---: | :---: | :---: |
| <img src="docs/screenshots/04-shortcuts.png" width="240"> | <img src="docs/screenshots/12-now-panel.png" width="240"> | <img src="docs/screenshots/05-layouts.png" width="240"> |
| 随 Mac 前台应用自动切换 | 点击底部应用条展开 | 每个应用一套布局，可增删改 |

| 布局：触控板手势 | 权限确认 | 灵动岛：权限确认 |
| :---: | :---: | :---: |
| <img src="docs/screenshots/05b-gestures.png" width="240"> | <img src="docs/screenshots/06-approval.png" width="240"> | <img src="docs/screenshots/08-island.png" width="240"> |
| 默认同步 Mac 的触控板设置 | 应用请求运行命令时，顶部显示卡片 | 在其他应用中也可操作 |

| 灵动岛：快捷操作 | 设置 | 设置：语音输入 |
| :---: | :---: | :---: |
| <img src="docs/screenshots/09-island-controls.png" width="240"> | <img src="docs/screenshots/10-settings.png" width="240"> | <img src="docs/screenshots/10b-settings-voice.png" width="240"> |
| 长按展开：切换应用、发送、语音输入 | 连接、延迟、链路、触控板参数 | 语音键、手机麦克风、松开后自动发送 |

| 首次启动 | 添加 Mac |
| :---: | :---: |
| <img src="docs/screenshots/00-first-launch.png" width="240"> | <img src="docs/screenshots/07-pairing.png" width="240"> |
| 尚未配对 | 扫描 Mac 上的二维码或粘贴配对链接（模拟器无相机） |

### Mac

| 菜单栏 | 配对窗口 |
| :---: | :---: |
| <img src="docs/screenshots/20-mac-menu.png" width="320"> | <img src="docs/screenshots/21-mac-pairing.png" width="380"> |
| 已连接的 iPhone、权限状态、灵动岛推送 | 二维码包含 Mac 的标识和配对密钥 |

> 截图使用[演示服务端](#演示服务端)生成，其中的设备名称、应用和二维码均为示例数据。

## 系统要求

| 项目 | 要求 |
| --- | --- |
| iPhone | iOS 26 或更高版本 |
| Mac | macOS 26 或更高版本，需授予「辅助功能」权限 |
| 语音输入 | Mac 上安装 [Chatterfly](https://chatterfly.tencent.com/) |
| 构建 | Xcode 26、[XcodeGen](https://github.com/yonaskolb/XcodeGen) |

Remo 未上架 App Store，需要使用 Xcode 自行构建安装。免费 Apple 账号即可安装到自己的 iPhone（有效期 7 天）；灵动岛推送需要付费开发者账号。

## 安装

### 1. 准备工程

```bash
brew install xcodegen
git clone https://github.com/thtomzkmx645/Remo.git
cd Remo
```

在 `Config/` 下新建 `Local.xcconfig`，填写自己的开发团队 ID 和 Bundle ID 前缀（该文件已加入 `.gitignore`）：

```
DEVELOPMENT_TEAM = ABCDE12345
REMO_BUNDLE_PREFIX = com.yourname.remo
```

团队 ID 可在 Xcode › Settings › Accounts 中查看。然后生成工程：

```bash
xcodegen generate
open Remo.xcodeproj
```

修改 `project.yml` 或增删文件后，需要重新运行 `xcodegen generate`。

### 2. Mac 端

在 Xcode 中选择 `RemoMac` scheme 并运行。Remo 是菜单栏应用（右上角的指针图标），不显示 Dock 图标。

首次运行时，需要在「系统设置 › 隐私与安全性 › 辅助功能」中允许 Remo，否则无法控制鼠标和键盘。首次切换应用时，系统还会请求自动化权限。

如需开机自动运行，在菜单中开启「登录时启动」。

### 3. iPhone 端

用数据线连接 iPhone，选择 `Remo` scheme 和目标设备后运行。首次安装需要在 iPhone 上：

- 在「设置 › 隐私与安全性」中开启「开发者模式」（需要重启）；
- 在「设置 › 通用 › VPN 与设备管理」中信任开发者证书。

### 4. 配对

1. 在 Mac 菜单栏点击 Remo 图标，选择 **配对新 iPhone…**，屏幕上会显示二维码。
2. 在 iPhone 上打开 Remo，点击 **添加 Mac** 并扫描二维码（也可以使用系统相机扫描）。
3. 设备没有相机时（如模拟器），在 Mac 上点击「复制配对链接」，粘贴到 iPhone 的配对页面。

二维码中包含一个 32 字节的随机密钥。iPhone 将其保存在钥匙串中，之后双方使用该密钥完成加密握手，未配对的设备无法连接。在 Mac 上执行「重置配对…」会生成新密钥，所有 iPhone 需要重新配对。

支持配对多台 Mac，可在主页「我的 Mac」中切换。

### 5. 配置语音输入

Remo 本身不做语音识别。按住「按住说话」时，Remo 在 Mac 上按住语音快捷键，由 [Chatterfly](https://chatterfly.tencent.com/)（腾讯 AI 语音输入法）完成识别并输入文字。

1. 从 [Chatterfly 官网](https://chatterfly.tencent.com/) 下载并安装 macOS 版，确认在 Mac 上按快捷键可以正常语音输入。
2. 语音快捷键无需另行设置。Mac 端会读取 Chatterfly 中设置的语音输入快捷键并告知 iPhone，按住说话时在 Mac 上按住同一组键。快捷键可以是组合键（如 ⌥C），也可以区分左右修饰键或只使用修饰键（如「右⌃ + 右⇧」、fn）。在 Chatterfly 中修改快捷键后，下次按住说话即使用新的按键。
   - iPhone 的「设置 › 语音输入 › 语音键」中显示当前读取到的快捷键。
   - 如需使用其他语音工具，可在该页面关闭「跟随 Chatterfly 的快捷键」，手动指定语音键（修饰键 ⌃ ⌥ ⇧ ⌘ 与字母、数字、符号、F1–F12 等主键的任意组合）。未安装 Chatterfly 或无法读取其快捷键时，同样使用手动指定的语音键（预设为 ⌥C）。

Mac 端会自动检测 Chatterfly，无需额外配置。以下功能依赖 Chatterfly：

| 功能 | 使用 Chatterfly | 使用其他语音工具（系统听写、Typeless 等） |
| --- | --- | --- |
| 语音识别 | 由 Chatterfly 识别，支持长段口述 | 取决于所用工具 |
| 识别完成后自动发送 | Chatterfly 在文字输入完成后发出通知，Remo 收到后再发送 | 按固定时长（约 0.8 秒）估算，较长的语音可能在文字输入完成前就被发送 |
| 取消 | 在识别过程中发送 Esc，取消本次输入 | 无法获知识别状态，不发送 Esc（避免影响前台应用），文字可能仍会输入 |
| iPhone 麦克风 | 临时将 Chatterfly 的麦克风切换为 iPhone 麦克风，结束后恢复 | 仅支持跟随系统默认麦克风的工具 |

### 6. 可选：使用 iPhone 麦克风

语音输入默认使用 Mac 的麦克风。如需使用 iPhone 收音，需要在 Mac 上安装虚拟麦克风驱动：

```bash
driver/build-driver.sh      # 下载 BlackHole v0.7.1 源码并编译
driver/install-driver.sh    # 安装驱动（需要管理员密码）
```

安装后，系统声音设置中会出现「Remo 手机麦克风」。在 iPhone 的「设置 › 语音输入」中开启「用手机麦克风」后，语音输入期间 Mac 会临时将系统默认麦克风和 Chatterfly 的麦克风切换到该设备，iPhone 的音频实时传输到 Mac，结束后自动恢复。

### 7. 可选：灵动岛推送

Remo 在后台被系统挂起后，连接会断开。如需在此期间继续通过灵动岛处理权限确认，需要付费开发者账号：

1. 在 Apple Developer 网站的 Certificates, Identifiers & Profiles › Keys 中创建 APNs 密钥，下载 `AuthKey_XXXXXXXXXX.p8`（保留原文件名）。
2. 取消 `project.yml` 中 `entitlements` 相关行的注释，重新运行 `xcodegen generate` 并安装到 iPhone。
3. 在 Mac 菜单中选择「灵动岛推送 › 导入推送密钥…」，选择该 `.p8` 文件。密钥仅保存在本机（文件权限 600）。
4. 在 iPhone 上打开一次 Remo，菜单中显示「已接通」即配置完成。

### 8. 可选：有线连接

iPhone 通过数据线连接 Mac 且 Remo 位于前台时，Mac 会自动建立有线连接，设置中的「链路」显示为「有线」。前提是 iPhone 上当前选中的是这台 Mac。

## 使用说明

### 主页

- 顶部卡片显示连接状态、延迟和链路类型，右侧的齿轮按钮进入设置。
- **切换到应用**：蓝色边框表示 Mac 当前的前台应用。点击切换，长按移除，点击「编辑」增删。
- **常用**：当前应用布局中的前三个快捷键。
- **我的 Mac**：已配对的 Mac 列表，点击「连接」切换。

各页面底部有一条应用条：左侧为 Mac 当前的应用和延迟，中间为「发送」，右侧为「按住说话」。点击应用条可展开控制面板。

### 触控板

| 手势 | 操作 |
| --- | --- |
| 单指移动 | 移动指针（带加速） |
| 单指轻点 | 左键单击；连续轻点为双击、三击 |
| 单指按住约 0.5 秒后移动 | 拖动（选择文字、拖动窗口） |
| 双指移动 | 滚动（带惯性） |
| 双指轻点 | 右键 |
| 双指捏合 | 缩放（⌘+ / ⌘−） |
| 三指移动 | 三指拖移（需要在 Mac 上开启） |
| 三指 / 四指左右滑动 | 切换桌面和全屏应用 |
| 三指 / 四指上滑 / 下滑 | 调度中心 / 应用窗口 |

- 「布局 › 触控板手势」默认开启「和 Mac 的触控板一样」，Mac 上的设置变更会在下次连接时同步。修改其中任何一项后，改为使用 iPhone 上的独立设置。
- 手指在触控区上移动、滚动或拖动时，应用坞、左右键、底部标签栏、应用条以及横屏侧边导航会暂时收起，整个屏幕均可用于触控；手指全部离开约 0.5 秒后恢复显示。轻点不会触发收起。
- 右上角「…」菜单：指针速度、拖动锁定、隐藏左右键。
- 左下角键盘按钮：使用 iPhone 键盘向 Mac 输入文字。
- 横屏时导航栏位于侧边，可在设置中开启「左手模式」。

### 快捷键与布局

- 「快捷键」页显示当前应用的全部快捷键，并随 Mac 前台应用自动切换，也可以在右上角手动选择其他布局。底部输入框可直接向 Mac 发送文字。
- 「布局」页用于编辑布局。每个应用一套，没有专属布局的应用使用「通用」。按键可以是组合键，也可以是一段文字（如 `/compact`），文字可设置为输入后自动按回车。带星标的按键会突出显示。
- 「应用坞」为触控板页顶部的应用栏。

### 语音输入

1. 按照 [配置语音输入](#5-配置语音输入) 安装 Chatterfly。语音键默认跟随 Chatterfly 的快捷键，可在「设置 › 语音输入 › 语音键」中查看或改为手动指定。
2. 按住底部的麦克风按钮说话：
   - 直接松开：输入识别出的文字；
   - 左滑至「取消」后松开：取消本次输入；
   - 右滑至「发送」后松开：文字输入完成后自动发送。
3. 开启「松开后自动发送」后，每次松开都会在文字输入完成后自动发送。

### 权限确认

Mac 端通过辅助功能监测 Claude、Codex、ChatGPT、Antigravity 的权限确认提示。出现提示时：

- iPhone 上 Remo 顶部显示卡片，包含应用名称、请求内容和「拒绝 / 总是允许 / 允许一次」按钮；
- Remo 在后台时，提示同时显示在灵动岛上（长按展开）。

点击按钮后，Mac 上会执行对应的操作，不会切换前台窗口。

### 灵动岛与控制中心

- 连接 Mac 时，Remo 会启动实时活动。长按灵动岛可展开最近使用的应用、「发送」和「按住说话」。
- 在「控制中心 › 添加控制」中搜索 Remo，可添加「对 Mac 说话」控件：按一次开始，再按一次结束。

### 设置

- **连接**：已配对的 Mac、延迟、链路（Wi‑Fi / 点对点 / 有线 / 本机）、指针通道（UDP 或 TCP）。
- **触控板**：指针速度、加速度、滚动速度。
- **触感**：按键触感及强度。
- **语音输入**：语音键、用手机麦克风、松开后自动发送。
- **显示**：连接时屏幕常亮、左手模式、显示小遥（吉祥物）。

## 开发工具

### 演示服务端

`tools/remo-demo.swift` 模拟 Mac 端，用于界面开发和截图。它实现了配对、应用列表和权限确认等协议内容，但不执行任何输入操作，收到的指针和键盘事件只做计数。

```bash
swiftc -O Shared/*.swift tools/remo-demo.swift -o build/remo-demo
build/remo-demo --ask        # 连接后显示一条权限确认
```

启动后会输出配对链接，在模拟器中执行 `xcrun simctl openurl booted '<配对链接>'` 即可完成配对。运行期间执行 `kill -USR1 <PID>` 可显示或隐藏权限确认。

### 命令行客户端

`tools/remo-cli.swift` 用于测试 Mac 端的加密握手、快速通道和延迟：

```bash
swiftc Shared/*.swift tools/remo-cli.swift -o build/remo-cli
build/remo-cli '<配对链接>'
```

## 实现

iPhone 与 Mac 通过 Network.framework 直接通信，不经过服务器：

- **控制通道**：TCP + TLS 1.2 PSK（PSK = HMAC‑SHA256(配对密钥, "remo-psk-v1")）。点击、按键、文字、应用切换和心跳均通过此通道传输，消息格式为 4 字节长度前缀 + JSON，定义见 [`Shared/RemoProtocol.swift`](Shared/RemoProtocol.swift)。
- **快速通道**：UDP + DTLS（使用同一密钥），仅传输指针移动和滚动，每帧最多一个数据包。数据包携带累计位移，丢包不会丢失位移，也不会因重传造成卡顿。格式见 [`Shared/FastChannel.swift`](Shared/FastChannel.swift)。
- **发现**：Bonjour（`_remo._tcp`），启用点对点（`includePeerToPeer`）。
- **有线**：iPhone 端在本地 47830 端口监听，Mac 通过 usbmuxd 连接，同样使用 TLS‑PSK。
- **Mac 端**：通过 CGEvent 注入鼠标和键盘事件，通过辅助功能（AXUIElement）读取权限确认按钮，通过 Core Audio 切换默认麦克风。

### 目录结构

```
Shared/         两端共用：消息定义、配对信息、TLS 参数、快速通道数据包格式
iOS/            iPhone 应用
  Model/        设置与布局（Store）、连接管理（MacLink）、默认布局（Profiles）、麦克风
  Trackpad/     触控板手势识别与界面
  Views/        主页、快捷键、布局、设置、配对、控制面板
  Island/       灵动岛实时活动
Island/         灵动岛与小组件共用的数据结构
Widgets/        小组件扩展：灵动岛、控制中心控件
Mac/            Mac 菜单栏应用：服务端、输入注入、应用列表、权限确认、手机麦克风、有线连接、推送
Windows/        Windows 服务端（Python，开发中）
driver/         Mac 虚拟麦克风驱动（基于 BlackHole）的构建与安装脚本
tools/          演示服务端、命令行测试客户端
Config/         签名配置（个人配置写入 Local.xcconfig）
design/brand/   图标、吉祥物设定与配色
docs/           截图与设计资料
```

## 隐私与安全

- iPhone 与 Mac 直接连接，数据不经过任何服务器。
- 所有连接均使用配对密钥加密，密钥保存在 iPhone 和 Mac 的钥匙串中。
- 语音输入的音频仅发送到已配对的 Mac，Remo 不录音、不保存。
- 权限确认功能仅读取上述应用提示中的文字和按钮，不截屏。
- 灵动岛推送密钥仅保存在用户自己的 Mac 上。

## 已知限制

- 目前仅支持 iPhone 遥控 Mac，Windows 版正在开发中。
- 语音识别依赖 Chatterfly。使用其他语音工具时也可以语音输入，但识别效果取决于该工具，自动发送和取消的准确性也会下降（见 [配置语音输入](#5-配置语音输入)）。
- 虚拟麦克风驱动的内部名称（`DSBridgeMic`）沿用自作者的另一个项目 DSBridge，两个项目可以共用同一个驱动。
- 使用免费 Apple 账号安装的应用有效期为 7 天，且不支持灵动岛推送。

## Windows 版（开发中）

`Windows/` 目录为正在开发的 Windows 服务端（Python），尚未正式发布：暂无安装包，目前仅在一台设备上测试过，手机麦克风和有线连接仍在测试中。iPhone 端已支持识别 Windows 设备，连接后会自动将快捷键转换为 Windows 对应的按键（如 ⌘C → Ctrl+C）。详见 [Windows/README.md](Windows/README.md)。

## 许可证

本项目代码以 [MIT 许可证](LICENSE) 发布。

- `driver/` 构建的虚拟麦克风驱动基于 [BlackHole](https://github.com/ExistentialAudio/BlackHole)，以 GPL‑3.0 发布（构建脚本会将 BlackHole 的许可证一并放入驱动包）。
- 截图和小组件中出现的第三方应用图标及名称归其各自所有者所有。
