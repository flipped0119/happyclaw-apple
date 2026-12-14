import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

/// The files sheet hangs off the chat view, so the ⇧⌘O menu command and the files deep link must
/// switch to the chat tab first; otherwise the sheet is armed off-screen and pops up later.
@Suite("Workspace files command")
@MainActor
struct WorkspaceFilesCommandTests {
    @Test("Opening workspace files from another tab switches to chat and presents the sheet")
    func openWorkspaceFilesSwitchesToChat() throws {
        let (env, defaults, suite) = try Self.makeEnvironment()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = env.enterDemoSession()
        let scene = env.makeSceneSession(isMainWindow: true)
        defer { scene.disconnect() }

        scene.selectedTab = .agents
        scene.showWorkspaceFilesSheet = false
        scene.openWorkspaceFiles()

        #expect(scene.selectedTab == .chat)
        #expect(scene.showWorkspaceFilesSheet)
    }

    @Test("The menu command needs a selected workspace and no other sheet on screen")
    func menuCommandRequiresWorkspaceAndFreeWindow() throws {
        let (env, defaults, suite) = try Self.makeEnvironment()
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = env.enterDemoSession()
        let scene = env.makeSceneSession(isMainWindow: true)
        defer { scene.disconnect() }

        scene.selectedWorkspaceJid = nil
        #expect(!scene.canOpenWorkspaceFilesFromCommand)

        let workspace = try #require(session.store.workspaces.first)
        scene.selectedWorkspaceJid = workspace.jid
        #expect(scene.canOpenWorkspaceFilesFromCommand)

        scene.showQuickSwitcher = true
        #expect(!scene.canOpenWorkspaceFilesFromCommand)
        scene.showQuickSwitcher = false

        scene.newSessionWorkspaceJid = workspace.jid
        #expect(!scene.canOpenWorkspaceFilesFromCommand)
        scene.newSessionWorkspaceJid = nil

        scene.showWorkspaceFilesSheet = true
        #expect(!scene.canOpenWorkspaceFilesFromCommand)
    }

    private static func makeEnvironment() throws -> (AppEnvironment, UserDefaults, String) {
        let suite = "io.happyclaw.tests.files-command.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let env = AppEnvironment(
            keychain: FilesCommandCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false, enableWebSocket: false, registerAsActive: false, wireSystemServices: false
        )
        return (env, defaults, suite)
    }
}

private final class FilesCommandCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?
    func save(_ credentials: ServerCredentials) throws { lock.withLock { stored = credentials } }
    func load() -> ServerCredentials? { lock.withLock { stored } }
    func clear() { lock.withLock { stored = nil } }
}
