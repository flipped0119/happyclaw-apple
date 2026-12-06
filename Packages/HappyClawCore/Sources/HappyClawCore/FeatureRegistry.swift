import Foundation

// MARK: - Appearance Preferences (Aligned 1:1 with HappyClaw Web globals.css & useTheme.ts)

public enum HappyClawColorScheme: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Default HappyClaw / Claude warm terracotta palette (`#FAF9F5` + `#C96442`)
    case orange
    /// Ultra-clean Linear / Things 3 porcelain white & obsidian cobalt (`#F7F8FA` / `#0B0D12`)
    case porcelain
    /// Calm Scandinavian sage mist & pine forest (`#F4F7F5` / `#0D1512`)
    case sage
    /// HappyClaw Classic Teal palette (`#F8FAFC` + `#0D9488`)
    case teal
    /// Minimalist Monochrome Graphite (`#FAFAFA` + `#18181B`)
    case neutral
    /// Hermex-inspired warm archival paper (`#F8F4EC` + `#8F5213`)
    case paper
    /// Hermex-inspired deep indigo midnight (`#F5F7FC` / `#05071C`)
    case midnight
    /// Hermex-inspired serene ocean blue (`#F3F8FA` / `#08141B`)
    case ocean
    /// Hermex-inspired dusk iris violet (`#F8F5FC` / `#100C1C`)
    case iris

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .orange: return "Claude 暖陶土"
        case .porcelain: return "瓷白极简"
        case .sage: return "森野鼠尾草"
        case .teal: return "HappyClaw 翡翠青"
        case .neutral: return "极简石墨"
        case .paper: return "温润羊皮纸"
        case .midnight: return "午夜星蓝"
        case .ocean: return "深海青蓝"
        case .iris: return "暮光鸢尾"
        }
    }

    public var subtitle: String {
        switch self {
        case .orange: return "官方默认 · 温润纸感与陶土暖橙"
        case .porcelain: return "Linear 质感 · 瓷白纯卡与曜石钴蓝"
        case .sage: return "护眼静谧 · 晨雾白底与深林松绿"
        case .teal: return "经典清透 · 冰川白卡与翡翠青"
        case .neutral: return "纯黑 OLED 深色 · 极简黑白与中性灰"
        case .paper: return "暖调书页 · 细腻象牙纸与琥珀棕"
        case .midnight: return "极夜沉浸 · 深邃星蓝与亮靛"
        case .ocean: return "冷静专注 · 清透海盐白与晴空蓝"
        case .iris: return "柔和灵感 · 淡紫丝绸与鸢尾紫"
        }
    }

    /// Theme-level typography personality (beyond raw colors).
    public var recommendedFontFamily: HCFontFamily {
        switch self {
        case .orange, .paper: return .serif
        case .porcelain, .sage, .teal, .ocean, .midnight: return .system
        case .iris: return .rounded
        case .neutral: return .system
        }
    }

    /// Theme-level card corner geometry.
    public var cardCornerRadius: Double {
        switch self {
        case .neutral, .porcelain: return 12
        case .paper, .orange, .sage: return 14
        case .teal, .ocean, .midnight: return 15
        case .iris: return 18
        }
    }

    /// Theme-level user bubble corner geometry.
    public var bubbleCornerRadius: Double {
        switch self {
        case .neutral, .porcelain: return 16
        case .paper, .orange, .sage: return 18
        case .teal, .ocean, .midnight: return 18
        case .iris: return 20
        }
    }

    /// Theme-level border strength multiplier.
    public var borderOpacity: Double {
        switch self {
        case .neutral: return 0.9
        case .porcelain, .sage: return 0.65
        case .paper, .orange: return 0.78
        case .teal, .ocean: return 0.72
        case .midnight, .iris: return 0.68
        }
    }
}

