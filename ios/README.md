# 鸿枢 iPhone / iPad 客户端

一个原生 SwiftUI 应用，最低 iOS / iPadOS 17。共享的 `Hongshu` scheme 使用 Swift 6 和完整并发检查。通过系统导航、工具栏和控件采用当前系统的外观。没有 WebView、扩展、共享容器、推送 entitlement 或第三方 SDK。登录仅连接受信任的 HTTPS 中枢根地址。

## 在 Mac 上运行

需要 Apple 芯片、[Xcode 27 与对应版本的 macOS](https://developer.apple.com/xcode/system-requirements)、Python 3.10+、iOS 27 SDK 与 iPhone 和 iPad 模拟器。先在本机构建区创建一个不含 Git 元数据的项目副本。以下命令从仓库根目录执行，重新生成副本可纳入源文件及版本变动。

```bash
export IOS_BUILD_DIR="${BUILD_SCRATCH_ROOT:-$HOME/.build}/hongshu/ios"
mkdir -p "$IOS_BUILD_DIR"
work=$(mktemp -d "$IOS_BUILD_DIR/ide.XXXXXXXX")
python3 ios/tools/project.py prepare "$work"
open "$work/ios/Hongshu.xcodeproj"
```

- 选择 Hongshu 和目标设备。真机在 Signing & Capabilities 选自己的 Personal Team、自动签名，使用稳定且唯一的 `HONGSHU_BUNDLE`。需要时按 [Apple 说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)开启开发者模式。凭据、Team ID、证书、描述文件均留在本机。
- 根目录 `VERSION` 是版本真源。生成的 `Version.xcconfig` 为 `HongshuVersion` 保留完整版本串，`CFBundleShortVersionString` 取前三段，`CFBundleVersion` 复用[版本规则](../docs/VERSIONING.md)的数字顺序。例如 `0.2.0-alpha.30` 对应 `0.2.0` 与 `2000030`。
- 执行 `bash ios/ci.sh` 可在本机构建区重跑完整模拟器与归档流程。直接在 Xcode 按 ⌘U 时，未准备回环夹具的联网用例会提示跳过。CI 必须收到每台模拟器的真实请求完成标记，缺少任何一个都会失败。

## CI 与未签名安装包

沿用[计然的归档方式](https://github.com/IGNGserver/jiran-monitor/blob/807ac92/scripts/build-ios.sh)，从 `generic/platform=iOS` 未签名归档中取出 `Hongshu.app`，用 `ditto` 打包 `Payload/Hongshu.app`。鸿枢只需一个应用标识。仓库无需保存 Apple 证书、描述文件或账号。

`Hongshu validation` 的 `ios` 作业使用 [xcode-27](https://github.blog/changelog/2026-10-15-xcode-27-runner-image-generally-available/) 镜像，校验 Apple 芯片、工具链、SDK 版本和两类模拟器，串行运行 XCTest 与 XCUITest。CI 选择 Xcode 27.2。测试服务先绑定回环端口并写好两份测试配置。每台设备先用 `build-for-testing` 编译，成功后分别用 `test-without-building` 执行 `HongshuTests` 和 `HongshuUITests`，避免宿主进程和 UI 测试启动重叠。每台模拟器的测试阶段含冷启动和 UI 测试进程启动，最多 20 分钟。单项测试默认限时 180 秒。任一阶段超时或失败均会中止 CI。每次拉起仅监听 `127.0.0.1` 随机端口的临时 HTTP / WebSocket 服务。随机口令只写入构建区的测试资源，测试结束即清理。只有模拟器 Debug 路径可连此回环服务。此项验证 Apple 客户端与协议替身的交互，Go 和真实 MySQL 契约由 Linux 作业检查。

`ios/` 源码和构建工具变化、共享契约或全量范围会触发此作业。纯文档及单独 `VERSION` 变化保留轻量验证，始终测试版本编码。CI 使用 Release 配置对通用 iOS 真机目标禁用签名，检查二进制、版本、平台、设备族、图标、启动屏、敏感权限和测试资源隔离，生成并校验 ZIP。Actions 保留 `hongshu-ios-unsigned` 七天，内含 `hongshu-ios-v<VERSION>.ipa` 与 SHA-256 清单。不会发布或部署。下载并解压 Actions 产物后可在目录内运行 `shasum -a 256 -c SHA256SUMS`。

## 免费签名与验收边界

1. 优先用 Xcode Personal Team 从上述构建副本安装，验证自有设备和账号的签名能力。未签名 IPA 需要本人使用可信工具和匹配的开发描述文件签名才能安装。
2. 试用重签工具时，先核对 Actions 运行指向的提交，解压下载的外层 ZIP 并校验清单，再将 IPA 原文件交给工具签名安装。第三方工具兼容性待真机测试，不要把账号、中枢凭据或真实短信交给未知服务。
3. [Apple 免费账号的描述文件有七天期限](https://developer.apple.com/help/account/basics/about-your-developer-account/)，与 Actions 下载期限分别计算。到期前手动续签一次。例如用 [AltStore Classic](https://faq.altstore.io/altstore-classic/your-altstore) 侧载时可在 My Apps 选择 Refresh All，并重新打开鸿枢核对登录状态。

[免费签名不含原生 APNs](https://developer.apple.com/help/account/reference/supported-capabilities-ios/)。本地提醒取决于权限、保护数据可用性和系统调度。主屏幕网页推送使用独立的网页登录与授权。

用合成数据在 iPhone、iPad 分别验证安装、更新、续签、重装、锁屏、受保护数据、Face ID、局域网授权和本地提醒跳转。核对安装结果的 Bundle ID、Team ID、签名、描述文件有效期、实际授权、`hongshu://inbox` 和 Info.plist 的后台任务标识。身份变更需重新登录，在中枢撤销不用的旧设备。记录系统版本、设备、签名方式和通过情况，勿保存短信、凭据或含验证码的截图。
