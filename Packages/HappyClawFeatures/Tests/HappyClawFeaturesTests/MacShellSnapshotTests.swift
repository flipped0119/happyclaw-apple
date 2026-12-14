#if os(macOS)
import AppKit
import Foundation
import HappyClawCore
import HappyClawDemo
@testable import HappyClawFeatures
import HappyClawKit
import SnapshotTesting
import SwiftUI
import Testing

/// Screenshot baselines of the macOS main window (#189), rendered from demo data at the two
/// widths the issue asks for. References are kept per backing scale (`-1x` / `-2x`, #200):
/// `HC_RECORD_SNAPSHOTS=1 swift test --filter MacShellSnapshot` re-records only the local scale
/// (`-2x` on a Retina Mac). The `-1x` references come from the CI `xcode-27` runner: take them from
/// the `snapshot-failures-*` artifact of a failing SwiftPM Unit Tests job (see ios-ci.yml).
@Suite("macOS shell snapshots", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct MacShellSnapshotTests {
    enum Page: String, CaseIterable {
        case conversation, emptySession, settings
    }

    static let widths: [CGFloat] = [1280, 1800]
    static let height: CGFloat = 860

    private var recordMode: SnapshotTestingConfiguration.Record {
        ProcessInfo.processInfo.environment["HC_RECORD_SNAPSHOTS"] == "1" ? .all : .missing
    }

    @Test("Main window pages at 1280 and 1800 pt", arguments: Page.allCases)
    func mainWindow(page: Page) async throws {
        for width in Self.widths {
            let (env, defaults, suite) = try makeEnvironment()
            defer { defaults.removePersistentDomain(forName: suite) }
            let session = env.enterDemoSession()
            let scene = env.makeSceneSession(isMainWindow: true)
            scene.updatePhase(.active)
            scene.seedSelectionSynchronouslyIfPossible()
            try await prepare(page, scene: scene, store: session.store)

            let root = HappyClawRootView(store: session.store)
                .environment(env)
                .environment(scene)
                .environment(\.colorScheme, .light)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: Self.height),
                styleMask: [.titled, .fullSizeContentView, .resizable],
                backing: .buffered,
                defer: false
            )
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.appearance = NSAppearance(named: .aqua)
            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: width, height: Self.height)
            window.contentView = host
            try await settle()

            // References are per backing scale: the CI runner renders @1x, a Retina Mac @2x, and a
            // reference recorded at one scale can never match the other (#200). The offscreen window
            // takes the scale of the primary display, so a Retina laptop driving a non-Retina primary
            // monitor compares against the -1x references. No `@` in the name: the library turns
            // non-word characters into `-`.
            let scale = Int(window.backingScaleFactor.rounded())
            withSnapshotTesting(record: recordMode) {
                assertSnapshot(
                    of: host,
                    as: .image(precision: 0.97, perceptualPrecision: 0.95),
                    named: "\(page.rawValue)-\(Int(width))-\(scale)x"
                )
            }
            window.contentView = nil
            scene.disconnect()
        }
    }

    private func prepare(_ page: Page, scene: SceneSession, store: AppStore) async throws {
        switch page {
        case .conversation:
            let ws = try #require(store.workspaces.first)
            let first = try #require(store.sessionsByWorkspace[ws.jid]?.first)
            await scene.openSessionFromUserAction(workspaceJid: ws.jid, sessionId: first.id, switchToChat: true).value
        case .emptySession:
            let ws = try #require(store.workspaces.first)
            let created = try #require(await store.createSession(in: ws.jid, name: "新对话"))
            await scene.openSessionFromUserAction(workspaceJid: ws.jid, sessionId: created.id, switchToChat: true).value
        case .settings:
            scene.selectedTab = .platform
            scene.selectedPlatformDestination = .appearance
        }
    }

    /// Lets SwiftUI lay out, run `.task`/`.onAppear`, and finish the demo transport round trips.
    private func settle() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(1200))
        while clock.now < deadline {
            await Task.yield()
        }
    }

    private func makeEnvironment() throws -> (env: AppEnvironment, defaults: UserDefaults, suite: String) {
        let suite = "io.happyclaw.tests.mac-snapshots.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let env = AppEnvironment(
            keychain: SnapshotCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        return (env, defaults, suite)
    }
}

private final class SnapshotCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?
    func save(_ credentials: ServerCredentials) throws { lock.withLock { stored = credentials } }
    func load() -> ServerCredentials? { lock.withLock { stored } }
    func clear() { lock.withLock { stored = nil } }
}
#endif
