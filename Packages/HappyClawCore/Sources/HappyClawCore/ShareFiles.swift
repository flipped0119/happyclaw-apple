import Foundation

/// Files outlive the originating sheet because the OS may read them after dismissal.
public enum ShareFiles {
    public static func write(_ data: Data, name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HappyClawShare/\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent((name as NSString).lastPathComponent)
        try data.write(to: file, options: .atomic)
        return file
    }

    public static func cleanExpired() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HappyClawShare", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) {
            if let date = try url.resourceValues(forKeys: [.creationDateKey]).creationDate, date < cutoff {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}
