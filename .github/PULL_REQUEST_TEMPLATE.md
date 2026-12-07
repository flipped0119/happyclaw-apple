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

## 验证证据（CI + 真机 / 模拟器）

<!-- 必填：
     1. 写明在哪个最终提交 SHA 上执行了哪些命令及结果；
     2. Bug / 崩溃修复须写明「在旧代码上失败、修复后通过」的回归测试名；
     3. UI / 交互 / 动效 / 闪退类改动必须附 iOS 27 模拟器或真机验证证据（截图/录屏或 `ci/run_ios_smoke_and_audit.sh` 审计摘要）。 -->

- 旧代码上失败的回归测试：
- 验证提交 SHA：`<full-sha>`
- [ ] `bash ci/check_engineering_guards.sh && bash ci/check_crash_guards.sh`
- [ ] 4 个 SwiftPM Package 单测（`SwiftPM Unit Tests`）
- [ ] `Xcode 27 Build`（iOS 模拟器目标 + `HappyClawMac` 编译）
- [ ] UI / 交互改动：本地跑过 `ci/run_ios_smoke_and_audit.sh`（0 崩溃 / 0 反馈环 / 0 KVS 故障审计；CI 只在发版时跑）
- 真机 / 模拟器测试证据（截图或审计日志）：

## 未验证

<!-- 尚未覆盖的路径、需真机或真实服务端才能确认的行为及原因。没有请写「无」。 -->

## 自检清单

- [ ] 无 `Dictionary(uniqueKeysWithValues:)`、无 `kCFBooleanTrue!`/`try!`/`as!`/`fatalError()`、无裸调 `NSUbiquitousKeyValueStore.default`
- [ ] 无 `withTaskGroup(of: (` 元组返回（规避 Swift 6.4 `-O` DSE 误编崩溃）与无作用域 `withAnimation(.*repeatForever)`
- [ ] 新增系统权限已同步 `Apps/iOS/Info.plist` / `Apps/macOS/Info.plist` 的 `*UsageDescription`
- [ ] 无内网 IP、本机路径、真实域名、账号、密钥、`.p8`/`.p12`/`Config.xcconfig` 或 `.xcodeproj` 入库
