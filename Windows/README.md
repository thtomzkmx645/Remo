# Remo Windows 服务端（开发中）

> [!NOTE]
> Windows 版正在开发中，尚未正式发布。Remo 目前正式支持的平台为 iPhone 与 Mac。
> 当前代码可以运行，但仅在一台设备上测试过，手机麦克风和有线连接仍在测试中。

Windows 服务端使用与 Mac 端相同的协议（`Shared/RemoProtocol.swift`）。iPhone 端根据 `MacInfo.platform == "windows"` 识别 Windows 设备，并在发送组合键前将其转换为 Windows 对应的按键（`KeyCombo.onWindows`）。

## 安装与更新

需要 Python 3.14（`winget install Python.Python.3.14`）。

**在 Windows 上安装**：将本目录中的文件复制到 `%LOCALAPPDATA%\Remo\app`，然后在 PowerShell 中运行：

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Remo\app\install.ps1"
```

**从 Mac 部署**（需要配置 SSH 免密登录）：

```bash
./deploy.sh <用户名>@<Windows 主机地址>
```

两种方式都会完成以下操作：

- 将文件安装到 `%LOCALAPPDATA%\Remo\app`；
- 在 `%LOCALAPPDATA%\Remo\venv` 创建 Python 3.14 虚拟环境（TLS PSK 需要 Python 3.13 或更高版本）；
- 在开始菜单添加「Remo」；
- 创建计划任务「Remo」，在用户登录后以普通权限启动；
- 重启 Remo。

使用说明：

- 配对：从开始菜单打开「Remo」，或在系统托盘图标菜单中选择「配对手机…」，然后用 iPhone 扫描二维码。
- 日志：`%LOCALAPPDATA%\Remo\remo.log`。
- 配置与配对密钥（使用 DPAPI 加密）：`%LOCALAPPDATA%\Remo\config.json`。

## 文件

| 文件 | 说明 |
| --- | --- |
| `remo_win.py` | 入口：TLS 服务、消息处理、Bonjour（`_remo._tcp`）、配对密钥 |
| `winput.py` | 指针（绝对坐标，按屏幕缩放换算）、滚轮、按键、Unicode 文字输入、临时关闭输入法 |
| `winapps.py` | 应用列表、图标、前台应用、切换与启动应用；常见应用的可执行文件与 Mac bundle ID 的对应关系 |
| `winapprove.py` | 权限确认提示的检测与操作 |
| `winusb.py` | 有线连接 |
| `winaudio.py`、`winvoice.py` | 手机麦克风与语音输入 |
| `ui.py` | 托盘图标和配对窗口 |
| `selftest.py` | 输入自检（仅向自身的测试窗口输入），需要在已登录的桌面会话中运行 |

## 开发状态

已可用：触控板、快捷键、文字输入、应用切换、托盘和配对窗口。

| 功能 | 状态 |
| --- | --- |
| 权限确认 | 在测试窗口中端到端验证通过（iPhone 点击「允许一次」后，Windows 上执行对应操作且不切换窗口）；可读取 Codex 和 Antigravity 的按钮（每次检测 60–180 ms）。尚未在 Claude 的实际提示上验证。 |
| 有线连接 | 可通过 Apple 设备服务识别已连接的 iPhone，Windows 作为 TLS 客户端的握手已验证；尚未与 iPhone 端到端验证。 |
| 手机麦克风 | 依赖 VB-CABLE。切换系统录音设备、向虚拟麦克风写入音频、结束后恢复均已验证。Windows 上的语音输入工具和快捷键尚未确定，可在 iPhone 的「设置 › 语音输入 › Windows 上的语音键」中单独设置（Windows 自带语音输入为 Win+H）。 |

调试：在 `config.json` 中加入 `"approval_extra_apps": ["win:powershell"]`，可将测试窗口纳入权限确认检测。

注意：安装 VB-CABLE 后，如果拔掉所有实体音频设备，Windows 会切换到虚拟声卡（此时没有声音）。重新连接后通常会自动切回；如未切回，请在声音设置中手动选择。

## 暂不支持

- 快速通道（UDP）：iPhone 会自动回退到 TCP，局域网内延迟通常仅几毫秒。
- 以管理员身份运行的窗口：Remo 以普通权限运行，无法向这些窗口发送按键。
