import AppKit
import SwiftUI

struct MenuBarContentView: View {
    @Bindable var manager: TunnelManager
    @Bindable var syncManager: SyncManager
    let piBridgeManager: PiBridgeManager

    private enum MainTab: Hashable {
        case tunnels
        case sync
        case piBridge
    }

    private enum Screen {
        case list
        case tunnelEditor(TunnelConfig?)
        case syncEditor(SyncTaskConfig?)
    }

    @State private var selectedTab: MainTab = .tunnels
    @State private var screen: Screen = .list
    @State private var expandedLogTunnelID: UUID?
    @State private var confirmingDeleteTunnelID: UUID?
    @State private var searchText: String = ""

    private var displayedTunnels: [TunnelConfig] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [TunnelConfig]
        if query.isEmpty {
            filtered = manager.tunnels
        } else {
            filtered = manager.tunnels.filter { tunnel in
                tunnel.displayName.lowercased().contains(query)
                    || tunnel.connectionMode.displayTarget.lowercased().contains(query)
                    || tunnel.forwardsSummary.lowercased().contains(query)
            }
        }

        // Pin running tunnels to the top while preserving relative order in each group.
        let running = filtered.filter { manager.state(for: $0.id).isRunning }
        let idle = filtered.filter { !manager.state(for: $0.id).isRunning }
        return running + idle
    }

    var body: some View {
        Group {
            switch screen {
            case .list:
                listView
            case .tunnelEditor(let editingConfig):
                TunnelEditorView(
                    sshHosts: manager.sshHosts,
                    existing: editingConfig,
                    existingIsRunning: editingConfig.map { manager.state(for: $0.id).isRunning } ?? false,
                    onCancel: {
                        screen = .list
                    },
                    onSave: { config, password, clearPassword, startImmediately in
                        let wasRunning = manager.state(for: config.id).isRunning
                        let connectionChanged = editingConfig.map { !$0.hasSameConnectionParameters(as: config) } ?? true
                        let passwordChanged = (password?.isEmpty == false) || clearPassword
                        manager.saveTunnel(config, password: password, clearSavedPassword: clearPassword)
                        if startImmediately || (wasRunning && (connectionChanged || passwordChanged)) {
                            manager.startTunnel(id: config.id, passwordOverride: password)
                        }
                        screen = .list
                    }
                )
            case .syncEditor(let editingConfig):
                SyncTaskEditorView(
                    sshHosts: manager.sshHosts,
                    existing: editingConfig,
                    onDryRun: { config, passwordOverride, token in
                        try await syncManager.runDryRun(
                            config: config,
                            passwordOverride: passwordOverride,
                            cancellationToken: token
                        )
                    },
                    onCancel: {
                        screen = .list
                    },
                    onSave: { config, password, clearPassword, startImmediately in
                        let wasAutoActive = syncManager.isAutoActive(for: config.id)
                        let paramsChanged = editingConfig.map { !$0.hasSameSyncParameters(as: config) } ?? true
                        let passwordChanged = (password?.isEmpty == false) || clearPassword
                        syncManager.saveTask(config, password: password, clearSavedPassword: clearPassword)
                        if startImmediately {
                            if config.supportsAutoSync {
                                syncManager.startAutoSync(
                                    id: config.id,
                                    passwordOverride: password,
                                    restartIfRunning: true
                                )
                            } else {
                                syncManager.syncNow(id: config.id, passwordOverride: password)
                            }
                        } else if wasAutoActive {
                            if !config.supportsAutoSync {
                                syncManager.stopAutoSync(id: config.id)
                            } else if paramsChanged || passwordChanged {
                                syncManager.startAutoSync(
                                    id: config.id,
                                    passwordOverride: password,
                                    restartIfRunning: true
                                )
                            }
                        }
                        screen = .list
                    }
                )
            }
        }
        .frame(width: 430)
    }

    private var listView: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            tabSwitcherBar
            Divider()

            switch selectedTab {
            case .tunnels:
                tunnelsContentView
            case .sync:
                SyncListView(
                    syncManager: syncManager,
                    sshHostCount: manager.sshHosts.count,
                    onCreateNew: {
                        screen = .syncEditor(nil)
                    },
                    onEdit: { task in
                        screen = .syncEditor(task)
                    }
                )
            case .piBridge:
                PiBridgeView(manager: piBridgeManager)
            }

            Divider()
            footerBar
        }
        .onAppear {
            manager.refreshLaunchAtLoginStatus()
        }
    }

    private var tabSwitcherBar: some View {
        Picker("功能切换", selection: $selectedTab) {
            Text(manager.activeCount > 0 ? "端口隧道 (\(manager.connectedCount)/\(manager.activeCount))" : "端口隧道")
                .tag(MainTab.tunnels)
            Text(syncManager.activeCount > 0 ? "文件同步 (\(syncManager.activeCount))" : "文件同步")
                .tag(MainTab.sync)
            Text(piBridgeManager.state.isActive ? "Pi 桥接 (运行中)" : "Pi 桥接")
                .tag(MainTab.piBridge)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var tunnelsContentView: some View {
        if manager.tunnels.isEmpty {
            emptyStateView
        } else {
            if manager.tunnels.count > 3 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索隧道名称、主机或端口...", text: $searchText)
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

            if displayedTunnels.isEmpty {
                Text("没有匹配的隧道")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(displayedTunnels) { tunnel in
                            TunnelRowView(
                                tunnel: tunnel,
                                state: manager.state(for: tunnel.id),
                                logs: manager.logs(for: tunnel.id),
                                isShowingLogs: expandedLogTunnelID == tunnel.id,
                                isConfirmingDelete: confirmingDeleteTunnelID == tunnel.id,
                                onStart: {
                                    confirmingDeleteTunnelID = nil
                                    manager.startTunnel(id: tunnel.id)
                                },
                                onStop: {
                                    confirmingDeleteTunnelID = nil
                                    manager.stopTunnel(id: tunnel.id)
                                },
                                onOpenBrowser: { rule in
                                    manager.openInBrowser(tunnelID: tunnel.id, rule: rule)
                                },
                                onToggleLogs: {
                                    if expandedLogTunnelID == tunnel.id {
                                        expandedLogTunnelID = nil
                                    } else {
                                        expandedLogTunnelID = tunnel.id
                                    }
                                },
                                onEdit: {
                                    confirmingDeleteTunnelID = nil
                                    screen = .tunnelEditor(tunnel)
                                },
                                onRequestDelete: {
                                    confirmingDeleteTunnelID = tunnel.id
                                },
                                onCancelDelete: {
                                    confirmingDeleteTunnelID = nil
                                },
                                onConfirmDelete: {
                                    confirmingDeleteTunnelID = nil
                                    if expandedLogTunnelID == tunnel.id {
                                        expandedLogTunnelID = nil
                                    }
                                    manager.deleteTunnel(id: tunnel.id)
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

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("ChannelHelper")
                .font(.headline)

            if selectedTab == .tunnels && manager.activeCount > 0 {
                let tunnelBadgeColor: Color = manager.connectedCount > 0 ? .green : .orange
                Text("\(manager.connectedCount)/\(manager.activeCount) 运行中")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tunnelBadgeColor.opacity(0.18), in: Capsule())
                    .foregroundStyle(tunnelBadgeColor)
            } else if selectedTab == .sync && syncManager.activeCount > 0 {
                let syncBadgeColor: Color = {
                    if syncManager.syncingCount > 0 { return .blue }
                    if syncManager.failedActiveCount == syncManager.activeCount { return .red }
                    if syncManager.failedActiveCount > 0 { return .orange }
                    return .green
                }()
                let syncBadgeText: String = {
                    if syncManager.syncingCount > 0 {
                        return "同步中 (\(syncManager.syncingCount))"
                    }
                    if syncManager.failedActiveCount == syncManager.activeCount {
                        return "\(syncManager.failedActiveCount) 项失败重试中"
                    }
                    if syncManager.failedActiveCount > 0 {
                        return "\(syncManager.activeCount) 运行中 (\(syncManager.failedActiveCount) 失败)"
                    }
                    return "\(syncManager.activeCount) 运行中"
                }()
                Text(syncBadgeText)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(syncBadgeColor.opacity(0.18), in: Capsule())
                    .foregroundStyle(syncBadgeColor)
            } else if selectedTab == .piBridge && piBridgeManager.state.isActive {
                let bridgeColor: Color = piBridgeManager.state.isTunnelRunning ? .green : .orange
                Text(piBridgeManager.state.isTunnelRunning ? "桥接运行中" : "桥接处理中")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(bridgeColor.opacity(0.18), in: Capsule())
                    .foregroundStyle(bridgeColor)
            }

            Spacer()

            Button {
                manager.reloadSSHConfig()
                piBridgeManager.reloadSSHConfig()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("重新读取 ~/.ssh/config")

            if selectedTab == .tunnels && manager.activeCount > 0 {
                Button("全部关闭") {
                    manager.stopAllTunnels()
                }
                .controlSize(.small)
                .tint(.red)
            } else if selectedTab == .sync && syncManager.activeCount > 0 {
                Button("全部停止") {
                    syncManager.stopAllTasks()
                }
                .controlSize(.small)
                .tint(.red)
            } else if selectedTab == .piBridge && piBridgeManager.state.isActive {
                Button("停止") {
                    Task { await piBridgeManager.stopTunnel() }
                }
                .controlSize(.small)
                .tint(.red)
                .disabled(piBridgeManager.state.isBusy)
            }

            if selectedTab != .piBridge {
                Button {
                    confirmingDeleteTunnelID = nil
                    switch selectedTab {
                    case .tunnels:
                        screen = .tunnelEditor(nil)
                    case .sync:
                        screen = .syncEditor(nil)
                    case .piBridge:
                        break
                    }
                } label: {
                    Label("新建", systemImage: "plus")
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("暂无隧道配置")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("已从 ~/.ssh/config 读取到 \(manager.sshHosts.count) 台主机")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Button("新建本地转发隧道") {
                screen = .tunnelEditor(nil)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    private var footerBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("SSH 主机: \(manager.sshHosts.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Toggle("开机自启", isOn: Binding(
                    get: { manager.launchAtLoginEnabled },
                    set: { manager.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)
                .foregroundStyle(.secondary)

                Button("退出") {
                    syncManager.shutdown()
                    manager.shutdown()
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if let error = manager.launchAtLoginError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            if let error = manager.persistenceError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            if let error = manager.keychainError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            if let error = syncManager.persistenceError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            if let error = syncManager.keychainError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private struct TunnelRowView: View {
    let tunnel: TunnelConfig
    let state: TunnelState
    let logs: [String]
    let isShowingLogs: Bool
    let isConfirmingDelete: Bool
    let onStart: () -> Void
    let onStop: () -> Void
    let onOpenBrowser: (PortForwardRule) -> Void
    let onToggleLogs: () -> Void
    let onEdit: () -> Void
    let onRequestDelete: () -> Void
    let onCancelDelete: () -> Void
    let onConfirmDelete: () -> Void

    @State private var copiedCommand = false
    @State private var copyResetTask: Task<Void, Never>?

    private var statusColor: Color {
        switch state {
        case .connected:
            return .green
        case .connecting, .reconnecting:
            return .orange
        case .failed:
            return .red
        case .stopped:
            return .secondary.opacity(0.5)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(tunnel.displayName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if tunnel.usesPassword {
                            Image(systemName: "key.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .help("使用密码认证")
                        }
                        if tunnel.autoConnectOnLaunch {
                            Image(systemName: "bolt.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .help("启动应用时自动连接")
                        }
                    }

                    Text("\(tunnel.connectionMode.displayTarget) | \(tunnel.forwardsSummary)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                if state.isRunning {
                    Button("关闭") {
                        onStop()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(.red)
                } else {
                    Button("连接") {
                        onStart()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
            }

            HStack(spacing: 10) {
                Text(state.statusText)
                    .font(.caption2)
                    .foregroundStyle(stateColorText)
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
                    browserButton

                    Button {
                        copySSHCommand()
                    } label: {
                        Image(systemName: copiedCommand ? "checkmark" : "terminal")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("复制 SSH 命令")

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

            if isShowingLogs {
                VStack(alignment: .leading, spacing: 2) {
                    if logs.isEmpty {
                        Text("暂无日志")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(logs.suffix(20).enumerated()), id: \.offset) { _, line in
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
    private var browserButton: some View {
        let localRules = tunnel.forwards.filter { $0.direction == .local }
        if localRules.count == 1, let rule = localRules.first {
            Button {
                onOpenBrowser(rule)
            } label: {
                Image(systemName: "safari")
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .help(state.isConnected
                ? "在浏览器中打开 \(rule.browserURLString)"
                : "连接并在浏览器中打开 \(rule.browserURLString)")
        } else if localRules.count > 1 {
            Menu {
                ForEach(localRules) { rule in
                    Button(rule.browserURLString) {
                        onOpenBrowser(rule)
                    }
                }
            } label: {
                Image(systemName: "safari")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .font(.caption)
            .help("选择端口并在浏览器中打开")
        }
    }

    private var stateColorText: Color {
        switch state {
        case .failed:
            return .red
        case .connected:
            return .green
        case .connecting, .reconnecting:
            return .orange
        case .stopped:
            return .secondary
        }
    }

    private func copySSHCommand() {
        let command = SSHProcessRunner.displayCommand(for: tunnel)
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
}
