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
        let windows: [(CGFloat, CGFloat, Bool, Bool, HCDuoWindowPosture)] = [
            (393, 852, false, false, .compact),     // iPhone portrait
            (932, 430, true, false, .wideRegular), // Pro Max landscape
            (360, 780, false, false, .compact),     // folded
            (720, 810, true, false, .tallRegular),
            (810, 720, true, false, .wideRegular),
            (720, 720, true, false, .wideRegular),
            (834, 1194, true, true, .wideRegular),
            (1194, 834, true, true, .wideRegular),
            (375, 1024, false, true, .compact),
            (900, 650, true, true, .wideRegular)
        ]
        for (width, height, regular, pad, expected) in windows {
            #expect(Layout.posture(
                width: width, height: height, isRegularWidth: regular, isPadIdiom: pad
            ) == expected)
            #expect(Layout.quantizedPosture(
                size: CGSize(width: width, height: height), isRegularWidth: regular, isPadIdiom: pad
            ) == expected)
        }
    }

    @Test func invalidGeometryAndCompactWidthOverrideHistory() {
        let sizes: [CGSize] = [
            .zero, .init(width: -1, height: 700), .init(width: 700, height: 0),
            .init(width: CGFloat.nan, height: 700), .init(width: 700, height: CGFloat.infinity)
        ]
        for size in sizes {
            #expect(Layout.quantizedPosture(
                size: size, isRegularWidth: true, isPadIdiom: false, previous: .wideRegular
            ) == .compact)
            #expect(!Layout.wideWindowConflict(size: size, isPadIdiom: false))
        }
        let square = CGSize(width: 720, height: 721)
        #expect(Layout.quantizedPosture(
            size: square, isRegularWidth: false, isPadIdiom: false, previous: .tallRegular
        ) == .compact)
        #expect(Layout.quantizedPosture(
            size: square, isRegularWidth: true, isPadIdiom: true, previous: .tallRegular
        ) == .wideRegular)
    }

    @Test func squareDeadBandRetainsDirectionUntilClearRotation() {
        var last = HCDuoWindowPosture.compact
        func resize(_ width: CGFloat) -> HCDuoWindowPosture {
            Layout.quantizedPosture(
                size: CGSize(width: width, height: 720), isRegularWidth: true, isPadIdiom: false, previous: last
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
                #expect(HCShellChromePolicy.showsSidebarSectionBar(
                    usesSectionShell: false, hidesChatTabBar: hidden
                ) == hidden)
            }
        }
        #expect(HCShellChromePolicy.showsSidebarSectionBar(usesSectionShell: true, hidesChatTabBar: false))
    }

    @Test func wideConflictOnlyForConstrainedPhoneWindows() {
        let low = CGSize(width: 932, height: 430)
        let narrow = CGSize(width: 620, height: 540)
        for size in [low, narrow] {
            let conflict = Layout.wideWindowConflict(size: size, isPadIdiom: false)
            #expect(conflict)
            #expect(Layout.hidesBottomTabBarInChat(
                posture: .wideRegular, hasActiveSession: true, wideWindowConflict: conflict
            ))
            #expect(!Layout.wideWindowConflict(size: size, isPadIdiom: true))
        }
        #expect(Layout.wideWindowConflict(
            size: CGSize(width: 932, height: 440.1), isPadIdiom: false, previous: true
        ))
        #expect(!Layout.wideWindowConflict(
            size: CGSize(width: 810, height: 720), isPadIdiom: false, previous: true
        ))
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
}