/// Optional brand emblem halo accent preset (inspired by Hermex `HeaderLogoColor`).
public enum HCBrandAccentPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case themeDefault
    case amber
    case cobalt
    case violet
    case coral
    case emerald

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .themeDefault: return "跟随主题"
        case .amber: return "暖琥珀"
        case .cobalt: return "星海蓝"
        case .violet: return "鸢尾紫"
        case .coral: return "珊瑚红"
        case .emerald: return "翡翠绿"
        }
    }

    public var hex: String? {
        switch self {
        case .themeDefault: return nil
        case .amber: return "#F59E0B"
        case .cobalt: return "#3B82F6"
        case .violet: return "#A855F7"
        case .coral: return "#EF4444"
        case .emerald: return "#10B981"
        }
    }
}

/// Curated vector assistant icon presets (Hermes & Persona inspired, plus the user-requested "奶娃" mascot).
public enum HCAssistantIconStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case classic
    case baby
    case hermes
    case persona
    case terminal
    case paw

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .classic: return "经典星芒"
        case .baby: return "奶娃"
        case .hermes: return "Hermes 双环"
        case .persona: return "Persona 光球"
        case .terminal: return "终端极客"
        case .paw: return "招财猫爪"
        }
    }

    public var subtitle: String {
        switch self {
        case .classic: return "HappyClaw 默认"
        case .baby: return "萌系小奶娃"
        case .hermes: return "极简双环星标"
        case .persona: return "液态柔光球"
        case .terminal: return "极客命令提示符"
        case .paw: return "治愈软萌猫爪"
        }
    }
}

/// Pure policy determining when a long user message bubble collapses by default
/// so pasted logs/stack traces never flood the transcript (inspired by Hermex `UserBubbleFoldPolicy`).
public enum HCUserBubbleFoldPolicy {
    public static let maxUnfoldedCharacters = 320
    public static let maxUnfoldedLines = 8
    public static let foldedLineLimit = 6

    public static func shouldFold(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.count > maxUnfoldedCharacters {
            return true
        }
        let lineCount = trimmed.reduce(1) { partial, ch in
            partial + (ch == "\n" ? 1 : 0)
        }
        return lineCount > maxUnfoldedLines
    }
}

/// Reading text size scale for AI prose (inspired by Hermex `AppTextSize`, MIT).
public enum HCTextSizeScale: String, Codable, Sendable, CaseIterable, Identifiable {
    case compact
    case standard
    case comfortable
    case large
    case extraLarge

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .compact: return "紧凑"
        case .standard: return "标准"
        case .comfortable: return "舒适"
        case .large: return "大字"
        case .extraLarge: return "特大"
        }
    }

    public var multiplier: Double {
        switch self {
        case .compact: return 0.90
        case .standard: return 1.00
        case .comfortable: return 1.08
        case .large: return 1.18
        case .extraLarge: return 1.28
        }
    }
}

public enum HappyClawAppearanceMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// Prose typography options (inspired by Hermex `AppFontFamily`, MIT).
public enum HCFontFamily: String, Codable, Sendable, CaseIterable, Identifiable {
    case system
    case rounded
    case serif
    case mono

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "San Francisco（系统）"
        case .rounded: return "SF Rounded（圆润）"
        case .serif: return "Claude 衬线阅读"
        case .mono: return "SF Mono（等宽）"
        }
    }
}

public struct AppearancePreferences: Codable, Sendable, Equatable {
    public var colorScheme: HappyClawColorScheme
    public var separateLightDarkThemes: Bool
    public var lightColorScheme: HappyClawColorScheme
    public var darkColorScheme: HappyClawColorScheme
    public var appearanceMode: HappyClawAppearanceMode
    public var useAnthropicSerif: Bool
    public var fontFamily: HCFontFamily
    public var textSize: HCTextSizeScale
    public var wrapsCodeLines: Bool
    public var codeFontSize: Double
    public var brandAccentPreset: HCBrandAccentPreset
    public var assistantIconStyle: HCAssistantIconStyle
    public var reduceGlassEffects: Bool
    /// When true (default), pressing the keyboard Send/Return key submits the message immediately
    /// (Shift+Return inserts a newline on macOS; multi-line paste always keeps newlines).
    /// When false, Return always inserts a newline and messages are sent via the explicit Send button.
    public var returnKeySendsMessage: Bool

