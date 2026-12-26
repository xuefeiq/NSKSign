#!/bin/bash
# 云 Mac 一键上机脚本
# 前提：已经在仓库根目录（有 project.yml 和 Sources/）
# 用法： ./scripts/bootstrap-mac.sh

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "=========================================="
echo " NSKSign 云 Mac 上机脚本"
echo " 工作目录：$ROOT"
echo "=========================================="
echo ""

# ---------- 1. 环境体检 ----------
echo "==> [1/5] 环境体检"
if ! xcode-select -p >/dev/null 2>&1; then
  echo "!! 没有 Xcode 命令行工具。请先安装 Xcode，再跑："
  echo "   sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  exit 1
fi
echo "  Xcode: $(xcodebuild -version | head -1)"
echo "  iOS SDK: $(xcrun --sdk iphoneos --show-sdk-version)"

echo ""
# ---------- 2. 依赖 ----------
echo "==> [2/5] 依赖"
if ! command -v brew >/dev/null 2>&1; then
  echo "!! 没装 Homebrew。请先跑："
  echo '   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
  exit 1
fi
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "  安装 xcodegen..."
  brew install xcodegen
fi
echo "  xcodegen: $(xcodegen --version)"

echo ""
# ---------- 3. 第三方库 ----------
echo "==> [3/5] 编译 zsign + OpenSSL（首次 5-12 分钟）"
./scripts/build-zsign.sh

echo ""
# ---------- 4. 生成工程 ----------
echo "==> [4/5] 生成 Xcode 工程"
xcodegen generate
ls -d NSKSign.xcodeproj

echo ""
# ---------- 5. 编译 ----------
echo "==> [5/5] 编译 App（不签名，只为看能不能过）"
mkdir -p build
set +e
xcodebuild \
  -project NSKSign.xcodeproj \
  -scheme NSKSign \
  -configuration Debug \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  build > build/build.log 2>&1
CODE=$?
set -e

 if [ $CODE -ne 0 ]; then
  echo ""
  echo "!! 编译失败，错误摘要："
  grep -E "error:" build/build.log | head -40
  echo ""
  echo "完整日志：build/build.log"
  exit $CODE
fi

echo ""
echo "✅ 编译通过"
APP="$(find build/DerivedData/Build/Products -name 'NSKSign.app' -maxdepth 4 | head -1)"
echo "  产物：$APP"
echo ""
echo "下一步：把 Xcode 签名配置改成你自己的 Apple ID 开发证书，然后真机运行。"
