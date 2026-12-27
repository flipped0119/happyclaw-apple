import Foundation
import HappyClawChatUI
import HappyClawFeatureSupport
import HappyClawSession
#if canImport(UIKit)
import UIKit
#endif

/// Cold-launch idle prewarming for the first chat open (FirstUse / PM-465).
///
/// Defers work until after the app is active and the main interface has rendered its first frames,
/// then warms:
/// 1. Frequently used chat toolbar/composer/list SF Symbols off the main thread (`OffMainWork.run`).
/// 2. TextKit first-time initialization via an offscreen lightweight `UITextView` on an idle main
///    run-loop turn (skipped if the real composer already mounted).
///
/// Strictly idempotent: completes at most once per process launch.
@MainActor
final class ChatFirstUsePrewarmController {
    /// SF Symbols shown across the chat toolbar, composer, message actions, and session list.
    nonisolated static let symbolNames: [String] = [
        "chevron.left", "chevron.down", "plus", "mic.fill", "arrow.up", "ellipsis",
        "keyboard.chevron.compact.down", "waveform", "stop.fill", "square.and.pencil",
        "xmark", "checkmark", "folder", "paperclip", "doc.on.doc", "arrow.clockwise",
        "trash", "pencil", "pin", "pin.fill", "tray", "magnifyingglass",
        "sidebar.left", "info.circle",
    ]

    enum Step: Equatable, Sendable {
        case symbols
        case textView
    }

    private let waitForActive: @MainActor () async -> Bool
    private let sleep: @MainActor (Duration) async -> Bool
    private let runAtRest: @MainActor (@escaping @MainActor () -> Void) async -> Bool
    private let warmSymbols: @MainActor () async -> Void
    private let warmTextView: @MainActor () -> Void
    private let hasComposerAlreadyMounted: @MainActor () -> Bool
    private let initialDelay: Duration

    private(set) var hasCompleted = false
    private(set) var isRunning = false
    private(set) var executedSteps: [Step] = []

    init(
        initialDelay: Duration = .milliseconds(700),
        waitForActive: @escaping @MainActor () async -> Bool,
        sleep: @escaping @MainActor (Duration) async -> Bool,
        runAtRest: @escaping @MainActor (@escaping @MainActor () -> Void) async -> Bool,
        warmSymbols: @escaping @MainActor () async -> Void,
        warmTextView: @escaping @MainActor () -> Void,
        hasComposerAlreadyMounted: @escaping @MainActor () -> Bool
    ) {
        self.initialDelay = initialDelay
        self.waitForActive = waitForActive
        self.sleep = sleep
        self.runAtRest = runAtRest
        self.warmSymbols = warmSymbols
        self.warmTextView = warmTextView
        self.hasComposerAlreadyMounted = hasComposerAlreadyMounted
    }

    /// Runs the idle prewarm sequence once. If cancelled before finishing, `isRunning` resets so a
    /// subsequent mount can finish warming; once completed, later calls are immediate no-ops.
    func runIfNeeded() async {
        guard !hasCompleted, !isRunning else { return }
        isRunning = true
        defer { isRunning = false }

        guard await waitForActive(), !Task.isCancelled else { return }
        // Let the main shell and conversation list finish their initial frames untouched.
        guard await sleep(initialDelay), !Task.isCancelled else { return }

        if !executedSteps.contains(.symbols) {
            await warmSymbols()
            guard !Task.isCancelled else { return }
            executedSteps.append(.symbols)
        }

        if !hasComposerAlreadyMounted(), !executedSteps.contains(.textView) {
            let warmed = await runAtRest { [weak self] in
                guard let self, !self.hasComposerAlreadyMounted() else { return }
                self.warmTextView()
                self.executedSteps.append(.textView)
            }
            guard !Task.isCancelled else { return }
            // Even if no idle window arrived (e.g. a sheet stayed open), do not retry forever.
            _ = warmed
        }

        hasCompleted = true
    }
}

/// Process-wide entrypoint used by `HappyClawRootView` after the main shell appears.
@MainActor
enum ChatFirstUsePrewarm {
    static let shared: ChatFirstUsePrewarmController = makeShared()

    private static func makeShared() -> ChatFirstUsePrewarmController {
        #if canImport(UIKit)
        return ChatFirstUsePrewarmController(
            initialDelay: .milliseconds(700),
            waitForActive: {
                if UIApplication.shared.applicationState == .active { return true }
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                    return !Task.isCancelled
                }
                return false
            },
            sleep: { duration in
                do {
                    try await Task.sleep(for: duration)
                    return true
                } catch {
                    return false
                }
            },
            runAtRest: { step in
                await Self.performAtRestOnMainRunLoop(step)
            },
            warmSymbols: {
                let names = ChatFirstUsePrewarmController.symbolNames
                await OffMainWork.run(priority: .utility) {
                    let config = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
                    for name in names {
                        if Task.isCancelled { return }
                        _ = UIImage(systemName: name, withConfiguration: config)
                    }
                }
            },
            warmTextView: {
                Self.warmOffscreenTextKit()
            },
            hasComposerAlreadyMounted: {
                HCComposerUITextView.hasBeenInstantiated
            }
        )
        #else
        return ChatFirstUsePrewarmController(
            initialDelay: .zero,
            waitForActive: { true },
            sleep: { _ in true },
            runAtRest: { step in
                step()
                return true
            },
            warmSymbols: {},
            warmTextView: {},
            hasComposerAlreadyMounted: { true }
        )
        #endif
    }

    #if canImport(UIKit)
    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
    }

    /// Runs `step` on a `.default`-mode main run-loop turn (not while dragging/decelerating a scroll
    /// view) and only when no modal sheet or App Lock privacy cover is active. Observes structured
    /// task cancellation across the `RunLoop.main.perform` boundary.
    private static func performAtRestOnMainRunLoop(_ step: @escaping @MainActor () -> Void) async -> Bool {
        for _ in 0..<12 {
            if Task.isCancelled { return false }
            let flag = CancellationFlag()
            let didRun = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    RunLoop.main.perform(inModes: [.default]) {
                        MainActor.assumeIsolated {
                            guard !flag.isCancelled else {
                                continuation.resume(returning: false)
                                return
                            }
                            let isActive = UIApplication.shared.applicationState == .active
                            let hasPresentedModal = keyWindow?.rootViewController?.presentedViewController != nil
                            let isAppLocked = AppLockCoordinator.shared.isLocked
                            guard isActive, !hasPresentedModal, !isAppLocked else {
                                continuation.resume(returning: false)
                                return
                            }
                            step()
                            continuation.resume(returning: true)
                        }
                    }
                }
            } onCancel: {
                flag.cancel()
            }
            if didRun { return true }
            if Task.isCancelled { return false }
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return false
            }
        }
        return false
    }

    /// Triggers TextKit initialization offscreen without attaching to any window.
    private static func warmOffscreenTextKit() {
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
        view.font = .preferredFont(forTextStyle: .body)
        view.isScrollEnabled = false
        view.text = "A"
        _ = view.sizeThatFits(CGSize(width: 200, height: 1000))
    }
    #endif
}
