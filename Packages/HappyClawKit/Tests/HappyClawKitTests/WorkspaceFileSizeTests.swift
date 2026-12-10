import Testing
@testable import HappyClawKit

struct WorkspaceFileSizeTests {
    @Test func parsesTotalFromContentRange() {
        #expect(HappyClawAPIClient.totalSize(fromContentRange: "bytes 0-0/1234") == 1234)
        #expect(HappyClawAPIClient.totalSize(fromContentRange: "bytes */99") == 99)
        #expect(HappyClawAPIClient.totalSize(fromContentRange: "bytes 0-0/*") == nil)
        #expect(HappyClawAPIClient.totalSize(fromContentRange: "garbage") == nil)
        #expect(HappyClawAPIClient.totalSize(fromContentRange: nil) == nil)
    }
}
