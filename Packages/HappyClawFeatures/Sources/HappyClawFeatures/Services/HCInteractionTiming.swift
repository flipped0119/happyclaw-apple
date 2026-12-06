import Foundation
import OSLog
import QuartzCore

/// 交互耗时打点：从点击到目标界面首帧。
///
/// - Instruments：`os_signpost` 区间，子系统 `io.happyclaw.interaction`，类别 `PointsOfInterest`。
/// - 日志：每次结束写一条 notice，便于在模拟器上用
///   `log show --predicate 'subsystem == "io.happyclaw.interaction"'` 汇总。
@MainActor
enum HCInteractionTiming {
    enum Interaction: String {
        case inspectorOpen = "inspector_open"
    }

    private static let subsystem = "io.happyclaw.interaction"
    private static let signposter = OSSignposter(subsystem: subsystem, category: .pointsOfInterest)
    private static let logger = Logger(subsystem: subsystem, category: "timing")
    private static var pending: [Interaction: (start: CFTimeInterval, state: OSSignpostIntervalState)] = [:]

    static func begin(_ interaction: Interaction) {
        let state = signposter.beginInterval("interaction", id: signposter.makeSignpostID(), "\(interaction.rawValue, privacy: .public)")
        pending[interaction] = (CACurrentMediaTime(), state)
    }

    /// 在目标视图 `onAppear` 里调用：等到下一次主线程循环（即首帧提交之后）再结束计时。
    static func endAfterFirstFrame(_ interaction: Interaction) {
        guard pending[interaction] != nil else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { end(interaction) }
        }
    }

    static func end(_ interaction: Interaction) {
        guard let entry = pending.removeValue(forKey: interaction) else { return }
        signposter.endInterval("interaction", entry.state)
        let elapsedMs = (CACurrentMediaTime() - entry.start) * 1000
        logger.notice("\(interaction.rawValue, privacy: .public) ms=\(elapsedMs, format: .fixed(precision: 1), privacy: .public)")
    }
}
