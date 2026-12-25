#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
HELPERS_DIR="$PWD/.helpers"
CACHE_DIR="$HELPERS_DIR/.cache"
mkdir -p "$HELPERS_DIR/transcribe" "$HELPERS_DIR/sherpa" "$CACHE_DIR"

# 1. transcribe.cpp (macOS arm64 Metal) + transcribe-cli C wrapper
TRANSCRIBE_TAR="$CACHE_DIR/transcribe-native-0.6.0-macos-arm64-metal.tar.gz"
if [[ ! -f "$TRANSCRIBE_TAR" ]]; then
    print "下载 transcribe.cpp v0.6.0 (macOS arm64 Metal)…"
    curl -fL --retry 3 -o "$TRANSCRIBE_TAR" \
        "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/transcribe-native-0.6.0-macos-arm64-metal.tar.gz"
fi
TMP_TR="$(mktemp -d)"
tar -xzf "$TRANSCRIBE_TAR" -C "$TMP_TR"
cp -f "$TMP_TR"/transcribe-native-macos-arm64-metal/*.dylib "$HELPERS_DIR/transcribe/"
rm -rf "$TMP_TR"

clang -O2 -Wall -Wextra \
    -I"$PWD/NativeHelpers" \
    "$PWD/NativeHelpers/transcribe-cli.c" \
    -L"$HELPERS_DIR/transcribe" -ltranscribe \
    -Wl,-rpath,@executable_path \
    -o "$HELPERS_DIR/transcribe/transcribe-cli"
chmod +x "$HELPERS_DIR/transcribe/transcribe-cli"

# 2. sherpa-onnx (macOS arm64 via Tsinghua PyPI mirror for fast domestic download)
if [[ ! -f "$HELPERS_DIR/sherpa/sherpa-onnx-offline" || ! -f "$HELPERS_DIR/sherpa/libonnxruntime.dylib" ]]; then
    if ! ls "$CACHE_DIR"/sherpa_onnx_bin-*macosx*arm64.whl >/dev/null 2>&1 || \
       ! ls "$CACHE_DIR"/sherpa_onnx_core-*macosx*arm64.whl >/dev/null 2>&1; then
        print "从清华镜像下载 sherpa-onnx (macOS arm64)…"
        python3 -m pip download --no-deps \
            -i https://pypi.tuna.tsinghua.edu.cn/simple \
            -d "$CACHE_DIR" \
            sherpa-onnx-bin sherpa-onnx-core
    fi
    TMP_SH="$(mktemp -d)"
    for whl in "$CACHE_DIR"/sherpa_onnx_bin-*macosx*arm64.whl "$CACHE_DIR"/sherpa_onnx_core-*macosx*arm64.whl; do
        unzip -qo "$whl" -d "$TMP_SH"
    done
    BIN_SRC="$(find "$TMP_SH" -name "sherpa-onnx-offline" -print -quit)"
    ONLINE_SRC="$(find "$TMP_SH" -name "sherpa-onnx" -type f -print -quit)"
    ORT_SRC="$(find "$TMP_SH" -name "libonnxruntime.dylib" -print -quit)"
    cp -f "$BIN_SRC" "$HELPERS_DIR/sherpa/sherpa-onnx-offline"
    cp -f "$ONLINE_SRC" "$HELPERS_DIR/sherpa/sherpa-onnx"
    cp -f "$ORT_SRC" "$HELPERS_DIR/sherpa/libonnxruntime.dylib"
    chmod +x "$HELPERS_DIR/sherpa/sherpa-onnx-offline" "$HELPERS_DIR/sherpa/sherpa-onnx"
    install_name_tool -add_rpath "@executable_path" "$HELPERS_DIR/sherpa/sherpa-onnx-offline" 2>/dev/null || true
    install_name_tool -add_rpath "@executable_path" "$HELPERS_DIR/sherpa/sherpa-onnx" 2>/dev/null || true
    rm -rf "$TMP_SH"
fi

# 3. llama.cpp (Metal arm64 for local SayIt-Polish GGUF)
if ! command -v llama-completion >/dev/null 2>&1 && command -v brew >/dev/null 2>&1; then
    print "通过 Homebrew 安装 llama.cpp…"
    HOMEBREW_NO_AUTO_UPDATE=1 brew install llama.cpp
fi

print "本地推理引擎已就绪：$HELPERS_DIR"
