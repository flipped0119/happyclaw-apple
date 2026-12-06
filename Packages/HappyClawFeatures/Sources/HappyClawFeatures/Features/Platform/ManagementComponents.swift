import SwiftUI
import HappyClawCore
import HappyClawKit

struct ManagementError: View {
    @Environment(AppStore.self) private var store
    var key: String = "management"
    var body: some View {
        if let error = store.domainErrors[key] { Text(error).foregroundStyle(.red).accessibilityLabel("操作失败：" + error) }
        if store.workflowBusyKeys.contains(key) { ProgressView("正在处理…") }
    }
}
struct SecretEntriesEditor: View {
    @Binding var entries: [SecretEntry]
    let title: String
    var body: some View {
        Section(title) {
            ForEach($entries) { $entry in
                VStack {
                    TextField("键名", text: $entry.key).autocorrectionDisabled()
                    SecureField("敏感值", text: $entry.value).autocorrectionDisabled()
                    Button("移除 \(entry.key.isEmpty ? "此字段" : entry.key)", role: .destructive) { entries.removeAll { $0.id == entry.id } }.frame(minHeight: 44)
                }
            }
            Button("添加\(title)字段") { entries.append(SecretEntry()) }.frame(minHeight: 44)
        }
    }
}
struct PermissionNotice: View {
    var text = "当前账号只有查看权限"
    var body: some View { Label(text, systemImage: "lock").font(.caption).foregroundStyle(.secondary) }
}
