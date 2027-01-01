#if canImport(UIKit)
import Darwin
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import SwiftUI
import Testing
import UIKit
@testable import HappyClaw
@testable import HappyClawFeatures

/// Measures how far below the caller's frame a SwiftUI first-frame render reaches into the
/// current thread's stack by painting the unused stack region with a sentinel pattern first
/// and scanning for the lowest overwritten word afterwards.
///
/// Physical iPhones allocate a ~1 MB main-thread stack whereas the iOS Simulator allocates 8 MB,
/// so overly deep unoptimized Debug view modifier chains can crash only on device. Enforcing
/// a `< 512 KB` budget catches stack-depth regressions in Simulator tests with zero production code changes.
private enum HCStackPeak {
    static let pageBudget = 512 * 1024
    private static let pattern: UInt64 = 0x5EED_5EED_5EED_5EED

    static func paintRange(here: UInt, bottom: UInt) -> (low: UInt, high: UInt)? {
        guard here > 32 * 1024, bottom < UInt.max - 64 * 1024 else { return nil }
        // Stay below this stack frame (and helper calls) and above the guard pages.
        let high = (here - 32 * 1024) & ~UInt(7)
        let low = (bottom + 64 * 1024) & ~UInt(7)
        guard low < high else { return nil }
        return (low, high)
    }

    @inline(never)
    static func measure(_ body: () -> Void) -> Int? {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let size = UInt(pthread_get_stacksize_np(thread))
        guard size > 0, top >= size else { return nil }
        let bottom = top - size
        var marker = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        guard let range = paintRange(here: here, bottom: bottom) else { return nil }
        paint(from: range.low, to: range.high)
        body()
        let lowest = lowestTouched(from: range.low, to: range.high)
        guard here > lowest else { return nil }
        let peak = Int(here - lowest)
        return peak > 0 ? peak : nil
    }

    @MainActor
    static func render<V: View>(_ view: V, in scene: UIWindowScene) -> (bytes: Int?, window: UIWindow) {
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: view)
        let bytes = measure {
            window.rootViewController = host
            window.isHidden = false
            window.layoutIfNeeded()
        }
        return (bytes, window)
    }

    @inline(never)
    private static func paint(from low: UInt, to high: UInt) {
        var pointer = low
        while pointer < high {
            if let word = UnsafeMutablePointer<UInt64>(bitPattern: pointer) {
                word.pointee = pattern
            }
            pointer += 8
        }
    }

    @inline(never)
    private static func lowestTouched(from low: UInt, to high: UInt) -> UInt {
        var pointer = low
        while pointer < high {
            guard let word = UnsafeMutablePointer<UInt64>(bitPattern: pointer),
                  word.pointee == pattern else { break }
            pointer += 8
        }
        return pointer
    }
}

private final class StackTestCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Main pages 1MB device main-thread stack budget")
@MainActor
struct MainPagesStackBudgetTests {
    /// Every core main page must stay strictly under the 512 KB Debug main-thread stack budget.
    static let ceilings: [Page: Int] = [:]

    enum Page: String, CaseIterable, CustomTestStringConvertible {
        case signedOutRoot
        case sidebar
        case chat
        case agents
        case automations
        case platform
        case appearanceSettings

        var testDescription: String { rawValue }
    }

    @Test("Probe sanity: invalid or inverted stack bounds return nil instead of false-passing with 0")
    func probeRejectsInvalidOrInvertedBounds() {
        #expect(HCStackPeak.paintRange(here: 16 * 1024, bottom: 0) == nil)
        #expect(HCStackPeak.paintRange(here: 96 * 1024, bottom: 0) == nil)
        #expect(HCStackPeak.paintRange(here: 100 * 1024, bottom: 200 * 1024) == nil)
        let valid = HCStackPeak.paintRange(here: 512 * 1024, bottom: 0)
        #expect(valid != nil)
        if let valid {
            #expect(valid.low < valid.high)
        }
    }

    @Test("Probe sanity: a plain SwiftUI List stays far under the 512 KB budget")
    func plainListStaysFarUnderBudget() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let (measuredBytes, window) = HCStackPeak.render(NavigationStack { List { Text("row") } }, in: scene)
        defer { window.isHidden = true }
        let bytes = try #require(measuredBytes, "Plain List stack probe returned invalid measurement")
        #expect(bytes > 0 && bytes < 200 * 1024, "Plain List reached \(bytes / 1024) KB")
    }

    @Test("Core main pages render their first Debug frame within the 512 KB main-thread stack budget", arguments: Page.allCases)
    func coreMainPagesStayUnderHalfMegabyteBudget(_ page: Page) throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let suiteName = "io.happyclaw.stack-budget.\(page.rawValue).\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let environment = AppEnvironment(
            keychain: StackTestCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let store: AppStore = (page == .signedOutRoot)
            ? environment.activeStore
            : environment.enterDemoSession().store
        let sceneSession = environment.makeSceneSession(isMainWindow: true)
        let chatUIHost = ChatUIHostBridge.bridge(for: store)

        let root: AnyView = {
            switch page {
            case .signedOutRoot:
                return AnyView(
                    HappyClawRootView(store: store)
                        .environment(environment)
                        .environment(sceneSession)
                )
            case .sidebar:
                return AnyView(
                    NavigationStack {
                        WorkspaceSessionSidebarView(
                            preferredCompactColumn: .constant(.sidebar),
                            onOpenCompactSession: nil
                        )
                    }
                    .environment(environment)
                    .environment(store)
                    .environment(sceneSession)
                    .environment(\.chatUIHost, chatUIHost)
                )
            case .chat:
                return AnyView(
                    NavigationStack {
                        ChatFeatureView()
                    }
                    .environment(environment)
                    .environment(store)
                    .environment(sceneSession)
                    .environment(\.chatUIHost, chatUIHost)
                )
            case .agents:
                return AnyView(
                    AgentsFeatureView()
                        .environment(environment)
                        .environment(store)
                        .environment(sceneSession)
                )
            case .automations:
                return AnyView(
                    AutomationsFeatureView()
                        .environment(environment)
                        .environment(store)
                        .environment(sceneSession)
                )
            case .platform:
                return AnyView(
                    PlatformHubView()
                        .environment(environment)
                        .environment(store)
                        .environment(sceneSession)
                )
            case .appearanceSettings:
                return AnyView(
                    NavigationStack {
                        AppearanceSettingsView()
                    }
                    .environment(environment)
                    .environment(store)
                    .environment(sceneSession)
                )
            }
        }()

        let (measuredBytes, window) = HCStackPeak.render(root, in: scene)
        defer {
            sceneSession.disconnect()
            window.isHidden = true
        }
        let bytes = try #require(
            measuredBytes,
            "\(page.rawValue) stack probe returned invalid measurement"
        )
        let limit = Self.ceilings[page] ?? HCStackPeak.pageBudget
        let summary = "MainPagesStackBudgetTests: \(page.rawValue) = \(bytes / 1024) KB (limit \(limit / 1024) KB)"
        print(summary)
        fputs(summary + "\n", stderr)
        Attachment.record(summary, named: "stack-peak-\(page.rawValue).txt")
        #expect(
            bytes > 0 && bytes < limit,
            "\(page.rawValue) reached \(bytes / 1024) KB stack peak (limit \(limit / 1024) KB)"
        )
    }
}
#endif
