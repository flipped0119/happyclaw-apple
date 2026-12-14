import Foundation

/// The only way tests open a `UserDefaults` suite (enforced by `ci/check_engineering_guards.sh`).
///
/// `UserDefaults(suiteName:)` writes `~/Library/Preferences/<suite>.plist`, and cfprefsd keeps
/// writing that file after the test removed the domain, even after the test process exited. With
/// a UUID in every suite name each run added hundreds of files, until cfprefsd stopped writing.
///
/// Every suite opened here is marked done and its plist deleted when the test process exits; on
/// macOS a detached `rm` deletes them again 10 s and 60 s after the exit, once cfprefsd's late
/// writes have landed. The next run's first call sweeps whatever a crash or a slow flush still left: UUID-named
/// plists that carry the done marker, or are empty and older than ten minutes.
///
/// Opening the same name twice returns the same domain, so "relaunch" tests keep working.
enum TestDefaults {
    static func suite(named name: String) -> UserDefaults? {
        registry.register(name)
        return UserDefaults(suiteName: name)
    }

    private static let doneKey = "io.happyclaw.tests.defaults-done"
    private static let registry = Registry()

    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var names: Set<String> = []
        private var installed = false

        func register(_ name: String) {
            lock.lock()
            names.insert(name)
            let first = !installed
            installed = true
            lock.unlock()
            if first {
                TestDefaults.sweepAbandonedPlists()
                atexit { TestDefaults.registry.removeAll() }
            }
        }

        func removeAll() {
            lock.lock()
            let all = names
            names.removeAll()
            lock.unlock()
            TestDefaults.remove(all)
        }
    }

    private static var preferencesDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Preferences", isDirectory: true)
    }

    private static func remove(_ names: Set<String>) {
        guard !names.isEmpty else { return }
        let files = names.map { "\($0).plist" }
        for name in names {
            UserDefaults(suiteName: name)?.set(true, forKey: doneKey)
            CFPreferencesAppSynchronize(name as CFString)
        }
        for file in files {
            try? FileManager.default.removeItem(at: preferencesDirectory.appendingPathComponent(file))
        }
        #if os(macOS)
        // cfprefsd writes these domains back 2-4 s after this process exits, under load later still;
        // delete them 10 s and again 60 s after that.
        let rm = Process()
        rm.executableURL = URL(fileURLWithPath: "/bin/sh")
        rm.arguments = ["-c", "cd \"$0\" || exit; for wait in 10 50; do sleep $wait; rm -f -- \"$@\"; done", preferencesDirectory.path] + files
        rm.standardOutput = FileHandle.nullDevice
        rm.standardError = FileHandle.nullDevice
        try? rm.run()
        #endif
    }

    private static func sweepAbandonedPlists() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: preferencesDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-600)
        let uuidSuffix = #/[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\.plist$/#
        for file in files where file.lastPathComponent.contains(uuidSuffix) {
            guard let contents = NSDictionary(contentsOf: file) else { continue }
            let done = contents[doneKey] != nil
            let staleEmpty = contents.count == 0
                && ((try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    .map { $0 < cutoff } ?? false)
            if done || staleEmpty { try? fm.removeItem(at: file) }
        }
    }
}
