# Contributing to HappyClaw Apple (iOS / iPadOS / macOS)

欢迎协作者和社区提交 Pull Request！提交前请完整阅读 [**开发与测试规范（docs/DEVELOPMENT_GUIDELINES.md）**](docs/DEVELOPMENT_GUIDELINES.md)。

## 提交流程

1. Fork 本仓库，或作为被邀请的协作者从 `main` 切出新分支（`feat/...`、`fix/...`、`docs/...`；`main` 开启分支保护，不允许直接 push）。
2. 本地运行工程守护脚本与全部 4 个 SwiftPM Package 单元测试：

```bash
# 一键执行崩溃安全守护 + 4 个 SwiftPM Package 全部单测
bash ci/run_all_tests.sh
```

3. 如果本机安装了 **Xcode 27.1+** 与 **XcodeGen**（`brew install xcodegen`），同时验证 iOS Simulator 与 macOS Target 编译和测试：

```bash
xcodegen generate --spec project.yml
xcodebuild -project HappyClaw.xcodeproj -scheme HappyClaw \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  CODE_SIGNING_ALLOWED=NO test
```

4. 提交 Pull Request 到 `main`，确保以下 CI Checks 全部变绿：
   - `SwiftPM Unit Tests`（含敏感信息检查、崩溃安全守护、原生 UX 基线检查、4 包单测）
   - `Xcode 27 Build & iOS Tests`
   - `Xcode 27 macOS Build`

## PR 自检清单

- [ ] **单测同步维护**：新功能覆盖正常/异常路径；每个 Bug / 崩溃修复都附带回归单测。
- [ ] **无高危崩溃模式**：无 `Dictionary(uniqueKeysWithValues:)`、无 `try!`/`as!`/`fatalError()`、无裸调 `NSUbiquitousKeyValueStore.default`。
- [ ] **隐私权限同步**：若新增或修改相机、麦克风、语音识别、相册、Face ID 等系统 API，已同步补齐 `Apps/iOS/Info.plist` 的 `*UsageDescription`。
- [ ] **持久化向后兼容**：新增 `Codable` 字段均有默认值或可选类型，升级旧版本缓存不会解码失败。
- [ ] **Liquid Glass & iPhone Duo**：仅对悬浮控制层应用 `.glassEffect()`，尊重 `accessibilityReduceTransparency`，不硬编码机型/像素宽高。
- [ ] **无敏感信息**：不提交 `Config.xcconfig`、`.p8`、`.p12`、`.mobileprovision`、真实服务器地址、内网 IP 或个人凭据。
- [ ] **`.xcodeproj` 不入库**：所有工程配置变更仅修改 `project.yml`。
