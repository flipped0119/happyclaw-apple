# HappyClaw Apple RFC 流程规范

对于以下类型的变更，在编写大规模代码前应先提交 RFC（可使用 GitHub Issue 模板 `[RFC]`，或在 `docs/rfcs/` 下提交设计文档）：

1. **跨层架构变更**：改动包边界、`AccountSession` / `SceneSession` / `SyncCoordinator` / 领域 Store 的职责划分，或核心状态机（认证、WebSocket、置顶/草稿/iCloud 同步）。目标架构见 [RFC-0001](0001-architecture-reset.md)、[修订 1](0001-amendment-1.md) 与 [修订 2](0001-amendment-2.md)（冲突处以最新修订为准）。
2. **新增系统扩展**：Widgets、Live Activity、Share Extension、Watch App、后台推送等。
3. **重大 UI 壳重构或协议契约变动**：影响 iPhone / iPad / iPhone Duo / macOS 多端导航或服务端 API 契约。

## 标准迭代链路（Issue → RFC → 小步 PR → 验证与自动合入）

```text
1. 建 Issue / RFC    ──▶ 明确问题、非目标、兼容与验收标准
2. 分支实现与单测    ──▶ 单 PR 聚焦单一主题，控制在可审查体积内，附回归单测
3. 本地与真机验证    ──▶ 跑过静态守卫（工程、崩溃、架构）+ Debug/Release(-O) 单测 + iOS 27 模拟器/真机截图或日志审计
4. 提交 PR 填实证据  ──▶ 按 PR 模板填齐背景、改动前后、兼容回滚、Head SHA 验证命令与真机/模拟器证据
5. 合入             ──▶ 必需检查（SwiftPM Unit Tests、Xcode 27 Build）通过后 Squash 合入目标分支；多路并行特性可先合拢至批集成分支统一验证，再合入 main（正式合入 main 前仍须满足各 RFC 与 CLAUDE.md 的硬验收门槛）
6. 发版              ──▶ 合入 main 不会自动发版；集成验证后手动触发 `release.yml`（`workflow_dispatch`，可选 `targets=ios|macos|both`）或推送 `v*` / `ios-v*` / `macos-v*` 标签
```

参考模板见 [`0000-template.md`](0000-template.md)。

## RFC 索引

| 编号 | 文档 | 状态 | 主题 |
| --- | --- | --- | --- |
| RFC-0001 | [`0001-architecture-reset.md`](0001-architecture-reset.md)（[`修订 1`](0001-amendment-1.md) / [`修订 2`](0001-amendment-2.md)） | Implemented（核心已落地，视图解耦按单调基线收口） | 客户端架构重构、单写者 SQLite 与分层隔离 |
| RFC-0002 | [`0002-apns-live-activity-and-widgets.md`](0002-apns-live-activity-and-widgets.md)（`#112` / `#337`） | Implemented | APNs 生产级加固、推送驱动 Fleet 灵动岛与原生小组件家族接入 |
| RFC-0003 | [`0003-ios-fluidity-and-hig-polish.md`](0003-ios-fluidity-and-hig-polish.md)（`#167`） | Implemented | iOS 120Hz 流畅度、交互丝滑度、Apple HIG 对齐与性能自动化守卫 |
| RFC-0004 | 未独立入库（核心协议能力已并入 `#320` / `#336` 落地） | Superseded | Workflow 实时流式展示、二进制分片传输与增量同步协议 |
| RFC-0005 | [`0005-package-modularization-and-native-xcodeproj.md`](0005-package-modularization-and-native-xcodeproj.md)（`#319` / `#322`） | Partially Implemented（Track A 已合入；Track B 暂缓） | 深化本地 Swift Packages 模块拆分与原生 Xcode Synchronized Folders 工程化 |
| RFC-0006 | 未独立入库（能力已通过 `#329` / `#336` 合入） | Implemented | 对齐上游与 `prod` 最新能力（图标同步、Worker 引导/MCP、ETag/分片传输）与 Persona/Alma 体验优化 |
| RFC-0007 | [`0007-alma-visual-dark-theme-and-trace-stability.md`](0007-alma-visual-dark-theme-and-trace-stability.md)（`#345` / `#351`） | Implemented | 对标 Alma 视觉美学与体验重构：护眼深色色板、外观去反相、无闪烁思考预取、会话列表与工作区切换器精炼 |
| RFC-0008 | [`0008-multiform-ipad-duo-mac-adaptation.md`](0008-multiform-ipad-duo-mac-adaptation.md)（`#349` / `#351`） | Implemented | 多形态适配升级：iPad 侧栏释放与 Tab 保活、iPhone Duo 折合连续性、宽屏锁定 Sheet（对标 Alma） |
| RFC-0009 | [`0009-apple-hig-liquid-glass-swiftui-resizability.md`](0009-apple-hig-liquid-glass-swiftui-resizability.md)（`#355` / `#359`） | Implemented | Apple HIG 极限 UI 优化：Widgets/全端 Liquid Glass、SwiftUI 聊天热路径性能与数据流、iPhone Duo/iPad 多窗解耦 |
| RFC-0010 | [`0010-ios27-advanced-platform-capabilities.md`](0010-ios27-advanced-platform-capabilities.md)（`FLP-426` / `#378`） | Implemented | 全面落地 iOS 27.x 高级平台特性（Toolbar 27、App Intents 27、非 List 滑动与拖拽排序、端侧 `FoundationModels` 离线辅助），保持 iOS 26.0 / macOS 26.0 最低兼容 |
