public enum AppTab: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case chat
    case workspaces
    case agents
    case automations
    /// 底栏显示为「设置」（账号、收件箱与各项管理入口）。
    case platform

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chat: return "对话"
        case .workspaces: return "工作区"
        case .agents: return "智能体"
        case .automations: return "自动化"
        case .platform: return "设置"
        }
    }

    public var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.text.bubble.right"
        case .workspaces: return "square.stack.3d.up"
        case .agents: return "sparkles"
        case .automations: return "bolt.badge.clock"
        case .platform: return "gearshape"
        }
    }
}

/// 「设置」页或其他标签页可以打开的应用内目标。
public enum PlatformDestination: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case inbox
    case memory
    case workItems
    case skills
    case mcpServers
    case plugins
    case channels
    case usage
    case monitor
    case appearance
    case voiceInput
    case settings

    public var id: String { rawValue }
}
