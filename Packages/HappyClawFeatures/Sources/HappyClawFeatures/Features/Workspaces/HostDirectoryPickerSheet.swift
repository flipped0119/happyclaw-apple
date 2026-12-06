import SwiftUI
import HappyClawDesignSystem
import HappyClawKit

/// Visual host filesystem directory picker backed by `GET/POST /api/browse/directories`
/// for selecting a Host workspace's working directory (`custom_cwd`).
struct HostDirectoryPickerSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    @Binding var selectedPath: String

    @State private var requestedPath: String?
    @State private var currentPath: String?
    @State private var parentPath: String?
    @State private var directories: [HCHostDirectoryEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var initialized = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if let parentPath {
                        Button {
                            HCHaptics.light()
                            requestedPath = parentPath
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(palette.surface))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("返回上级目录")
                    }

                    Text(currentPath ?? "允许浏览的根目录")
                        .font(.caption.monospaced())
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider().overlay(palette.border.opacity(0.45))

                Group {
                    if isLoading && directories.isEmpty {
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("正在读取宿主机目录…")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let errorMessage, directories.isEmpty {
                        ContentUnavailableView("无法浏览宿主机目录", systemImage: "folder.badge.questionmark", description: Text(errorMessage))
                    } else if directories.isEmpty {
                        ContentUnavailableView("暂无子目录", systemImage: "folder", description: Text("你可以直接使用当前目录，或点击右上角新建子文件夹。"))
                    } else {
                        List(directories) { dir in
                            Button {
                                HCHaptics.light()
                                requestedPath = dir.path
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(palette.accent)
                                    Text(dir.name)
                                        .font(.subheadline)
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    if dir.hasChildren {
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(palette.textMuted)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .hcGroupedListStyle()
                    }
                }
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("选择工作目录")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose { dismiss() }
                ToolbarItemGroup(placement: .primaryAction) {
                    if currentPath != nil {
                        Button {
                            newFolderName = ""
                            showNewFolderAlert = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .accessibilityLabel("在此新建文件夹")

                        Button("选择此目录") {
                            if let currentPath {
                                selectedPath = currentPath
                                HCHaptics.success()
                                dismiss()
                            }
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
            .task(id: requestedPath ?? "__root__") {
                if !initialized {
                    initialized = true
                    let initial = selectedPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !initial.isEmpty && requestedPath == nil {
                        requestedPath = initial
                        return
                    }
                }
                await load(path: requestedPath)
            }
            .alert("在当前位置新建文件夹", isPresented: $showNewFolderAlert) {
                TextField("文件夹名称", text: $newFolderName)
                Button("取消", role: .cancel) {}
                Button("创建") {
                    guard let parent = currentPath else { return }
                    let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    Task {
                        let res = await store.createHostDirectory(parentPath: parent, name: name)
                        switch res {
                        case .success(let created):
                            requestedPath = created.path
                        case .failure(let err):
                            errorMessage = err.localizedDescription
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 540, minHeight: 460, idealHeight: 580)
    }

    private func load(path: String?) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let res = await store.browseHostDirectoryTree(path: path)
        guard !Task.isCancelled else { return }
        switch res {
        case .success(let listing):
            currentPath = listing.currentPath
            parentPath = listing.parentPath
            directories = listing.directories
        case .failure(let err):
            errorMessage = err.localizedDescription
        }
    }
}
