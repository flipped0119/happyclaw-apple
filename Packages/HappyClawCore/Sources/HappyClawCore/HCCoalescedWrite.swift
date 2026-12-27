import Foundation

/// Coalesces main-thread persistence triggered at input rate (keystrokes, scroll stops): the
/// latest `schedule` wins and runs once after `delay` of quiet; `flush` runs it now
/// (backgrounding). See RFC-0003 P0-2 / P1-2.
@MainActor
public final class HCCoalescedWrite {
    private let delay: Duration
    private var pending: (@MainActor () -> Void)?
    private var task: Task<Void, Never>?

    public init(delay: Duration) {
        self.delay = delay
    }

    public var hasPending: Bool { pending != nil }

    public func schedule(_ write: @escaping @MainActor () -> Void) {
        pending = write
        task?.cancel()
        let delay = delay
        task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    public func flush() {
        task?.cancel()
        task = nil
        guard let write = pending else { return }
        pending = nil
        write()
    }

    public static func flush(_ writes: HCCoalescedWrite...) {
        for write in writes { write.flush() }
    }

    public func cancel() {
        task?.cancel()
        task = nil
        pending = nil
    }
}
