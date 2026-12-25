import AppKit
import SwiftUI

struct SyncListView: View {
    @Bindable var syncManager: SyncManager
    let sshHostCount: Int
    let onCreateNew: () -> Void
    let onEdit: (SyncTaskConfig) -> Void

    @State private var searchText: String = ""
    @State private var expandedLogTaskID: UUID?
    @State private var confirmingDeleteTaskID: UUID?
    @State private var dryRunLoadingTaskIDs: Set<UUID> = []
    @State private var dryRunResults: [UUID: SyncDryRunResult] = [:]
    @State private var dryRunErrors: [UUID: String] = [:]
    @State private var dryRunTokens: [UUID: RsyncCancellationToken] = [:]
    @State private var dryRunTasks: [UUID: Task<Void, Never>] = [:]

    private var displayedTasks: [SyncTaskConfig] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [SyncTaskConfig]
        if query.isEmpty {
            filtered = syncManager.tasks
        } else {
            filtered = syncManager.tasks.filter { task in
                task.displayName.lowercased().contains(query)
                    || task.connectionMode.displayTarget.lowercased().contains(query)
                    || task.localPath.lowercased().contains(query)
                    || task.remotePath.lowercased().contains(query)
            }
        }

        let active = filtered.filter { syncManager.state(for: $0.id).isActive }
        let idle = filtered.filter { !syncManager.state(for: $0.id).isActive }
        return active + idle
    }

    var body: some View {
        Group {
            if syncManager.tasks.isEmpty {
                emptyStateView
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if syncManager.tasks.count > 3 {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("搜索同步名称、主机或路径...", text: $searchText)
                                .textFieldStyle(.plain)
                                .font(.callout)
                            if !searchText.isEmpty {
                                Button {
                                    searchText = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.quaternary.opacity(0.35))
                        Divider()
                    }

                    if displayedTasks.isEmpty {
                        Text("没有匹配的同步任务")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(displayedTasks) { task in
                                    SyncTaskRowView(
                                        task: task,
                                        state: syncManager.state(for: task.id),
                                        isAutoActive: syncManager.isAutoActive(for: task.id),
                                        lastSummary: syncManager.lastSummary(for: task.id),
                                        logs: syncManager.logs(for: task.id),
                                        isShowingLogs: expandedLogTaskID == task.id,
                                        isConfirmingDelete: confirmingDeleteTaskID == task.id,
                                        isRunningDryRun: dryRunLoadingTaskIDs.contains(task.id),
                                        dryRunResult: dryRunResults[task.id],
                                        dryRunError: dryRunErrors[task.id],
                                        onSyncNow: {
                                            confirmingDeleteTaskID = nil
                                            cancelDryRun(for: task.id)
                                            dryRunResults.removeValue(forKey: task.id)
                                            dryRunErrors.removeValue(forKey: task.id)
                                            syncManager.syncNow(id: task.id)
                                        },
                                        onCancelSync: {
                                            syncManager.cancelCurrentSync(id: task.id)
                                        },
                                        onStartAuto: {
                                            confirmingDeleteTaskID = nil
                                            cancelDryRun(for: task.id)
                                            dryRunResults.removeValue(forKey: task.id)
                                            dryRunErrors.removeValue(forKey: task.id)
                                            syncManager.startAutoSync(id: task.id)
                                        },
                                        onStopAuto: {
                                            confirmingDeleteTaskID = nil
                                            syncManager.stopAutoSync(id: task.id)
                                        },
                                        onDryRun: {
                                            runDryRun(for: task)
                                        },
                                        onDismissDryRun: {
                                            cancelDryRun(for: task.id)
                                            dryRunResults.removeValue(forKey: task.id)
                                            dryRunErrors.removeValue(forKey: task.id)
                                        },
                                        onToggleLogs: {
                                            if expandedLogTaskID == task.id {
                                                expandedLogTaskID = nil
                                            } else {
                                                expandedLogTaskID = task.id
                                            }
                                        },
                                        onEdit: {
                                            confirmingDeleteTaskID = nil
                                            cancelDryRun(for: task.id)
                                            onEdit(task)
                                        },
                                        onRequestDelete: {
                                            confirmingDeleteTaskID = task.id
                                        },
                                        onCancelDelete: {
                                            confirmingDeleteTaskID = nil
                                        },
                                        onConfirmDelete: {
                                            confirmingDeleteTaskID = nil
                                            cancelDryRun(for: task.id)
                                            if expandedLogTaskID == task.id {
                                                expandedLogTaskID = nil
                                            }
                                            dryRunResults.removeValue(forKey: task.id)
                                            dryRunErrors.removeValue(forKey: task.id)
                                            syncManager.deleteTask(id: task.id)
                                        }
                                    )
                                }
                            }
                            .padding(12)
                        }
                        .frame(maxHeight: 380)
                    }
                }
            }
        }
        .onDisappear {
            cancelAllDryRuns()
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath.circle")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("暂无文件夹同步任务")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("支持上传、下载与双向同步，复用 ~/.ssh/config 中 \(sshHostCount) 台主机")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Button("新建文件夹同步") {
                onCreateNew()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    private func cancelDryRun(for taskID: UUID) {
        dryRunTokens.removeValue(forKey: taskID)?.cancel()
        dryRunTasks.removeValue(forKey: taskID)?.cancel()
        dryRunLoadingTaskIDs.remove(taskID)
    }

    private func cancelAllDryRuns() {
        for token in dryRunTokens.values {
            token.cancel()
        }
        for task in dryRunTasks.values {
            task.cancel()
        }
        dryRunTokens.removeAll()
        dryRunTasks.removeAll()
        dryRunLoadingTaskIDs.removeAll()
    }

    private func runDryRun(for task: SyncTaskConfig) {
        cancelDryRun(for: task.id)
        let token = RsyncCancellationToken()
        dryRunTokens[task.id] = token
        dryRunLoadingTaskIDs.insert(task.id)
        dryRunErrors.removeValue(forKey: task.id)

        dryRunTasks[task.id] = Task {
            do {
                let result = try await syncManager.runDryRun(
                    config: task,
                    cancellationToken: token
                )
                guard !Task.isCancelled, dryRunTokens[task.id] === token else { return }
                dryRunResults[task.id] = result
                dryRunLoadingTaskIDs.remove(task.id)
                dryRunTokens.removeValue(forKey: task.id)
                dryRunTasks.removeValue(forKey: task.id)
            } catch let error as RsyncError {
                guard dryRunTokens[task.id] === token else { return }
                if case .cancelled = error {
                    // User cancelled; skip error banner.
                } else {
                    dryRunErrors[task.id] = "试运行失败: \(error.localizedDescription)"
                }
                dryRunLoadingTaskIDs.remove(task.id)
                dryRunTokens.removeValue(forKey: task.id)
                dryRunTasks.removeValue(forKey: task.id)
            } catch {
                guard !Task.isCancelled, dryRunTokens[task.id] === token else { return }
                dryRunErrors[task.id] = "试运行失败: \(error.localizedDescription)"
                dryRunLoadingTaskIDs.remove(task.id)
                dryRunTokens.removeValue(forKey: task.id)
                dryRunTasks.removeValue(forKey: task.id)
            }
        }
    }
}

