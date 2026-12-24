#!/bin/bash
set -euo pipefail

echo "============================================"
echo "  LyricIsland 一键编译未签名 IPA (macOS)"
echo "============================================"

if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "错误：未检测到 Xcode 命令行工具，请先安装 Xcode 并运行: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    exit 1
fi

if [ ! -d "LyricIsland.xcodeproj" ]; then
    if ! command -v xcodegen >/dev/null 2>&1; then
        echo "未检测到 xcodegen，正在尝试通过 Homebrew 安装..."
        if command -v brew >/dev/null 2>&1; then
            brew install xcodegen
        else
            echo "请先安装 Homebrew 或手动安装 xcodegen: brew install xcodegen"
            exit 1
        fi
    fi
    echo "[1/3] 正在生成 LyricIsland.xcodeproj..."
    xcodegen generate
fi

BUILD_DIR="$(pwd)/build"
DERIVED_DIR="$BUILD_DIR/DerivedData"
PAYLOAD_DIR="$BUILD_DIR/Payload"
OUTPUT_IPA="$BUILD_DIR/LyricIsland_unsigned.ipa"

rm -rf "$BUILD_DIR"
mkdir -p "$PAYLOAD_DIR"

echo "[2/3] 正在编译 iOS 真机 Release 版本（无签名模式）..."
xcodebuild \
    -project LyricIsland.xcodeproj \
    -scheme LyricIsland \
    -configuration Release \
    -sdk iphoneos \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$DERIVED_DIR" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    AD_HOC_CODE_SIGNING_ALLOWED=NO \
    build

APP_PATH="$DERIVED_DIR/Build/Products/Release-iphoneos/LyricIsland.app"
if [ ! -d "$APP_PATH" ]; then
    echo "错误：未找到编译产物 $APP_PATH"
    exit 1
fi

echo "[3/3] 正在打包 Payload 并生成 IPA..."
cp -R "$APP_PATH" "$PAYLOAD_DIR/"
(cd "$BUILD_DIR" && zip -qry "$OUTPUT_IPA" Payload)

echo "============================================"
echo "编译成功！未签名 IPA 路径："
echo "  $OUTPUT_IPA"
echo ""
echo "提示：导入自签工具重签时，请保留 PlugIns/LyricIslandWidget.appex"
echo "（不要勾选移除扩展），否则灵动岛和小组件无法显示。"
echo "============================================"
