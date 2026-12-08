import Foundation

/// Loads a server contract fixture from `Tests/HappyClawKitTests/Fixtures/server/`.
///
/// Fixtures are captured from the real server response shapes (see `Fixtures/server/README.md`)
/// and read straight from disk, so they never ship inside a bundle.
enum ServerFixture {
    /// `#filePath` here is this file, not the caller's.
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Support/
        .deletingLastPathComponent() // HappyClawKitTests/
        .appendingPathComponent("Fixtures/server", isDirectory: true)

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(name))
    }

    /// Loads a JSON fixture with the top-level `_source` provenance metadata stripped so HTTP
    /// stubs feed the exact wire payload without leaking fixture metadata into production parsers.
    static func payloadData(_ name: String) throws -> Data {
        let raw = try data(name)
        guard var object = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return raw
        }
        object.removeValue(forKey: "_source")
        return try JSONSerialization.data(withJSONObject: object)
    }

    static func text(_ name: String) throws -> String {
        String(decoding: try data(name), as: UTF8.self)
    }

    static func allFixtureRelativePaths() throws -> [String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let basePath = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        var paths: [String] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "json" else { continue }
            let full = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard full.hasPrefix(basePath) else { continue }
            let rel = String(full.dropFirst(basePath.count))
            if rel == "manifest.json" { continue }
            paths.append(rel)
        }
        return paths.sorted()
    }
}
