import CoreGraphics
import Foundation
import HappyClawCore
import Testing

@Suite("FLP-502 · HCDuoHomeLayoutPolicy")
struct HCDuoHomeLayoutPolicyTests {
    @Test("Resolves all four Duo modes (compact, tall, wide, book) and rejects narrow fold transients")
    func resolvesAllFourModesAndRejectsNarrowTransients() {
        // Folded outer display & narrow fold transients (< 600pt) always resolve to `.compact`.
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 466, height: 678),
            isRegularWidth: true,
            isBookPosture: true
        ) == .compact)
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 599.9, height: 700),
            isRegularWidth: true,
            isBookPosture: false
        ) == .compact)
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 951, height: 669),
            isRegularWidth: false,
            isBookPosture: true
        ) == .compact)
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: CGFloat.nan, height: 700),
            isRegularWidth: true,
            isBookPosture: false
        ) == .compact)
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: .zero,
            isRegularWidth: true,
            isBookPosture: false
        ) == .compact)

        // Tall unfolded regular (portrait): `.tall` (floating overlay drawer), even if hinge is half-open.
        let tall = HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isBookPosture: true
        )
        #expect(tall == .tall)
        #expect(tall.usesOverlayDrawer)
        #expect(tall.usesOverlaySidebar)
        #expect(!tall.isSideBySide)
        #expect(HCDuoHomeLayoutPolicy.splitBehavior(for: tall) == .overlay)

        // Wide unfolded regular (landscape) flat: `.wide` (floating overlay drawer over full-width detail).
        let wide = HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isBookPosture: false
        )
        #expect(wide == .wide)
        #expect(wide.usesOverlayDrawer)
        #expect(wide.isSideBySide)
        #expect(!wide.usesBookArrangement)
        #expect(HCDuoHomeLayoutPolicy.splitBehavior(for: wide) == .overlay)

        // Wide unfolded regular (landscape) half-open: `.book` (UIArrangementViewController.split).
        let book = HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isBookPosture: true,
            supportsBookArrangement: true
        )
        #expect(book == .book)
        #expect(book.usesBookArrangement)
        #expect(!book.usesOverlayDrawer)
        #expect(book.isSideBySide)

        // Older OS without UIArrangementViewController falls back cleanly to `.wide`.
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isBookPosture: true,
            supportsBookArrangement: false
        ) == .wide)

        // Deferred Book exit on wide -> tall regular rotation holds `.book` while `preserveCommittedBookArrangement`
        // and `isBookPosture` remain true, while narrow (<600pt) fold transients still converge to `.compact`.
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isBookPosture: true,
            supportsBookArrangement: true,
            previousMode: .book,
            preserveCommittedBookArrangement: true
        ) == .book)
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isBookPosture: false,
            supportsBookArrangement: true,
            previousMode: .book,
            preserveCommittedBookArrangement: true
        ) == .tall)
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 466, height: 678),
            isRegularWidth: true,
            isBookPosture: true,
            supportsBookArrangement: true,
            previousMode: .book,
            preserveCommittedBookArrangement: true
        ) == .compact)
    }

    @Test("Applies 16pt near-square hysteresis across tall ⇄ wide and flags container migrations accurately")
    func nearSquareHysteresisAndPaneMigrationFlags() {
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 735, height: 720),
            isRegularWidth: true,
            isBookPosture: false,
            previousMode: .tall
        ) == .tall)
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 736, height: 720),
            isRegularWidth: true,
            isBookPosture: false,
            previousMode: .tall
        ) == .wide)

        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 710, height: 720),
            isRegularWidth: true,
            isBookPosture: true,
            previousMode: .book
        ) == .book)
        #expect(HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 710, height: 720),
            isRegularWidth: true,
            isBookPosture: false,
            previousMode: .book
        ) == .wide)

        #expect(HCDuoHomeLayoutPolicy.shouldMigratePanes(from: .wide, to: .book))
        #expect(HCDuoHomeLayoutPolicy.shouldMigratePanes(from: .book, to: .wide))
        #expect(HCDuoHomeLayoutPolicy.shouldMigratePanes(from: .book, to: .tall))
        #expect(HCDuoHomeLayoutPolicy.shouldMigratePanes(from: .tall, to: .book))
        #expect(!HCDuoHomeLayoutPolicy.shouldMigratePanes(from: .wide, to: .tall))
        #expect(!HCDuoHomeLayoutPolicy.shouldMigratePanes(from: .tall, to: .wide))
        #expect(!HCDuoHomeLayoutPolicy.shouldMigratePanes(from: .book, to: .book))
    }

    @Test("Computes bounded floating drawer width, interactive settle thresholds, native sidebar.leading icon, and narrow transition guard")
    func safePrimaryColumnWidthAndNarrowTransitionGuard() {
        #expect(HCDuoHomeLayoutPolicy.sidebarToggleSymbolName == "sidebar.leading")

        // Duo landscape (951pt) -> 300pt, Duo portrait (720pt) -> 280pt, iPad (1194pt) -> 320pt.
        #expect(HCDuoHomeLayoutPolicy.floatingDrawerWidth(requestedWidth: 300, containerWidth: 951) == 300)
        #expect(HCDuoHomeLayoutPolicy.floatingDrawerWidth(requestedWidth: 280, containerWidth: 720) == 280)
        #expect(HCDuoHomeLayoutPolicy.floatingDrawerWidth(requestedWidth: 320, containerWidth: 1194) == 320)

        // Narrow transient (360pt) caps drawer cleanly to 82% of inner width while keeping a tappable scrim strip.
        #expect(HCDuoHomeLayoutPolicy.floatingDrawerWidth(requestedWidth: 320, containerWidth: 360) == 278)
        #expect(HCDuoHomeLayoutPolicy.floatingDrawerWidth(requestedWidth: .nan, containerWidth: 951) == 316)
        #expect(HCDuoHomeLayoutPolicy.floatingDrawerWidth(requestedWidth: 900, containerWidth: 1400) == 340)
        #expect(HCDuoHomeLayoutPolicy.floatingDrawerWidth(requestedWidth: 50, containerWidth: 951) == 280)

        // Interactive drawer drag settlement rules (velocity overrides progress, else 0.35 progress threshold).
        #expect(HCDuoHomeLayoutPolicy.drawerShouldSettleOpen(progress: 0.1, logicalVelocity: 400))
        #expect(!HCDuoHomeLayoutPolicy.drawerShouldSettleOpen(progress: 0.9, logicalVelocity: -400))
        #expect(HCDuoHomeLayoutPolicy.drawerShouldSettleOpen(progress: 0.35, logicalVelocity: 0))
        #expect(!HCDuoHomeLayoutPolicy.drawerShouldSettleOpen(progress: 0.34, logicalVelocity: 0))
        #expect(!HCDuoHomeLayoutPolicy.drawerShouldSettleOpen(progress: .nan, logicalVelocity: .nan))

        // Narrow transition detector triggers on < 600pt (e.g. Duo fold 466×678) or non-finite sizes.
        #expect(HCDuoHomeLayoutPolicy.shouldCollapseForNarrowTransition(targetSize: CGSize(width: 466, height: 678)))
        #expect(HCDuoHomeLayoutPolicy.shouldCollapseForNarrowTransition(targetSize: CGSize(width: 599.5, height: 678)))
        #expect(HCDuoHomeLayoutPolicy.shouldCollapseForNarrowTransition(targetSize: CGSize(width: CGFloat.nan, height: 678)))
        #expect(!HCDuoHomeLayoutPolicy.shouldCollapseForNarrowTransition(targetSize: CGSize(width: 600, height: 678)))
        #expect(!HCDuoHomeLayoutPolicy.shouldCollapseForNarrowTransition(targetSize: CGSize(width: 951, height: 669)))
    }

    @Test("Computes presentation-layer glide deltas and ignores sub-epsilon or degenerate frames")
    func glideTransformDeltaCalculations() throws {
        // Full-width detail (951) -> Book right pane (475.5) on 951×669 Duo landscape.
        let detailFrom = CGRect(x: 0, y: 0, width: 951, height: 669)
        let detailTo = CGRect(x: 475.5, y: 0, width: 475.5, height: 669)
        let detailDelta = try #require(HCDuoHomeLayoutPolicy.glideTransformDelta(from: detailFrom, to: detailTo))
        #expect(abs(detailDelta.dx - (475.5 - 713.25)) < 0.01)
        #expect(abs(detailDelta.dy) < 0.01)
        #expect(abs(detailDelta.scaleX - 2.0) < 0.001)
        #expect(abs(detailDelta.scaleY - 1.0) < 0.001)

        // Overlay drawer (316) -> Book left pane (475.5).
        let drawerFrom = CGRect(x: 10, y: 10, width: 316, height: 649)
        let bookLeft = CGRect(x: 0, y: 0, width: 475.5, height: 669)
        let drawerDelta = try #require(HCDuoHomeLayoutPolicy.glideTransformDelta(from: drawerFrom, to: bookLeft))
        #expect(abs(drawerDelta.scaleX - (316 / 475.5)) < 0.001)

        // Identical or sub-epsilon frames return nil (no redundant animation).
        #expect(HCDuoHomeLayoutPolicy.glideTransformDelta(from: detailTo, to: detailTo) == nil)
        #expect(HCDuoHomeLayoutPolicy.glideTransformDelta(
            from: CGRect(x: 0, y: 0, width: 475.5, height: 669),
            to: CGRect(x: 0.2, y: 0.1, width: 475.6, height: 669)
        ) == nil)

        // Zero or non-finite frames return nil.
        #expect(HCDuoHomeLayoutPolicy.glideTransformDelta(from: .zero, to: detailTo) == nil)
        #expect(HCDuoHomeLayoutPolicy.glideTransformDelta(from: detailFrom, to: .zero) == nil)
        #expect(HCDuoHomeLayoutPolicy.glideTransformDelta(
            from: CGRect(x: CGFloat.nan, y: 0, width: 300, height: 669),
            to: detailTo
        ) == nil)
    }
}
