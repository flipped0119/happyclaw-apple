# Apps/Widgets (Reserved)

Reserved location for future WidgetKit / ActivityKit extensions:
- Lock Screen & Dynamic Island Live Activity (`AgentRunLiveActivityWidget`)
- Home Screen active workspaces / quota widgets

Adding a WidgetKit extension target requires registering a dedicated App Group and Widget Bundle ID (`io.happyclaw.ios.widgets`) in Apple Developer Portal before enabling it in `project.yml`, so automated TestFlight signing remains uninterrupted.
