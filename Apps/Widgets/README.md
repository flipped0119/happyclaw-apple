# HappyClaw Widgets

主屏/锁屏小组件与本地 Live Activity。使用 `HAPPYCLAW_SYSTEM_EXTENSIONS=YES ruby ci/generate_project.rb` 生成 target；默认关闭以保留原有签名发布。数据共享、能力开通与 GitHub 变量见 [主 README](../../README.md#批次-4系统集成与可选签名能力)。

轻量快照不含 token 或消息正文；分享凭据在独立 Keychain 访问组。Live Activity 仅在主 App 运行期间更新，不依赖后端推送。
