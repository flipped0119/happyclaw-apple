import Foundation

/// The list route keys groups by jid, while creation returns the jid alongside the group.
struct WorkspaceGroupPayload: Decodable {
    private let name, folder: String
    private let addedAt, interactionMode, conversationNavMode, conversationSource, workMode, kind: String?
    private let isHome, isMyHome, readOnly, canModify: Bool?
    private let executionMode, agentProfileId, agentProfileName, agentProfileAvatarEmoji: String?
    private let pinnedAt, lastMessageTime, customCwd, iconEmoji: String?
    private let iconEmojiKnown: Bool?

    private enum CodingKeys: String, CodingKey {
        case name, folder, kind, added_at, addedAt, interaction_mode, interactionMode
        case conversation_nav_mode, conversationNavMode, conversation_source, conversationSource
        case work_mode, workMode, is_home, isHome, is_my_home, isMyHome, execution_mode, executionMode
        case agent_profile_id, agentProfileId, agent_profile_name, agentProfileName
        case agent_profile_avatar_emoji, agentProfileAvatarEmoji, pinned_at, pinnedAt, icon_emoji, iconEmoji
        case iconEmojiKnown
        case last_message_time, lastMessageTime, read_only, readOnly, custom_cwd, customCwd, can_modify, canModify
    }

    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        func metadata<T: Decodable>(_ first: CodingKeys, _ second: CodingKeys) -> T? {
            (try? keys.decode(T.self, forKey: first)) ?? (try? keys.decode(T.self, forKey: second))
        }
        name = try keys.decode(String.self, forKey: .name)
        folder = try keys.decode(String.self, forKey: .folder)
        addedAt = metadata(.added_at, .addedAt)
        interactionMode = metadata(.interaction_mode, .interactionMode)
        conversationNavMode = metadata(.conversation_nav_mode, .conversationNavMode)
        conversationSource = metadata(.conversation_source, .conversationSource)
        workMode = metadata(.work_mode, .workMode)
        kind = try? keys.decode(String.self, forKey: .kind)
        isHome = metadata(.is_home, .isHome)
        isMyHome = metadata(.is_my_home, .isMyHome)
        executionMode = metadata(.execution_mode, .executionMode)
        agentProfileId = metadata(.agent_profile_id, .agentProfileId)
        agentProfileName = metadata(.agent_profile_name, .agentProfileName)
        agentProfileAvatarEmoji = metadata(.agent_profile_avatar_emoji, .agentProfileAvatarEmoji)
        let hasIconKey = keys.contains(.icon_emoji) || keys.contains(.iconEmoji)
        iconEmoji = try? keys.decode(String.self, forKey: keys.contains(.icon_emoji) ? .icon_emoji : .iconEmoji)
        iconEmojiKnown = hasIconKey ? true : (try? keys.decodeIfPresent(Bool.self, forKey: .iconEmojiKnown))
        pinnedAt = metadata(.pinned_at, .pinnedAt)
        lastMessageTime = metadata(.lastMessageTime, .last_message_time)
        readOnly = metadata(.read_only, .readOnly)
        customCwd = metadata(.custom_cwd, .customCwd)
        canModify = metadata(.can_modify, .canModify)
    }

    func workspace(jid: String, fallbackCwd: String? = nil) -> WorkspaceGroup {
        WorkspaceGroup(
            jid: jid, name: name, folder: folder, addedAt: addedAt, interactionMode: interactionMode,
            workMode: workMode, kind: kind, isHome: isHome, isMyHome: isMyHome, executionMode: executionMode,
            agentProfileId: agentProfileId, agentProfileName: agentProfileName,
            agentProfileAvatarEmoji: agentProfileAvatarEmoji, pinnedAt: pinnedAt,
            lastMessageTime: lastMessageTime, readOnly: readOnly, customCwd: customCwd ?? fallbackCwd,
            canModify: canModify, conversationNavMode: conversationNavMode, conversationSource: conversationSource,
            iconEmoji: iconEmoji, iconEmojiKnown: iconEmojiKnown
        )
    }
}
