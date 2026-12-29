## 关联 Issue / RFC

<!-- 填写 Closes #xx 或 Refs #xx；重大架构或跨模块重构须先关联 RFC。 -->
- 关联 Issue / RFC：

## 背景

<!-- 为什么要改：现象、证据（日志、崩溃堆栈、截图、复现步骤）、根因。只写本次改动依赖的事实。 -->

## 改动

<!-- 按子系统分段。每段写清：触发条件、改前行为、改后行为。 -->

- **子系统**：触发条件：……；改前：……；改后：……。

## 相邻版本兼容与回滚

<!-- 旧版本缓存/持久化（UserDefaults / HCStateCache / iCloud KVS / Keychain）升级后是否可无损解码？
     回滚到上一版本后是否安全？不涉及请写「不涉及」并说明原因。 -->

## Opus 评审

<!-- 合入前必填：本地 Opus / Gemini / Codex 独立评审（只给 diff，不给结论）。 -->
- 评审模型 / 评分（≥ 90）/ 卡点（须为 0）：
- 指纹记录（`python3 ci/opus_review_gate.py stamp ...` 的输出，原样贴在下一行）：
- 发现与处理（逐条：已修 / 不修及理由；无发现写「无」）：

## 验证证据（CI + 真机 / 模拟器）

<!-- 必填：
     1. 写明在哪个最终提交 SHA 上执行了哪些命令及结果；
     2. Bug / 崩溃修复须写明「在旧代码上失败、修复后通过」的回归测试名，没有这条测试不合入；
     3. 不删除、跳过（disabled / .skip）或放宽已有测试的断言；业务契约确实变了，写明改了哪条测试、为什么；
     4. UI / 交互 / 动效 / 闪退类改动附改前、改后两组证据：同一台设备或同一型号模拟器、同样的步骤（截图/录屏或 `ci/run_ios_smoke_and_audit.sh` 审计摘要）；
     5. 性能改动给数字：同一设备、同样步骤下与 main 对比（耗时、帧率、内存等），不写「更流畅」；
     6. 长日志、长输出放进 <details>，正文只留结论。 -->

- 旧代码上失败的回归测试：
- 验证提交 SHA：`<full-sha>`（改了代码的 PR 必须是最终提交；下面两项编译和测试都要在这个 SHA 上通过，附 CI 运行链接或本地命令输出。只改文档的 PR 写「只改文档，CI 跳过」）
- [ ] `bash ci/check_engineering_guards.sh && bash ci/check_architecture_guards.sh && python3 -I ci/check_baseline_monotonicity.py --self-test`
- [ ] 4 个 SwiftPM Package 单测（`SwiftPM Unit Tests`：HappyClawKit、HappyClawCore、HappyClawDesignSystem、HappyClawFeatures）
- [ ] `Xcode 27 Build`（iOS 模拟器目标 + `HappyClawMac` 编译）
- [ ] UI / 交互改动：本地跑过 `ci/run_ios_smoke_and_audit.sh`（0 崩溃 / 0 反馈环 / 0 KVS 故障审计；CI 只在发版时跑）
- 改前 / 改后证据（设备或模拟器型号、步骤）：
- 性能数字（对比 main，不涉及写「不涉及」）：
- 涉及的[体验原则](https://github.com/flipped0119/happyclaw-apple/blob/main/docs/dev/experience-principles.md)与验证证据（写编号和对应守卫的结果，如「M10：`ChatRenderBudgetTests` 每 100 个 delta 聊天 body 2 次、侧栏 0 次」；守卫还是「待建」的写评审依据；不涉及写「不涉及」）：
- [回归用例](https://github.com/flipped0119/happyclaw-apple/blob/main/docs/dev/regression-cases.md)：重跑了第 … 条，新增了第 … 条（写编号，不加 #，免得链到 Issue；不涉及写「不涉及」）

### 变异测试

<!-- 改了 Packages/*/Sources 下非 UI 的 Swift 源码时填写，否则写「不涉及」。
     数字取自 CI 的 `Mutation Tests (changed files)` job summary，或本地 `bash ci/mutation_changed_files.sh`。
     每个存活的变异体二选一：补测试把它杀掉；或写明为什么可以接受（等价变异、只影响日志或诊断文案等）。
     暂不设得分门槛，先积累数据；这个 job 不是必选检查。 -->

- 改动文件的变异得分（文件：得分，杀死 / 总数）：
- 存活的变异体与处理（位置、算子、补了哪条测试或为什么可以接受）：

<details>
<summary>完整输出</summary>

```
（长日志、测试输出贴这里）
```

</details>

## 未验证

<!-- 尚未覆盖的路径、需真机或真实服务端才能确认的条件及原因，逐条写。没有请写「无」。 -->

## 自检清单

- [ ] 无 `Dictionary(uniqueKeysWithValues:)`、无 `kCFBooleanTrue!`/`try!`/`as!`/`fatalError()`、无裸调 `NSUbiquitousKeyValueStore.default`
- [ ] 无 `withTaskGroup(of: (` 元组返回（规避 Swift 6.4 `-O` DSE 误编崩溃）与无作用域 `withAnimation(.*repeatForever)`
- [ ] 新增系统权限已同步 `Apps/iOS/Info.plist` / `Apps/macOS/Info.plist` 的 `*UsageDescription`
- [ ] 无内网 IP、本机路径、真实域名、账号、密钥、`.p8`/`.p12`/`Config.xcconfig` 或 `.xcodeproj` 入库
- [ ] 没有删除、跳过或放宽任何测试（有的话已在「验证证据」里逐条说明原因）
- [ ] 测试改名或删除时已同步 [docs/dev/regression-cases.md](https://github.com/flipped0119/happyclaw-apple/blob/main/docs/dev/regression-cases.md)
- [ ] 用户能感知的变化已在 [CHANGELOG.md](https://github.com/flipped0119/happyclaw-apple/blob/main/CHANGELOG.md)（英文）和 [CHANGELOG.zh-CN.md](https://github.com/flipped0119/happyclaw-apple/blob/main/CHANGELOG.zh-CN.md)（中文）的 Unreleased /「未发布」下各加一行，内容对应（纯内部改动不写）
- [ ] 改动文件里存活的变异体都已补测试或说明原因（不涉及则不勾）
