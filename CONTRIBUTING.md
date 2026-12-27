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

   改了代码的 PR 必须在 PR 里写出验证提交 SHA：上面两项（4 个包的 SwiftPM 单测、`Xcode 27 Build`）都在这个最终提交上通过，附 CI 运行链接或本地命令输出。代码包括 Swift 源码、`project.yml` 等工程文件、`Package.swift` / `Package.resolved`、`ci/` 下的脚本和 `.github/workflows/`、`.github/actions/`。

   只有真正只改文档的 PR 例外：仓库根目录的 Markdown（`README.md`、`CONTRIBUTING.md`、`CHANGELOG*.md` 等）、`docs/`、`LICENSE`、Issue / PR 模板、`.github/dependabot.yml`。这类 PR 不跑这两项 macOS job：它们显示为跳过，GitHub 把跳过的必选检查算作通过。`Packages/`、`Apps/`、`ci/` 里的 Markdown（测试夹具、代码旁的 README）算代码，照常触发。判断由 CI 的 `Detect code changes` 做；它失败或 `Repository checks` 失败时照常运行，后者会让 `SwiftPM Unit Tests` 标红。拿不准时宁可多跑。

   **本机测试证据与远端 CI 二选一**：提交后在本机跑 `bash ci/run_all_tests.sh`，全部通过时末尾会打印一条 `<!-- local-ci {...} -->` 记录（指纹与 Opus 记录相同，绑定开始测试时所在提交相对 `origin/main` 的 diff；开始时工作区有未提交改动、或测试期间 HEAD 变了，都不打印）。把它贴进 PR 描述（推送后再贴也行：编辑描述会重新触发一次 CI，旧的那次被取消），远端 `SwiftPM Unit Tests` 就不再对这份 diff 重跑同样的测试，依赖它的变异测试照常运行（`ci/local_ci_gate.py`，脚本取 base 提交里的版本），提交后再改代码记录即失效。没有记录时远端照常跑。记录是自行声明的，发版仍会完整跑一遍。

   **合入前必须做一次独立 AI 评审（Opus / Gemini / Codex）**：由提交者用自己的 Agent 或 Codex（自己的额度）在本地启动一个 Claude Opus（`claude-opus-*`）、Gemini（`gemini-*`）或 Codex（`gpt-*` / `codex-*`）独立评审（用 Agent 自带的子代理或 Codex MCP 即可，不必另起 `claude -p` 进程），只给它 `git diff origin/main...HEAD` 和相关文件，不给你的结论，让它找正确性、崩溃安全、兼容性和测试缺口问题。把评审模型、所评审的提交 SHA、发现及处理结果写进 PR 的「Opus 评审」一节；评审须给出 0–100 分和卡点数，**分数 ≥ 90 且卡点为 0** 才能合入。评审通过后运行 `python3 ci/opus_review_gate.py stamp --model <模型 id> --score <分数> --blockers 0`，把输出的 `<!-- opus-review {...} -->` 贴进 PR 描述：其中的指纹是当前 diff（`git diff --binary origin/main...HEAD`，含空白和二进制改动）的 sha256。必选检查 `Opus Review Gate` 用 base 提交里的脚本（不用 PR 里的）重新计算指纹并核对模型、分数和卡点；评审后再改代码指纹就会失效，须重新评审。这项检查不调用模型、不消耗额度，记录由提交者自行声明。发版不检查它。`Secret scan (gitleaks)` 在 PR 和推送 `main` 时扫描全部历史，同样不是必选检查，但标红时先查清楚再合入：真密钥立即作废并告知维护者，误报按值加进 `.gitleaks.toml` 并写明原因。发版不跑它（发出去的提交合入 `main` 时已扫过），所以它不会拦发版。下载 gitleaks 失败时只给警告并跳过，重跑这个 job 即可；只有扫出命中（或 `.gitleaks.toml` 写坏）才标红。

   合入 `main` 不发版。合完一批 PR 后运行 `gh workflow run release.yml` 发 iOS TestFlight + macOS DMG：先对该提交跑一次发版测试（SwiftPM Release `-O`、iPhone + iPad XCUITest + 运行时零崩溃/零反馈环审计），通过后才归档上传。

## PR 验证证据

- **Bug 修复带一条修复前失败的测试**，在 PR 里写出测试名。修复了却说不出哪条测试在旧代码上会失败，就是还没证明修好。
- **不删除、不跳过、不放宽测试**。业务契约确实变了才改断言，并在 PR 里逐条说明改了哪条、为什么（[开发规范 §3.2](docs/DEVELOPMENT_GUIDELINES.md)）。
- **改前 / 改后证据**：同一台设备或同一型号模拟器、同样的步骤，各给一组截图、录屏或审计摘要。
- **性能改动给数字**：与 `main` 在同一设备、同样步骤下对比，写耗时、帧率或内存的具体值。
- **回归用例**：[docs/dev/regression-cases.md](docs/dev/regression-cases.md) 登记了踩过的坑和兜住它们的测试。改动碰到相关代码时写明重跑了第几条；修了新坑就补测试并新增一行。测试改名或删除时同步改这张表，`ruby ci/check_regression_cases.rb` 在 CI 里核对表里的每个测试和脚本都存在。
- **变异测试**：改了 `Packages/*/Sources` 下非 UI 的 Swift 源码时，CI 的 `Mutation Tests (changed files)` 把得分和存活的变异体写进 job summary，PR 里逐个处理存活者（见下方「变异测试」）。
- **未验证的条件逐条写**：哪些路径没测到、需要真机或真实服务端才能确认，各自为什么。
- **长输出放进 `<details>`**，正文只留结论。

