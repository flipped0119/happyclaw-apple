# Contributing to HappyClaw Apple (iOS / iPadOS / macOS)

欢迎协作者和社区提交 Pull Request！提交前请完整阅读 [**开发与测试规范（docs/DEVELOPMENT_GUIDELINES.md）**](docs/DEVELOPMENT_GUIDELINES.md)。

## 标准开源迭代流程（Issue → RFC → PR → 验证合入）

1. **先建 Issue / RFC**：
   - Bug / 闪退请用 `.github/ISSUE_TEMPLATE/bug_report.yml`（建议附 App 内导出的脱敏诊断包）；
   - 新功能请用 `feature_request.yml`；
   - 跨层架构、状态机或大型交互重构（>500 行或跨多模块）请先提 **RFC**（`rfc.yml` 或 `docs/rfcs/`），对齐后再拆小步 PR 提交。
2. **Fork / 切分支开发**：从最新 `main` 切出单一主题分支（`feat/...`、`fix/...`、`docs/...`；`main` 开启分支保护，禁止直接 push）。
3. **本地全量验证（含静态守卫 + Debug & Release `-O` 单测）**：

```bash
# 1) 双静态崩溃与工程守卫
bash ci/check_engineering_guards.sh
bash ci/check_crash_guards.sh

# 2) 全部 4 个 SwiftPM Package 单元测试（并验证 Release -O 防 Swift 6.4 编译器回归）
bash ci/run_all_tests.sh
swift test -c release --package-path Packages/HappyClawKit
swift test -c release --package-path Packages/HappyClawFeatures
```

4. **真机 / iOS 27 模拟器与 macOS 验证证据**：
   - 如本机有 **Xcode 27.1+** 与 **XcodeGen**，运行 `bash ci/run_ios_smoke_and_audit.sh` 验证 iOS 27 模拟器严格 XCUITest 与零崩溃/零布局反馈环审计，并在 PR 中附上真机或模拟器截图/审计结果：

```bash
xcodegen generate --spec project.yml
TRIM_SIM_DAEMONS=0 bash ci/run_ios_smoke_and_audit.sh
xcodebuild -project HappyClaw.xcodeproj -scheme HappyClawMac \
  -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build
```

5. **提交 PR 与自动合入门禁**：按 `.github/PULL_REQUEST_TEMPLATE.md` 填齐背景、改动前后、兼容与回滚、验证 SHA 与真机/模拟器证据。合入 `main` 需要以下 2 项必选检查通过（不要求分支与 `main` 同步）：
   - `SwiftPM Unit Tests`（4 包 Debug 单测；也带出 `Repository checks` 的结果：隐私检查、双静态崩溃守卫、原生 UX 基线在 Linux 上先跑，未通过时这一项同样失败）
   - `Xcode 27 Build`（iOS 27 模拟器目标编译全部可选扩展 + macOS 编译，不启动模拟器）

   `HappyClaw Opus Review` 照常运行、结果供参考，不阻断合入；发布时只把未通过的 Opus 评审记为警告。

   合入 `main` 不发版。合完一批 PR 后运行 `gh workflow run release.yml` 发 iOS TestFlight + macOS DMG：先对该提交跑一次发版测试（SwiftPM Release `-O`、iPhone + iPad XCUITest + 运行时零崩溃/零反馈环审计），通过后才归档上传。

## PR 自检清单

- [ ] **单测同步维护**：新功能覆盖正常/异常路径；每个 Bug / 崩溃修复都附带回归单测。
- [ ] **无高危崩溃模式**：无 `Dictionary(uniqueKeysWithValues:)`、无 `try!`/`as!`/`fatalError()`、无裸调 `NSUbiquitousKeyValueStore.default`。
- [ ] **隐私权限同步**：若新增或修改相机、麦克风、语音识别、相册、Face ID 等系统 API，已同步补齐 `Apps/iOS/Info.plist` 的 `*UsageDescription`。
- [ ] **持久化向后兼容**：新增 `Codable` 字段均有默认值或可选类型，升级旧版本缓存不会解码失败。
- [ ] **Liquid Glass & iPhone Duo**：仅对悬浮控制层应用 `.glassEffect()`，尊重 `accessibilityReduceTransparency`，不硬编码机型/像素宽高。
- [ ] **无敏感信息**：不提交 `Config.xcconfig`、`.p8`、`.p12`、`.mobileprovision`、真实服务器地址、内网 IP 或个人凭据。
- [ ] **`.xcodeproj` 不入库**：所有工程配置变更仅修改 `project.yml`。
