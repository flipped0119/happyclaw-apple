import Foundation
import Testing
@testable import HappyClawDesignSystem

@Suite("PersonaAdaptedComponents")
struct PersonaAdaptedTests {
    @Test("HCApprovalAnswers formats single, multiple, and free-text responses accurately")
    func approvalAnswersFormatting() {
        let q1 = HCApprovalQuestion(
            prompt: "选择部署目标",
            kind: .single,
            choices: [
                .init("TestFlight", detail: "自动构建上传", tag: "推荐"),
                .init("本地真机"),
            ]
        )
        let q2 = HCApprovalQuestion(
            prompt: "启用的能力",
            kind: .multiple,
            choices: [.init("iCloud"), .init("APNs"), .init("Passkey")]
        )

        var answers = HCApprovalAnswers()
        answers.toggle(0, in: 0, kind: .single)
        answers.toggle(0, in: 1, kind: .multiple)
        answers.toggle(2, in: 1, kind: .multiple)
        answers.custom[1] = "灵动岛"

        #expect(answers.hasAnswer(for: 0))
        #expect(answers.hasAnswer(for: 1))
        let formatted = answers.formattedResponse(for: [q1, q2])
        #expect(formatted.contains("选择部署目标：TestFlight"))
        #expect(formatted.contains("启用的能力：iCloud、Passkey、灵动岛"))
    }

    @Test("HCConfirmationQueue serializes concurrent confirmations in strict FIFO order")
    @MainActor
    func confirmationQueueFIFO() async {
        let queue = HCConfirmationQueue()

        let firstTask = Task {
            await queue.ask(title: "删除工作区", message: "确认删除？", isDestructive: true)
        }
        await Task.yield()
        let secondTask = Task {
            await queue.ask(title: "退出登录", message: "确认退出？", isDestructive: true)
        }
        await Task.yield()

        #expect(queue.current?.title == "删除工作区")
        #expect(queue.queuedCount == 1)

        if let firstId = queue.current?.id {
            queue.answer(firstId, allow: true)
        }
        let firstResult = await firstTask.value
        #expect(firstResult == true)

        #expect(queue.current?.title == "退出登录")
        #expect(queue.queuedCount == 0)

        if let secondId = queue.current?.id {
            queue.answer(secondId, allow: false)
        }
        let secondResult = await secondTask.value
        #expect(secondResult == false)
        #expect(queue.current == nil)
    }
}