## 变异测试

变异测试检查测试是不是真的在断言行为：工具把源码改坏一处（`<` 换成 `>=`、`&&` 换成 `||`、删掉一次调用、`true` 换成 `false` 等），每改一处跑一遍单测。测试因此失败，这个变异体就被「杀死」；测试照样通过，它就「存活」，说明这段逻辑改坏了也没有测试发现。得分是杀死数占总数的比例。

- **范围**：只变异 PR 改动的 `Packages/*/Sources/**/*.swift`，跳过 import 了 SwiftUI / UIKit / AppKit / WidgetKit / ActivityKit / WatchKit 的文件、生成的代码和测试文件；包里要有 `Tests/`。UI 由 UI 测试和截图兜底。
- **CI**：`Mutation Tests (changed files)` 只在 PR 改了上述文件时运行，用固定版本的 [Muter](https://github.com/muter-mutation-testing/muter) 17（下载后校验 SHA-256），最长 45 分钟。它等同一个 PR 的 `SwiftPM Unit Tests` 和 `Xcode 27 Build` 都通过后才开始，不和必选检查抢自托管 Mac 的两个槽位；在自托管 Mac 上用 2 个并行，托管 runner 上用 4 个。它不是必选检查，也不会让整个运行失败；发版测试不跑它。
- **PR 里怎么写**：在模板的「变异测试」一节填改动文件的得分，并逐个处理存活的变异体：补一条测试把它杀死，或写明为什么可以接受（等价变异，即改了也不改变行为；只影响日志或诊断文案；超时等）。暂不设得分门槛，先积累数据。
- **和「Bug 修复带一条修复前失败的测试」的关系**：那条测试证明这次修的 Bug 被兜住；变异测试检查改动的其余逻辑是否也被测试兜住。一个存活的变异体就是一处「改坏了也没有测试会失败」的地方，补的测试同样要先在变异后的代码上失败、在正确代码上通过，也就是对这个变异体做一次「修复前失败」。

本地运行（需要 Xcode 27.1+ 的 Swift 工具链；没装 Muter 时脚本会下载固定版本并校验）：

```bash
# 和 CI 相同：变异当前分支相对 origin/main 改动的文件，汇总写到 $MUTATION_OUT/summary.md
MUTATION_OUT=scratch/mutation bash ci/mutation_changed_files.sh origin/main

# 只看一个文件（在包目录里运行；先写一个 muter.conf.yml，格式见脚本里的 write_conf）
cd Packages/HappyClawKit
muter run --skip-update-check --files-to-mutate Sources/HappyClawKit/SessionOrdering.swift
```

每个变异体跑一次所在包的 `swift test`（默认 4 个并行，`MUTATION_WORKERS` 可调）。包目录里已有 `muter.conf.yml` 时脚本直接用它、不覆盖；这个文件在 `.gitignore` 里，确实要给某个包提交定制配置时用 `git add -f`。Muter 会在包旁边生成 `<包名>_mutated`、每个额外并行各一份 `<包名>_mutated_worker<n>` 和 `<包名>_muter_logs`，脚本跑完会删掉；手动跑 `muter` 时自己删。

## 更新日志

更新日志有两份，内容一一对应：[CHANGELOG.md](CHANGELOG.md)（英文）和 [CHANGELOG.zh-CN.md](CHANGELOG.zh-CN.md)（中文）。用户能感知的变化（新功能、体验改进、修复、升级时要注意的事）在两份的 Unreleased /「未发布」下按类别各加一行：用用户的话写，结尾带 PR 号。一个 PR 同时改两份。CI、测试、重构等纯内部改动不写。发版时把两份的 Unreleased /「未发布」都改成版本号和日期。

## PR 自检清单

- [ ] **单测同步维护**：新功能覆盖正常/异常路径；每个 Bug / 崩溃修复都附带修复前失败的回归单测。
- [ ] **无高危崩溃模式**：无 `Dictionary(uniqueKeysWithValues:)`、无 `try!`/`as!`/`fatalError()`、无裸调 `NSUbiquitousKeyValueStore.default`。
- [ ] **隐私权限同步**：若新增或修改相机、麦克风、语音识别、相册、Face ID 等系统 API，已同步补齐 `Apps/iOS/Info.plist` 的 `*UsageDescription`。
- [ ] **持久化向后兼容**：新增 `Codable` 字段均有默认值或可选类型，升级旧版本缓存不会解码失败。
- [ ] **Liquid Glass & iPhone Duo**：仅对悬浮控制层应用 `.glassEffect()`，尊重 `accessibilityReduceTransparency`，不硬编码机型/像素宽高。
- [ ] **无敏感信息**：不提交 `Config.xcconfig`、`.p8`、`.p12`、`.mobileprovision`、真实服务器地址、内网 IP 或个人凭据。
- [ ] **`.xcodeproj` 不入库**：所有工程配置变更仅修改 `project.yml`。
- [ ] **回归目录与更新日志**：测试改名或删除已同步 `docs/dev/regression-cases.md`；用户可感知的变化已同时写进 `CHANGELOG.md`（英文）和 `CHANGELOG.zh-CN.md`（中文）。
- [ ] **验证 SHA 与变异测试**：改了代码的 PR 写明在哪个最终提交上通过了 4 个包的单测和 `Xcode 27 Build`；改动文件里存活的变异体已补测试或说明原因。

## 安全问题

不要在公开 Issue 里报告安全漏洞，请按 [SECURITY.md](SECURITY.md) 通过 GitHub 私密安全公告提交。
