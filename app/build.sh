#!/usr/bin/env bash
# build.sh — 在 app/build/ 下生成协同岛 App。
set -euo pipefail
cd "$(dirname "$0")"
SWIFT_ARGS=(-c release)
INSTALL=1
for arg in "$@"; do
  case "$arg" in
    --no-install) INSTALL=0 ;;
    --disable-sandbox) SWIFT_ARGS+=(--disable-sandbox) ;;
    *) echo "用法: $0 [--no-install] [--disable-sandbox]" >&2; exit 2 ;;
  esac
done
swift build "${SWIFT_ARGS[@]}"
BIN_DIR="$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)"
APP=build/CollabIsland.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/scripts"
cp -X "$BIN_DIR/CollabIsland" "$BIN_DIR/collab-hook" "$APP/Contents/MacOS/"
for script in ask_gpt.sh ask_gemini.sh collab_event.sh collab_mark.sh collab_quota.sh collab_quota.py collab_demo.sh collab_paths.py collab_showcase.sh collab_showcase_review.py; do
  cp -X "../scripts/$script" "$APP/Contents/Resources/scripts/"
done
cp -X ../LICENSE ../THIRD_PARTY_NOTICES "$APP/Contents/Resources/"
# 只复制图标数据，避免 FinderInfo 扩展属性阻止应用签名。
# 安装包里不带任何厂商图标：图标由用户在设置里自己提供（上传图片 / 从本机已安装的 App 选择）
cp -X Resources/AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>CollabIsland</string>
  <key>CFBundleDisplayName</key><string>协同岛</string>
  <key>CFBundleIdentifier</key><string>local.ai-collab.island.native</string>
  <key>CFBundleExecutable</key><string>CollabIsland</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.3</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PL
codesign -s - --force "$APP"
echo "已生成 $(pwd)/$APP"
if [[ "$INSTALL" == 0 ]]; then exit 0; fi
# 同步一份到 ~/Applications，方便用聚焦搜索（Spotlight）输入"协同岛"打开
mkdir -p "$HOME/Applications" && rm -rf "$HOME/Applications/CollabIsland.app" && cp -R "$APP" "$HOME/Applications/" && echo "已安装到 ~/Applications/CollabIsland.app"
