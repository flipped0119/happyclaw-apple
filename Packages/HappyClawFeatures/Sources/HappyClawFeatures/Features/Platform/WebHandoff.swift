import SwiftUI
import HappyClawCore

/// Opens a HappyClaw Web page on the server the user is signed in to.
/// Editors, settings and admin pages are Web-only (RFC-0001 §9); the app keeps the entry.
struct OpenInWebButton: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    let title: String
    let route: HCWebRoute
    var systemImage = "safari"

    var body: some View {
        let url = route.url(serverURLString: store.serverURLString)
        Button {
            if let url { openURL(url) }
        } label: {
            Label(title, systemImage: systemImage)
        }
        .frame(minHeight: 44)
        .disabled(url == nil)
        .accessibilityHint(url == nil ? "未连接服务器" : "在浏览器中打开 HappyClaw Web")
    }
}

/// A page whose content lives on the Web: a short summary and the button that opens it.
struct WebHandoffView: View {
    let title: String
    let summary: String
    let route: HCWebRoute
    var buttonTitle = "在 Web 中打开"

    var body: some View {
        Form {
            Section {
                OpenInWebButton(title: buttonTitle, route: route)
            } footer: {
                Text(summary + (route.isApproximate ? "\n打开后在 Web 页面中继续找到对应设置。" : ""))
            }
        }
        .navigationTitle(title)
    }
}

extension View {
    /// Opens `route` whenever `trigger` becomes non-nil, then clears it.
    /// Used where an in-app flow used to present an editor sheet that now lives on the Web.
    func openWebRoute<Trigger: Equatable>(
        on trigger: Binding<Trigger?>,
        route: @escaping (Trigger) -> HCWebRoute
    ) -> some View {
        modifier(OpenWebRouteOnTrigger(trigger: trigger, route: route))
    }
}

private struct OpenWebRouteOnTrigger<Trigger: Equatable>: ViewModifier {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Binding var trigger: Trigger?
    let route: (Trigger) -> HCWebRoute

    func body(content: Content) -> some View {
        content.onChange(of: trigger) { _, value in
            guard let value else { return }
            trigger = nil
            if let url = route(value).url(serverURLString: store.serverURLString) { openURL(url) }
        }
    }
}

/// Channel accounts, IM bindings and team mode are managed on the Web settings page.
struct ChannelsHandoffView: View {
    var body: some View {
        Form {
            Section {
                OpenInWebButton(title: "渠道账号", route: .channelAccounts)
            } footer: {
                Text("飞书、Telegram、QQ、钉钉、微信、企业微信、Discord、WhatsApp 的机器人账号在 HappyClaw Web 中添加和配置。")
            }
            Section {
                OpenInWebButton(title: "会话绑定与团队模式", route: .imBindings)
            } footer: {
                Text("把私聊、群聊或话题群绑定到工作区与会话，以及为飞书群开启团队模式。")
            }
        }
        .navigationTitle("飞书与 IM 渠道")
    }
}
