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
    @Test func watchRejectsStaleCrossAccountRevisionsAndForgedOptions() {
        let now = Date()
        let question = HCWatchQuestion(text: "选择？", options: ["A", "B"], multiSelect: false)
        let item = HCWatchItem(id: "item", revision: "r1", title: "任务", subtitle: "", kind: "pending", questions: [question], actions: [.answer])
        let snapshot = HCWatchSnapshot(identity: "login-A", updatedAt: now, items: [item])
        let good = HCWatchCommand(identity: "login-A", itemID: "item", revision: "r1", kind: .answer, answers: [["B"]], createdAt: now)
        #expect(good.validationError(snapshot: snapshot, now: now) == nil)
        #expect(good.answerText(questions: [question]) == "选择？：B")
        #expect(good.validationError(snapshot: snapshot, now: now.addingTimeInterval(91)) != nil)
        #expect(good.validationError(snapshot: HCWatchSnapshot(identity: "login-B", updatedAt: now, items: [item]), now: now) != nil)
        for (revision, kind, answers) in [("r2", HCWatchCommand.Kind.answer, [["A"]]), ("r1", .approve, []), ("r1", .answer, [["C"]]), ("r1", .answer, [["A", "B"]]), ("r1", .answer, [])] {
            #expect(HCWatchCommand(identity: "login-A", itemID: "item", revision: revision, kind: kind, answers: answers, createdAt: now).validationError(snapshot: snapshot, now: now) != nil)
        }
    }
    @Test func oversizedWatchQuestionsBecomeViewOnly() throws {
        let item = HCWatchItem(id: "a", revision: "r", title: "问题", subtitle: "", kind: "pending", questions: [HCWatchQuestion(text: String(repeating: "大", count: 5000), options: ["A"], multiSelect: false)], actions: [.answer])
        let snapshot = try HCWatchSnapshot(identity: "login", items: [item]).bounded(maximumBytes: 1000)
        #expect(snapshot.items.count == 1)
        #expect(snapshot.items[0].questions.isEmpty && snapshot.items[0].actions.isEmpty)
        #expect(try JSONEncoder().encode(snapshot).count <= 1000)
    }
    @Test func watchMultiSelectAndSnapshotContainNoCredentials() throws {
        let item = HCWatchItem(id: "s", revision: "r", title: "问", subtitle: "会话", kind: "pending", questions: [HCWatchQuestion(text: "工具", options: ["A", "B"], multiSelect: true)], actions: [.answer])
        let snapshot = HCWatchSnapshot(identity: "generation", items: [item])
        #expect(HCWatchCommand(identity: "generation", itemID: "s", revision: "r", kind: .answer, answers: [["B", "A"]]).validationError(snapshot: snapshot) == nil)
        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(HCWatchSnapshot.self, from: data) == snapshot)
        #expect(!String(decoding: data, as: UTF8.self).contains("token"))
    }
}
