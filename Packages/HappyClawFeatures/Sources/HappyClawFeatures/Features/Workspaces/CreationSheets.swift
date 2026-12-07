import SwiftUI
import HappyClawDesignSystem
import HappyClawKit

struct SessionCreationSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    let workspaceJid: String
    @State private var name = ""
    @State private var selectedModel = ""
    @State private var worktree = false
    private var workspace: WorkspaceGroup? { store.workspaces.first { $0.jid == workspaceJid } }
    private var models: [ModelOptionItem] { store.modelOptionsByWorkspace[workspaceJid] ?? [] }
    var body: some View {
        NavigationStack {
            Form {
                if let error = store.chatError { Text(error).foregroundStyle(.red) }
                DomainLoadErrorRow(keys: ["sessionModels"])
                VStack(alignment: .leading, spacing: 4) {
                    TextField("会话名称（可选，最多 40 字）", text: $name)
                        .accessibilityHint("最多 \(SessionNameLimit.maxLength) 字")
                    if let message = SessionNameLimit.overLimitMessage(for: name) {
                        Text(message).font(.caption).foregroundStyle(palette.danger)
                    } else if !name.isEmpty {
                        Text(SessionNameLimit.counter(for: name)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Picker("模型", selection: $selectedModel) {
                    Text("跟随默认模型").tag("")
                    ForEach(models.filter { $0.usable && !$0.needsReauth }) { Text($0.displayName).tag($0.id) }
                }
                if workspace?.executionMode == "host", store.currentUser?.role == "admin" {
                    Toggle("创建独立 worktree", isOn: $worktree)
                    Text("适用于宿主机 Git 工作区；后端会检查仓库条件。").font(.caption).foregroundStyle(.secondary)
                }
            }.disabled(store.isCreatingSession)
            .navigationTitle("新建会话")
            .toolbar {
                HCSheetClose { dismiss() }
                HCSheetConfirm(store.isCreatingSession ? "创建中…" : "创建", disabled: store.isCreatingSession || SessionNameLimit.overLimitMessage(for: name) != nil) {
                    let model = models.first { $0.id == selectedModel }
                    let preparedDraft = store.selectedSessionId == nil ? store.composerText : nil
                    let generation = store.loginGeneration
                    Task {
                        if await store.createSession(in: workspaceJid, name: name, model: model, worktree: worktree) != nil,
                           store.isCurrentGeneration(generation) {
                            if let preparedDraft { store.composerText = preparedDraft }
                            dismiss()
                        }
                    }
                }
            }
            .task(id: workspaceJid) { await store.loadSessionCreationModels(workspaceJid: workspaceJid) }
        }
    }
}

struct WorkspaceCreationSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var folder = ""
    @State private var mode = "container"
    @State private var workMode = "single"
    @State private var customCwd = ""
    @State private var profileId = ""
    @State private var creating = false
    @State private var mountListing: HostDirectoryListing?
    @State private var selectedHostPath = ""
    @State private var containerPath = ""
    @State private var readonly = true
    @State private var showHostBrowser = false
    @State private var showHostCwdBrowser = false
    var body: some View {
        NavigationStack {
            Form {
                if let error = store.chatError { Text(error).foregroundStyle(.red) }
                DomainLoadErrorRow(keys: ["workspaceAction", "agents", "hostMounts"])
                Section("基本信息") {
                    TextField("工作区名称（如：产品研发）", text: $name)
                    TextField("目录标识（可选，留空自动生成）", text: $folder)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                }
                Section("运行模式与工作方式") {
                    Picker("执行环境", selection: $mode) {
                        Text("Container 隔离容器").tag("container")
                        if store.currentUser?.role == "admin" { Text("Host 宿主机").tag("host") }
                    }.pickerStyle(.segmented)

                    Picker("工作方式", selection: $workMode) {
                        Text("单任务").tag("single")
                        Text("多任务（后台派发）").tag("multi")
                    }.pickerStyle(.segmented)
                }
                Section("高级选项") {
                    Picker("绑定智能体档案", selection: $profileId) {
                        Text("默认档案").tag("")
                        ForEach(store.agentProfiles) { Text($0.name).tag($0.id) }
                    }
                    if mode == "host", store.currentUser?.role == "admin" {
                        Button {
                            showHostCwdBrowser = true
                        } label: {
                            HStack {
                                Label("宿主机工作目录", systemImage: "folder.badge.gearshape")
                                Spacer()
                                Text(customCwd.isEmpty ? "默认工作区目录" : customCwd)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        .frame(minHeight: 44)
                        if !customCwd.isEmpty {
                            Button("恢复默认目录", role: .destructive) { customCwd = "" }.frame(minHeight: 44)
                        }
                    }
                    if mode == "container", store.canBrowseHostMounts, mountListing?.mountingEnabled == true {
                        Button("选择宿主目录", systemImage: "folder.badge.plus") { showHostBrowser = true }.frame(minHeight: 44)
                        if !selectedHostPath.isEmpty {
                            Text(selectedHostPath).font(.caption).textSelection(.enabled)
                            TextField("容器内目录（如 data）", text: $containerPath)
                            Toggle("只读挂载", isOn: $readonly)
                            Button("移除挂载", role: .destructive) { selectedHostPath = "" }.frame(minHeight: 44)
                        }
                    }
                }
            }.hcGroupedFormStyle().disabled(creating)
            .navigationTitle("新建工作区")
            .toolbar {
                HCSheetClose { dismiss() }
                HCSheetConfirm(creating ? "创建中…" : "创建", disabled: creating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (mode == "container" && !selectedHostPath.isEmpty && containerPath.trimmingCharacters(in: .whitespaces).isEmpty)) {
                    let mounts = mode == "container" && !selectedHostPath.isEmpty ? [HostMount(hostPath: selectedHostPath, containerPath: containerPath, readonly: readonly)] : []
                    let selectedCwd = mode == "host" && !customCwd.isEmpty ? customCwd : nil
                    creating = true
                    let generation = store.loginGeneration
                    Task {
                        defer { creating = false }
                        let success = await store.createWorkspace(
                            name: name,
                            folder: folder,
                            executionMode: mode,
                            agentProfileId: profileId.isEmpty ? nil : profileId,
                            customCwd: selectedCwd,
                            workMode: workMode,
                            additionalMounts: mounts
                        )
                        guard store.isCurrentGeneration(generation) else { return }
                        if success { dismiss() }
                    }
                }
            }
            .task {
                let generation = store.loginGeneration
                await store.loadAgentsIfNeeded()
                guard store.isCurrentGeneration(generation) else { return }
                if store.canBrowseHostMounts {
                    let listing = await store.browseHostMounts()
                    guard store.isCurrentGeneration(generation) else { return }
                    mountListing = listing
                }
            }
            .sheet(isPresented: $showHostBrowser) {
                HostMountBrowser(forWorkingDirectory: false) { path in selectedHostPath = path; showHostBrowser = false }
            }
            .sheet(isPresented: $showHostCwdBrowser) {
                HostMountBrowser(forWorkingDirectory: true) { path in customCwd = path; showHostCwdBrowser = false }
            }
        }
        .presentationDetents([.medium, .large])
        .hcAdaptiveSheetFrame(minWidth: 420, idealWidth: 480, minHeight: 360, idealHeight: 480)
    }
}

private struct HostMountBrowser: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let forWorkingDirectory: Bool
    let select: (String) -> Void
    @State private var requestedPath: String?
    @State private var listing: HostDirectoryListing?
    @State private var loading = false
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    var body: some View {
        NavigationStack {
            List {
                DomainLoadErrorRow(keys: ["hostMounts"])
                if let listing {
                    if let path = listing.currentPath { Text(path).font(.caption.monospaced()).textSelection(.enabled) }
                    Button("返回允许的根目录", systemImage: "house") { requestedPath = nil }.frame(minHeight: 44)
                    if let parent = listing.parentPath {
                        Button("返回上级目录", systemImage: "arrow.up") { requestedPath = parent }.frame(minHeight: 44)
                    }
                    ForEach(listing.directories) { directory in
                        HStack {
                            Button(directory.name, systemImage: "folder") { requestedPath = directory.path }.frame(minHeight: 44)
                            Spacer()
                            if forWorkingDirectory || directory.selectable == true {
                                Button("选择") { select(directory.path) }.frame(minWidth: 44, minHeight: 44)
                                    .accessibilityLabel("选择目录 \(directory.name)")
                            }
                        }
                    }
                }
                if loading { ProgressView("加载目录…") }
            }.disabled(loading)
            .navigationTitle(forWorkingDirectory ? "选择工作目录" : "宿主目录")
            .toolbar {
                HCSheetClose { dismiss() }
                if forWorkingDirectory, let current = listing?.currentPath {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            newFolderName = ""
                            showNewFolderAlert = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .accessibilityLabel("在此新建文件夹")

                        Button("使用此目录") {
                            select(current)
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
            .task(id: requestedPath ?? "__root__") {
                await load(requestedPath)
            }
            .alert("在当前位置新建文件夹", isPresented: $showNewFolderAlert) {
                TextField("文件夹名称", text: $newFolderName)
                Button("取消", role: .cancel) {}
                Button("创建") {
                    guard let parent = listing?.currentPath else { return }
                    let cleaned = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleaned.isEmpty else { return }
                    Task {
                        if case .success(let created) = await store.createHostDirectory(parentPath: parent, name: cleaned) {
                            requestedPath = created.path
                        }
                    }
                }
            }
        }
    }
    private func load(_ path: String?) async {
        loading = true
        defer { loading = false }
        let value = forWorkingDirectory
            ? await store.browseHostWorkingDirectories(path: path)
            : await store.browseHostMounts(path: path)
        guard !Task.isCancelled else { return }
        if let value { listing = value }
    }
}

struct WorkspaceAgentBindingSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let workspaceJid: String
    @State private var profileId = ""
    @State private var saving = false
    var body: some View {
        NavigationStack {
            Form {
                DomainLoadErrorRow(keys: ["agents", "workspaceAction"])
                Picker("智能体档案", selection: $profileId) {
                    Text("请选择").tag("")
                    ForEach(store.agentProfiles) { Text($0.name).tag($0.id) }
                }
            }.disabled(saving)
            .navigationTitle("绑定智能体档案")
            .toolbar {
                HCSheetClose { dismiss() }
                HCSheetConfirm(saving ? "保存中…" : "绑定", disabled: saving || profileId.isEmpty) {
                    saving = true
                    Task { let success = await store.bindAgentProfile(workspaceJid: workspaceJid, profileId: profileId); saving = false; if success { dismiss() } }
                }
            }
            .task { await store.loadAgentsIfNeeded() }
        }
    }
}

/// 会话名称长度上限，与 `AppStore.renameSession` 的截断和服务端保持一致。
enum SessionNameLimit {
    static let maxLength = 40

    static func count(_ name: String) -> Int {
        name.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    static func counter(for name: String) -> String {
        "\(count(name))/\(maxLength) 字"
    }

    /// 超长时给出明确提示，而不是只把「创建」按钮置灰。
    static func overLimitMessage(for name: String) -> String? {
        let current = count(name)
        guard current > maxLength else { return nil }
        return "会话名称最多 \(maxLength) 字，当前 \(current) 字，请删掉 \(current - maxLength) 字"
    }

    /// 重命名弹窗里无法显示实时提示，输入时直接截到上限。
    static func clamped(_ name: String) -> String {
        name.count > maxLength ? String(name.prefix(maxLength)) : name
    }
}
