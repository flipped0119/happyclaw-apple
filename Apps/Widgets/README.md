# HappyClaw Widgets

主屏/锁屏小组件与本地 Live Activity（灵动岛）。

- 仅启用灵动岛与锁屏实时活动（无需 App Group）：`HAPPYCLAW_LIVE_ACTIVITIES=YES ruby ci/generate_project.rb`（TestFlight 默认开启）。
- 同时启用主屏状态小组件与系统分享扩展（需 App Group）：`HAPPYCLAW_SYSTEM_EXTENSIONS=YES ruby ci/generate_project.rb`。

轻量快照不含 token 或消息正文；分享凭据在独立 Keychain 访问组。Live Activity 仅在主 App 运行期间本地更新，不依赖后端推送。
