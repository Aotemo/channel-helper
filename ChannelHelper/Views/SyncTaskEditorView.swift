import AppKit
import SwiftUI

struct SyncTaskEditorView: View {
    let sshHosts: [SSHHostConfig]
    let existing: SyncTaskConfig?
    let onDryRun: @MainActor (
        _ config: SyncTaskConfig,
        _ passwordOverride: String?,
        _ cancellationToken: RsyncCancellationToken
    ) async throws -> SyncDryRunResult
    let onCancel: () -> Void
    let onSave: (_ config: SyncTaskConfig, _ password: String?, _ clearPassword: Bool, _ startImmediately: Bool) -> Void

    private enum ModeTab: String, CaseIterable {
        case sshConfig = "SSH Config"
        case manual = "手动输入"
    }

    private struct RemoteBrowserSession {
        let connectionMode: ConnectionMode
        let password: String?
    }

    @State private var modeTab: ModeTab
    @State private var name: String
    @State private var selectedAlias: String
    @State private var hostFilter: String = ""
    @State private var manualHost: String
    @State private var manualPort: String
    @State private var manualUser: String
    @State private var manualIdentityFile: String
    @State private var password: String = ""
    @State private var clearSavedPassword: Bool = false

    @State private var localPath: String
    @State private var remotePath: String
    @State private var direction: SyncDirection
    @State private var triggerMode: SyncTriggerMode
    @State private var intervalSeconds: Int
    @State private var customIntervalText: String
    @State private var useCustomInterval: Bool
    @State private var remotePollSeconds: Int
    @State private var deleteExtraneous: Bool
    @State private var includeDefaultMacIgnores: Bool
    @State private var selectedPresets: Set<String>
    @State private var customExcludeText: String
    @State private var respectGitignore: Bool
    @State private var autoStartOnLaunch: Bool

    @State private var remoteBrowserSession: RemoteBrowserSession?
    @State private var validationError: String?
    @State private var isRunningDryRun: Bool = false
    @State private var dryRunResult: SyncDryRunResult?
    @State private var dryRunToken: RsyncCancellationToken?
    @State private var dryRunTask: Task<Void, Never>?

    init(
        sshHosts: [SSHHostConfig],
        existing: SyncTaskConfig?,
        onDryRun: @escaping @MainActor (
            _ config: SyncTaskConfig,
            _ passwordOverride: String?,
            _ cancellationToken: RsyncCancellationToken
        ) async throws -> SyncDryRunResult,
        onCancel: @escaping () -> Void,
        onSave: @escaping (_ config: SyncTaskConfig, _ password: String?, _ clearPassword: Bool, _ startImmediately: Bool) -> Void
    ) {
        self.sshHosts = sshHosts
        self.existing = existing
        self.onDryRun = onDryRun
        self.onCancel = onCancel
        self.onSave = onSave

        if let existing {
            _name = State(initialValue: existing.name)
            _localPath = State(initialValue: existing.localPath)
            _remotePath = State(initialValue: existing.remotePath)
            _direction = State(initialValue: existing.direction)
            _triggerMode = State(initialValue: existing.triggerMode)

            let isPreset = SyncTaskConfig.presetIntervalsSeconds.contains(existing.intervalSeconds)
            _intervalSeconds = State(initialValue: isPreset ? existing.intervalSeconds : 60)
            _useCustomInterval = State(initialValue: !isPreset)
            _customIntervalText = State(initialValue: String(existing.intervalSeconds))

            let poll = SyncTaskConfig.presetIntervalsSeconds.contains(existing.remotePollIntervalSeconds)
                ? existing.remotePollIntervalSeconds
                : 30
            _remotePollSeconds = State(initialValue: poll)
            _deleteExtraneous = State(initialValue: existing.deleteExtraneous)
            _respectGitignore = State(initialValue: existing.respectGitignore)
            _autoStartOnLaunch = State(initialValue: existing.autoStartOnLaunch)

            let defaultSet = Set(SyncTaskConfig.defaultExcludePatterns)
            let presetSet = Set(SyncTaskConfig.commonExcludePresets)
            let existingSet = Set(existing.excludePatterns)

            _includeDefaultMacIgnores = State(initialValue: defaultSet.isSubset(of: existingSet))
            _selectedPresets = State(initialValue: existingSet.intersection(presetSet))

            let customList = existing.excludePatterns.filter { pattern in
                !defaultSet.contains(pattern) && !presetSet.contains(pattern)
            }
            _customExcludeText = State(initialValue: customList.joined(separator: ", "))

            switch existing.connectionMode {
            case .sshConfig(let alias):
                _modeTab = State(initialValue: .sshConfig)
                _selectedAlias = State(initialValue: alias)
                _manualHost = State(initialValue: "")
                _manualPort = State(initialValue: "22")
                _manualUser = State(initialValue: "")
                _manualIdentityFile = State(initialValue: "")
            case .manual(let server):
                _modeTab = State(initialValue: .manual)
                _selectedAlias = State(initialValue: sshHosts.first?.alias ?? "")
                _manualHost = State(initialValue: server.host)
                _manualPort = State(initialValue: String(server.port))
                _manualUser = State(initialValue: server.user)
                _manualIdentityFile = State(initialValue: server.identityFile)
            }
        } else {
            let defaultMode: ModeTab = sshHosts.isEmpty ? .manual : .sshConfig
            _modeTab = State(initialValue: defaultMode)
            _name = State(initialValue: "")
            _selectedAlias = State(initialValue: sshHosts.first?.alias ?? "")
            _manualHost = State(initialValue: "")
            _manualPort = State(initialValue: "22")
            _manualUser = State(initialValue: "")
            _manualIdentityFile = State(initialValue: "")
            _localPath = State(initialValue: "")
            _remotePath = State(initialValue: "")
            _direction = State(initialValue: .upload)
            _triggerMode = State(initialValue: .manual)
            _intervalSeconds = State(initialValue: 60)
            _useCustomInterval = State(initialValue: false)
            _customIntervalText = State(initialValue: "60")
            _remotePollSeconds = State(initialValue: 30)
            _deleteExtraneous = State(initialValue: false)
            _includeDefaultMacIgnores = State(initialValue: true)
            _selectedPresets = State(initialValue: [])
            _customExcludeText = State(initialValue: "")
            _respectGitignore = State(initialValue: false)
            _autoStartOnLaunch = State(initialValue: false)
        }
    }