    public static let codeFontSizeRange: ClosedRange<Double> = 10 ... 24

    public init(
        colorScheme: HappyClawColorScheme = .orange,
        separateLightDarkThemes: Bool = false,
        lightColorScheme: HappyClawColorScheme? = nil,
        darkColorScheme: HappyClawColorScheme? = nil,
        appearanceMode: HappyClawAppearanceMode = .system,
        useAnthropicSerif: Bool = false,
        fontFamily: HCFontFamily? = nil,
        textSize: HCTextSizeScale = .standard,
        wrapsCodeLines: Bool = false,
        codeFontSize: Double = 13,
        brandAccentPreset: HCBrandAccentPreset = .themeDefault,
        assistantIconStyle: HCAssistantIconStyle = .classic,
        reduceGlassEffects: Bool = false,
        returnKeySendsMessage: Bool = true
    ) {
        self.colorScheme = colorScheme
        self.separateLightDarkThemes = separateLightDarkThemes
        self.lightColorScheme = lightColorScheme ?? colorScheme
        self.darkColorScheme = darkColorScheme ?? colorScheme
        self.appearanceMode = appearanceMode
        self.useAnthropicSerif = useAnthropicSerif
        self.fontFamily = fontFamily ?? (useAnthropicSerif ? .serif : .system)
        self.textSize = textSize
        self.wrapsCodeLines = wrapsCodeLines
        self.codeFontSize = min(max(codeFontSize, Self.codeFontSizeRange.lowerBound), Self.codeFontSizeRange.upperBound)
        self.brandAccentPreset = brandAccentPreset
        self.assistantIconStyle = assistantIconStyle
        self.reduceGlassEffects = reduceGlassEffects
        self.returnKeySendsMessage = returnKeySendsMessage
    }

    public func resolvedScheme(isDark: Bool) -> HappyClawColorScheme {
        guard separateLightDarkThemes else { return colorScheme }
        return isDark ? darkColorScheme : lightColorScheme
    }

    enum CodingKeys: String, CodingKey {
        case colorScheme
        case separateLightDarkThemes
        case lightColorScheme
        case darkColorScheme
        case appearanceMode
        case useAnthropicSerif
        case fontFamily
        case textSize
        case wrapsCodeLines
        case codeFontSize
        case brandAccentPreset
        case assistantIconStyle
        case reduceGlassEffects
        case returnKeySendsMessage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let baseScheme = try c.decodeIfPresent(HappyClawColorScheme.self, forKey: .colorScheme) ?? .orange
        colorScheme = baseScheme
        separateLightDarkThemes = try c.decodeIfPresent(Bool.self, forKey: .separateLightDarkThemes) ?? false
        lightColorScheme = try c.decodeIfPresent(HappyClawColorScheme.self, forKey: .lightColorScheme) ?? baseScheme
        darkColorScheme = try c.decodeIfPresent(HappyClawColorScheme.self, forKey: .darkColorScheme) ?? baseScheme
        appearanceMode = try c.decodeIfPresent(HappyClawAppearanceMode.self, forKey: .appearanceMode) ?? .system
        let legacySerif = try c.decodeIfPresent(Bool.self, forKey: .useAnthropicSerif) ?? false
        useAnthropicSerif = legacySerif
        fontFamily = try c.decodeIfPresent(HCFontFamily.self, forKey: .fontFamily) ?? (legacySerif ? .serif : .system)
        textSize = try c.decodeIfPresent(HCTextSizeScale.self, forKey: .textSize) ?? .standard
        wrapsCodeLines = try c.decodeIfPresent(Bool.self, forKey: .wrapsCodeLines) ?? false
        let rawCodeSize = try c.decodeIfPresent(Double.self, forKey: .codeFontSize) ?? 13
        codeFontSize = min(max(rawCodeSize, Self.codeFontSizeRange.lowerBound), Self.codeFontSizeRange.upperBound)
        brandAccentPreset = try c.decodeIfPresent(HCBrandAccentPreset.self, forKey: .brandAccentPreset) ?? .themeDefault
        assistantIconStyle = try c.decodeIfPresent(HCAssistantIconStyle.self, forKey: .assistantIconStyle) ?? .classic
        reduceGlassEffects = try c.decodeIfPresent(Bool.self, forKey: .reduceGlassEffects) ?? false
        returnKeySendsMessage = try c.decodeIfPresent(Bool.self, forKey: .returnKeySendsMessage) ?? true
    }
}

