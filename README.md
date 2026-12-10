# OctoCrack

Octo Browser (net.octobrowser.mobile) 3.2.0 脱壳版的订阅解锁注入 dylib + GitHub Actions 云 Mac 构建。

## 原理

Octo Browser 是订阅制 + 服务端强校验。App 通过 `NSURLSession` 请求订阅验证接口
（`validate_signed_subscription` / `validate_subscription` / `validateAndLog`），
拿到服务器下发的 `UserPermissionsDTO` / `Subscription` 状态决定是否解锁。

本 dylib 用 Objective-C runtime 的 method swizzling（不依赖 libsubstrate），
hook `NSURLSession` 的 `dataTaskWithRequest:completionHandler:` 等方法，
在 completion 回调里拦截订阅验证接口的响应，改写成「已订阅 + 无限 profile」。

## 文件结构

```
src/OctoCrack.m                             注入 dylib 源码
scripts/build.sh                            编译 + 注入 + 重签名 + 打包脚本
.github/workflows/build.yml                 GitHub Actions 云 Mac 构建
OctoBrowser_3.2.0_decrypted.lossless.zip   脱壳版 ipa（zip）
```

## 构建（GitHub Actions 云 Mac）

1. 推到 GitHub 仓库（含本仓库所有文件）
2. Actions 自动触发，或在 Actions 页手动 `Run workflow`
3. 构建完成后在 Artifact 里下载 `OctoCrack.dylib` 和 `OctoBrowser_unlocked.ipa`

## 本地构建（需 macOS + Xcode）

```bash
# 只编 dylib
cd src
xcrun -sdk iphoneos clang -arch arm64 -dynamiclib \
  -miphoneos-version-min=14.0 \
  -framework Foundation -framework CFNetwork \
  -o OctoCrack.dylib OctoCrack.m

# 完整打包
./scripts/build.sh
```

## 使用

- **越狱设备**：把 `OctoCrack.dylib` 放进 `/Library/MobileSubstrate/DynamicLibraries/`，
  并写一个同名 plist 指定目标 bundle id `net.octobrowser.mobile`。
- **未越狱设备**：用 `OctoBrowser_unlocked.ipa` 侧载（TrollStore / AltStore / 自签）。

## 注意

- 若 `validate_signed_subscription` 的 `signed` 响应带服务端签名校验，纯 JSON 改写可能被拒。
  此时 fallback 方案：App 内置 `StubBillingAPI`（桩计费）与 `octo.api.hostOverride`（API 主机覆盖），
  可进一步挖掘这两条更干净的路径。