    private var filteredHosts: [SSHHostConfig] {
        let query = hostFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty {
            return sshHosts
        }
        return sshHosts.filter {
            $0.alias.lowercased().contains(query)
                || ($0.hostName?.lowercased().contains(query) ?? false)
                || ($0.user?.lowercased().contains(query) ?? false)
        }
    }

    private var pickerHosts: [SSHHostConfig] {
        var hosts = filteredHosts
        if hostFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !selectedAlias.isEmpty,
           !hosts.contains(where: { $0.alias == selectedAlias }) {
            hosts.insert(
                SSHHostConfig(alias: selectedAlias, hostName: "未在 ~/.ssh/config 中找到", sourceFile: ""),
                at: 0
            )
        }
        return hosts
    }

    private var selectedHostInfo: SSHHostConfig? {
        sshHosts.first { $0.alias == selectedAlias }
    }

    var body: some View {
        Group {
            if let session = remoteBrowserSession {
                RemoteDirectoryBrowserView(
                    connectionMode: session.connectionMode,
                    password: session.password,
                    initialPath: remotePath,
                    onSelect: { picked in
                        remotePath = picked
                        remoteBrowserSession = nil
                    },
                    onCancel: {
                        remoteBrowserSession = nil
                    }
                )
            } else {
                editorContent
            }
        }
        .onDisappear {
            cancelDryRun()
        }
    }

