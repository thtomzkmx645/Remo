#!/bin/bash
# 构建「Remo 手机麦克风」虚拟音频驱动（HAL 插件）
# 基于 BlackHole v0.7.1（GPL-3.0，https://github.com/ExistentialAudio/BlackHole），只改了显示名和默认设备：
#   设备 1「Remo 手机麦克风通道（内部）」：仅输出，Remo（Mac）把手机传来的声音写进来，不能成为默认设备
#   设备 2「Remo 手机麦克风」：仅输入，与设备 1 共用同一个环形缓冲区，Chatterfly 等应用从这里录音
# 驱动名、bundle id、设备 UID（DSBridgeMic_UID / DSBridgeMic_2_UID）沿用作者另一个项目 DSBridge 的，
# 两个项目可以共用同一个驱动，各应用记住的麦克风设置也照常认得。
# 源码：默认下载 BlackHole v0.7.1 到 build/blackhole；已经有的话用 BLACKHOLE_DIR 指定目录
# 产物：build/driver/DSBridgeMic.driver；安装：driver/install-driver.sh（会弹系统密码框）
set -euo pipefail
cd "$(dirname "$0")/.."
BH="${BLACKHOLE_DIR:-build/blackhole}"
if [ -z "${BLACKHOLE_DIR:-}" ] && [ ! -f "$BH/BlackHole/BlackHole.c" ]; then
  rm -rf "$BH"
  git clone -q --depth 1 --branch v0.7.1 https://github.com/ExistentialAudio/BlackHole.git "$BH"
fi
SRC="$BH/BlackHole/BlackHole.c"
[ -f "$SRC" ] || { echo "找不到 BlackHole 源码：$SRC"; exit 1; }
OUT=build/driver
DRV="$OUT/DSBridgeMic.driver"
rm -rf "$OUT"; mkdir -p "$OUT" "$DRV/Contents/MacOS" "$DRV/Contents/Resources"

# 补丁（同 DSBridge）：只有设备 2（输入）可以作为默认设备；两者都不做系统提示音设备
python3 - "$SRC" "$OUT/DSBridgeMic.c" <<'EOF'
import sys
s = open(sys.argv[1], encoding='utf-8').read()
a = '*((UInt32*)outData) = kCanBeDefaultDevice;'
b = '*((UInt32*)outData) = kCanBeDefaultSystemDevice;'
assert s.count(a) == 1 and s.count(b) == 1, "BlackHole 源码结构变了，补丁需要更新"
s = s.replace(a, '*((UInt32*)outData) = (inObjectID == kObjectID_Device2) ? 1 : 0;   // DSBridge 补丁')
s = s.replace(b, '*((UInt32*)outData) = 0;   // DSBridge 补丁')
open(sys.argv[2], 'w', encoding='utf-8').write(s)
EOF

DEFS=(
  -DkDriver_Name='"DSBridgeMic"'          # 决定设备 UID，不能改
  -DkHas_Driver_Name_Format=false
  -DkPlugIn_BundleID='"local.dsbridge.mic"'
  -DkPlugIn_Icon='"DSBridgeMic.icns"'
  -DkManufacturer_Name='"Remo"'
  -DkDevice_Name='"Remo 手机麦克风通道（内部）"'
  -DkDevice2_Name='"Remo 手机麦克风"'
  -DkDevice_IsHidden=false
  -DkDevice2_IsHidden=false
  -DkDevice_HasInput=false
  -DkDevice_HasOutput=true
  -DkDevice2_HasInput=true
  -DkDevice2_HasOutput=false
  -DkNumber_Of_Channels=2
  -DkSampleRates=48000
)
clang -bundle -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 -w \
  "${DEFS[@]}" "$OUT/DSBridgeMic.c" -o "$DRV/Contents/MacOS/DSBridgeMic" \
  -framework CoreAudio -framework CoreFoundation -framework Accelerate

cat > "$DRV/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>DSBridgeMic</string>
  <key>CFBundleIdentifier</key><string>local.dsbridge.mic</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>DSBridgeMic</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
  <key>CFBundleShortVersionString</key><string>1.1.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>CFPlugInFactories</key>
  <dict><key>6A3F1C2E-8B4D-4E7A-9C1F-0D5B2E8A7C41</key><string>BlackHole_Create</string></dict>
  <key>CFPlugInTypes</key>
  <dict>
    <key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key>
    <array><string>6A3F1C2E-8B4D-4E7A-9C1F-0D5B2E8A7C41</string></array>
  </dict>
</dict>
</plist>
EOF
ICON_SRC=iOS/Assets.xcassets/AppIcon.appiconset/icon-1024.png
[ -f "$ICON_SRC" ] && sips -s format icns "$ICON_SRC" --out "$DRV/Contents/Resources/DSBridgeMic.icns" >/dev/null 2>&1 || true
cp "$BH/LICENSE" "$DRV/Contents/Resources/LICENSE-BlackHole-GPL3.txt"
codesign -f -s - "$DRV" >/dev/null 2>&1
echo "✅ $DRV"
