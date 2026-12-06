import Foundation

public struct WorkspaceTextContent: Codable, Sendable, Equatable {
    public let content: String
    public let size: Int
    public init(content: String, size: Int) { self.content = content; self.size = size }
}
public struct GitReviewFile: Codable, Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let path: String
    public let orig_path: String?
    public let status: String
    public let additions: Int?
    public let deletions: Int?
    public let binary: Bool
    public init(path: String, orig_path: String? = nil, status: String = "modified", additions: Int? = nil, deletions: Int? = nil, binary: Bool = false) {
        self.path = path; self.orig_path = orig_path; self.status = status
        self.additions = additions; self.deletions = deletions; self.binary = binary
    }
}
public struct GitReviewStatus: Codable, Sendable, Equatable {
    public let state: String
    public let message: String?
    public let error: String?
    public let branch: String?
    public let files: [GitReviewFile]?
    public let total_files: Int?
    public let truncated: Bool?
    public init(state: String = "ok", message: String? = nil, error: String? = nil, branch: String? = nil, files: [GitReviewFile]? = nil, total_files: Int? = nil, truncated: Bool? = nil) {
        self.state = state; self.message = message; self.error = error; self.branch = branch
        self.files = files; self.total_files = total_files; self.truncated = truncated
    }
}
public struct GitReviewDiff: Codable, Sendable, Equatable {
    public let state: String
    public let message: String?
    public let error: String?
    public let diff: String?
    public let binary: Bool?
    public let truncated: Bool?
    public init(state: String = "ok", message: String? = nil, error: String? = nil, diff: String? = nil, binary: Bool? = nil, truncated: Bool? = nil) {
        self.state = state; self.message = message; self.error = error
        self.diff = diff; self.binary = binary; self.truncated = truncated
    }
}
