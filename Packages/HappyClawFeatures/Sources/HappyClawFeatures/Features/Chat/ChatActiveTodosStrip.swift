import SwiftUI
import HappyClawKit

/// The "任务进度" disclosure above the message list.
///
/// `SceneSession.activeTodos` reads the active session's stream reducer, which changes on every
/// streamed batch. Read in `ChatFeatureView`'s body it re-ran the whole chat page per batch:
/// list model, snapshot diff and every visible row's reconfiguration check, 20 times a second
/// while a reply streamed. Only this leaf re-runs now.
struct ChatActiveTodosStrip: View {
    @Environment(SceneSession.self) private var scene
    @Binding var isExpanded: Bool

    var body: some View {
        let todos = scene.activeTodos
        if !todos.isEmpty {
            let completed = todos.filter { $0.status == "completed" }.count
            DisclosureGroup(isExpanded: $isExpanded) {
                ForEach(todos) { todo in
                    Label(todo.content, systemImage: Self.icon(for: todo.status))
                        .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                }
            } label: {
                HStack {
                    Text("任务进度 \(completed)/\(todos.count)")
                    ProgressView(value: Double(completed), total: Double(todos.count)).frame(width: 80)
                }.font(.caption)
            }.padding(12)
        }
    }

    static func icon(for status: String) -> String {
        switch status {
        case "completed": "checkmark.circle.fill"
        case "in_progress": "clock"
        default: "circle"
        }
    }
}
