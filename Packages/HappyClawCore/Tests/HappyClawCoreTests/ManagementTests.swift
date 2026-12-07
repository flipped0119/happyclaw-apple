import Foundation
import Testing
import HappyClawKit
@testable import HappyClawCore

struct ManagementTests {
    @Test func secretsRejectDuplicateAndInvalidEnvironmentKeys() throws {
        #expect(throws: ManagementLogic.ValidationError.self) { try ManagementLogic.secretValues([.init(key: "TOKEN"), .init(key: " TOKEN ")]) }
        #expect(throws: ManagementLogic.ValidationError.self) { try ManagementLogic.secretValues([.init(key: "BAD-KEY")], environment: true) }
        #expect(try ManagementLogic.secretValues([.init(key: " API_KEY ", value: " leading and trailing ")], environment: true) == ["API_KEY": " leading and trailing "])
    }
}
