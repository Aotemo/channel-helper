import AppKit
import SwiftUI

struct TunnelEditorView: View {
    let sshHosts: [SSHHostConfig]
    let existing: TunnelConfig?
    let existingIsRunning: Bool
    let onCancel: () -> Void
    let onSave: (_ config: TunnelConfig, _ password: String?, _ clearPassword: Bool, _ startImmediately: Bool) -> Void

    private enum ModeTab: String, CaseIterable {
        case sshConfig = "SSH Config"
        case manual = "手动输入"
    }

    private struct ForwardDraft: Identifiable {
        var id: UUID
        var direction: ForwardDirection
        var localBindAddress: String
        var localPort: String
        var remoteHost: String
        var remotePort: String
        var browserScheme: BrowserScheme
        var didEditLocalPort: Bool
        var didEditScheme: Bool

        init(
            id: UUID = UUID(),
            direction: ForwardDirection = .local,
            localBindAddress: String = "127.0.0.1",
            localPort: String = "",
            remoteHost: String = "127.0.0.1",
            remotePort: String = "",
            browserScheme: BrowserScheme = .http,
            didEditLocalPort: Bool = false,
            didEditScheme: Bool = false
        ) {
            self.id = id
            self.direction = direction
            self.localBindAddress = localBindAddress
            self.localPort = localPort
            self.remoteHost = remoteHost
            self.remotePort = remotePort
            self.browserScheme = browserScheme
            self.didEditLocalPort = didEditLocalPort
            self.didEditScheme = didEditScheme
        }
    }

    private struct PortCheckRequest: Equatable, Sendable {
        let id: UUID
        let bindAddress: String
        let port: Int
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
    @State private var forwardDrafts: [ForwardDraft]
    @State private var autoReconnect: Bool
    @State private var autoConnectOnLaunch: Bool
    @State private var validationError: String?
    @State private var portIssueByDraftID: [UUID: PortChecker.PortBindStatus] = [:]
    @State private var hasCheckedPortsOnce: Bool = false

