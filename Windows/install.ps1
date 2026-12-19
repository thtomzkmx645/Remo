# Remo Windows 服务端安装 / 更新（在 Windows 上以当前用户运行；不需要管理员）
#   1. 在 %LOCALAPPDATA%\Remo\venv 建 Python 3.14 环境，装依赖
#      装了 VB-CABLE 虚拟声卡、又是管理员运行（deploy.sh 走 SSH 就是）时，把它改名成「Remo 手机麦克风」
#   2. 开始菜单放一个「Remo」（点它打开配对窗口）
#   3. 计划任务「Remo」：登录后自动启动（普通权限，在你的桌面里运行）
#   4. 重启 Remo
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$base = Join-Path $env:LOCALAPPDATA "Remo"
$app = Join-Path $base "app"
$venv = Join-Path $base "venv"
$py = Join-Path $venv "Scripts\python.exe"
$pyw = Join-Path $venv "Scripts\pythonw.exe"
$main = Join-Path $app "remo_win.py"

if (-not (Test-Path $py)) {
    Write-Output "建 Python 环境…"
    & py -3.14 -m venv $venv
    if ($LASTEXITCODE -ne 0) { throw "需要 Python 3.13 以上（预共享密钥加密要用）。可以用 winget install Python.Python.3.14 安装" }
}

Write-Output "装依赖…"
& $py -m pip install -q --disable-pip-version-check -r (Join-Path $app "requirements.txt")
if ($LASTEXITCODE -ne 0) {
    Write-Output "默认源不通，换清华镜像…"
    & $py -m pip install -q --disable-pip-version-check -i https://pypi.tuna.tsinghua.edu.cn/simple -r (Join-Path $app "requirements.txt")
    if ($LASTEXITCODE -ne 0) { throw "依赖装不上" }
}

$env:PYTHONIOENCODING = "utf-8"
# UI 自动化的接口包装先生成好（「等你同意」提示要用），免得第一次启动时现生成
& $py -c "import comtypes.client; comtypes.client.GetModule('UIAutomationCore.dll')" 2>$null

# 手机麦克风：给 VB-CABLE 改名，装驱动时被它占掉的默认播放 / 录音设备换回去（改名要管理员）
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if ($admin) { & $py $main --setup-audio } else { Write-Output "（不是管理员运行：虚拟声卡不改名，不影响使用）" }

$ico = Join-Path $app "remo.ico"
& $py -c "from PIL import Image; Image.open(r'$app\remo.png').save(r'$ico', sizes=[(16,16),(24,24),(32,32),(48,48),(64,64),(128,128),(256,256)])"

# 开始菜单
$lnk = Join-Path ([Environment]::GetFolderPath("Programs")) "Remo.lnk"
$shell = New-Object -ComObject WScript.Shell
$s = $shell.CreateShortcut($lnk)
$s.TargetPath = $pyw
$s.Arguments = "`"$main`""
$s.WorkingDirectory = $app
$s.IconLocation = $ico
$s.Description = "Remo：用 iPhone 遥控这台电脑（点开显示配对二维码）"
$s.Save()

# 登录后自动启动
$user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name  # 例如 desktop-pc\me（SSH 里 USERDOMAIN 不可靠）
$action = New-ScheduledTaskAction -Execute $pyw -Argument "`"$main`"" -WorkingDirectory $app
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName "Remo" -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description "Remo：用 iPhone 遥控这台电脑" -Force | Out-Null

# 重启：先停掉正在跑的 Remo（只认 remo_win.py），再从计划任务启动（这样它跑在你的桌面里，不是 SSH 会话里）
Stop-ScheduledTask -TaskName "Remo" -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name='pythonw.exe' OR Name='python.exe'" |
    Where-Object { $_.CommandLine -like "*remo_win.py*" -and $_.CommandLine -notlike "*--print-pairing-url*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Milliseconds 800
Start-ScheduledTask -TaskName "Remo"
Start-Sleep -Seconds 3
$p = Get-CimInstance Win32_Process -Filter "Name='pythonw.exe'" | Where-Object { $_.CommandLine -like "*remo_win.py*" }
if ($p) { Write-Output "Remo 在运行（进程 $($p.ProcessId -join ', ')）" } else { Write-Output "Remo 没跑起来，看日志：$base\remo.log" }
