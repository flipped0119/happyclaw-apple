import Foundation
import HappyClawCore
import Testing
@testable import HappyClawFeatureSupport

@Suite("FLP-501 notification auto-prompt policy")
struct HCNotificationAutoPromptPolicyTests {
    private func makeContext(
        isAuthenticated: Bool = true,
        isDemoAccount: Bool = false,
        isAutomatedTestProcess: Bool = false,
        isBuildPushCapable: Bool = true,
        isNotificationCenterAvailable: Bool = true,
        isAppLocked: Bool = false,
        authorizationState: APNsPushCenter.AuthorizationState = .notDetermined,
        hasAutoPrompted: Bool = false
    ) -> HCNotificationAutoPromptPolicy.Context {
        HCNotificationAutoPromptPolicy.Context(
            isAuthenticated: isAuthenticated,
            isDemoAccount: isDemoAccount,
            isAutomatedTestProcess: isAutomatedTestProcess,
            isBuildPushCapable: isBuildPushCapable,
            isNotificationCenterAvailable: isNotificationCenterAvailable,
            isAppLocked: isAppLocked,
            authorizationState: authorizationState,
            hasAutoPrompted: hasAutoPrompted
        )
    }

    @Test("All safety guardrails force .skip before prompting or registering")
    func notificationAutoPromptGuardrailsForceSkip() {
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(isAuthenticated: false)) == .skip)
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(isDemoAccount: true)) == .skip)
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(isAutomatedTestProcess: true)) == .skip)
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(isBuildPushCapable: false)) == .skip)
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(isNotificationCenterAvailable: false)) == .skip)
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(isAppLocked: true)) == .skip)
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(authorizationState: .denied)) == .skip)
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(authorizationState: .unknown)) == .skip)
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(isDemoAccount: true, authorizationState: .authorized)) == .skip)
        #expect(HCNotificationAutoPromptPolicy.decide(makeContext(isAutomatedTestProcess: true, authorizationState: .authorized)) == .skip)
    }

    @Test("Not-determined prompts once; authorized and provisional register silently")
    func notificationAutoPromptStateTransitions() {
        #expect(
            HCNotificationAutoPromptPolicy.decide(
                makeContext(authorizationState: .notDetermined, hasAutoPrompted: false)
            ) == .requestPermissionAndRegister
        )
        #expect(
            HCNotificationAutoPromptPolicy.decide(
                makeContext(authorizationState: .notDetermined, hasAutoPrompted: true)
            ) == .skip
        )
        #expect(
            HCNotificationAutoPromptPolicy.decide(
                makeContext(authorizationState: .authorized, hasAutoPrompted: false)
            ) == .registerAndSyncSilently
        )
        #expect(
            HCNotificationAutoPromptPolicy.decide(
                makeContext(authorizationState: .authorized, hasAutoPrompted: true)
            ) == .registerAndSyncSilently
        )
        #expect(
            HCNotificationAutoPromptPolicy.decide(
                makeContext(authorizationState: .provisional, hasAutoPrompted: false)
            ) == .registerAndSyncSilently
        )
        #expect(
            HCNotificationAutoPromptPolicy.decide(
                makeContext(authorizationState: .provisional, hasAutoPrompted: true)
            ) == .registerAndSyncSilently
        )
    }

    @Test("Automated test process detection catches XCTest and XCUITest markers while allowing normal launches")
    func notificationAutoPromptTestProcessDetection() {
        #expect(!HCNotificationAutoPromptPolicy.isAutomatedTestProcess(arguments: ["/App/HappyClaw"], environment: [:]))
        #expect(HCNotificationAutoPromptPolicy.isAutomatedTestProcess(
            arguments: ["/App/HappyClaw"],
            environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]
        ))
        #expect(HCNotificationAutoPromptPolicy.isAutomatedTestProcess(
            arguments: ["/App/HappyClaw"],
            environment: ["XCTestSessionIdentifier": "ABC-123"]
        ))
        #expect(HCNotificationAutoPromptPolicy.isAutomatedTestProcess(
            arguments: ["/App/HappyClaw"],
            environment: ["XCTestBundlePath": "/tmp/Tests.xctest"]
        ))
        #expect(HCNotificationAutoPromptPolicy.isAutomatedTestProcess(
            arguments: ["/App/HappyClaw"],
            environment: ["HC_UITEST_SILENCE_CONSOLE": "1"]
        ))
        #expect(HCNotificationAutoPromptPolicy.isAutomatedTestProcess(
            arguments: ["/App/HappyClaw"],
            environment: ["DYLD_INSERT_LIBRARIES": "/usr/lib/libXCTTargetBootstrapInject.dylib"]
        ))
        #expect(HCNotificationAutoPromptPolicy.isAutomatedTestProcess(
            arguments: ["/App/HappyClaw", "--uitesting"],
            environment: [:]
        ))
        #expect(HCNotificationAutoPromptPolicy.isAutomatedTestProcess(
            arguments: ["/App/HappyClaw", "--reset-auth"],
            environment: [:]
        ))
    }

    @Test("Auto-enable pending badge applies only when authorized and preference has never been written")
    func notificationAutoEnablePendingBadgePolicy() {
        #expect(HCNotificationAutoPromptPolicy.shouldAutoEnablePendingBadge(
            authorizationState: .authorized,
            storedPendingBadgePreference: nil
        ))
        #expect(!HCNotificationAutoPromptPolicy.shouldAutoEnablePendingBadge(
            authorizationState: .authorized,
            storedPendingBadgePreference: false
        ))
        #expect(!HCNotificationAutoPromptPolicy.shouldAutoEnablePendingBadge(
            authorizationState: .authorized,
            storedPendingBadgePreference: true
        ))
        #expect(!HCNotificationAutoPromptPolicy.shouldAutoEnablePendingBadge(
            authorizationState: .provisional,
            storedPendingBadgePreference: nil
        ))
        #expect(!HCNotificationAutoPromptPolicy.shouldAutoEnablePendingBadge(
            authorizationState: .notDetermined,
            storedPendingBadgePreference: nil
        ))
        #expect(!HCNotificationAutoPromptPolicy.shouldAutoEnablePendingBadge(
            authorizationState: .denied,
            storedPendingBadgePreference: nil
        ))
        #expect(!HCNotificationAutoPromptPolicy.shouldAutoEnablePendingBadge(
            authorizationState: .unknown,
            storedPendingBadgePreference: nil
        ))
    }

    @Test("UserDefaults helpers persist auto-prompt flag and distinguish unset vs explicit false badge preference")
    func notificationAutoPromptDefaultsPersistence() throws {
        let suite = "io.happyclaw.flp501.policy.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults))
        HCNotificationAutoPromptPolicy.markAutoPrompted(in: defaults)
        #expect(HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults))

        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == nil)
        defaults.set(false, forKey: PersistenceDefaultsKeys.pendingBadgeEnabledKey)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == false)
        defaults.set(true, forKey: PersistenceDefaultsKeys.pendingBadgeEnabledKey)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == true)
    }

    @Test("Silent remote notification registration guards missing entitlement and hostless test bundles")
    @MainActor
    func silentRemoteRegistrationGuardsEntitlementAndHostlessRunner() throws {
        let suite = "io.happyclaw.flp501.silent.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let incapable = APNsPushCenter(
            userDefaults: defaults,
            infoDictionaryProvider: { ["HappyClawAPNsEnabled": "NO"] }
        )
        incapable.registerForRemoteNotificationsSilently()
        #expect(incapable.lastRegistrationMessage == APNsPushCenter.missingEntitlementMessage)
        #expect(incapable.lastRegistrationFailed)

        let capable = APNsPushCenter(
            userDefaults: defaults,
            infoDictionaryProvider: { ["HappyClawAPNsEnabled": "YES"] }
        )
        // Hostless SwiftPM test runner has no .app/.appex bundle, so this must safely no-op.
        capable.registerForRemoteNotificationsSilently()
        #expect(capable.lastRegistrationMessage == nil)
        #expect(!capable.lastRegistrationFailed)

        capable.handleRegistrationError(NSError(domain: "test", code: 1))
        #expect(capable.lastRegistrationFailed)
        capable.handleRegisteredDeviceToken(Data([0x01, 0x02]))
        #expect(!capable.lastRegistrationFailed)
    }
}
