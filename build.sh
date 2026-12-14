#!/bin/bash
# 构建 build/SideLinker.app；./build.sh install 额外复制到 /Applications；
# ./build.sh release 额外打包成 build/SideLinker-版本号.zip（仅支持 Apple 芯片）
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/SideLinker"
APP=build/SideLinker.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
if METADATA_PROC=$(xcrun --find appintentsmetadataprocessor 2>/dev/null); then
  CONST_LIST=$(mktemp)
  SRC_LIST=$(mktemp)
  find .build -path "*Release*" -name "*.swiftconstvalues" > "$CONST_LIST" 2>/dev/null || true
  if [[ ! -s "$CONST_LIST" ]]; then
    find .build -name "*.swiftconstvalues" > "$CONST_LIST" 2>/dev/null || true
  fi
  find Sources/SideLinker -name "*.swift" > "$SRC_LIST"
  if [[ -s "$CONST_LIST" ]]; then
    TOOLCHAIN_DIR=$(dirname "$(dirname "$METADATA_PROC")")
    SDK_ROOT=$(xcrun --sdk macosx --show-sdk-path)
    XCODE_VER=$(xcodebuild -version 2>/dev/null | awk '/Xcode/{print $2; exit}')
    "$METADATA_PROC" \
      --output "$APP/Contents/Resources/Metadata.appintents" \
      --toolchain-dir "$TOOLCHAIN_DIR" \
      --module-name "SideLinker" \
      --sdk-root "$SDK_ROOT" \
      --xcode-version "${XCODE_VER:-27.0}" \
      --platform-family "macOS" \
      --deployment-target "27.0" \
      --target-triple "arm64-apple-macos27.0" \
      --source-file-list "$SRC_LIST" \
      --swift-const-vals-list "$CONST_LIST" \
      --force-metadata-output || echo "提示：AppIntents 元数据提取跳过（不影响 sidelinker:// 与 CLI）"
  fi
  rm -f "$CONST_LIST" "$SRC_LIST"
fi
codesign --force --sign - "$APP"
echo "已构建 $APP"

if [[ "${1:-}" == release ]]; then
  VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
  rm -f "build/SideLinker-$VERSION.zip"
  ditto -c -k --keepParent "$APP" "build/SideLinker-$VERSION.zip"
  echo "已打包 build/SideLinker-$VERSION.zip"
fi

if [[ "${1:-}" == install ]]; then
  # 单屏显示开启时物理显示器是关着的，重装会让旧进程退出并恢复它们，正在远程的画面会被打断
  if defaults read com.yx1100.sidelinker savedLayoutV3 >/dev/null 2>&1 || defaults read com.yx1100.sidelinker savedLayout >/dev/null 2>&1; then
    echo "单屏显示正在使用中，请先关闭后再安装" >&2
    exit 1
  fi
  # 退出旧进程：单屏开启时它要先恢复物理显示器，可能需要几十秒，等它完全退出再启动新版，
  # 否则 open 只会唤起还没退出的旧进程
  if pkill -x SideLinker; then
    for _ in {1..120}; do pgrep -x SideLinker >/dev/null || break; sleep 0.5; done
  fi
  rm -rf /Applications/SideLinker.app
  cp -R "$APP" /Applications/
  echo "已安装到 /Applications/SideLinker.app"
  # 开启了「登录时启动」时交给 launchd 启动，崩溃后会被自动拉起
  JOB="gui/$(id -u)/com.yx1100.sidelinker"
  PLIST="$HOME/Library/LaunchAgents/com.yx1100.sidelinker.plist"
  if [[ -f "$PLIST" ]]; then
    launchctl kickstart "$JOB" 2>/dev/null || launchctl bootstrap "gui/$(id -u)" "$PLIST"
  else
    open /Applications/SideLinker.app
  fi
  echo "已启动"
fi
