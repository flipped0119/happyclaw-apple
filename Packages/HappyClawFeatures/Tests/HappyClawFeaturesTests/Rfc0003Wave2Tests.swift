import Testing
@testable import HappyClawFeatures

@Suite("RFC-0003 wave 2: diff runs")
struct Rfc0003Wave2DiffRunTests {
    @Test("Adjacent lines of the same kind merge into one run")
    func mergesRuns() {
        let runs = HCDiffRun.runs(in: "@@ -1 +1 @@\n a\n b\n-x\n-y\n+z")
        #expect(runs.map(\.kind) == [.hunk, .context, .removed, .added])
        #expect(runs[1].text == " a\n b")
        #expect(runs[2].text == "-x\n-y")
    }

    @Test("File headers are context, not additions or removals")
    func fileHeaders() {
        #expect(HCDiffRun.kind(of: "+++ b/f") == .context)
        #expect(HCDiffRun.kind(of: "--- a/f") == .context)
        #expect(HCDiffRun.kind(of: "+new") == .added)
        #expect(HCDiffRun.kind(of: "-old") == .removed)
    }

    @Test("Empty lines keep their height")
    func emptyLines() {
        let runs = HCDiffRun.runs(in: "a\n\nb")
        #expect(runs.count == 1)
        #expect(runs[0].text == "a\n \nb")
    }
}
