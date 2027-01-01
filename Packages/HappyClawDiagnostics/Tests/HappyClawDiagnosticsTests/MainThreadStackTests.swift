import Foundation
import Testing
import HappyClawKit
@testable import HappyClawDiagnostics

@Suite("Main-thread stack sampling & hang report export")
struct MainThreadStackTests {
    private let ms: UInt64 = 1_000_000

    /// A thread parked in a known function: the sample must hold its frames and resume it.
    @Test("Sampling a blocked thread returns its frames and leaves it running")
    func samplesBlockedThread() throws {
        let parked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let port = LockedPort()
        let thread = Thread {
            port.set(mach_thread_self())
            parked.signal()
            release.wait()
            finished.signal()
        }
        thread.start()
        parked.wait()
        let target = try #require(port.value)

        let buffer = UnsafeMutablePointer<UInt64>.allocate(capacity: 64)
        defer { buffer.deallocate() }
        let addresses = HCMainThreadStack.sample(target, buffer: buffer, capacity: 64)
        #expect(addresses.count >= 2)
        let located = HCMainThreadStack.locate(addresses)
        #expect(located.count == addresses.count)
        #expect(located.contains { $0.image != "?" })
        #expect(located.allSatisfy { !$0.line.isEmpty })

        // The thread was resumed: it can still finish (generous budget avoids flakes on loaded CI hosts).
        release.signal()
        #expect(finished.wait(timeout: .now() + 15) == .success)
    }

    @Test("A capacity of zero captures nothing")
    func zeroCapacity() {
        let buffer = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        defer { buffer.deallocate() }
        #expect(HCMainThreadStack.capture(mach_thread_self(), buffer: buffer, capacity: 0) == 0)
    }

    @Test("Sampling the calling thread returns nothing instead of suspending it forever")
    func samplingSelfIsRefused() {
        let buffer = UnsafeMutablePointer<UInt64>.allocate(capacity: 8)
        defer { buffer.deallocate() }
        #expect(HCMainThreadStack.sample(pthread_mach_thread_np(pthread_self()), buffer: buffer, capacity: 8).isEmpty)
        // The warm-up runs the capture path on the calling thread without suspending it.
        HCMainThreadStack.warmUp(buffer: buffer, capacity: 8)
    }

    /// Build 229's launch hang came with no stack: the port was read from a block queued on the
    /// main queue, behind the very work that hung.
    @MainActor
    @Test("Started on the main thread, the watchdog knows the main thread at once")
    func startOnMainReadsPortSynchronously() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let watchdog = HCHangWatchdog(store: HCPerformanceReportStore(directory: dir))
        watchdog.start()
        defer { watchdog.stop() }
        #expect(watchdog.mainThreadPortForTesting == pthread_mach_thread_np(pthread_self()))
    }

    @Test("Hang reports carry the stack, export it as text, and survive a reload")
    func reportCarriesStack() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HCPerformanceReportStore(directory: dir)
        let hang = HCHangDetector.Hang(durationNanos: 420 * ms, snapshot: nil)
        let report = HCHangWatchdog.report(for: hang, stack: ["HappyClaw +0x1f00 ChatCollectionListCoordinator.apply", "UIKitCore +0x200"])
        store.append(report)
        store.flush()
        let reloaded = HCPerformanceReportStore(directory: dir).load()
        #expect(reloaded.first?.mainThreadStack?.count == 2)
        let text = store.exportText(header: ["App 1.0 (229)"])
        #expect(text.hasPrefix("App 1.0 (229)"))
        #expect(text.contains("主线程调用栈："))
        #expect(text.contains("0 HappyClaw +0x1f00 ChatCollectionListCoordinator.apply"))
        let file = try store.writeExportFile()
        #expect(try String(contentsOf: file, encoding: .utf8).contains("420ms"))
    }

    @Test("A MetricKit diagnostic delivered twice is kept once")
    func appendIfNewDeduplicates() {
        let store = HCPerformanceReportStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let json = Data(#"{"callStackTree":{"callStacks":[]}}"#.utf8)
        let id = HCCrashDiagnosticsCenter.digestID(json)
        #expect(id == HCCrashDiagnosticsCenter.digestID(json))
        #expect(id != HCCrashDiagnosticsCenter.digestID(Data("{}".utf8)))
        let report = HCPerformanceReport(id: id, source: .metricKitHang, durationMs: 800, appVersion: "1", osVersion: "27", summary: "MetricKit 卡顿 800ms")
        #expect(store.appendIfNew(report))
        #expect(!store.appendIfNew(report))
        #expect(store.load().count == 1)
    }
}

private final class LockedPort: @unchecked Sendable {
    private let lock = NSLock()
    private var port: thread_act_t?
    func set(_ value: thread_act_t) { lock.withLock { port = value } }
    var value: thread_act_t? { lock.withLock { port } }
}
