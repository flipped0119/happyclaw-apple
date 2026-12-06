import Foundation
import HappyClawKit

public struct SecretEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var key: String
    public var value: String
    public init(key: String = "", value: String = "") { id = UUID(); self.key = key; self.value = value }
}
public enum ManagementLogic {
    public static func secretValues(_ entries: [SecretEntry], environment: Bool = false) throws -> [String: String] {
        var result: [String: String] = [:]
        for entry in entries {
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { throw ValidationError("键名不能为空") }
            if environment && key.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) == nil { throw ValidationError("环境变量键名格式无效：\(key)") }
            guard result[key] == nil else { throw ValidationError("键名重复：\(key)") }
            result[key] = entry.value
        }
        return result
    }
    public struct ValidationError: LocalizedError, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }
}
