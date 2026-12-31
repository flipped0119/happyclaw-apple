import Foundation

// MARK: - Appearance Preferences (Aligned 1:1 with HappyClaw Web globals.css & useTheme.ts)

public enum HappyClawColorScheme: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Default HappyClaw / Claude warm terracotta palette (`#FAF9F5` + `#C96442`)
    case orange
    /// Ultra-clean Linear / Things 3 porcelain white & obsidian cobalt
    case porcelain
    /// Calm Scandinavian sage mist & pine forest
    case sage
    /// HappyClaw Classic Teal palette (`#F8FAFC` + `#0D9488`)
    case teal
    /// Minimalist Monochrome Graphite (`#FAFAFA` + `#18181B`)
    case neutral
    /// Hermex-inspired warm archival paper (`#F8F4EC` + `#8F5213`)
    case paper
    /// Hermex-inspired deep indigo midnight
    case midnight
    /// Hermex-inspired serene ocean blue
    case ocean
    /// Hermex-inspired dusk iris violet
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
        case .neutral: return "护眼石墨暗夜 · 极简中性灰"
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

/// Curated high-resolution assistant & brand icon presets (raw values preserved for upgrade compatibility).
public enum HCAssistantIconStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case classic
    case baby
    case terminal
    case paw
    case hermes
    case persona

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .classic: return "官方经典"
        case .baby: return "瓷白极简"
        case .terminal: return "曜石暗夜"
        case .paw: return "暖陶土"
        case .hermes: return "星环双轨"
        case .persona: return "液态光球"
        }
    }

    public var subtitle: String {
        switch self {
        case .classic: return "HappyClaw 暖奶白"
        case .baby: return "石墨雕纹 · 纯净瓷白"
        case .terminal: return "深炭磨砂 · 暖铜徽标"
        case .paw: return "丝绒陶土 · 象牙浮雕"
        case .hermes: return "钛灰星轨 · 几何星芒"
        case .persona: return "柔光缎面 · 立体球体"
        }
    }

    /// Alternate iOS Home Screen icon set name (or `nil` for the primary liquid-glass icon).
    public var alternateAppIconName: String? {
        switch self {
        case .terminal: return "AppIconObsidian"
        case .paw: return "AppIconTerracotta"
        case .hermes: return "AppIconAstral"
        case .classic, .baby, .persona: return nil
        }
    }

    /// Whether selecting this style updates the iOS Home Screen app icon.
    /// `.classic` restores the primary icon (`nil`), while `.terminal`, `.paw`, and `.hermes`
    /// apply their matching alternate icon sets; assistant-only presets leave the Home Screen icon untouched.
    public var syncsHomeScreenAppIcon: Bool {
        switch self {
        case .classic, .terminal, .paw, .hermes: return true
        case .baby, .persona: return false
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
    /// When true (default), compact-width chat screens (`horizontalSizeClass == .compact`) use
    /// minimalist floating corner Liquid Glass capsules and auto-collapse the empty composer on scroll.
    public var compactFloatingChrome: Bool
    /// Unfolded iPhone Duo landscape opt-in: moves New Chat, Search, and Settings into a 48pt
    /// trailing Liquid Glass capsule while keeping Chat, Agents, and Automations in the sidebar bar (default `false`).
    public var duoTrailingActionRail: Bool
    /// Persisted user-dragged regular-width sidebar width in points (`220...340`), or `nil` for policy default.
    public var regularSidebarWidth: Double?

    public static let codeFontSizeRange: ClosedRange<Double> = 10 ... 24
    public static let regularSidebarWidthRange: ClosedRange<Double> = 220 ... 340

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
        returnKeySendsMessage: Bool = true,
        compactFloatingChrome: Bool = true,
        duoTrailingActionRail: Bool = false,
        regularSidebarWidth: Double? = nil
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
        self.compactFloatingChrome = compactFloatingChrome
        self.duoTrailingActionRail = duoTrailingActionRail
        self.regularSidebarWidth = Self.clampedSidebarWidth(regularSidebarWidth)
    }

    public static func clampedSidebarWidth(_ width: Double?) -> Double? {
        guard let width, width.isFinite else { return nil }
        return min(max(width, regularSidebarWidthRange.lowerBound), regularSidebarWidthRange.upperBound)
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
        case compactFloatingChrome
        case duoTrailingActionRail
        case regularSidebarWidth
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
        compactFloatingChrome = try c.decodeIfPresent(Bool.self, forKey: .compactFloatingChrome) ?? true
        duoTrailingActionRail = try c.decodeIfPresent(Bool.self, forKey: .duoTrailingActionRail) ?? false
        regularSidebarWidth = Self.clampedSidebarWidth(try c.decodeIfPresent(Double.self, forKey: .regularSidebarWidth))
    }
}
