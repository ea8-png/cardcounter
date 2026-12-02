#!/bin/bash
# 在 macOS + Xcode 上构建「巨魔(TrollStore)可直接安装」的 IPA
# 用法: ./build_ipa.sh
# 产物: build/CardCounter.ipa —— 真机 arm64 架构，ldid 伪签 + App Group entitlements
# 失败时：编译日志写入 build/ios/ipa/build_error.txt，并上传到 GitHub 仓库 logs/last_error.txt
set -euo pipefail

cd "$(dirname "$0")"

OUT="build"
DERIVED="$OUT/derived"
mkdir -p "$OUT"

# 失败时把错误日志上传到 GitHub 仓库（Codemagic 构建失败时不发布 artifacts）
upload_log() {
  local f="$1"
  [ -s "$f" ] || return 0
  cp "$f" "$OUT/ios/ipa/build_error.txt" 2>/dev/null || true
  if [ -n "${GH_PAT:-}" ]; then
    B64=$(base64 < "$f" | tr -d '\n')
    curl -s -X PUT -H "Authorization: token $GH_PAT" \
      -H "Accept: application/vnd.github+json" \
      -d "{\"message\":\"ci: build error log\",\"content\":\"$B64\"}" \
      "https://api.github.com/repos/lj249969619/cardcounter/contents/logs/last_error.txt" >/dev/null || true
  fi
}

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "安装 XcodeGen..."
  brew install xcodegen
fi
if ! command -v ldid >/dev/null 2>&1; then
  echo "安装 ldid（伪签并注入 entitlements）..."
  brew install ldid
fi

echo "生成工程..."
if ! xcodegen generate 2>&1 | tee "$OUT/xcodegen.log"; then
  mkdir -p "$OUT/ios/ipa"
  tail -n 80 "$OUT/xcodegen.log" > "$OUT/ios/ipa/build_error.txt"
  upload_log "$OUT/ios/ipa/build_error.txt"
  exit 1
fi

rm -rf "$DERIVED"

# 关键 1：必须真机目标 generic/platform=iOS，不能用 iOS Simulator，
# 否则是模拟器架构，巨魔装真机会失败/闪退。
# 关键 2：用 build 而非 archive，绕开 archive 对 app extension 的签名前置检查。
echo "编译真机 arm64 版本（不签名）..."
if ! xcodebuild -project CardCounter.xcodeproj \
  -scheme CardCounter \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  build 2>&1 | tee "$OUT/xcodebuild.log"; then
  echo "编译失败，提取错误日志..."
  mkdir -p "$OUT/ios/ipa"
  grep -E "error:" "$OUT/xcodebuild.log" | head -30 > "$OUT/ios/ipa/build_error.txt" || true
  if [ ! -s "$OUT/ios/ipa/build_error.txt" ]; then
    tail -n 150 "$OUT/xcodebuild.log" > "$OUT/ios/ipa/build_error.txt"
  fi
  upload_log "$OUT/ios/ipa/build_error.txt"
  exit 1
fi

APP="$DERIVED/Build/Products/Release-iphoneos/CardCounter.app"
if [ ! -d "$APP" ]; then
  echo "编译失败，找不到 $APP"
  exit 1
fi

echo "确认架构为 arm64（真机）..."
lipo -info "$APP/CardCounter" || file "$APP/CardCounter"

echo "打包 Payload..."
mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"

# 关键 3：不签名时 entitlements 不会嵌入二进制，必须 ldid 手动伪签注入，
# 否则 App Group 不生效，扩展传帧给主 App 失败。
echo "ldid 伪签注入 entitlements..."
ldid -SCardCounter/CardCounter.entitlements "$OUT/Payload/CardCounter.app/CardCounter"

APPEX="$OUT/Payload/CardCounter.app/PlugIns/BroadcastExtension.appex/BroadcastExtension"
if [ -f "$APPEX" ]; then
  ldid -SBroadcastExtension/BroadcastExtension.entitlements "$APPEX"
else
  echo "警告：找不到扩展二进制 $APPEX，检查工程是否嵌入了 BroadcastExtension"
  find "$OUT/Payload/CardCounter.app" -name 'BroadcastExtension*' -print
fi

echo "生成 IPA..."
(cd "$OUT" && zip -q -r CardCounter.ipa Payload)
rm -rf "$OUT/Payload"

echo "完成: $OUT/CardCounter.ipa"
echo "架构: 真机 arm64；签名: ldid 伪签 + App Group entitlements"
echo "用巨魔(TrollStore)打开此 IPA 安装即可，永久有效，无需开发者账号、无需 7 天重签。"