// MARK: - App Tabs & Hub Destinations (1:1 Mapping to HappyClaw Web Pages)

public enum AppTab: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case chat
    case workspaces
    case agents
    case automations
    case platform

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chat: return "对话"
        case .workspaces: return "工作区"
        case .agents: return "智能体"
        case .automations: return "自动化"
        case .platform: return "平台"
        }
    }

    public var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.text.bubble.right"
        case .workspaces: return "square.stack.3d.up"
        case .agents: return "sparkles"
        case .automations: return "bolt.badge.clock"
        case .platform: return "square.grid.2x2"
        }
    }
}

/// Secondary routes hosted inside the Platform Hub or pushed from any tab.
/// Every route corresponds directly to a HappyClaw Web page and backend `/api/*` prefix.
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
    case webParityRegistry

    public var id: String { rawValue }
}

/// Feature category for grouping modules in the Platform Hub and team ownership documentation.
public enum FeatureCategory: String, Codable, Sendable, CaseIterable {
    case coreWorkflow = "核心工作流"
    case knowledgeAndTasks = "记忆与工作项"
    case capabilities = "扩展能力中心"
    case observability = "用量与运维监控"
    case personalization = "外观与系统设置"
}

/// Declarative descriptor mapping a HappyClaw Web module to its native iOS feature module.
/// When HappyClaw Web ships a new page/API, register a new `WebFeatureDescriptor` here
/// and plug its SwiftUI view into `FeatureCatalog` — no shell rewrite needed.
public struct WebFeatureDescriptor: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let systemImage: String
    public let category: FeatureCategory
    /// Corresponding Web route path (e.g. `/chat`, `/agent-profiles`, `/memory`, `/mcp-servers`)
    public let webRoute: String
    /// Corresponding HappyClaw Web page file (e.g. `web/src/pages/MemoryPage.tsx`)
    public let webPageFile: String
    /// Backend REST API prefix (e.g. `/api/memory`)
    public let apiPrefix: String
    /// Primary tab or secondary destination in iOS
    public let primaryTab: AppTab?
    public let platformDestination: PlatformDestination?

    public init(
        id: String,
        title: String,
        subtitle: String,
        systemImage: String,
        category: FeatureCategory,
        webRoute: String,
        webPageFile: String,
        apiPrefix: String,
        primaryTab: AppTab? = nil,
        platformDestination: PlatformDestination? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.category = category
        self.webRoute = webRoute
        self.webPageFile = webPageFile
        self.apiPrefix = apiPrefix
        self.primaryTab = primaryTab
        self.platformDestination = platformDestination
    }
}

// MARK: - Central Feature Registry (Single Source of Truth for Team & Web Parity)

