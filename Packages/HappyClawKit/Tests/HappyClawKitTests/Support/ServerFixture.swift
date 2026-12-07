import Foundation

/// Loads a server contract fixture from `Tests/HappyClawKitTests/Fixtures/server/`.
///
/// Fixtures are captured from the real server response shapes (see `Fixtures/server/README.md`)
/// and read straight from disk, so they never ship inside a bundle.
enum ServerFixture {
    /// `#filePath` here is this file, not the caller's.
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Support/
        .deletingLastPathComponent() // HappyClawKitTests/
        .appendingPathComponent("Fixtures/server", isDirectory: true)

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(name))
    }

    static func text(_ name: String) throws -> String {
        String(decoding: try data(name), as: UTF8.self)
    }
}
