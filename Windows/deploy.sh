#!/bin/bash
# 从 Mac 把 Windows 服务端装到 Windows 电脑上（需要能 SSH 免密登录）
#   ./deploy.sh 用户名@Windows电脑的地址      例如 ./deploy.sh me@192.168.1.20
set -euo pipefail
HOST="${1:?用法：./deploy.sh 用户名@Windows电脑的地址}"
DIR="$(cd "$(dirname "$0")" && pwd)"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST")

"${SSH[@]}" 'New-Item -ItemType Directory -Force -Path "$env:LOCALAPPDATA\Remo\app" | Out-Null' >/dev/null
scp -q -o BatchMode=yes "$DIR"/{remo_win.py,winput.py,winapps.py,winaudio.py,winvoice.py,winapprove.py,winusb.py,ui.py,requirements.txt,remo.png,install.ps1} \
    "$HOST:AppData/Local/Remo/app/"
"${SSH[@]}" 'powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Remo\app\install.ps1"' | tr -d '\r'
