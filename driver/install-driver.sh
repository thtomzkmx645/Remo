#!/bin/bash
# 安装「Remo 手机麦克风」虚拟音频驱动（装过 DSBridge 的会替换它装的同一个驱动，UID 不变），然后重启系统音频服务。
# 会弹出系统的管理员密码框，由你自己输入；正在播放的声音会中断一两秒。
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$PWD/build/driver/DSBridgeMic.driver"
[ -d "$SRC" ] || { echo "请先运行 driver/build-driver.sh"; exit 1; }
DST=/Library/Audio/Plug-Ins/HAL/DSBridgeMic.driver
SH="rm -rf '$DST' && cp -R '$SRC' '$DST' && chown -R root:wheel '$DST' && killall coreaudiod"
osascript -e "do shell script \"$SH\" with prompt \"Remo 要把虚拟麦克风改名为「Remo 手机麦克风」（更新音频驱动）。\" with administrator privileges"
echo "✅ 已安装 $DST"
