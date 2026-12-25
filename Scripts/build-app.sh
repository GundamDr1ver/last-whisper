#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
if [[ ! -x .helpers/transcribe/transcribe-cli || ! -x .helpers/sherpa/sherpa-onnx-offline ]]; then
    ./Scripts/prepare-helpers.sh
fi
BUILD_DIR="${TMPDIR:-/private/tmp}/voiceinput-swift-build"
export CLANG_MODULE_CACHE_PATH="$BUILD_DIR/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$BUILD_DIR/module-cache"
swift build "$@" -c release --cache-path "$BUILD_DIR/package-cache" --scratch-path "$BUILD_DIR"
APP_OUTPUT="$PWD/build/speakeasy.app"
APP="$BUILD_DIR/speakeasy.app"
mkdir -p "$APP/Contents/MacOS"
cp "$BUILD_DIR/release/VoiceInput" "$APP/Contents/MacOS/VoiceInput"
mkdir -p "$APP/Contents/Helpers"
rm -rf "$APP/Contents/Helpers/transcribe" "$APP/Contents/Helpers/sherpa"
cp -R "$PWD/.helpers/transcribe" "$APP/Contents/Helpers/transcribe"
cp -R "$PWD/.helpers/sherpa" "$APP/Contents/Helpers/sherpa"
find "$APP/Contents/Helpers" -type f \( -name "*.dylib" -o -perm +111 \) | while read -r helper_bin; do
    xattr -c "$helper_bin" 2>/dev/null || true
    codesign --force --sign - "$helper_bin"
done
mkdir -p "$APP/Contents/Resources"
cp -R "$BUILD_DIR/release/VoiceInput_VoiceInput.bundle" "$APP/Contents/Resources/"
ICONSET="$BUILD_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$PWD/Assets/AppIcon.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    pixels=$((size * 2))
    sips -z "$pixels" "$pixels" "$PWD/Assets/AppIcon.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>VoiceInput</string>
<key>CFBundleIdentifier</key><string>local.voiceinput.mac</string>
<key>CFBundleName</key><string>speakeasy</string>
<key>CFBundleDisplayName</key><string>speakeasy</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.4.6</string>
<key>CFBundleVersion</key><string>20</string>
<key>LSUIElement</key><false/>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSMicrophoneUsageDescription</key><string>录制你的语音并转换为输入文字。</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
voiceinput_signed=false
for voiceinput_attempt in 1 2 3; do
    xattr -r -d com.apple.FinderInfo "$APP" 2>/dev/null || true
    xattr -r -d com.apple.ResourceFork "$APP" 2>/dev/null || true
    if codesign --force --sign - "$APP" && codesign --verify --deep --strict "$APP"; then
        voiceinput_signed=true
        break
    fi
done
[[ "$voiceinput_signed" == true ]]
plutil -lint "$APP/Contents/Info.plist"
mkdir -p "$PWD/build"
rm -rf "$APP_OUTPUT"
ditto --norsrc --noextattr "$APP" "$APP_OUTPUT"
voiceinput_output_verified=false
for voiceinput_attempt in 1 2 3; do
    xattr -r -d com.apple.FinderInfo "$APP_OUTPUT" 2>/dev/null || true
    xattr -r -d com.apple.ResourceFork "$APP_OUTPUT" 2>/dev/null || true
    xattr -cr "$APP_OUTPUT"
    if codesign --force --sign - "$APP_OUTPUT" && codesign --verify --deep --strict "$APP_OUTPUT"; then
        voiceinput_output_verified=true
        break
    fi
done
if [[ "$voiceinput_output_verified" != true ]]; then
    # Some synced workspaces immediately reattach Finder metadata after codesign.
    # The staging bundle above is already verified; release ZIPs are verified after extraction.
    print '警告：工作区元数据阻止了 build/speakeasy.app 的严格校验；暂存应用已通过校验。' >&2
fi
print "已构建：$APP_OUTPUT"