    private var editorContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(existing == nil ? "新建文件夹同步" : "编辑文件夹同步")
                    .font(.headline)
                Spacer()
                Button("返回") {
                    cancelDryRun()
                    onCancel()
                }
                .buttonStyle(.borderless)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("连接方式", selection: $modeTab) {
                        ForEach(ModeTab.allCases, id: \.self) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if modeTab == .sshConfig {
                        sshConfigSection
                    } else {
                        manualServerSection
                    }

                    passwordSection
                    folderMappingSection
                    directionSection
                    triggerSection
                    filterSection
                    optionsSection

                    if let dryRunResult {
                        SyncDryRunPreviewView(result: dryRunResult) {
                            self.dryRunResult = nil
                        }
                    }

                    if let validationError {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 440)

            Divider()

            HStack(spacing: 8) {
                Button("取消") {
                    cancelDryRun()
                    onCancel()
                }

                Button {
                    if isRunningDryRun {
                        cancelDryRun()
                    } else {
                        triggerDryRun()
                    }
                } label: {
                    if isRunningDryRun {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("取消预览")
                        }
                    } else {
                        Text("试运行预览")
                    }
                }

                Spacer()

                Button("仅保存") {
                    submit(startImmediately: false)
                }

                Button(triggerMode == .manual ? "保存并同步" : "保存并开启") {
                    submit(startImmediately: true)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
    }

    private var sshConfigSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("远程主机 (~/.ssh/config)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if sshHosts.isEmpty && selectedAlias.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("未在 ~/.ssh/config 中找到可用的 Host 配置。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("切换到手动输入") {
                        modeTab = .manual
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            } else {
                if sshHosts.count > 8 {
                    HStack(spacing: 6) {
                        TextField("筛选主机别名或地址...", text: $hostFilter)
                            .textFieldStyle(.roundedBorder)
                        if !hostFilter.isEmpty {
                            Button {
                                hostFilter = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("清空筛选")
                        }
                    }
                }

                if pickerHosts.isEmpty {
                    HStack(spacing: 8) {
                        Text("没有匹配的主机")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("清空筛选") {
                            hostFilter = ""
                        }
                        .controlSize(.small)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                } else {
                    Picker("主机", selection: $selectedAlias) {
                        ForEach(pickerHosts) { host in
                            Text(host.summary.isEmpty ? host.alias : "\(host.alias) (\(host.summary))")
                                .tag(host.alias)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: hostFilter) { _, _ in
                        if !pickerHosts.contains(where: { $0.alias == selectedAlias }),
                           let first = pickerHosts.first {
                            selectedAlias = first.alias
                        }
                    }

                    if let info = selectedHostInfo {
                        HStack(spacing: 8) {
                            if !info.summary.isEmpty {
                                Text(info.summary)
                            }
                            if let jump = info.proxyJump {
                                Text("跳板: \(jump)")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    } else if !selectedAlias.isEmpty {
                        Text("警告：当前别名 \"\(selectedAlias)\" 不在 ~/.ssh/config 中")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private var manualServerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("远程服务器信息")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField("主机地址 (IP 或域名)", text: $manualHost)
                    .textFieldStyle(.roundedBorder)
                TextField("端口", text: $manualPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 68)
            }

            TextField("用户名 (可选)", text: $manualUser)
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 6) {
                TextField("私钥路径 (可选，如 ~/.ssh/id_ed25519)", text: $manualIdentityFile)
                    .textFieldStyle(.roundedBorder)
                Button("选择") {
                    chooseIdentityFile()
                }
                .controlSize(.small)
            }
        }
    }

    private var passwordSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("登录密码 (可选)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if existing?.usesPassword == true && !clearSavedPassword {
                    Button("清除已存密码") {
                        clearSavedPassword = true
                        password = ""
                    }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                }
            }

            let placeholder = (existing?.usesPassword == true && !clearSavedPassword)
                ? "已保存到 Keychain，留空保持不变"
                : "留空则使用 SSH 密钥 / ssh-agent"

            SecureField(placeholder, text: $password)
                .textFieldStyle(.roundedBorder)
                .onChange(of: password) { _, newValue in
                    if !newValue.isEmpty {
                        clearSavedPassword = false
                    }
                }
        }
    }

    private var folderMappingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("同步文件夹映射")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                Text("本地 Mac 目录")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("例如 ~/Projects/demo", text: $localPath)
                        .textFieldStyle(.roundedBorder)
                    Button("选择") {
                        chooseLocalDirectory()
                    }
                    .controlSize(.small)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("远程服务器目录")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("例如 /srv/app 或 ~/workspace", text: $remotePath)
                        .textFieldStyle(.roundedBorder)
                    Button("浏览远端") {
                        openRemoteBrowser()
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var directionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("同步方向")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("方向", selection: $direction) {
                ForEach(SyncDirection.allCases, id: \.self) { dir in
                    Text("\(dir.title) (\(dir.arrowSymbol))").tag(dir)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if direction == .bidirectional {
                Text("双向同步按文件最新修改时间优先合并（rsync -u），不同步删除文件以防误删。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Toggle("镜像删除目标端多余文件 (--delete)", isOn: $deleteExtraneous)
                    .font(.callout)

                if deleteExtraneous {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.caption)
                        Text("风险提示：目标文件夹中源端不存在的文件将被永久删除。请确认路径无误，并建议先执行「试运行预览」。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private var triggerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("触发方式")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("触发方式", selection: $triggerMode) {
                ForEach(SyncTriggerMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch triggerMode {
            case .manual:
                Text("仅在点击「同步」时手动执行。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

            case .interval:
                HStack(spacing: 8) {
                    Text("同步间隔")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if useCustomInterval {
                        TextField("秒数 (>=5)", text: $customIntervalText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 85)
                        Text("秒")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("选预设") {
                            useCustomInterval = false
                        }
                        .font(.caption2)
                        .buttonStyle(.borderless)
                    } else {
                        Picker("间隔", selection: $intervalSeconds) {
                            ForEach(SyncTaskConfig.presetIntervalsSeconds, id: \.self) { sec in
                                Text(SyncTaskConfig.formatInterval(sec)).tag(sec)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 110)

                        Button("自定义") {
                            customIntervalText = String(intervalSeconds)
                            useCustomInterval = true
                        }
                        .font(.caption2)
                        .buttonStyle(.borderless)
                    }
                }

            case .watch:
                if direction == .upload {
                    Text("通过 macOS FSEvents 实时监听本地改动，文件变更防抖后自动上传。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        Text("远端轮询间隔")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("轮询间隔", selection: $remotePollSeconds) {
                            ForEach(SyncTaskConfig.presetIntervalsSeconds, id: \.self) { sec in
                                Text(SyncTaskConfig.formatInterval(sec)).tag(sec)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 110)
                    }
                    Text(direction == .bidirectional
                        ? "本地改动由 FSEvents 实时触发上传，远端改动按上述间隔轻量轮询拉取。"
                        : "远端目录按上述间隔轻量轮询，有新改动时增量拉取到本地。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var filterSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("忽略规则")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("忽略 macOS 系统文件 (.DS_Store, ._*)", isOn: $includeDefaultMacIgnores)
                .font(.callout)

            Toggle("自动遵循目录内 .gitignore", isOn: $respectGitignore)
                .font(.callout)

            VStack(alignment: .leading, spacing: 4) {
                Text("常用排除预设")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 84), spacing: 6)],
                    alignment: .leading,
                    spacing: 6
                ) {
                    ForEach(SyncTaskConfig.commonExcludePresets, id: \.self) { preset in
                        let isSelected = selectedPresets.contains(preset)
                        Button {
                            if isSelected {
                                selectedPresets.remove(preset)
                            } else {
                                selectedPresets.insert(preset)
                            }
                        } label: {
                            Text(preset)
                                .font(.caption2.monospaced())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 3)
                                .padding(.horizontal, 6)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 5)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            TextField("自定义排除规则 (逗号分隔，如 *.tmp, build/)", text: $customExcludeText)
                .textFieldStyle(.roundedBorder)
        }
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("备注名称 (可选)", text: $name)
                .textFieldStyle(.roundedBorder)

            if triggerMode != .manual {
                Toggle("启动应用时自动开启同步", isOn: $autoStartOnLaunch)
                    .font(.callout)
            }
        }
    }

    private func chooseLocalDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.level = .floating
        let current = (localPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        if !current.isEmpty, FileManager.default.fileExists(atPath: current) {
            panel.directoryURL = URL(fileURLWithPath: current)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                localPath = SyncTaskConfig.abbreviateHomePath(url.path)
            }
        }
    }

    private func chooseIdentityFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.level = .floating
        panel.directoryURL = URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent(".ssh"))
        NSApplication.shared.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let selectedPath = panel.url?.path else { return }
            Task { @MainActor in
                manualIdentityFile = selectedPath
            }
        }
    }

    private func openRemoteBrowser() {
        validationError = nil
        do {
            let mode = try buildConnectionMode()
            let resolvedPassword = try resolveEffectivePasswordForBrowser()
            remoteBrowserSession = RemoteBrowserSession(connectionMode: mode, password: resolvedPassword)
        } catch {
            validationError = error.localizedDescription
        }
    }

    private func resolveEffectivePasswordForBrowser() throws -> String? {
        if !password.isEmpty {
            return password
        }
        if clearSavedPassword {
            return nil
        }
        guard let existing, existing.usesPassword else { return nil }
        switch KeychainStore.loadResult(for: existing.id, service: KeychainStore.syncService) {
        case .success(let secret):
            return secret
        case .failure(let error):
            throw ValidationMessageError("读取 Keychain 密码失败: \(error.localizedDescription)")
        }
    }

    private func buildConnectionMode() throws -> ConnectionMode {
        switch modeTab {
        case .sshConfig:
            let alias = selectedAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !alias.isEmpty else {
                throw ValidationMessageError("请选择一个 SSH Config 主机")
            }
            guard !alias.hasPrefix("-"), !alias.contains(where: \.isWhitespace) else {
                throw ValidationMessageError("SSH 主机别名格式无效")
            }
            return .sshConfig(alias: alias)
        case .manual:
            let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else {
                throw ValidationMessageError("请输入远程服务器地址")
            }
            guard !host.hasPrefix("-"), !host.contains(where: \.isWhitespace) else {
                throw ValidationMessageError("远程服务器地址不能以 '-' 开头或包含空白字符")
            }
            let user = manualUser.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !user.hasPrefix("-"), !user.contains(where: \.isWhitespace) else {
                throw ValidationMessageError("用户名不能以 '-' 开头或包含空白字符")
            }
            let trimmedPort = manualPort.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedPort: Int
            if trimmedPort.isEmpty {
                parsedPort = 22
            } else if let port = Int(trimmedPort), (1...65535).contains(port) {
                parsedPort = port
            } else {
                throw ValidationMessageError("请输入有效的 SSH 端口 (1-65535)")
            }
            return .manual(
                ManualServerConfig(
                    host: host,
                    port: parsedPort,
                    user: user,
                    identityFile: manualIdentityFile.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            )
        }
    }

    private func buildConfig() throws -> SyncTaskConfig {
        let connectionMode = try buildConnectionMode()

        let trimmedLocal = localPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLocal.isEmpty else {
            throw ValidationMessageError("请选择或输入本地 Mac 目录")
        }

        let trimmedRemote = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRemote.isEmpty else {
            throw ValidationMessageError("请输入或浏览选择远程服务器目录")
        }

        let effectiveInterval: Int
        if triggerMode == .interval && useCustomInterval {
            guard let parsed = Int(customIntervalText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  parsed >= 5 else {
                throw ValidationMessageError("自定义同步间隔必须为不小于 5 的整数秒")
            }
            effectiveInterval = parsed
        } else {
            effectiveInterval = intervalSeconds
        }

        var patterns: [String] = []
        if includeDefaultMacIgnores {
            patterns.append(contentsOf: SyncTaskConfig.defaultExcludePatterns)
        }
        for preset in SyncTaskConfig.commonExcludePresets where selectedPresets.contains(preset) {
            patterns.append(preset)
        }
        let customParts = customExcludeText
            .split { $0 == "," || $0 == "\n" || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for item in customParts where !patterns.contains(item) {
            patterns.append(item)
        }

        let effectivePassword = password.isEmpty ? nil : password
        let effectiveClearPassword = effectivePassword == nil ? clearSavedPassword : false

        return SyncTaskConfig(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            connectionMode: connectionMode,
            localPath: trimmedLocal,
            remotePath: trimmedRemote,
            direction: direction,
            triggerMode: triggerMode,
            intervalSeconds: effectiveInterval,
            remotePollIntervalSeconds: remotePollSeconds,
            deleteExtraneous: direction == .bidirectional ? false : deleteExtraneous,
            excludePatterns: patterns,
            respectGitignore: respectGitignore,
            autoStartOnLaunch: triggerMode == .manual ? false : autoStartOnLaunch,
            usesPassword: effectiveClearPassword ? false : (existing?.usesPassword ?? false)
        )
    }

    private func cancelDryRun() {
        dryRunToken?.cancel()
        dryRunToken = nil
        dryRunTask?.cancel()
        dryRunTask = nil
        isRunningDryRun = false
    }

    private func triggerDryRun() {
        cancelDryRun()
        validationError = nil
        let config: SyncTaskConfig
        do {
            config = try buildConfig()
        } catch {
            validationError = error.localizedDescription
            return
        }

        let token = RsyncCancellationToken()
        dryRunToken = token
        isRunningDryRun = true
        dryRunResult = nil
        let passwordOverride = password.isEmpty ? nil : password

        dryRunTask = Task {
            do {
                let result = try await onDryRun(config, passwordOverride, token)
                guard !Task.isCancelled, dryRunToken === token else { return }
                dryRunResult = result
                isRunningDryRun = false
                dryRunToken = nil
                dryRunTask = nil
            } catch let error as RsyncError {
                guard dryRunToken === token else { return }
                if case .cancelled = error {
                    // User cancelled dry-run; no error banner needed.
                } else {
                    validationError = "试运行失败: \(error.localizedDescription)"
                }
                isRunningDryRun = false
                dryRunToken = nil
                dryRunTask = nil
            } catch {
                guard !Task.isCancelled, dryRunToken === token else { return }
                validationError = "试运行失败: \(error.localizedDescription)"
                isRunningDryRun = false
                dryRunToken = nil
                dryRunTask = nil
            }
        }
    }

    private func submit(startImmediately: Bool) {
        cancelDryRun()
        validationError = nil
        let config: SyncTaskConfig
        do {
            config = try buildConfig()
        } catch {
            validationError = error.localizedDescription
            return
        }

        let effectivePassword = password.isEmpty ? nil : password
        let effectiveClearPassword = effectivePassword == nil ? clearSavedPassword : false
        onSave(config, effectivePassword, effectiveClearPassword, startImmediately)
    }
}

private struct ValidationMessageError: LocalizedError {
    let message: String
    init(_ message: String) {
        self.message = message
    }
    var errorDescription: String? { message }
}
