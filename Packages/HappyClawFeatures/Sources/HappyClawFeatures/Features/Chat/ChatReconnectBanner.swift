import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens

/// RFC-0003 P1-5：断线提示浮在消息流顶部，不再插进 VStack 把视口顶下去；
/// 断开 1.5 秒后才出现，回前台的短暂重连不会闪一下。
struct ChatReconnectBanner: View {
    static let debounce: Duration = .milliseconds(1500)

    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    var body: some View {
        let connected = store.wsConnected
        ZStack {
            if visible {
                Button { Task { await store.reconnectChat() } } label: {
                    Label("正在重新连接… 点此立即重连", systemImage: "wifi.exclamationmark")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .hcLiquidGlass(in: Capsule(), interactive: true)
                .padding(.top, 6)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion), value: visible)
        .task(id: connected) {
            guard !connected else {
                visible = false
                return
            }
            try? await ContinuousClock().sleep(for: Self.debounce)
            guard !Task.isCancelled, !store.wsConnected else { return }
            visible = true
        }
    }
}
