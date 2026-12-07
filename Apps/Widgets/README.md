# HappyClaw Widgets

主屏/锁屏状态小组件（运行任务、待处理与最近会话）。

- 需要 App Group，随系统扩展一起启用：`HAPPYCLAW_SYSTEM_EXTENSIONS=YES ruby ci/generate_project.rb`（同时嵌入分享扩展）。

轻量快照不含 token 或消息正文；分享凭据在独立 Keychain 访问组。