private struct SyncTaskRowView: View {
    let task: SyncTaskConfig
    let state: SyncTaskState
    let isAutoActive: Bool
    let lastSummary: SyncRunSummary?
    let logs: [String]
    let isShowingLogs: Bool
    let isConfirmingDelete: Bool
    let isRunningDryRun: Bool
    let dryRunResult: SyncDryRunResult?
    let dryRunError: String?

    let onSyncNow: () -> Void
    let onCancelSync: () -> Void
    let onStartAuto: () -> Void
    let onStopAuto: () -> Void
    let onDryRun: () -> Void
    let onDismissDryRun: () -> Void
    let onToggleLogs: () -> Void
    let onEdit: () -> Void
    let onRequestDelete: () -> Void
    let onCancelDelete: () -> Void
    let onConfirmDelete: () -> Void

    @State private var copiedCommand = false
    @State private var copyResetTask: Task<Void, Never>?

    private var statusColor: Color {
        switch state {
        case .watching, .scheduled:
            return .green
        case .syncing:
            return .blue
        case .failed:
            return .red
        case .idle:
            return .secondary.opacity(0.5)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                if state.isSyncing {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 10, height: 10)
                } else {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(task.displayName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)

                        Text(task.direction.title)
                            .font(.system(size: 9, weight: .medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(directionBadgeColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(directionBadgeColor)

                        if task.effectiveDeleteExtraneous {
                            Image(systemName: "trash.slash")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .help("已开启镜像删除 (--delete)")
                        }

                        if task.usesPassword {
                            Image(systemName: "key.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .help("使用密码认证")
                        }

                        if task.autoStartOnLaunch && task.supportsAutoSync {
                            Image(systemName: "bolt.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .help("启动应用时自动开启")
                        }
                    }

                    Text(task.pathSummary)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                primaryActionButtons
            }

            HStack(spacing: 8) {
                Text(statusLineText)
                    .font(.caption2)
                    .foregroundStyle(statusLineColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer()

                if isConfirmingDelete {
                    Button("取消") {
                        onCancelDelete()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)

                    Button("确认删除") {
                        onConfirmDelete()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(.red)
                } else {
                    if task.supportsAutoSync && !state.isSyncing {
                        Button {
                            onSyncNow()
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .help("立即同步一次")
                    }

                    Button {
                        onDryRun()
                    } label: {
                        if isRunningDryRun {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "eye")
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(isRunningDryRun || state.isSyncing)
                    .help("试运行预览 (--dry-run)")

                    Button {
                        openLocalFolder()
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("在 Finder 中打开本地目录")

                    Button {
                        copyRsyncCommand()
                    } label: {
                        Image(systemName: copiedCommand ? "checkmark" : "terminal")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("复制 rsync 命令")

                    Button {
                        onToggleLogs()
                    } label: {
                        Image(systemName: isShowingLogs ? "doc.text.fill" : "doc.text")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("查看日志")

                    Button {
                        onEdit()
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("编辑")

                    Button {
                        onRequestDelete()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("删除")
                }
            }

            if let dryRunError {
                HStack {
                    Text(dryRunError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                    Spacer()
                    Button {
                        onDismissDryRun()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }

            if let dryRunResult {
                SyncDryRunPreviewView(result: dryRunResult, onDismiss: onDismissDryRun)
            }

            if isShowingLogs {
                VStack(alignment: .leading, spacing: 2) {
                    if logs.isEmpty {
                        Text("暂无日志")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(logs.suffix(25).enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .frame(maxHeight: 110)
                    }
                }
                .padding(6)
                .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    @ViewBuilder
    private var primaryActionButtons: some View {
        if task.supportsAutoSync {
            if isAutoActive {
                Button("停止") {
                    onStopAuto()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(.red)
            } else if state.isSyncing {
                Button("取消") {
                    onCancelSync()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(.orange)
            } else {
                Button("开启") {
                    onStartAuto()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
        } else {
            if state.isSyncing {
                Button("取消") {
                    onCancelSync()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(.orange)
            } else {
                Button("同步") {
                    onSyncNow()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var directionBadgeColor: Color {
        switch task.direction {
        case .upload:
            return .blue
        case .download:
            return .purple
        case .bidirectional:
            return .teal
        }
    }

    private var statusLineText: String {
        if case .idle = state, let summary = lastSummary {
            let time = Self.formatClockTime(summary.timestamp)
            return "\(task.triggerSummary) · 上次 \(time) (\(summary.message))"
        }
        if case .watching = state, let summary = lastSummary {
            let time = Self.formatClockTime(summary.timestamp)
            return "\(state.statusText) · 上次 \(time) (\(summary.message))"
        }
        if case .scheduled = state, let summary = lastSummary {
            let time = Self.formatClockTime(summary.timestamp)
            return "\(state.statusText) · 上次 \(time) (\(summary.message))"
        }
        if case .idle = state {
            return task.triggerSummary
        }
        return state.statusText
    }

    private var statusLineColor: Color {
        switch state {
        case .failed:
            return .red
        case .syncing:
            return .blue
        case .watching, .scheduled:
            return .green
        case .idle:
            return .secondary
        }
    }

    private func openLocalFolder() {
        let path = task.expandedLocalPath
        guard !path.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }

    private func copyRsyncCommand() {
        let command = RsyncProcessRunner.displayCommand(for: task)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        copiedCommand = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            copiedCommand = false
        }
    }

    private static func formatClockTime(_ date: Date) -> String {
        date.formatted(
            .dateTime
                .hour(.twoDigits(amPM: .omitted))
                .minute(.twoDigits)
                .second(.twoDigits)
        )
    }
}
