import SwiftUI
import HappyClawCore
import HappyClawKit

struct PermissionNotice: View {
    var text = "当前账号只有查看权限"
    var body: some View { Label(text, systemImage: "lock").font(.caption).foregroundStyle(.secondary) }
}
