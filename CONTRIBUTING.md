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

5. **提交 PR 与自动合入门禁**：按 `.github/PULL_REQUEST_TEMPLATE.md` 填齐背景、改动前后、兼容与回滚、验证 SHA 与真机/模拟器证据（证据要求见下方「PR 验证证据」）。合入 `main` 需要以下 2 项必选检查通过（不要求分支与 `main` 同步）：
   - `SwiftPM Unit Tests`（4 包 Debug 单测；也带出 `Repository checks` 的结果：隐私检查、双静态崩溃守卫、原生 UX 基线在 Linux 上先跑，未通过时这一项同样失败）
   - `Xcode 27 Build`（iOS 27 模拟器目标编译全部可选扩展 + macOS 编译，不启动模拟器）

   只改文档的 PR（Markdown、`docs/`、Issue / PR 模板、`.github/dependabot.yml`）不跑这两项 macOS job：它们显示为跳过，GitHub 把跳过的必选检查算作通过。判断由 CI 的 `Detect code changes` 做；它失败或 `Repository checks` 失败时照常运行，后者会让 `SwiftPM Unit Tests` 标红。

   `HappyClaw Opus Review` 照常运行、结果供参考，不阻断合入；发布时只把未通过的 Opus 评审记为警告。`Secret scan (gitleaks)` 每次扫描全部历史，同样不是必选检查，但标红时先查清楚再合入：真密钥立即作废并告知维护者，误报按值加进 `.gitleaks.toml` 并写明原因。

   合入 `main` 不发版。合完一批 PR 后运行 `gh workflow run release.yml` 发 iOS TestFlight + macOS DMG：先对该提交跑一次发版测试（SwiftPM Release `-O`、iPhone + iPad XCUITest + 运行时零崩溃/零反馈环审计），通过后才归档上传。

## PR 验证证据

- **Bug 修复带一条修复前失败的测试**，在 PR 里写出测试名。修复了却说不出哪条测试在旧代码上会失败，就是还没证明修好。
- **不删除、不跳过、不放宽测试**。业务契约确实变了才改断言，并在 PR 里逐条说明改了哪条、为什么（[开发规范 §3.2](docs/DEVELOPMENT_GUIDELINES.md)）。
- **改前 / 改后证据**：同一台设备或同一型号模拟器、同样的步骤，各给一组截图、录屏或审计摘要。
- **性能改动给数字**：与 `main` 在同一设备、同样步骤下对比，写耗时、帧率或内存的具体值。
- **回归用例**：[docs/dev/regression-cases.md](docs/dev/regression-cases.md) 登记了踩过的坑和兜住它们的测试。改动碰到相关代码时写明重跑了第几条；修了新坑就补测试并新增一行。测试改名或删除时同步改这张表，`ruby ci/check_regression_cases.rb` 在 CI 里核对表里的每个测试和脚本都存在。
- **未验证的条件逐条写**：哪些路径没测到、需要真机或真实服务端才能确认，各自为什么。
- **长输出放进 `<details>`**，正文只留结论。

## 更新日志

用户能感知的变化（新功能、体验改进、修复、升级时要注意的事）在 [CHANGELOG.md](CHANGELOG.md) 的「未发布」下按类别加一行：用用户的话写，结尾带 PR 号。CI、测试、重构等纯内部改动不写。发版时把「未发布」改成版本号和日期。

## PR 自检清单

- [ ] **单测同步维护**：新功能覆盖正常/异常路径；每个 Bug / 崩溃修复都附带修复前失败的回归单测。
- [ ] **无高危崩溃模式**：无 `Dictionary(uniqueKeysWithValues:)`、无 `try!`/`as!`/`fatalError()`、无裸调 `NSUbiquitousKeyValueStore.default`。
- [ ] **隐私权限同步**：若新增或修改相机、麦克风、语音识别、相册、Face ID 等系统 API，已同步补齐 `Apps/iOS/Info.plist` 的 `*UsageDescription`。
- [ ] **持久化向后兼容**：新增 `Codable` 字段均有默认值或可选类型，升级旧版本缓存不会解码失败。
- [ ] **Liquid Glass & iPhone Duo**：仅对悬浮控制层应用 `.glassEffect()`，尊重 `accessibilityReduceTransparency`，不硬编码机型/像素宽高。
- [ ] **无敏感信息**：不提交 `Config.xcconfig`、`.p8`、`.p12`、`.mobileprovision`、真实服务器地址、内网 IP 或个人凭据。
- [ ] **`.xcodeproj` 不入库**：所有工程配置变更仅修改 `project.yml`。
- [ ] **回归目录与更新日志**：测试改名或删除已同步 `docs/dev/regression-cases.md`；用户可感知的变化已写进 `CHANGELOG.md`。

## 安全问题

不要在公开 Issue 里报告安全漏洞，请按 [SECURITY.md](SECURITY.md) 通过 GitHub 私密安全公告提交。
