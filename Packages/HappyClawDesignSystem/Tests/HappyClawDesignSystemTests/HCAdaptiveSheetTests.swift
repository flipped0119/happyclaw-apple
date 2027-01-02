import Testing
import HappyClawDesignSystem

@Suite("Adaptive sheet presentation lock")
struct HCAdaptiveSheetTests {
    @Test("An idle lock follows the current width without activating a channel", arguments: [true, false])
    func idle(wide: Bool) {
        let lock = HCAdaptivePresentationLock()
        #expect(lock.heldWide == nil)
        #expect(lock.resolvedIsWide(currentIsWide: wide) == wide)
        #expect(lock.activeChannel(isPresented: false, currentIsWide: wide) == .none)
        // SwiftUI may read the binding before the initial onChange synchronizes the lock.
        let expected: HCAdaptivePresentationChannel = wide ? .popover : .sheet
        #expect(lock.activeChannel(isPresented: true, currentIsWide: wide) == expected)
    }

    @Test("Repeated syncs and width changes preserve the opening channel", arguments: [true, false])
    func holdsChannel(wide: Bool) {
        var lock = HCAdaptivePresentationLock()
        let expected: HCAdaptivePresentationChannel = wide ? .popover : .sheet
        lock.sync(isPresented: true, currentIsWide: wide)
        #expect(lock.heldWide == wide)
        #expect(lock.activeChannel(isPresented: true, currentIsWide: !wide) == expected)

        for current in [wide, !wide, !wide, wide] {
            lock.sync(isPresented: true, currentIsWide: current)
            #expect(lock.heldWide == wide)
            #expect(lock.resolvedIsWide(currentIsWide: current) == wide)
            #expect(lock.activeChannel(isPresented: true, currentIsWide: current) == expected)
        }
    }

    @Test("Dismissal releases the lock and reopening samples the new width", arguments: [true, false])
    func reopen(wide: Bool) {
        var lock = HCAdaptivePresentationLock()
        lock.sync(isPresented: true, currentIsWide: wide)
        #expect(lock.activeChannel(isPresented: false, currentIsWide: wide) == .none)
        lock.sync(isPresented: false, currentIsWide: !wide)
        #expect(lock.heldWide == nil)
        #expect(lock.activeChannel(isPresented: false, currentIsWide: !wide) == .none)
        #expect(lock.resolvedIsWide(currentIsWide: !wide) == !wide)

        lock.sync(isPresented: true, currentIsWide: !wide)
        let expected: HCAdaptivePresentationChannel = wide ? .sheet : .popover
        #expect(lock.heldWide == !wide)
        #expect(lock.activeChannel(isPresented: true, currentIsWide: wide) == expected)
    }

    @Test("Compact-height windows release popover preference to sheet while Duo vertical-toolbar displays keep top-anchored popovers")
    func shortWindowReleasesPopoverToSheet() {
        #expect(HCAdaptivePresentationLock.effectivePrefersPopover(prefersPopover: true, isCompactHeight: false, hasVerticalToolbar: false))
        #expect(!HCAdaptivePresentationLock.effectivePrefersPopover(prefersPopover: true, isCompactHeight: true, hasVerticalToolbar: false))
        #expect(HCAdaptivePresentationLock.effectivePrefersPopover(prefersPopover: true, isCompactHeight: false, hasVerticalToolbar: true))
        #expect(!HCAdaptivePresentationLock.effectivePrefersPopover(prefersPopover: true, isCompactHeight: true, hasVerticalToolbar: true))
        #expect(!HCAdaptivePresentationLock.effectivePrefersPopover(prefersPopover: false, isCompactHeight: false, hasVerticalToolbar: false))
    }
}
