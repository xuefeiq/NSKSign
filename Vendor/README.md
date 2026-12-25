# Vendor 目录

这里放编译产物，**不入版本库**（见 `.gitignore`）。

## 需要生成的东西

```
Vendor/
  libzsign.a              # zsign + OpenSSL 静态库合体
  include/zsign.h
  include/zsig_wrapper.h
  openssl/include/*.h
  openssl/lib/
```

## 生成步骤（必须 macOS）

```bash
cd client-ios
chmod +x scripts/build-zsign.sh
./scripts/build-zsign.sh
```

脚本会做三件事：

1. 拉 OpenSSL 3.1.4，按 ios-arm64 交叉编译（no-shared, no-tests）
2. 拉 zsign，用它自带的 Makefile 目标编出对象文件
3. 把 `zsig_wrapper.cpp` 编进去，用 `libtool -static` 合成 `libzsign.a`

## 为什么不在 CI 里编

OpenSSL 交叉编译空跑 20–30 分钟，且对 Xcode 版本敏感。
CI 目前只做 Swift 类型检查，就是为了把“代码写得对不对”和“库能不能编”两件事分开。
