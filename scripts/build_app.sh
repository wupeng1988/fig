#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "编译 fig（release）…"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN="$BIN_DIR/fig"
[[ -x "$BIN" ]] || { echo "未找到编译产物：$BIN" >&2; exit 1; }

APP="$ROOT/fig.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

cp "$BIN" "$APP/Contents/MacOS/fig"
chmod +x "$APP/Contents/MacOS/fig"

# 资源
cp "$ROOT/scripts/aliyun_helper.py" "$APP/Contents/Resources/aliyun_helper.py"
if [[ -f "$ROOT/vendor/wx-cli" ]]; then
  cp "$ROOT/vendor/wx-cli" "$APP/Contents/Resources/wx-cli"
  chmod +x "$APP/Contents/Resources/wx-cli"
fi
if [[ -f "$ROOT/vendor/silk2wav" ]]; then
  cp "$ROOT/vendor/silk2wav" "$APP/Contents/Resources/silk2wav"
  chmod +x "$APP/Contents/Resources/silk2wav"
fi
if [[ ! -s "$ROOT/vendor/AppIcon.icns" ]]; then
  echo "错误：缺少应用图标 vendor/AppIcon.icns（否则生成的 fig.app 会显示默认空白图标）" >&2
  exit 1
fi
cp -f "$ROOT/vendor/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
[[ -s "$APP/Contents/Resources/AppIcon.icns" ]] || { echo "错误：复制 AppIcon.icns 失败" >&2; exit 1; }
if [[ -f "$ROOT/vendor/ffmpeg/ffmpeg" ]]; then
  cp "$ROOT/vendor/ffmpeg/ffmpeg" "$APP/Contents/Resources/ffmpeg"
  chmod +x "$APP/Contents/Resources/ffmpeg"
else
  echo "警告：vendor/ffmpeg/ffmpeg 不存在，HEVC 图片解码可能依赖系统 ffmpeg" >&2
fi

# 密钥抓取动态库
KEYCAP_SRC="$ROOT/Sources/WXKeyCaptureDylib/keycap.c"
KEYCAP_OUT="$APP/Contents/Resources/wxkeycap.dylib"
if clang -arch arm64 -dynamiclib -O2 -o "$KEYCAP_OUT" "$KEYCAP_SRC"; then
  codesign --force --sign - "$KEYCAP_OUT" >/dev/null 2>&1 || true
else
  echo "警告：wxkeycap.dylib 编译失败" >&2
fi

# 动态库（SQLCipher / OpenSSL crypto / zstd）打包重写路径
LIBS_DIR="$APP/Contents/Frameworks"
copy_lib() {
  local src="$1" name="$2"
  if [[ -f "$src" ]]; then
    cp "$src" "$LIBS_DIR/$name"
    chmod u+w "$LIBS_DIR/$name"
    install_name_tool -id "@rpath/$name" "$LIBS_DIR/$name" 2>/dev/null || true
  else
    echo "警告：找不到动态库 $src" >&2
  fi
}
copy_lib "/opt/homebrew/opt/sqlcipher/lib/libsqlcipher.3.55.0.dylib" "libsqlcipher.3.55.0.dylib"
copy_lib "/opt/homebrew/opt/openssl@4/lib/libcrypto.4.dylib" "libcrypto.4.dylib"
copy_lib "/opt/homebrew/opt/zstd/lib/libzstd.1.6.0.dylib" "libzstd.1.6.0.dylib"

EXE="$APP/Contents/MacOS/fig"
install_name_tool -change "/opt/homebrew/opt/sqlcipher/lib/libsqlcipher.dylib" "@executable_path/../Frameworks/libsqlcipher.3.55.0.dylib" "$EXE" 2>/dev/null || true
install_name_tool -change "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib" "@executable_path/../Frameworks/libzstd.1.6.0.dylib" "$EXE" 2>/dev/null || true
install_name_tool -change "/opt/homebrew/opt/openssl@4/lib/libcrypto.4.dylib" "@loader_path/libcrypto.4.dylib" "$LIBS_DIR/libsqlcipher.3.55.0.dylib" 2>/dev/null || true

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>fig</string>
  <key>CFBundleIdentifier</key><string>com.local.fig</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>fig</string>
  <key>CFBundleDisplayName</key><string>fig 微信聊天归档</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
</dict>
</plist>
PLIST

xattr -cr "$APP" 2>/dev/null || true
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

# 刷新 LaunchServices/Finder 的图标与 Bundle 缓存，避免原地重建后偶发显示空白图标
touch "$APP"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$APP" >/dev/null 2>&1 || true
fi
if pgrep -f "$APP/Contents/MacOS/fig" >/dev/null 2>&1; then
  echo "提示：检测到旧 fig.app 仍在运行；若界面或图标未刷新，请退出后重新打开。" >&2
fi
echo "完成: $APP"