public enum FeatureRegistry {
    /// Complete 1:1 registry covering every HappyClaw Web page & backend domain.
    public static let allFeatures: [WebFeatureDescriptor] = [
        // Native aggregate over existing chat/work-item/automation domains.
        WebFeatureDescriptor(
            id: "pending-inbox", title: "待处理收件箱", subtitle: "提问、审批、失败与运行中的会话",
            systemImage: "tray", category: .coreWorkflow,
            webRoute: "/chat · /work-items · /automations", webPageFile: "web/src/pages/ChatPage.tsx",
            apiPrefix: "/api/groups · /api/work-items · /api/automations", platformDestination: .inbox
        ),
        // 1. Core Workflow (Primary Liquid Glass TabBar)
        WebFeatureDescriptor(
            id: "chat",
            title: "对话",
            subtitle: "流式回复、推理步骤、工具调用轨迹与文件检查器",
            systemImage: "bubble.left.and.text.bubble.right.fill",
            category: .coreWorkflow,
            webRoute: "/chat",
            webPageFile: "web/src/pages/ChatPage.tsx",
            apiPrefix: "/api/messages · /ws",
            primaryTab: .chat
        ),
        WebFeatureDescriptor(
            id: "workspaces",
            title: "工作区与会话",
            subtitle: "独立文件隔离、Host/Container 模式与多会话管理",
            systemImage: "square.stack.3d.up.fill",
            category: .coreWorkflow,
            webRoute: "/workspaces",
            webPageFile: "web/src/pages/ChatPage.tsx",
            apiPrefix: "/api/groups · /api/workspaces",
            primaryTab: .workspaces
        ),
        WebFeatureDescriptor(
            id: "agents",
            title: "智能体",
            subtitle: "自定义 AgentProfile 四段提示词、技能与 MCP 策略",
            systemImage: "sparkles",
            category: .coreWorkflow,
            webRoute: "/agents",
            webPageFile: "web/src/pages/AgentProfilesPage.tsx",
            apiPrefix: "/api/agent-profiles",
            primaryTab: .agents
        ),
        WebFeatureDescriptor(
            id: "automations",
            title: "自动化",
            subtitle: "Cron / 间隔 / 单次定时任务、安静模式与运行历史",
            systemImage: "bolt.badge.clock.fill",
            category: .coreWorkflow,
            webRoute: "/automations",
            webPageFile: "web/src/pages/AutomationsPage.tsx",
            apiPrefix: "/api/automations",
            primaryTab: .automations
        ),

        // 2. Knowledge & Work Items
        WebFeatureDescriptor(
            id: "memory",
            title: "工作区记忆",
            subtitle: "事实、决策、经验与待办的结构化持久记忆库",
            systemImage: "brain.head.profile",
            category: .knowledgeAndTasks,
            webRoute: "/memory",
            webPageFile: "web/src/pages/MemoryPage.tsx",
            apiPrefix: "/api/memory",
            platformDestination: .memory
        ),
        WebFeatureDescriptor(
            id: "work-items",
            title: "工作项队列",
            subtitle: "跨会话任务跟踪、人工确认审批与后台进展",
            systemImage: "checklist",
            category: .knowledgeAndTasks,
            webRoute: "/work-items",
            webPageFile: "web/src/pages/WorkItemsPage.tsx",
            apiPrefix: "/api/work-items",
            platformDestination: .workItems
        ),

        // 3. Capabilities Center
        WebFeatureDescriptor(
            id: "skills",
            title: "Skills 技能库",
            subtitle: "管理用户与宿主机技能包，一键启停与同步",
            systemImage: "wand.and.stars",
            category: .capabilities,
            webRoute: "/skills",
            webPageFile: "web/src/pages/SkillsPage.tsx",
            apiPrefix: "/api/skills",
            platformDestination: .skills
        ),
        WebFeatureDescriptor(
            id: "mcp-servers",
            title: "MCP 服务器",
            subtitle: "外部工具协议连接状态、传输方式与工具目录",
            systemImage: "puzzlepiece.extension",
            category: .capabilities,
            webRoute: "/mcp-servers",
            webPageFile: "web/src/pages/McpServersPage.tsx",
            apiPrefix: "/api/mcp-servers",
            platformDestination: .mcpServers
        ),
        WebFeatureDescriptor(
            id: "plugins",
            title: "插件市场",
            subtitle: "管理已安装的插件与扩展能力源",
            systemImage: "shippingbox",
            category: .capabilities,
            webRoute: "/plugins",
            webPageFile: "web/src/pages/PluginsPage.tsx",
            apiPrefix: "/api/plugins",
            platformDestination: .plugins
        ),
        WebFeatureDescriptor(
            id: "channels",
            title: "IM 渠道挂载",
            subtitle: "飞书、Telegram、Discord、钉钉、微信与 QQ 账号连接",
            systemImage: "antenna.radiowaves.left.and.right",
            category: .capabilities,
            webRoute: "/setup/channels",
            webPageFile: "web/src/pages/SetupChannelsPage.tsx",
            apiPrefix: "/api/channel-accounts",
            platformDestination: .channels
        ),

        // 4. Observability & Operations
        WebFeatureDescriptor(
            id: "usage",
            title: "用量与计费",
            subtitle: "Token 消耗、缓存命中率、分模型统计与套餐额度",
            systemImage: "chart.bar.xaxis",
            category: .observability,
            webRoute: "/usage · /billing",
            webPageFile: "web/src/pages/UsagePage.tsx",
            apiPrefix: "/api/usage · /api/billing",
            platformDestination: .usage
        ),
        WebFeatureDescriptor(
            id: "monitor",
            title: "系统监控",
            subtitle: "服务健康度、活跃会话、容器运行状态与诊断",
            systemImage: "waveform.path.ecg",
            category: .observability,
            webRoute: "/monitor",
            webPageFile: "web/src/pages/MonitorPage.tsx",
            apiPrefix: "/api/monitor",
            platformDestination: .monitor
        ),

        // 5. Appearance & System Settings
        WebFeatureDescriptor(
            id: "appearance",
            title: "主题、字体与液态玻璃",
            subtitle: "7 套双态阅读主题、日夜独立配色、代码块与实时画廊",
            systemImage: "paintpalette",
            category: .personalization,
            webRoute: "/settings#appearance",
            webPageFile: "web/src/hooks/useTheme.ts",
            apiPrefix: "local",
            platformDestination: .appearance
        ),
        WebFeatureDescriptor(
            id: "voice-input",
            title: "语音输入与离线模型",
            subtitle: "服务端 Qwen3-ASR / OpenAI 兼容 / 豆包 2.0 / 端侧按需离线模型",
            systemImage: "waveform.and.mic",
            category: .personalization,
            webRoute: "/settings#voice",
            webPageFile: "src/routes/audio.ts",
            apiPrefix: "/api/audio/transcribe",
            platformDestination: .voiceInput
        ),
        WebFeatureDescriptor(
            id: "settings",
            title: "账号与服务器设置",
            subtitle: "服务端连接、身份认证、推送通知与安全退出",
            systemImage: "gearshape",
            category: .personalization,
            webRoute: "/settings · /users",
            webPageFile: "web/src/pages/SettingsPage.tsx",
            apiPrefix: "/api/config · /api/auth · /api/push",
            platformDestination: .settings
        ),
        WebFeatureDescriptor(
            id: "web-parity",
            title: "官网能力映射表",
            subtitle: "查看 Web 路由、API 前缀与 iOS 模块的 1:1 对照矩阵",
            systemImage: "arrow.triangle.branch",
            category: .personalization,
            webRoute: "/*",
            webPageFile: "web/src/App.tsx",
            apiPrefix: "/api/*",
            platformDestination: .webParityRegistry
        ),
    ]

    public static func features(in category: FeatureCategory) -> [WebFeatureDescriptor] {
        allFeatures.filter { $0.category == category }
    }

    public static func descriptor(for destination: PlatformDestination) -> WebFeatureDescriptor? {
        allFeatures.first { $0.platformDestination == destination }
    }

    public static func descriptor(for tab: AppTab) -> WebFeatureDescriptor? {
        allFeatures.first { $0.primaryTab == tab }
    }
}
