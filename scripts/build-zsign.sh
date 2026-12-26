#!/bin/bash
# 在 macOS 上交叉编译 zsign + OpenSSL 为 iOS 静态库
# 用法： ./scripts/build-zsign.sh
# 产物： Vendor/libzsign.a  Vendor/include/*.h  Vendor/openssl/
#
# 预估耗时（M1 4核）：OpenSSL 5-10 分钟，zsign 1-2 分钟

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build-zsign"
VENDOR="$ROOT/Vendor"
OPENSSL_VER="${OPENSSL_VER:-3.1.4}"
MIN_IOS="${MIN_IOS:-16.0}"
NCPU="$(sysctl -n hw.ncpu)"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "== 环境 =="
echo "  Xcode:  $(xcodebuild -version | head -1)"
echo "  SDK:    $SDK"
echo "  min iOS:$MIN_IOS"
echo "  CPU:    $NCPU"
echo ""

mkdir -p "$BUILD" "$VENDOR/include" "$VENDOR/openssl/lib"

# ----------------------------------------------------------------
# 1. OpenSSL
# ----------------------------------------------------------------
if [ -f "$VENDOR/openssl/lib/libcrypto.a" ] && [ -f "$VENDOR/openssl/lib/libssl.a" ]; then
  echo "==> 1/4 OpenSSL 已存在，跳过"
else
  echo "==> 1/4 编译 OpenSSL $OPENSSL_VER"
  cd "$BUILD"
  if [ ! -d "openssl-$OPENSSL_VER" ]; then
    URL1="https://www.openssl.org/source/openssl-$OPENSSL_VER.tar.gz"
    URL2="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VER/openssl-$OPENSSL_VER.tar.gz"
    curl -fL -o "openssl-$OPENSSL_VER.tar.gz" "$URL1" || curl -fL -o "openssl-$OPENSSL_VER.tar.gz" "$URL2"
    tar xzf "openssl-$OPENSSL_VER.tar.gz"
  fi
  cd "openssl-$OPENSSL_VER"

  make clean >/dev/null 2>&1 || true
  # ios64-xcrun 是 OpenSSL 3.x 自带的 iOS arm64 交叉编译目标
  ./Configure ios64-xcrun \
      no-shared no-tests no-asm no-legacy \
      --prefix="$VENDOR/openssl" \
      --openssldir="$VENDOR/openssl" \
      -mios-version-min="$MIN_IOS"

  make -j"$NCPU" build_libs
  make install_dev
  cd "$ROOT"
fi

# ----------------------------------------------------------------
# 2. zsign 源码
# ----------------------------------------------------------------
if [ ! -d "$BUILD/zsign" ]; then
  echo "==> 2/4 拉取 zsign"
  git clone --depth 1 https://github.com/zhlynn/zsign.git "$BUILD/zsign"
fi

SRC="$BUILD/zsign/src"
if [ ! -d "$SRC" ]; then
  echo "!! 找不到 $SRC，zsign 目录结构可能与预期不同"
  echo "   实际结构如下（请据此调整脚本）："
  find "$BUILD/zsign" -maxdepth 2 -type d
  exit 1
fi

echo ""
echo "==> zsign 真实接口声明（用于核对 Sources/Bridge/zsig_wrapper.cpp）"
grep -rnE "bool[[:space:]]+Init\(|bool[[:space:]]+SignFolder\(|class[[:space:]]+ZSignAsset" "$SRC" | head -20 || true
echo ""

# ----------------------------------------------------------------
# 3. 编译 zsign + 包装层
# ----------------------------------------------------------------
 echo "==> 3/4 编译 zsign"
mkdir -p "$BUILD/obj"

CPPFLAGS=(
  -std=c++17 -O2 -fPIC
  -arch arm64 -target "arm64-apple-ios$MIN_IOS" -isysroot "$SDK"
  -I"$SRC" -I"$SRC/common"
  -I"$VENDOR/openssl/include"
)

OBJS=()
while IFS= read -r f; do
  # 带 main() 的文件会造成符号冲突，剔除
  if grep -qE "^[[:space:]]*int[[:space:]]+main[[:space:]]*\(" "$f"; then
    echo "  skip (has main): ${f#$ROOT/}"
    continue
  fi
  base="$(echo "${f#$SRC/}" | tr '/.' '__')"
  o="$BUILD/obj/$base.o"
  echo "  cc ${f#$ROOT/}"
  xcrun --sdk iphoneos clang++ "${CPPFLAGS[@]}" -c "$f" -o "$o"
  OBJS+=("$o")
done < <(find "$SRC" -name '*.cpp' | sort)

echo "  cc Sources/Bridge/zsig_wrapper.cpp"
xcrun --sdk iphoneos clang++ "${CPPFLAGS[@]}" \
  -I"$ROOT/Sources/Bridge" \
  -c "$ROOT/Sources/Bridge/zsig_wrapper.cpp" \
  -o "$BUILD/obj/zsig_wrapper.o"
OBJS+=("$BUILD/obj/zsig_wrapper.o")

# ----------------------------------------------------------------
# 4. 合成静态库
# ----------------------------------------------------------------
 echo "==> 4/4 合成 libzsign.a"
rm -f "$VENDOR/libzsign.a"
xcrun --sdk iphoneos libtool -static -o "$VENDOR/libzsign.a" \
  "${OBJS[@]}" \
  "$VENDOR/openssl/lib/libssl.a" \
  "$VENDOR/openssl/lib/libcrypto.a"

# 头文件
cp "$ROOT/Sources/Bridge/zsig_wrapper.h" "$VENDOR/include/"
for h in zsign.hpp zsign.h; do
  if [ -f "$SRC/$h" ]; then cp "$SRC/$h" "$VENDOR/include/"; fi
done

 echo ""
echo "完成："
echo "  $VENDOR/libzsign.a  ($(du -h "$VENDOR/libzsign.a" | cut -f1))"
echo ""
echo "校验关键符号："
xcrun --sdk iphoneos nm "$VENDOR/libzsign.a" 2>/dev/null | grep -i "zsig_sign_folder" | head -3 \
  || echo "  !! 没找到 zsig_sign_folder，wrapper 可能没编进去"
