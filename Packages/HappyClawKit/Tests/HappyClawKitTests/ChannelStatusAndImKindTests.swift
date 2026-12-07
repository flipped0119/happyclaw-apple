import Foundation
import Testing
@testable import HappyClawKit

/// Channel accounts and IM bindings are edited in HappyClaw Web. The app keeps the
/// read paths: live channel status over WebSocket and the IM chat badge on sessions.
struct ChannelStatusAndImKindTests {
    @Test("channel_account_status frames decode lastError as set, unchanged or clear")
    func channelAccountStatusFrames() throws {
        let set = HappyClawWebSocketClient.parseFrame("""
        {"type":"channel_account_status","accountId":"acc-feishu","transportStatus":"error","lastError":"feishu websocket handshake failed","connectedAt":"2026-12-07T08:00:00Z"}
        """)
        guard case let .channelAccountStatus(accountId, transportStatus, lastError, connectedAt) = set else {
            Issue.record("Expected .channelAccountStatus, got \(String(describing: set))")
            return
        }
        #expect(accountId == "acc-feishu")
        #expect(transportStatus == "error")
        #expect(lastError == .set("feishu websocket handshake failed"))
        #expect(connectedAt == "2026-12-07T08:00:00Z")

        guard case let .channelAccountStatus(_, reconnecting, omitted, _) = HappyClawWebSocketClient.parseFrame("""
        {"type":"channel_account_status","accountId":"acc-feishu","transportStatus":"reconnecting"}
        """) else { Issue.record("Expected .channelAccountStatus for omitted lastError"); return }
        #expect(reconnecting == "reconnecting")
        #expect(omitted == .unchanged)

        guard case let .channelAccountStatus(_, _, nullError, _) = HappyClawWebSocketClient.parseFrame("""
        {"type":"channel_account_status","accountId":"acc-feishu","transportStatus":"connected","lastError":null}
        """) else { Issue.record("Expected .channelAccountStatus for null lastError"); return }
        #expect(nullError == .clear)

        guard case let .channelAccountStatus(_, _, blankError, _) = HappyClawWebSocketClient.parseFrame("""
        {"type":"channel_account_status","accountId":"acc-feishu","transportStatus":"connected","last_error":"   "}
        """) else { Issue.record("Expected .channelAccountStatus for blank last_error"); return }
        #expect(blankError == .clear)

        let account = ChannelAccountItem(id: "acc-feishu", provider: "feishu", name: "飞书助手", status: "disconnected", enabled: true, transportStatus: "disconnected")
        let withError = account.withTransportStatus("error", lastError: .set("ws dropped"), connectedAt: nil)
        #expect(withError.lastError == "ws dropped")
        let preserved = withError.withTransportStatus("reconnecting", lastError: .unchanged, connectedAt: nil)
        #expect(preserved.lastError == "ws dropped")
        let cleared = preserved.withTransportStatus("connected", lastError: .clear, connectedAt: "2026-12-07T08:05:00Z")
        #expect(cleared.lastError == nil)
        #expect(cleared.connectedAt == "2026-12-07T08:05:00Z")
    }

    @Test("Legacy IM chats without conversation_kind fail closed; JID fallback matches the server")
    func conversationKindFallback() throws {
        let unknown = try JSONDecoder().decode(AvailableImGroup.self, from: Data("""
        {"jid":"feishu:oc_opaque_1","name":"待同步飞书会话","channel_type":"feishu","conversation_kind":"unknown","is_thread_capable":true}
        """.utf8))
        #expect(unknown.conversationKind == .unknown)
        let legacyFeishu = try JSONDecoder().decode(AvailableImGroup.self, from: Data("""
        {"jid":"feishu:oc_legacy_p2p","name":"旧服务端飞书私聊","channel_type":"feishu","is_thread_capable":true}
        """.utf8))
        #expect(legacyFeishu.conversationKind == .unknown)

        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_1", chatMode: "p2p", isThreadCapable: true) == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_2", chatMode: "group", isThreadCapable: true) == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_3", chatMode: "topic") == .topic)
        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_4", groupMessageType: "thread") == .topic)
        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_5", isThreadCapable: true) == .unknown)
        #expect(ImBindingPolicy.inferConversationKind(jid: "telegram:12345") == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "telegram:-100123", isThreadCapable: false) == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "telegram:-100123", isThreadCapable: true) == .topic)
        #expect(ImBindingPolicy.inferConversationKind(jid: "qq:c2c:u1") == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "qq:group:g1") == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "whatsapp:123@s.whatsapp.net") == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "whatsapp:123@g.us") == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "discord:dm:1") == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "discord:guild_ch") == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "wechat:wxid_1") == .direct)
    }

    @Test("IM badge prefix: channel type from JID and its display name")
    func badgeChannelNames() {
        #expect(ImBindingPolicy.inferChannelType(fromJid: "feishu:oc_1") == "feishu")
        #expect(ImBindingPolicy.inferChannelType(fromJid: "Telegram:1") == "telegram")
        #expect(ImBindingPolicy.inferChannelType(fromJid: "matrix:!x") == "im")
        #expect(ImBindingPolicy.channelDisplayName("feishu") == "飞书")
        #expect(ImBindingPolicy.channelDisplayName("wecom") == "企业微信")
        #expect(ImBindingPolicy.channelDisplayName("im") == "IM")
    }
}