    init(
        sshHosts: [SSHHostConfig],
        existing: TunnelConfig?,
        existingIsRunning: Bool = false,
        onCancel: @escaping () -> Void,
        onSave: @escaping (_ config: TunnelConfig, _ password: String?, _ clearPassword: Bool, _ startImmediately: Bool) -> Void
    ) {
        self.sshHosts = sshHosts
        self.existing = existing
        self.existingIsRunning = existingIsRunning
        self.onCancel = onCancel
        self.onSave = onSave

        if let existing {
            _name = State(initialValue: existing.name)
            _autoReconnect = State(initialValue: existing.autoReconnect)
            _autoConnectOnLaunch = State(initialValue: existing.autoConnectOnLaunch)
            _forwardDrafts = State(
                initialValue: existing.forwards.map { rule in
                    ForwardDraft(
                        id: rule.id,
                        direction: rule.direction,
                        localBindAddress: rule.localBindAddress,
                        localPort: String(rule.localPort),
                        remoteHost: rule.remoteHost,
                        remotePort: String(rule.remotePort),
                        browserScheme: rule.browserScheme,
                        didEditLocalPort: true,
                        didEditScheme: true
                    )
                }
            )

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
            _forwardDrafts = State(initialValue: [ForwardDraft()])
            _autoReconnect = State(initialValue: true)
            _autoConnectOnLaunch = State(initialValue: false)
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

    private struct RunningBinding: Sendable {
        let address: String
        let port: Int
    }

    private var existingRunningBindings: [RunningBinding] {
        guard existingIsRunning, let existing else { return [] }
        return existing.forwards
            .filter { $0.direction == .local }
            .map { RunningBinding(address: $0.localBindAddress, port: $0.localPort) }
    }

    private var portCheckRequests: [PortCheckRequest] {
        forwardDrafts.compactMap { draft in
            guard draft.direction == .local,
                  let port = Int(draft.localPort.trimmingCharacters(in: .whitespacesAndNewlines)),
                  (1...65535).contains(port) else {
                return nil
            }
            return PortCheckRequest(id: draft.id, bindAddress: draft.localBindAddress, port: port)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(existing == nil ? "新建本地转发隧道" : "编辑隧道")
                    .font(.headline)
                Spacer()
                Button("返回") {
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
                    portForwardSection
                    optionsSection

                    if let validationError {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 420)

            Divider()

            HStack {
                Button("取消") {
                    onCancel()
                }
                Spacer()
                Button("仅保存") {
                    submit(startImmediately: false)
                }
                Button("保存并连接") {
                    submit(startImmediately: true)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .task(id: portCheckRequests) {
            await refreshPortConflicts(for: portCheckRequests)
        }
    }

    private func refreshPortConflicts(for requests: [PortCheckRequest]) async {
        if hasCheckedPortsOnce {
            try? await Task.sleep(for: .milliseconds(180))
            if Task.isCancelled { return }
        }
        hasCheckedPortsOnce = true

        let runningBindings = existingRunningBindings
        let issues = await Task.detached(priority: .utility) {
            var result: [UUID: PortChecker.PortBindStatus] = [:]
            for (idx, req) in requests.enumerated() {
                let duplicateInForm = requests.enumerated().contains { otherIdx, other in
                    otherIdx != idx && PortChecker.bindingsConflict(
                        addressA: req.bindAddress,
                        portA: req.port,
                        addressB: other.bindAddress,
                        portB: other.port
                    )
                }
                if duplicateInForm {
                    result[req.id] = .inUse
                    continue
                }

                let ownedBySelf = runningBindings.contains { binding in
                    PortChecker.bindingsConflict(
                        addressA: req.bindAddress,
                        portA: req.port,
                        addressB: binding.address,
                        portB: binding.port
                    )
                }
                if ownedBySelf {
                    continue
                }

                let status = PortChecker.portBindStatus(bindAddress: req.bindAddress, port: req.port)
                if status != .available {
                    result[req.id] = status
                }
            }
            return result
        }.value

        if !Task.isCancelled {
            portIssueByDraftID = issues
        }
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

    private var portForwardSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("端口转发 (-L 本地 / -R 远程，复用同一连接)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    forwardDrafts.append(ForwardDraft())
                } label: {
                    Label("添加端口", systemImage: "plus")
                }
                .font(.caption)
                .controlSize(.mini)
                .buttonStyle(.bordered)
            }

            ForEach($forwardDrafts) { $draft in
                forwardRow(
                    draft: $draft,
                    canRemove: forwardDrafts.count > 1,
                    portIssue: portIssueByDraftID[draft.id]
                )
            }
        }
    }

    @ViewBuilder
    private func forwardRow(
        draft: Binding<ForwardDraft>,
        canRemove: Bool,
        portIssue: PortChecker.PortBindStatus?
    ) -> some View {
        let draftID = draft.wrappedValue.id
        let currentBind = draft.wrappedValue.localBindAddress
        let bindOptions: [String] = {
            var options = ["127.0.0.1", "0.0.0.0"]
            if !currentBind.isEmpty && !options.contains(currentBind) {
                options.append(currentBind)
            }
            return options
        }()

        let isRemote = draft.wrappedValue.direction == .remote

        VStack(alignment: .leading, spacing: 6) {
            Picker("转发方向", selection: Binding(
                get: { draft.wrappedValue.direction },
                set: { newValue in
                    draft.wrappedValue.direction = newValue
                    if newValue == .remote, !draft.wrappedValue.didEditLocalPort {
                        draft.wrappedValue.localPort = "0"
                    } else if newValue == .local, draft.wrappedValue.localPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                        draft.wrappedValue.localPort = ""
                    }
                }
            )) {
                ForEach(ForwardDirection.allCases, id: \.self) { direction in
                    Text(direction.title).tag(direction)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .font(.caption2)

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(isRemote ? "远程监听" : "本地监听")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Picker("监听地址", selection: draft.localBindAddress) {
                        ForEach(bindOptions, id: \.self) { addr in
                            Text(addr).tag(addr)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 92)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(isRemote ? "远程端口" : "本地端口")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField(isRemote ? "0" : "8080", text: Binding(
                        get: { draft.wrappedValue.localPort },
                        set: { newValue in
                            draft.wrappedValue.localPort = newValue
                            draft.wrappedValue.didEditLocalPort = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 62)
                }

                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 14)

                VStack(alignment: .leading, spacing: 2) {
                    Text(isRemote ? "本机目标" : "远程主机")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("127.0.0.1", text: draft.remoteHost)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(isRemote ? "目标端口" : "远程端口")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("80", text: Binding(
                        get: { draft.wrappedValue.remotePort },
                        set: { newValue in
                            draft.wrappedValue.remotePort = newValue
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            if draft.wrappedValue.direction == .local, !draft.wrappedValue.didEditLocalPort {
                                draft.wrappedValue.localPort = trimmed
                            }
                            if draft.wrappedValue.direction == .local, !draft.wrappedValue.didEditScheme, let port = Int(trimmed) {
                                draft.wrappedValue.browserScheme = BrowserScheme.defaultScheme(forRemotePort: port)
                            }
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 62)
                }

                if canRemove {
                    Button {
                        forwardDrafts.removeAll { $0.id == draftID }
                    } label: {
                        Image(systemName: "minus.circle")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .padding(.top, 14)
                    .help("移除此端口映射")
                }
            }

            HStack(spacing: 8) {
                if isRemote {
                    Text("远程端口填 0 时由 SSH 自动分配；方向为 -R 时左侧监听在服务器，右侧目标是本机服务。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("浏览器协议")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Picker("协议", selection: Binding(
                        get: { draft.wrappedValue.browserScheme },
                        set: { newValue in
                            draft.wrappedValue.browserScheme = newValue
                            draft.wrappedValue.didEditScheme = true
                        }
                    )) {
                        ForEach(BrowserScheme.allCases, id: \.self) { scheme in
                            Text(scheme.rawValue).tag(scheme)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 110)
                }

                Spacer()

                if !isRemote, let portIssue {
                    Text(portIssue == .permissionDenied ? "需管理员权限 (<1024)" : "端口已占用")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Button("换空闲端口") {
                        assignFreePort(for: draftID)
                    }
                    .font(.caption2)
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
    }

    private func assignFreePort(for draftID: UUID) {
        guard let index = forwardDrafts.firstIndex(where: { $0.id == draftID }) else { return }
        let usedInForm = Set(
            forwardDrafts
                .filter { $0.id != draftID }
                .compactMap { Int($0.localPort.trimmingCharacters(in: .whitespacesAndNewlines)) }
        )
        let current = Int(forwardDrafts[index].localPort.trimmingCharacters(in: .whitespacesAndNewlines))
        let preferred = current.map { $0 + 1 }
        if let freePort = PortChecker.findAvailablePort(
            bindAddress: forwardDrafts[index].localBindAddress,
            preferredPort: preferred,
            excluding: usedInForm
        ) {
            forwardDrafts[index].localPort = String(freePort)
            forwardDrafts[index].didEditLocalPort = true
        }
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("备注名称 (可选)", text: $name)
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 16) {
                Toggle("断线自动重连", isOn: $autoReconnect)
                    .font(.callout)
                Toggle("启动时自动连接", isOn: $autoConnectOnLaunch)
                    .font(.callout)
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
        let sshDir = URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent(".ssh"))
        panel.directoryURL = sshDir
        NSApplication.shared.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let selectedPath = panel.url?.path else { return }
            Task { @MainActor in
                manualIdentityFile = selectedPath
            }
        }
    }

    private func submit(startImmediately: Bool) {
        validationError = nil

        var rules: [PortForwardRule] = []

        for (idx, draft) in forwardDrafts.enumerated() {
            let portRange = draft.direction == .remote ? 0...65535 : 1...65535
            guard let parsedLocalPort = Int(draft.localPort.trimmingCharacters(in: .whitespacesAndNewlines)),
                  portRange.contains(parsedLocalPort) else {
                let label = draft.direction == .remote ? "远程监听端口" : "本地端口"
                validationError = "第 \(idx + 1) 组\(label)无效 (\(portRange.lowerBound)-\(portRange.upperBound))"
                return
            }

            let trimmedRemoteHost = draft.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRemoteHost.isEmpty, !trimmedRemoteHost.contains(where: \.isWhitespace) else {
                let label = draft.direction == .remote ? "本机目标地址" : "远程主机"
                validationError = "第 \(idx + 1) 组\(label)不能为空或包含空白字符"
                return
            }

            guard let parsedRemotePort = Int(draft.remotePort.trimmingCharacters(in: .whitespacesAndNewlines)),
                  (1...65535).contains(parsedRemotePort) else {
                let label = draft.direction == .remote ? "目标端口" : "远程端口"
                validationError = "第 \(idx + 1) 组\(label)无效 (1-65535)"
                return
            }

            let candidate = PortForwardRule(
                id: draft.id,
                localBindAddress: draft.localBindAddress,
                localPort: parsedLocalPort,
                remoteHost: trimmedRemoteHost,
                remotePort: parsedRemotePort,
                browserScheme: draft.browserScheme,
                direction: draft.direction
            )

            if rules.contains(where: { SSHProcessRunner.hasLocalPortConflict($0, candidate) }) {
                let side = draft.direction == .remote ? "远程监听端口" : "本地端口"
                validationError = "\(side) \(draft.localBindAddress):\(parsedLocalPort) 与其他转发规则冲突"
                return
            }

            rules.append(candidate)
        }

        let connectionMode: ConnectionMode
        switch modeTab {
        case .sshConfig:
            let alias = selectedAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !alias.isEmpty else {
                validationError = "请选择一个 SSH Config 主机"
                return
            }
            guard !alias.hasPrefix("-"), !alias.contains(where: \.isWhitespace) else {
                validationError = "SSH 主机别名格式无效"
                return
            }
            connectionMode = .sshConfig(alias: alias)
        case .manual:
            let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else {
                validationError = "请输入远程服务器地址"
                return
            }
            guard !host.hasPrefix("-"), !host.contains(where: \.isWhitespace) else {
                validationError = "远程服务器地址不能以 '-' 开头或包含空白字符"
                return
            }
            let user = manualUser.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !user.hasPrefix("-"), !user.contains(where: \.isWhitespace) else {
                validationError = "用户名不能以 '-' 开头或包含空白字符"
                return
            }
            let trimmedSSHPort = manualPort.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedSSHPort: Int
            if trimmedSSHPort.isEmpty {
                parsedSSHPort = 22
            } else if let port = Int(trimmedSSHPort), (1...65535).contains(port) {
                parsedSSHPort = port
            } else {
                validationError = "请输入有效的 SSH 端口 (1-65535)"
                return
            }
            connectionMode = .manual(
                ManualServerConfig(
                    host: host,
                    port: parsedSSHPort,
                    user: user,
                    identityFile: manualIdentityFile.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            )
        }

        let effectivePassword = password.isEmpty ? nil : password
        let effectiveClearPassword = effectivePassword == nil ? clearSavedPassword : false

        let config = TunnelConfig(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            connectionMode: connectionMode,
            forwards: rules,
            autoReconnect: autoReconnect,
            autoConnectOnLaunch: autoConnectOnLaunch,
            usesPassword: effectiveClearPassword ? false : (existing?.usesPassword ?? false)
        )

        onSave(config, effectivePassword, effectiveClearPassword, startImmediately)
    }
}
