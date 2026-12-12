import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens

/// 顶栏标题下的副标题：平时是工作区名；断线 1.5 秒后换成「正在重新连接…」。
/// 断线提示原来是浮在消息流上方的胶囊，会挡住正文；放进顶栏后不占内容区域。
/// 立即重连的入口在「更多」菜单里（标题本身点开的是会话切换器）。
struct ChatConnectionSubtitle: View {
    static let debounce: Duration = .milliseconds(1500)

    let workspaceName: String

    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var showsReconnecting = false

    var body: some View {
        let connected = store.wsConnected
        HStack(spacing: 4) {
            if showsReconnecting {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 5, height: 5)
                Text("正在重新连接…")
                    .font(.caption2)
                    .foregroundStyle(palette.warning)
                    .lineLimit(1)
            } else {
                Text(workspaceName)
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
            }
        }
        .task(id: connected) {
            guard !connected else {
                showsReconnecting = false
                return
            }
            try? await ContinuousClock().sleep(for: Self.debounce)
            guard !Task.isCancelled, !store.wsConnected else { return }
            showsReconnecting = true
        }
    }
}
