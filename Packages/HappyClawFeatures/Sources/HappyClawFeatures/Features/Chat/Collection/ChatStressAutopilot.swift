#if DEBUG && canImport(UIKit)
import Foundation
import HappyClawKit
import UIKit

/// Debug-only scripted reader for freeze hunting (`--demo-autoscroll[=cycles]`, with `--demo`).
///
/// Flings the iOS collection-view chat list up and down the way a reader does (drag began →
/// animated offset change → drag ended), jumps to the top every third cycle so older pages load,
/// returns to the bottom, and every fifth cycle (`--demo-autoswitch`) opens another session of the
/// workspace. No accessibility queries are involved, so the measured main-thread work is the
/// app's own (an attached UI test turns on accessibility, which rebuilds and re-reads every row).
@MainActor
final class ChatStressAutopilot {
    static let shared = ChatStressAutopilot()

    /// The list currently on screen; the coordinator registers it on attach.
    weak var collectionView: ChatMessageCollectionView?
    private var task: Task<Void, Never>?

    static var requestedCycles: Int? {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--demo") else { return nil }
        if let raw = arguments.last(where: { $0.hasPrefix("--demo-autoscroll=") }) {
            return Int(raw.dropFirst("--demo-autoscroll=".count)).map { min(max(1, $0), 500) }
        }
        return arguments.contains("--demo-autoscroll") ? 12 : nil
    }

    static var switchesSessions: Bool { ProcessInfo.processInfo.arguments.contains("--demo-autoswitch") }

    /// `--demo-autosweep[=passes]`: instead of animated flings, step the offset by most of a
    /// screen every frame-ish, top to bottom and back, so every row is laid out on the way (an
    /// animated fling hands the offset to UIKit, which a following list can win back).
    static var requestedSweeps: Int? {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--demo") else { return nil }
        if let raw = arguments.last(where: { $0.hasPrefix("--demo-autosweep=") }) {
            return Int(raw.dropFirst("--demo-autosweep=".count)).map { min(max(1, $0), 100) }
        }
        return arguments.contains("--demo-autosweep") ? 3 : nil
    }

    func startIfRequested(scene: SceneSession) {
        if task == nil, let sweeps = Self.requestedSweeps {
            task = Task { [weak self] in
                // Long enough for a profiler to attach after launch.
                try? await Task.sleep(for: .seconds(10))
                for pass in 0..<sweeps {
                    guard let self, !Task.isCancelled else { return }
                    HCPerf.mark("autopilot.sweep", "\(pass)")
                    await self.sweep(up: true)
                    await self.sweep(up: false)
                }
                HCPerf.mark("autopilot.done", "sweep")
                NSLog("autopilot.done sweep")
            }
            return
        }
        guard task == nil, let cycles = Self.requestedCycles else { return }
        let switches = Self.switchesSessions
        task = Task { [weak self, weak scene] in
            try? await Task.sleep(for: .seconds(4))
            for cycle in 0..<cycles {
                guard let self, !Task.isCancelled else { return }
                HCPerf.mark("autopilot.cycle", "\(cycle)")
                await self.flings(up: true)
                if cycle % 3 == 0 { await self.checkReaderRowDrift() }
                if cycle % 3 == 2 { await self.jumpToTop() }
                await self.flings(up: false)
                if cycle % 2 == 1 { await self.jumpToBottom() }
                if switches, cycle % 5 == 4, let scene { await Self.switchSession(in: scene, cycle: cycle) }
            }
            HCPerf.mark("autopilot.done", "\(cycles)")
        }
    }

    private func flings(up: Bool) async {
        for _ in 0..<6 {
            guard let view = collectionView, view.window != nil else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            let page = max(200, view.bounds.height) * 2.5
            let geometry = view.geometry
            let target = up
                ? max(-geometry.insetTop, view.contentOffset.y - page)
                : min(geometry.maxOffsetY, view.contentOffset.y + page)
            drag(view) { $0.setContentOffsetY(target, animated: true) }
            try? await Task.sleep(for: .milliseconds(380))
        }
    }

