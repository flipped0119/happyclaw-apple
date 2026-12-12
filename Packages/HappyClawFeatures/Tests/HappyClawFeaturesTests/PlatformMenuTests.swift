import SwiftUI
import HappyClawCore
import Testing
@testable import HappyClawFeatures

@Suite("平台菜单")
struct PlatformMenuTests {
    @Test("「设置」页与 macOS 侧栏包含相同的非收件箱入口，分组顺序保持不变")
    func menuIncludesEachPlatformDestinationOnce() {
        let expected: Set<PlatformDestination> = Set(PlatformDestination.allCases).subtracting([.inbox])
        #expect(PlatformMenu.hubCategories == [.knowledgeAndTasks, .capabilities, .observability, .personalization])
        #expect(PlatformMenu.sidebarCategories == [.personalization, .knowledgeAndTasks, .capabilities, .observability])
        for categories in [PlatformMenu.hubCategories, PlatformMenu.sidebarCategories] {
            let ids = categories.flatMap { PlatformMenu.entries(in: $0).map(\.id) }
            #expect(Set(ids) == expected)
            #expect(ids.count == expected.count)
        }
    }

    @Test("搜索可按标题或副标题命中，忽略首尾空白和大小写，未命中时不显示条目")
    func searchMatchesMenuLabels() {
        #expect(PlatformMenu.entries(in: .capabilities, matching: "  mCp \n").map(\.destination) == [.mcpServers])
        #expect(PlatformMenu.entries(in: .observability, matching: "tOkEn").map(\.destination) == [.usage])
        #expect(PlatformMenu.entries(in: .capabilities, matching: "团队模式").map(\.destination) == [.channels])
        #expect(PlatformMenu.entries(in: .capabilities, matching: " \n").map(\.destination) == [.skills, .mcpServers, .plugins, .channels])
        #expect(PlatformMenu.entries(in: .capabilities, matching: "不存在").isEmpty)
    }
}

@Suite("「设置」标签页命名")
struct PlatformTabNamingTests {
    @Test("底栏第 4 个标签页叫「设置」，图标是齿轮")
    func platformTabTitle() {
        #expect(AppTab.platform.title == "设置")
        #expect(AppTab.platform.systemImage == "gearshape")
    }
}

@Suite("设置页账号卡片")
struct PlatformAccountHeaderLayoutTests {
    @Test("辅助功能字号下账号卡片改为纵向排布，常规字号保持横排")
    func stacksOnlyAtAccessibilitySizes() {
        for size in DynamicTypeSize.allCases {
            #expect(PlatformHubView.stacksAccountHeader(size) == size.isAccessibilitySize)
        }
        #expect(!PlatformHubView.stacksAccountHeader(.xxxLarge))
        #expect(PlatformHubView.stacksAccountHeader(.accessibility1))
    }
}
