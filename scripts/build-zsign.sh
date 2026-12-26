#!/bin/bash
# 在 macOS 上交叉编译 zsign + OpenSSL 为 iOS 静态库
# 用法： ./scripts/build-zsign.sh
# 产物： Vendor/libzsign.a  Vendor/include/zsign/*.h  Vendor/openssl/
#
# 预估耗时（M1 4核）：OpenSSL 5-10 分钟，zsign 1-2 分钟
#
# 注意（第三轮核对后修正）：
#   1. zsign 源码里除了 C++（src/*.cpp + src/common/*.cpp）还依赖
#      src/third-party/minizip/*.c 与 src/third-party/zlib/*.c，
#      原脚本只编 *.cpp → 链接时 zip/unzip/inflate 全部未定义。
#   2. zsign 没有 zsign.h 这个头文件：真实接口在 src/openssl.h（ZSignAsset）
#      与 src/bundle.h（ZBundle），且它们 include "common.h"/"json.h"。
#      所以把 src/*.h 与 src/common/*.h 平铺复制到 Vendor/include/zsign/，
#      zsig_wrapper.cpp 里 #include "bundle.h" / "openssl.h" 即可。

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

mkdir -p "$BUILD" "$VENDOR/include/zsign" "$VENDOR/openssl/lib"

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
  # 注意：不能加 no-legacy！很多共享企业证书 p12 的证书袋用 RC2-40 (PBE-SHA1-RC2-40) 加密，
  # RC2 属于 legacy provider；缺了它 zsign PKCS12_parse 会解不开证书，报「密码错误/不匹配」。
  # 必须同时加 no-module：OpenSSL 3 默认把 legacy 编成独立 legacy.dylib 插件（不会打进 App），
  # 只有 no-module 才会让 legacy 以 STATIC_LEGACY 内建进 libcrypto.a。
  ./Configure ios64-xcrun \
      no-shared no-module no-tests no-asm enable-legacy \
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
grep -rnE "bool[[:space:]]+Init\(|SignFolder\(" "$SRC"/openssl.h "$SRC"/bundle.h | head -10 || true
echo ""

# ----------------------------------------------------------------
# 3. 编译 zsign + minizip/zlib + 包装层
# ----------------------------------------------------------------
echo "==> 3/4 编译 zsign"
rm -rf "$BUILD/obj"
mkdir -p "$BUILD/obj"

CPPFLAGS=(
  -std=c++17 -O2 -fPIC
  -arch arm64 -target "arm64-apple-ios$MIN_IOS" -isysroot "$SDK"
  -I"$SRC" -I"$SRC/common"
  -I"$SRC/third-party/minizip" -I"$SRC/third-party/zlib"
  -I"$VENDOR/openssl/include"
)
CFLAGS=(
  -O2 -fPIC
  -arch arm64 -target "arm64-apple-ios$MIN_IOS" -isysroot "$SDK"
  -DHAVE_UNISTD_H=1
  -I"$SRC/third-party/minizip" -I"$SRC/third-party/zlib"
)

OBJS=()

# 3.1 zsign C++（跳过带 main() 的 zsign.cpp，避免和 App 的 main 冲突）
while IFS= read -r f; do
  if grep -qE "^[[:space:]]*int[[:space:]]+main[[:space:]]*\(" "$f"; then
    echo "  skip (has main): ${f#$BUILD/zsign/}"
    continue
  fi
  base="$(echo "${f#$SRC/}" | tr '/.' '__')"
  o="$BUILD/obj/$base.o"
  echo "  cxx ${f#$BUILD/zsign/}"
  xcrun --sdk iphoneos clang++ "${CPPFLAGS[@]}" -c "$f" -o "$o"
  OBJS+=("$o")
done < <(find "$SRC" -name '*.cpp' ! -path '*/third-party/*' | sort)

# 3.2 minizip + zlib 的 C 源码（iowin32.c 是 Windows 专用；gz* 用不到）
while IFS= read -r f; do
  case "$f" in
    */iowin32.c|*/mztools.c|*/gzclose.c|*/gzlib.c|*/gzread.c|*/gzwrite.c) continue ;;
  esac
  base="$(echo "${f#$SRC/}" | tr '/.' '__')"
  o="$BUILD/obj/$base.o"
  echo "  cc  ${f#$BUILD/zsign/}"
  xcrun --sdk iphoneos clang "${CFLAGS[@]}" -c "$f" -o "$o"
  OBJS+=("$o")
done < <(find "$SRC/third-party/minizip" "$SRC/third-party/zlib" -name '*.c' | sort)

# 3.3 包装层 zsig_wrapper.cpp 不编进 libzsign.a！
#     Xcode 工程会把 Sources/Bridge/zsig_wrapper.cpp 直接编进 App target，
#     若这里也编进静态库（配合 -force_load）会报 duplicate symbol _zsig_sign_folder。

# ----------------------------------------------------------------
# 4. 合成静态库 + 导出头文件
# ----------------------------------------------------------------
echo "==> 4/4 合成 libzsign.a"
rm -f "$VENDOR/libzsign.a"
xcrun --sdk iphoneos libtool -static -o "$VENDOR/libzsign.a" \
  "${OBJS[@]}" \
  "$VENDOR/openssl/lib/libssl.a" \
  "$VENDOR/openssl/lib/libcrypto.a"

# 头文件：zsign 的 src/*.h + src/common/*.h 平铺进 Vendor/include/zsign/
# （bundle.h → common.h / json.h 是同目录引用；不与 OpenSSL 的 sha.h 混放，避免同名冲突）
rm -f "$VENDOR/include/zsign.hpp" "$VENDOR/include/zsign.h"
mkdir -p "$VENDOR/include/zsign"
cp "$SRC"/*.h "$VENDOR/include/zsign/"
cp "$SRC"/common/*.h "$VENDOR/include/zsign/"
cp "$ROOT/Sources/Bridge/zsig_wrapper.h" "$VENDOR/include/zsign/"

echo ""
echo "== 校验 OpenSSL legacy provider（RC2 等旧 p12 算法依赖它） =="
if xcrun --sdk iphoneos nm "$VENDOR/libzsign.a" 2>/dev/null | grep -qi "legacy_provider_init"; then
  echo "  ok：libzsign.a 内含 legacy provider，可解析 RC2 加密的 p12"
else
  echo "  !! 警告：未在 libzsign.a 找到 legacy_provider_init 符号"
fi

echo "完成："
echo "  $VENDOR/libzsign.a  ($(du -h "$VENDOR/libzsign.a" | cut -f1))"
echo ""
echo "校验关键符号（静态库里应只有 zsign 本体，不含 zsig_sign_folder）："
if xcrun --sdk iphoneos nm "$VENDOR/libzsign.a" 2>/dev/null | grep -qi "zsig_sign_folder"; then
  echo "  !! 静态库里出现了 zsig_sign_folder，会与 App 内的 wrapper 重复"
else
  echo "  ok：静态库不含 zsig_sign_folder（由 App target 编译 wrapper）"
fi
