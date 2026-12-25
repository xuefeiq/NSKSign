#!/bin/bash
# 在 macOS 上交叉编译 zsign + OpenSSL 为 iOS 静态库
# 用法：./scripts/build-zsign.sh
# 产物：Vendor/libzsign.a、Vendor/include/*.h、Vendor/openssl/
#
# 要求：Xcode 命令行工具已装（xcode-select -p 有输出）

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build-zsign"
VENDOR="$ROOT/Vendor"

OPENSSL_VER="3.1.4"
ZSIGN_REPO="https://github.com/zhlynn/zsign.git"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
MIN_IOS="16.0"
ARCH="arm64"
TARGET="${ARCH}-apple-ios${MIN_IOS}"

mkdir -p "$BUILD" "$VENDOR/include" "$VENDOR/openssl/lib"

# ----------------------------------------------------------------
# 1. OpenSSL
# ----------------------------------------------------------------
if [ ! -f "$VENDOR/openssl/lib/libssl.a" ]; then
  echo "==> 1/3 编译 OpenSSL ${OPENSSL_VER}"
  cd "$BUILD"
  if [ ! -d "openssl-${OPENSSL_VER}" ]; then
    curl -LO "https://www.openssl.org/source/openssl-${OPENSSL_VER}.tar.gz"
    tar xzf "openssl-${OPENSSL_VER}.tar.gz"
  fi
  cd "openssl-${OPENSSL_VER}"

  # zsign 只需要 C 部分，no-asm 避免 iOS 汇编坑
  ./Configure ios64-cross no-shared no-tests no-asm \
      --prefix="$VENDOR/openssl" \
      --openssldir="$VENDOR/openssl" \
      -isysroot "$SDK" \
      -mios-version-min="$MIN_IOS" 2>/dev/null \
    || ./Configure iossimulator-xcrun no-shared no-tests no-asm \
      --prefix="$VENDOR/openssl" --openssldir="$VENDOR/openssl"

  make -j"$(sysctl -n hw.ncpu)" build_libs
  make install_dev
  cd "$ROOT"
else
  echo "==> 1/3 OpenSSL 已存在，跳过"
fi

# ----------------------------------------------------------------
# 2. zsign 源码
# ----------------------------------------------------------------
if [ ! -d "$BUILD/zsign" ]; then
  echo "==> 2/3 拉取 zsign"
  git clone --depth 1 "$ZSIGN_REPO" "$BUILD/zsign"
fi

CPP_FLAGS=(
  -std=c++17 -O2 -fPIC
  -arch "$ARCH" -target "$TARGET" -isysroot "$SDK"
  -I"$BUILD/zsign/src"
  -I"$BUILD/zsign/src/common"
  -I"$VENDOR/openssl/include"
  -DOPENSSL_NO_UI=1
)

OBJS=()
mkdir -p "$BUILD/obj"
cd "$BUILD/zsign/src"
for f in $(find . -name '*.cpp'); do
  o="$BUILD/obj/$(echo "$f" | tr '/.' '__').o"
  echo "  cc $f"
  xcrun --sdk iphoneos clang++ "${CPP_FLAGS[@]}" -c "$f" -o "$o"
  OBJS+=("$o")
done

# 我们自己的 C 包装
echo "  cc zsig_wrapper.cpp"
xcrun --sdk iphoneos clang++ "${CPP_FLAGS[@]}" \
  -c "$ROOT/Sources/Bridge/zsig_wrapper.cpp" \
  -I"$ROOT/Sources/Bridge" \
  -o "$BUILD/obj/zsig_wrapper.o"
OBJS+=("$BUILD/obj/zsig_wrapper.o")
cd "$ROOT"

# ----------------------------------------------------------------
# 3. 合成静态库
# ----------------------------------------------------------------
 echo "==> 3/3 合成 libzsign.a"
xcrun --sdk iphoneos libtool -static -o "$VENDOR/libzsign.a" \
  "${OBJS[@]}" \
  "$VENDOR/openssl/lib/libssl.a" \
  "$VENDOR/openssl/lib/libcrypto.a"

# 头文件
cp "$BUILD/zsign/src/zsign.h" "$VENDOR/include/" 2>/dev/null || true
cp "$ROOT/Sources/Bridge/zsig_wrapper.h" "$VENDOR/include/"

# 打通头文件搜索路径：把 zsign 的 src 也软链进去
rm -rf "$VENDOR/include/zsign"
ln -s "$BUILD/zsign/src" "$VENDOR/include/zsign"

 echo ""
echo "✅ 完成"
echo "   $VENDOR/libzsign.a  ($(du -h "$VENDOR/libzsign.a" | cut -f1))"
echo ""
echo "校验符号："
xcrun --sdk iphoneos nm "$VENDOR/libzsign.a" 2>/dev/null | grep -i "zsig_sign_folder" | head -3 || echo "  （没找到，请检查 wrapper 是否编进去）"
