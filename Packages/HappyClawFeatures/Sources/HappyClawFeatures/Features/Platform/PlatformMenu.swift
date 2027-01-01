import Foundation
import HappyClawCore

/// 「设置」页与 macOS 设置侧栏共用的菜单，不记录 Web 实现细节。
enum PlatformMenu {
    struct Entry: Identifiable, Sendable {
        let destination: PlatformDestination
        let title: String
        let subtitle: String
        let systemImage: String

        var id: PlatformDestination { destination }
    }

    enum Category: String, CaseIterable, Sendable {
        case knowledgeAndTasks = "记忆与工作项"
        case capabilities = "扩展能力中心"
        case observability = "用量与运维监控"
        case personalization = "外观与系统设置"
    }

    static let hubCategories = Category.allCases
    static let sidebarCategories: [Category] = [.personalization, .knowledgeAndTasks, .capabilities, .observability]

    static func entries(in category: Category, matching searchText: String = "") -> [Entry] {
        let entries: [Entry]
        switch category {
        case .knowledgeAndTasks: entries = knowledgeAndTasks
        case .capabilities: entries = capabilities
        case .observability: entries = observability
        case .personalization: entries = personalization
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return entries }
        return entries.filter { $0.title.lowercased().contains(query) || $0.subtitle.lowercased().contains(query) }
    }

    private static let knowledgeAndTasks: [Entry] = [
        .init(destination: .memory, title: "工作区记忆", subtitle: "查看事实、决策、经验与待办，编辑请前往 Web", systemImage: "brain.head.profile"),
        .init(destination: .workItems, title: "工作项队列", subtitle: "跨会话任务跟踪、人工确认审批与后台进展", systemImage: "checklist"),
    ]
    private static let capabilities: [Entry] = [
        .init(destination: .skills, title: "Skills 技能库", subtitle: "在 Web 安装、启停和管理技能包", systemImage: "wand.and.stars"),
        .init(destination: .mcpServers, title: "MCP 服务器", subtitle: "在 Web 添加和管理外部工具连接", systemImage: "puzzlepiece.extension"),
        .init(destination: .plugins, title: "插件市场", subtitle: "在 Web 浏览插件市场和管理已安装插件", systemImage: "shippingbox"),
        .init(destination: .channels, title: "飞书与 IM 渠道", subtitle: "在 Web 管理飞书扫码、渠道账号、会话绑定与团队模式", systemImage: "antenna.radiowaves.left.and.right"),
    ]
    private static let observability: [Entry] = [
        .init(destination: .usage, title: "用量与计费", subtitle: "查看 Token 用量摘要，明细与计费请前往 Web", systemImage: "chart.bar.xaxis"),
        .init(destination: .monitor, title: "系统监控", subtitle: "本机连接诊断，服务器运行状态请前往 Web", systemImage: "waveform.path.ecg"),
    ]
    private static let personalization: [Entry] = [
        .init(destination: .appearance, title: "外观", subtitle: "主题、字体与液态玻璃、阅读主题、日夜独立配色、代码块、实时画廊与预览", systemImage: "paintpalette"),
        .init(destination: .voiceInput, title: "语音输入", subtitle: "服务端 Qwen3-ASR / Apple 系统听写", systemImage: "waveform.and.mic"),
        .init(destination: .settings, title: "账号与服务器设置", subtitle: "服务端连接、身份认证、推送通知与安全退出", systemImage: "gearshape"),
    ]
}
