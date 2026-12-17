# Veri Fin · iOS 移植版

这是对开源记账应用 **[LumiDesk/verifin](https://github.com/LumiDesk/verifin)**（Veri Fin）的 iOS 扩展，基于上游 `v1.25.2`（提交 `f20ac07`）。

上游只交付 Android；本仓库保留其 Flutter 业务层、SQLite 数据模型、GPL-3.0-or-later 许可证与原有 Android 工程，新增可独立编译的 iPhone 工程。

## iOS 版包含什么

- **核心记账**：支出、收入、转账、多级分类、多标签、图片附件、退款、待报销、周期记账与内置计算器。
- **资产与预算**：多账本、多币种账户、信用卡/信用账户、总预算与分类预算、预算周期、余额趋势和年度报告。
- **分析与导入**：日常/月度/年度看板、图表、支付宝/微信等账单导入、CSV 导出。
- **数据自主**：本地 SQLite、AES-GCM 加密备份、自动备份、WebDAV、可选 AI 助手（OpenAI 兼容端点，Key 仅存本机）。
- **系统集成**：每日记账本地通知、Face ID / Touch ID 应用锁、相机与相册附件。
- **界面**：沿用上游的深色/浅色主题、四 Tab 导航、中文/英文以及可选液态玻璃底栏。

## 为 iOS 做的改动

| 模块 | 实现 |
| --- | --- |
| 原生工程 | 新增 Swift AppDelegate、SceneDelegate、Runner.xcodeproj/xcworkspace、Swift Package 集成与资源目录 |
| 应用标识 | Bundle ID `top.talyra42.verifin`，显示名 `Veri Fin`，最低 iOS 15.0 |
| 图标 | 使用项目品牌图标生成不透明 AppIcon，避免透明通道被系统填黑 |
| 权限文案 | 相机、相册、Face ID、本地网络；ATS 允许用户自建 HTTP AI/WebDAV 端点 |
| 本地备份 | 写入应用沙盒 `Documents/Backups`，自动创建，目录 URI 使用稳定标识而非绝对路径 |
| 导出 | CSV、JSON、图片、ZIP 整包备份写入 `Documents/Downloads`，写后仍做字节数+SHA-256 校验 |
| 文件可见性 | 开启 `UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace`，在「文件 → 我的 iPhone → Veri Fin」可查看、恢复和导出 |
| Android 专属入口 | iOS 隐藏「桌面小组件」画廊；检查更新构建时关闭，避免把上游 Android APK 当成 iOS 更新 |
| 通知 | 复用 `flutter_local_notifications` 的 Darwin 实现；iOS 首次开启提醒时申请授权 |
| 生物识别 | 复用 `local_auth` 的 Darwin 实现，仅使用 Face ID / Touch ID |

核心账务、统计与迁移逻辑没有在 iOS 分支重写；它们与 Android 共用同一份 Dart 代码和测试。

## 构建

环境要求：macOS、Xcode（含 iOS SDK）、Flutter **3.47.2**（Dart 3.13）。插件由 Flutter 的 Swift Package Manager 集成生成，无需手写 Podfile。

```bash
flutter pub get
flutter analyze
flutter test

# 未签名 release；iOS 不需要 Android 的 flavor 参数
flutter build ios --release --no-codesign --dart-define=UPDATE_CHECK=false
```

需要真机安装时，用 Xcode 打开 `ios/Runner.xcworkspace`，在 Runner → Signing & Capabilities 选择自己的 Team，并把 Bundle ID 改成全网唯一的反向域名（或使用自己的 Apple Developer 账号注册原 Bundle ID），连接 iPhone 运行或 Archive。

### GitHub Actions 产物

`.github/workflows/ios.yml` 在 GitHub 托管的 macOS 上执行静态检查、release 构建，并把以下文件上传为 `VeriFin-iOS-unsigned` artifact：

- `VeriFin-iOS-unsigned.ipa`
- `VeriFin-iOS-unsigned.ipa.sha256`

也可在仓库 Actions 页面下载编译好的未签名 IPA，再用 Sideloadly、AltStore、爱思助手等使用自己的 Apple ID 重签安装。未签名 IPA 不能直接拖入 Finder 安装，也不需要把任何签名证书提交进仓库。

## iOS 端使用说明

- **本地备份**：在「我的 → 数据管理 → 本地备份」选择目录，iOS 会直接使用应用自己的 `Backups` 文件夹；恢复时使用系统文件选择器从「文件」中选取 `.zip` / `.json` / `.verifin` 备份。
- **导出位置**：页面提示的「下载目录」在 iOS 上是「文件 → 我的 iPhone → Veri Fin → Downloads」。这是应用沙盒内对用户可见的目录，不需要额外的文件访问权限。
- **WebDAV / AI**：地址支持 HTTPS，也允许自建 HTTP 端点；连接局域网服务时系统可能询问「本地网络」权限。
- **小组件**：当前版本没有 WidgetKit 扩展，入口已隐藏；Android 原有 RemoteViews 小组件不受影响。

## 验证

- `flutter analyze --no-pub`：通过，0 个问题。
- `flutter test --no-pub`：上游全部 1633 个测试通过，覆盖模型、SQLite 迁移/仓储、预算与报表统计、导入导出、备份恢复、设置及主要界面流程。
- iOS 原生编译与 IPA 产物：见下方「构建记录」。

### 构建记录

待本次本地 Xcode 构建完成后更新。

## 许可证

沿用上游 [GPL-3.0-or-later](LICENSE)。原项目版权归其作者所有；本仓库仅新增 iOS 适配。
