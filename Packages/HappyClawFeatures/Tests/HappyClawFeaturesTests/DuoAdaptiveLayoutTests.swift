import SwiftUI
import Testing
import HappyClawCore
@testable import HappyClawFeatures

@Suite("RFC-0008 #347 · Duo adaptive layout")
struct DuoAdaptiveLayoutTests {
    typealias Layout = HCDuoAdaptiveLayoutPolicy
    typealias Navigation = HCAdaptiveNavigationPolicy
    typealias Route = Navigation.ChatRouteKey
    typealias Context = Layout.SplitContext

    @Test func phoneDuoAndPadWindows() {
        let windows: [(CGFloat, CGFloat, Bool, HCDuoWindowPosture)] = [
            (393, 852, false, .compact),     // iPhone portrait
            (932, 430, true, .wideRegular),  // Pro Max landscape
            (360, 780, false, .compact),     // folded Duo
            (720, 810, true, .tallRegular),  // unfolded Duo portrait
            (810, 720, true, .wideRegular),  // unfolded Duo landscape
            (720, 720, true, .wideRegular),  // square regular window
            (834, 1194, true, .tallRegular), // iPad 11" portrait (tall regular)
            (1194, 834, true, .wideRegular), // iPad 11" landscape
            (375, 1024, false, .compact),    // iPad Slide Over / 1/3 split
            (900, 650, true, .wideRegular),  // iPad Stage Manager wide
            (680, 1024, true, .tallRegular), // iPad Stage Manager tall regular
        ]
        for (width, height, regular, expected) in windows {
            #expect(Layout.posture(
                width: width, height: height, isRegularWidth: regular
            ) == expected)
            #expect(Layout.quantizedPosture(
                size: CGSize(width: width, height: height), isRegularWidth: regular
            ) == expected)
        }
    }

    @Test func iPadStageManagerTallRegularWindowAdaptsLikeUnfoldedDuo() {
        // Tall regular Stage Manager window (e.g. 680×1024 or 740×980): classifies as `.tallRegular`,
        // collapses sidebar when a chat is active, and applies dead-band hysteresis near square.
        let tallStage = CGSize(width: 680, height: 1024)
        let posture = Layout.quantizedPosture(size: tallStage, isRegularWidth: true)
        #expect(posture == .tallRegular)
        #expect(Layout.preferredSplitColumnVisibility(posture: posture, hasActiveSession: true) == .detailOnly)
        #expect(Layout.preferredSplitColumnVisibility(posture: posture, hasActiveSession: false) == .all)

        // Resizing near square from tall keeps `.tallRegular` until width clears height by >= 16pt.
        let nearSquare = CGSize(width: 810, height: 800)
        #expect(Layout.quantizedPosture(size: nearSquare, isRegularWidth: true, previous: .tallRegular) == .tallRegular)
        let clearlyWide = CGSize(width: 820, height: 800)
        #expect(Layout.quantizedPosture(size: clearlyWide, isRegularWidth: true, previous: .tallRegular) == .wideRegular)
    }

    @Test func invalidGeometryAndCompactWidthOverrideHistory() {
        let sizes: [CGSize] = [
            .zero, .init(width: -1, height: 700), .init(width: 700, height: 0),
            .init(width: CGFloat.nan, height: 700), .init(width: 700, height: CGFloat.infinity)
        ]
        for size in sizes {
            #expect(Layout.quantizedPosture(
                size: size, isRegularWidth: true, previous: .wideRegular
            ) == .compact)
            #expect(!Layout.wideWindowConflict(size: size))
        }
        let square = CGSize(width: 720, height: 721)
        #expect(Layout.quantizedPosture(
            size: square, isRegularWidth: false, previous: .tallRegular
        ) == .compact)
        #expect(Layout.quantizedPosture(
            size: square, isRegularWidth: true, previous: .wideRegular
        ) == .wideRegular)
    }

    @Test func squareDeadBandRetainsDirectionUntilClearRotation() {
        var last = HCDuoWindowPosture.compact
        func resize(_ width: CGFloat) -> HCDuoWindowPosture {
            Layout.quantizedPosture(
                size: CGSize(width: width, height: 720), isRegularWidth: true, previous: last
            )
        }
        last = resize(719.9)
        #expect(last == .tallRegular)
        let jitter: [CGFloat] = [720.1, 719.5, 720, 735.9]
        for width in jitter {
            last = resize(width)
            #expect(last == .tallRegular)
        }
        last = resize(736)
        #expect(last == .wideRegular)
        #expect(resize(719.9) == .wideRegular)
        #expect(resize(640) == .tallRegular)
    }

    @Test func tabBarRestoresOnRotationOrDeselection() {
        for posture in HCDuoWindowPosture.allCases {
            for active in [false, true] {
                let hidden = Layout.hidesBottomTabBarInChat(posture: posture, hasActiveSession: active)
                #expect(hidden == (active && posture == .tallRegular))
                #expect(Layout.hidesBottomTabBarInChat(
                    posture: posture, hasActiveSession: active, wideWindowConflict: true
                ) == (active && posture != .compact))
            }
        }
        // FLP-498: regular windows collapse cleanly without any 56pt leading icon rail.
        #expect(HCShellChromePolicy.collapsedLeadingRailWidth == 0)
        #expect(!HCShellChromePolicy.showsCollapsedLeadingRail(
            isRegularWidth: true, splitVisibility: .detailOnly, hasConfiguredVisibility: true
        ))
        #expect(!HCShellChromePolicy.showsCollapsedLeadingRail(
            isRegularWidth: true, splitVisibility: .all, hasConfiguredVisibility: true
        ))
    }

    @Test func wideConflictRespondsPurelyToWindowGeometry() {
        let low = CGSize(width: 932, height: 430)
        let narrow = CGSize(width: 620, height: 540)
        for size in [low, narrow] {
            let conflict = Layout.wideWindowConflict(size: size)
            #expect(conflict)
            #expect(Layout.hidesBottomTabBarInChat(
                posture: .wideRegular, hasActiveSession: true, wideWindowConflict: conflict
            ))
        }
        #expect(Layout.wideWindowConflict(
            size: CGSize(width: 932, height: 440.1), previous: true
        ))
        #expect(!Layout.wideWindowConflict(
            size: CGSize(width: 810, height: 720), previous: true
        ))
        #expect(!Layout.wideWindowConflict(size: CGSize(width: 1194, height: 834)))
    }

    @Test func splitDefaultsAndManualOverrides() {
        for active in [false, true] {
            #expect(Layout.preferredSplitColumnVisibility(posture: .compact, hasActiveSession: active) == .automatic)
            #expect(Layout.preferredSplitColumnVisibility(posture: .wideRegular, hasActiveSession: active) == .all)
            #expect(Layout.preferredSplitColumnVisibility(
                posture: .tallRegular, hasActiveSession: active
            ) == (active ? .detailOnly : .all))
        }
        let a = Route(workspaceJid: "web:a", sessionId: "main")
        let b = Route(workspaceJid: "web:b", sessionId: "main")
        let empty = Context(posture: .tallRegular, selection: nil)
        let tall = Context(posture: .tallRegular, selection: a)
        let wide = Context(posture: .wideRegular, selection: a)
        let compact = Context(posture: .compact, selection: a)
        #expect(Layout.splitVisibilityUpdate(from: tall, to: tall, hasConfiguredVisibility: false) == .detailOnly)
        #expect(Layout.splitVisibilityUpdate(from: wide, to: wide, hasConfiguredVisibility: false) == .all)
        #expect(Layout.splitVisibilityUpdate(from: tall, to: tall, hasConfiguredVisibility: true) == nil)
        #expect(Layout.splitVisibilityUpdate(from: wide, to: wide, hasConfiguredVisibility: true) == nil)
        #expect(Layout.splitVisibilityUpdate(from: tall, to: empty, hasConfiguredVisibility: true) == .all)
        #expect(Layout.splitVisibilityUpdate(from: empty, to: tall, hasConfiguredVisibility: true) == .detailOnly)
        #expect(Layout.splitVisibilityUpdate(from: tall, to: wide, hasConfiguredVisibility: true) == .all)
        #expect(Layout.splitVisibilityUpdate(from: wide, to: tall, hasConfiguredVisibility: true) == .detailOnly)
        #expect(Layout.splitVisibilityUpdate(from: wide, to: compact, hasConfiguredVisibility: true) == nil)
        #expect(Layout.splitVisibilityUpdate(from: compact, to: compact, hasConfiguredVisibility: false) == nil)
        #expect(Layout.splitVisibilityUpdate(
            from: tall, to: Context(posture: .tallRegular, selection: b), hasConfiguredVisibility: true
        ) == .detailOnly)
        #expect(Layout.splitVisibilityUpdate(
            from: wide, to: Context(posture: .wideRegular, selection: b), hasConfiguredVisibility: true
        ) == nil)
    }

    @Test func roundTripKeepsChatAndInboxSeparateFromPlatform() {
        let a = Route(workspaceJid: "web:a", sessionId: "first")
        let b = Route(workspaceJid: "web:b", sessionId: "second")
        var path: [Navigation.CompactChatStackRoute] = [.session(a), .inbox]
        var previous = HCDuoWindowPosture.compact
        var platform = Navigation.transitionPlatformState(
            toRegular: false, compactPath: [.settings], splitSelection: .settings
        )
        let steps: [(HCDuoWindowPosture, Route, Bool)] = [
            (.tallRegular, a, true), (.wideRegular, a, false),
            (.tallRegular, b, true), (.compact, b, false)
        ]
        for (posture, selection, hidden) in steps {
            let regular = posture != .compact
            let next = Navigation.transitionChatPresentation(
                fromRegular: previous != .compact, toRegular: regular, compactPath: path,
                activeRoute: selection, inboxPresented: true, inspectorPresented: true
            )
            path = next.compactPath
            #expect(path == (regular ? [] : [.session(b), .inbox]))
            #expect(next.inspectorPresented == regular)
            #expect(Layout.hidesBottomTabBarInChat(posture: posture, hasActiveSession: true) == hidden)
            platform = Navigation.transitionPlatformState(
                toRegular: regular, compactPath: platform.compactPath, splitSelection: platform.splitSelection
            )
            #expect(platform.splitSelection == .settings)
            #expect(platform.compactPath == (regular ? [] : [.settings]))
            previous = posture
        }
        #expect(Navigation.compactChatPath(path, inboxPresented: false) == [.session(b)])
        #expect(Navigation.sessionRoutes(in: path) == [b])
    }

    @Test func foldingInboxWithoutSelectionDoesNotInventAChat() {
        let result = Navigation.transitionChatPresentation(
            fromRegular: true, toRegular: false, compactPath: [], activeRoute: nil,
            inboxPresented: true, inspectorPresented: true
        )
        #expect(result.compactPath == [.inbox])
        #expect(!result.inspectorPresented)
        let repeated = Navigation.transitionChatPresentation(
            fromRegular: false, toRegular: false, compactPath: result.compactPath, activeRoute: nil,
            inboxPresented: true, inspectorPresented: false
        )
        #expect(repeated.compactPath == [.inbox])
    }

    @Test("HCDuoWindowModalProbeBox defers posture swaps during active modal or voice dictation and tracks reversals before dismissal")
    @MainActor
    func modalProbeDeferralTracksLatestGeometryAndDismissal() {
        let probe = HCDuoWindowModalProbeBox()
        var modalOpen = true
        probe.modalPresentationOverride = { modalOpen }

        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: 2.1)
        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi)

        // Start flat, open a modal editor, then half-open -> swap to Book Posture must defer.
        var committed = false
        probe.latestDesiredBookPosture = Layout.isBookPosture(posture: .wideRegular, hingeState: halfOpen, forcedBookOverride: false)
        #expect(probe.latestDesiredBookPosture)
        committed = probe.resolvedNextPosture(currentBookPosture: committed)
        #expect(!committed, "Active modal editor must hold flat posture instead of tearing down the modal")

        // While modal is still open, user unfolds flat (desired reverses true -> false) and then
        // re-folds half-open (desired reverses false -> true); dismissal must honor the latest value.
        probe.latestDesiredBookPosture = Layout.isBookPosture(posture: .wideRegular, hingeState: flat, forcedBookOverride: false)
        #expect(!probe.latestDesiredBookPosture)
        probe.latestDesiredBookPosture = Layout.isBookPosture(posture: .wideRegular, hingeState: halfOpen, forcedBookOverride: false)
        #expect(probe.latestDesiredBookPosture)
        modalOpen = false
        committed = probe.resolvedNextPosture(currentBookPosture: committed)
        #expect(committed, "Dismissing modal must apply the latest desired Book Posture")

        // Active voice dictation also defers Book Posture exit until recording/transcription finishes.
        probe.isVoiceDictationActive = true
        probe.latestDesiredBookPosture = Layout.isBookPosture(posture: .wideRegular, hingeState: flat, forcedBookOverride: false)
        committed = probe.resolvedNextPosture(currentBookPosture: committed)
        #expect(committed, "Active voice recording/transcription must hold Book Posture to avoid cancelling dictation")

        probe.isVoiceDictationActive = false
        committed = probe.resolvedNextPosture(currentBookPosture: committed)
        #expect(!committed, "Ending voice dictation must reconcile immediately back to flat posture")
    }

    @Test("ShellLayoutMetrics quantizes Book Posture compact crease threshold at 720pt")
    func shellLayoutMetricsCompactCreaseThreshold() {
        let narrow = ShellLayoutMetrics.resolve(
            size: CGSize(width: 680, height: 640),
            isRegularWidth: true,
            isiPadOnMac: false,
            previous: nil
        )
        #expect(narrow.usesCompactCreaseInset)
        #expect(narrow.protectsInspectorSpace)

        let unfoldedDuoLandscape = ShellLayoutMetrics.resolve(
            size: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isiPadOnMac: false,
            previous: nil
        )
        #expect(!unfoldedDuoLandscape.usesCompactCreaseInset)
        #expect(unfoldedDuoLandscape.protectsInspectorSpace)

        // FLP-495: Book Posture stays intact when opening Inspector (Inspector presents as a sheet overlay
        // instead of flipping `isBookPosture` and tearing down `ChatFeatureView`).
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: 2.0)
        #expect(Layout.isBookPosture(
            posture: unfoldedDuoLandscape.posture,
            hingeState: halfOpen,
            inspectorPresented: false,
            protectsInspectorSpace: unfoldedDuoLandscape.protectsInspectorSpace,
            forcedBookOverride: false
        ))
        #expect(Layout.isBookPosture(
            posture: unfoldedDuoLandscape.posture,
            hingeState: halfOpen,
            inspectorPresented: true,
            protectsInspectorSpace: unfoldedDuoLandscape.protectsInspectorSpace,
            forcedBookOverride: false
        ))
        #expect(Layout.regularInspectorPresentationMode(isBookPosture: true) == .sheetOverlay)
        #expect(Layout.regularInspectorPresentationMode(isBookPosture: false) == .trailingColumn)
    }
}
