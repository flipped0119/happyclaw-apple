# HappyClaw Apple RFC 流程规范

对于以下类型的变更，在编写大规模代码前应先提交 RFC（可使用 GitHub Issue 模板 `[RFC]`，或在 `docs/rfcs/` 下提交设计文档）：

1. **跨层架构变更**：改动 `HappyClawKit` → `HappyClawCore` → `HappyClawDesignSystem` → `HappyClawFeatures` 边界或核心状态机（认证、WebSocket、置顶/草稿/iCloud 同步）。
2. **新增系统扩展**：Widgets、Live Activity、Share Extension、Watch App、后台推送等。
3. **重大 UI 壳重构或协议契约变动**：影响 iPhone / iPad / iPhone Duo / macOS 多端导航或服务端 API 契约。

## 标准迭代链路（Issue → RFC → 小步 PR → 验证与自动合入）

```text
1. 建 Issue / RFC    ──▶ 明确问题、非目标、兼容与验收标准
2. 分支实现与单测    ──▶ 单 PR 聚焦单一主题，控制在可审查体积内，附回归单测
3. 本地与真机验证    ──▶ 跑过双静态守卫 + Debug/Release(-O) 单测 + iOS 27 模拟器/真机截图或日志审计
4. 提交 PR 填实证据  ──▶ 按 PR 模板填齐背景、改动前后、兼容回滚、Head SHA 验证命令与真机/模拟器证据
5. 四重门禁自动合入  ──▶ SwiftPM Unit Tests + Xcode 27 iOS Tests + Xcode 27 macOS Build + HappyClaw Opus Review 全绿自动 Squash 合入 main
6. 自动发版          ──▶ 合入 main 自动触发 iOS TestFlight 与 macOS `macos-latest` DMG 发布
```

参考模板见 [`0000-template.md`](0000-template.md)。
