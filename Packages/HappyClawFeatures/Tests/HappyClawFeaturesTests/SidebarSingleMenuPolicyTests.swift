import Testing
import HappyClawCore
@testable import HappyClawFeatures

@Suite("Single unified sidebar menu policy (FLP-477)")
struct SidebarSingleMenuPolicyTests {
    @Test func returnToChatOnlyAppearsWhenOnSecondarySection() {
        #expect(!HCSidebarMenuPolicy.showsReturnToChat(activeSection: .chat))
        #expect(!HCSidebarMenuPolicy.showsReturnToChat(activeSection: .workspaces))
        #expect(HCSidebarMenuPolicy.showsReturnToChat(activeSection: .agents))
        #expect(HCSidebarMenuPolicy.showsReturnToChat(activeSection: .automations))
    }

    @Test func secondarySectionAccentHighlightOnlyTriggersForAgentsAndAutomations() {
        #expect(!HCSidebarMenuPolicy.highlightsSecondarySection(activeSection: .chat))
        #expect(!HCSidebarMenuPolicy.highlightsSecondarySection(activeSection: .workspaces))
        #expect(!HCSidebarMenuPolicy.highlightsSecondarySection(activeSection: .platform))
        #expect(HCSidebarMenuPolicy.highlightsSecondarySection(activeSection: .agents))
        #expect(HCSidebarMenuPolicy.highlightsSecondarySection(activeSection: .automations))
    }

    @Test func inboxRedDotAppearsStrictlyWhenPendingInboxCountIsPositive() {
        #expect(!HCSidebarMenuPolicy.showsInboxAlertDot(pendingInboxCount: 0))
        #expect(!HCSidebarMenuPolicy.showsInboxAlertDot(pendingInboxCount: -1))
        #expect(HCSidebarMenuPolicy.showsInboxAlertDot(pendingInboxCount: 1))
        #expect(HCSidebarMenuPolicy.showsInboxAlertDot(pendingInboxCount: 5))
    }
}