    /// Steps the offset 0.7 screens every 40 ms until the list's end, laying out what it passes.
    /// The whole sweep is one drag: ending a drag after each step re-latched the bottom follow
    /// (the bucket it read was still the one from before the step) and the list snapped back.
    private func sweep(up: Bool) async {
        guard let first = collectionView, first.window != nil else { return }
        first.delegate?.scrollViewWillBeginDragging?(first)
        var steps = 0
        while steps < 400, let view = collectionView, view.window != nil {
            let geometry = view.geometry
            let step = max(200, view.bounds.height) * 0.7
            let target = up
                ? max(geometry.minOffsetY, view.contentOffset.y - step)
                : min(geometry.maxOffsetY, view.contentOffset.y + step)
            if geometry.isAt(target) { break }
            view.setContentOffsetY(target, animated: false)
            view.layoutNow()
            steps += 1
            try? await Task.sleep(for: .milliseconds(40))
        }
        if let view = collectionView { view.delegate?.scrollViewDidEndDragging?(view, willDecelerate: false) }
        NSLog("autopilot.sweep %@ steps=%ld", up ? "up" : "down", steps)
        try? await Task.sleep(for: .milliseconds(500))
    }

    /// Scrolls up in small steps through rows that still have their estimated height and checks
    /// that the reader's row moves exactly by each step (`ChatCollectionReaderHold`): rows above it
    /// that self-size must not shift it. Logs the worst drift (`log show --predicate
    /// 'eventMessage CONTAINS "autopilot.drift"'`); more than 1 pt is a regression.
    private func checkReaderRowDrift() async {
        guard let view = collectionView, view.window != nil else { return }
        var worst: CGFloat = 0
        var steps = 0
        for _ in 0..<12 {
            guard let anchor = view.currentAnchor(), view.contentOffset.y > view.geometry.minOffsetY + 100 else { break }
            let screenY = anchor.minY - view.contentOffset.y
            let step: CGFloat = 90
            drag(view) { $0.setContentOffsetY($0.contentOffset.y - step, animated: false) }
            view.layoutNow()
            guard let minY = view.frame(of: anchor.id)?.minY else { continue }
            worst = max(worst, abs((minY - view.contentOffset.y) - (screenY + step)))
            steps += 1
            try? await Task.sleep(for: .milliseconds(60))
        }
        HCPerf.mark("autopilot.drift", "max=\(Int(worst.rounded()))pt steps=\(steps)")
        NSLog("autopilot.drift max=%.1fpt steps=%ld", Double(worst), steps)
    }

    private func jumpToTop() async {
        guard let view = collectionView else { return }
        drag(view) { $0.setContentOffsetY(-$0.geometry.insetTop, animated: false) }
        try? await Task.sleep(for: .seconds(1.5))
    }

    private func jumpToBottom() async {
        guard let view = collectionView else { return }
        drag(view) { $0.setContentOffsetY($0.geometry.maxOffsetY, animated: false) }
        try? await Task.sleep(for: .seconds(1))
    }

    /// Reports the movement as the reader's own, so the scroll controller stops following the bottom.
    private func drag(_ view: ChatMessageCollectionView, _ move: (ChatMessageCollectionView) -> Void) {
        view.delegate?.scrollViewWillBeginDragging?(view)
        move(view)
        view.delegate?.scrollViewDidEndDragging?(view, willDecelerate: false)
    }

    private static func switchSession(in scene: SceneSession, cycle: Int) async {
        guard let workspace = scene.selectedWorkspaceJid,
              let sessions = scene.store.sessionsByWorkspace[workspace], sessions.count > 2 else { return }
        let target = sessions[(cycle / 5 + 1) % 3]
        HCPerf.mark("autopilot.switch", private: target.id)
        await scene.selectSession(workspaceJid: workspace, sessionId: target.id)
        try? await Task.sleep(for: .seconds(3))
    }
}
#endif
