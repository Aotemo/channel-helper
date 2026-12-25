import SwiftUI

struct RemoteDirectoryBrowserView: View {
    let connectionMode: ConnectionMode
    let password: String?
    let initialPath: String
    let onSelect: (String) -> Void
    let onCancel: () -> Void

    @State private var currentPath: String
    @State private var parentPath: String?
    @State private var directories: [String] = []
    @State private var includeHidden: Bool = false
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var jumpPath: String
    @State private var loadTask: Task<Void, Never>?
    @State private var activeRequestID: UUID?

    init(
        connectionMode: ConnectionMode,
        password: String?,
        initialPath: String,
        onSelect: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.connectionMode = connectionMode
        self.password = password
        self.initialPath = initialPath
        self.onSelect = onSelect
        self.onCancel = onCancel
        let start = initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = start.isEmpty ? "~" : start
        _currentPath = State(initialValue: effective)
        _jumpPath = State(initialValue: effective)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("选择远端目录")
                        .font(.headline)
                    Text(connectionMode.displayTarget)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("返回") {
                    onCancel()
                }
                .buttonStyle(.borderless)
            }

            Divider()

            HStack(spacing: 6) {
                Button {
                    if let parent = parentPath {
                        load(path: parent)
                    }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .controlSize(.small)
                .disabled(parentPath == nil || isLoading)
                .help("返回上级目录")

                TextField("输入路径回车跳转", text: $jumpPath)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .onSubmit {
                        load(path: jumpPath)
                    }

                Button {
                    load(path: jumpPath)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(isLoading)
                .help("刷新当前目录")
            }

            HStack {
                Text("当前: \(currentPath)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Toggle("显示隐藏目录", isOn: $includeHidden)
                    .toggleStyle(.checkbox)
                    .font(.caption2)
                    .onChange(of: includeHidden) { _, _ in
                        load(path: currentPath)
                    }
            }

            Group {
                if isLoading {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在读取远端目录...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 210)
                } else if let errorMessage {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title3)
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        HStack(spacing: 8) {
                            Button("重试") {
                                load(path: currentPath)
                            }
                            .controlSize(.small)
                            Button("回到主目录 (~)") {
                                load(path: "~")
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, minHeight: 210)
                } else if directories.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "folder")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text("该目录下没有子文件夹")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 210)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(directories, id: \.self) { dir in
                                Button {
                                    let next = appendPathComponent(base: currentPath, component: dir)
                                    load(path: next)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "folder.fill")
                                            .font(.caption)
                                            .foregroundStyle(.blue)
                                        Text(dir)
                                            .font(.callout)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                        .padding(4)
                    }
                    .frame(height: 230)
                    .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
                }
            }

            Divider()

            HStack {
                Button("取消") {
                    onCancel()
                }
                Spacer()
                Button("选择当前目录") {
                    onSelect(currentPath)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isLoading)
            }
        }
        .padding(14)
        .onAppear {
            load(path: currentPath)
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
            activeRequestID = nil
        }
    }

    private func load(path: String) {
        loadTask?.cancel()
        let requestID = UUID()
        activeRequestID = requestID

        let targetPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = targetPath.isEmpty ? "~" : targetPath
        isLoading = true
        errorMessage = nil

        loadTask = Task {
            do {
                let listing = try await RemoteDirectoryBrowser.listDirectories(
                    connectionMode: connectionMode,
                    password: password,
                    path: effective,
                    includeHidden: includeHidden
                )
                guard !Task.isCancelled, activeRequestID == requestID else { return }
                currentPath = listing.resolvedPath
                jumpPath = listing.resolvedPath
                parentPath = listing.parentPath
                directories = listing.directories
                isLoading = false
            } catch let error as RemoteBrowserError {
                guard !Task.isCancelled, activeRequestID == requestID else { return }
                if case .cancelled = error { return }
                errorMessage = error.localizedDescription
                isLoading = false
            } catch {
                guard !Task.isCancelled, activeRequestID == requestID else { return }
                errorMessage = error.localizedDescription
                isLoading = false
            }
        }
    }

    private func appendPathComponent(base: String, component: String) -> String {
        if base == "/" {
            return "/\(component)"
        }
        if base.hasSuffix("/") {
            return base + component
        }
        return "\(base)/\(component)"
    }
}
