import AppKit
import SwiftUI

private struct PiBridgeValidationError: LocalizedError {
    let message: String
    init(_ message: String) {
        self.message = message
    }
    var errorDescription: String? { message }
}

private struct PiBridgeServerDraft {
    enum ModeTab: String, CaseIterable {
        case sshConfig = "SSH Config"
        case manual = "手动输入"
    }

    var modeTab: ModeTab
    var selectedAlias: String
    var manualHost: String
    var manualPort: String
    var manualUser: String
    var manualIdentityFile: String

    init(mode: ConnectionMode?, sshHosts: [SSHHostConfig]) {
        manualPort = "22"
        manualHost = ""
        manualUser = ""
        manualIdentityFile = ""
        selectedAlias = sshHosts.first?.alias ?? ""
        modeTab = sshHosts.isEmpty ? .manual : .sshConfig
        if let mode {
            switch mode {
            case .sshConfig(let alias):
                modeTab = .sshConfig
                selectedAlias = alias
            case .manual(let server):
                modeTab = .manual
                manualHost = server.host
                manualPort = String(server.port)
                manualUser = server.user
                manualIdentityFile = server.identityFile
            }
        }
    }

    func buildConnectionMode() throws -> ConnectionMode {
        switch modeTab {
        case .sshConfig:
            let alias = selectedAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !alias.isEmpty else {
                throw PiBridgeValidationError("请选择一个 SSH Config 主机")
            }
            guard !alias.hasPrefix("-"), !alias.contains(where: \.isWhitespace) else {
                throw PiBridgeValidationError("SSH 主机别名格式无效")
            }
            return .sshConfig(alias: alias)
        case .manual:
            let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else {
                throw PiBridgeValidationError("请输入服务器地址")
            }
            guard !host.hasPrefix("-"), !host.contains(where: \.isWhitespace) else {
                throw PiBridgeValidationError("服务器地址不能以 '-' 开头或包含空白字符")
            }
            let user = manualUser.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !user.hasPrefix("-"), !user.contains(where: \.isWhitespace) else {
                throw PiBridgeValidationError("用户名不能以 '-' 开头或包含空白字符")
            }
            let trimmedPort = manualPort.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedPort: Int
            if trimmedPort.isEmpty {
                parsedPort = 22
            } else if let port = Int(trimmedPort), (1...65535).contains(port) {
                parsedPort = port
            } else {
                throw PiBridgeValidationError("请输入有效的 SSH 端口 (1-65535)")
            }
            return .manual(ManualServerConfig(
                host: host,
                port: parsedPort,
                user: user,
                identityFile: manualIdentityFile.trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }
    }
}

struct PiBridgeView: View {
    let manager: PiBridgeManager

    @State private var server: PiBridgeServerDraft
    @State private var serverPassword: String = ""
    @State private var clearServerPassword: Bool = false
    @State private var deviceTag: String
    @State private var previewForward: Bool
    @State private var autoStartTunnel: Bool

    @State private var enableWindows: Bool
    @State private var windows: PiBridgeServerDraft
    @State private var windowsPassword: String = ""
    @State private var clearWindowsPassword: Bool = false
    @State private var windowsTag: String
    @State private var windowsAutoStart: Bool

    @State private var validationError: String?

    init(manager: PiBridgeManager) {
        self.manager = manager
        let config = manager.config
        _server = State(initialValue: PiBridgeServerDraft(mode: config?.connectionMode, sshHosts: manager.sshHosts))
        _windows = State(initialValue: PiBridgeServerDraft(mode: config?.windowsConnectionMode, sshHosts: manager.sshHosts))
        _enableWindows = State(initialValue: config?.windowsConnectionMode != nil)
        _deviceTag = State(initialValue: config?.deviceTag ?? "default")
        _previewForward = State(initialValue: config?.previewForward ?? true)
        _autoStartTunnel = State(initialValue: config?.autoStartTunnel ?? false)
        _windowsTag = State(initialValue: config?.windowsTag ?? "win")
        _windowsAutoStart = State(initialValue: config?.windowsAutoStart ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    statusSection
                    linuxSection
                    macSection
                    windowsSection
                    if let validationError {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    actionButtons
                    logSection
                }
                .padding(12)
            }
            .frame(maxHeight: 500)
            if let error = manager.persistenceError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
            if let error = manager.keychainError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("Pi 桥接")
                .font(.headline)
            Text("Linux + macOS + Windows")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                manager.reloadSSHConfig()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("重新读取 ~/.ssh/config")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(manager.state.statusText)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .textSelection(.enabled)
                if manager.state.isBusy {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            if let lastError = manager.lastError, !lastError.isEmpty {
                Text(lastError)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    }

    private var linuxSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Linux 服务端")
                .font(.subheadline.weight(.medium))
            connectionFields(draft: $server, sshHosts: manager.sshHosts)
            passwordField(
                title: "SSH 登录密码 (可选)",
                placeholder: "留空则使用 SSH 密钥 / ssh-agent",
                password: $serverPassword,
                clearSaved: $clearServerPassword,
                hasSavedPassword: manager.config?.usesPassword == true
            )
            HStack(spacing: 8) {
                Text("设备名")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("default", text: $deviceTag)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 130)
                Text("默认 default；非 default 需在 SSH 配置 SetEnv LC_PI_BRIDGE，服务端 AcceptEnv LC_*")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 16) {
                Toggle("同时转发预览端口 18943 (-L)", isOn: $previewForward)
                    .font(.callout)
                Toggle("启动时自动连接", isOn: $autoStartTunnel)
                    .font(.callout)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private var macSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("macOS 本机客户端")
                .font(.subheadline.weight(.medium))
            Text("自动编译并安装 Pi Clipboard LaunchAgent，监听 127.0.0.1:18944，并与 Linux 端自动配对。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private var windowsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("同时配置 Windows 客户端", isOn: $enableWindows)
                .font(.subheadline.weight(.medium))
            if enableWindows {
                Text("通过 SSH 登录 Windows（需开启 OpenSSH Server），自动编译并启动 Pi Clipboard、写入 DPAPI 配对密钥和开机自启。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                connectionFields(draft: $windows, sshHosts: manager.sshHosts)
                passwordField(
                    title: "Windows SSH 登录密码 (可选)",
                    placeholder: "留空则使用 SSH 密钥 / ssh-agent",
                    password: $windowsPassword,
                    clearSaved: $clearWindowsPassword,
                    hasSavedPassword: manager.config?.windowsUsesPassword == true
                )
                HStack(spacing: 8) {
                    Text("设备名")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("win", text: $windowsTag)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                    Toggle("开机自启", isOn: $windowsAutoStart)
                        .font(.callout)
                    Spacer()
                    Button("仅安装 Windows 服务") {
                        if let config = saveDraft() {
                            _ = config
                            Task { await manager.installWindowsServiceOnly() }
                        }
                    }
                    .controlSize(.small)
                    .disabled(manager.state.isBusy)
                }
                Text("Windows 连接 Linux 时请在 Windows 的 ~/.ssh/config 配置 RemoteForward 127.0.0.1:0 127.0.0.1:18944 和 SetEnv LC_PI_BRIDGE=\(windowsTag)。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func connectionFields(
        draft: Binding<PiBridgeServerDraft>,
        sshHosts: [SSHHostConfig]
    ) -> some View {
        Picker("连接方式", selection: draft.modeTab) {
            ForEach(PiBridgeServerDraft.ModeTab.allCases, id: \.self) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()

        switch draft.wrappedValue.modeTab {
        case .sshConfig:
            if sshHosts.isEmpty {
                Text("未在 ~/.ssh/config 中找到可用的 Host 配置。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Picker("主机", selection: draft.selectedAlias) {
                    ForEach(sshHosts) { host in
                        Text(host.summary.isEmpty ? host.alias : "\(host.alias) (\(host.summary))")
                            .tag(host.alias)
                    }
                }
                .labelsHidden()
            }
        case .manual:
            HStack(spacing: 8) {
                TextField("主机地址 (IP 或域名)", text: draft.manualHost)
                    .textFieldStyle(.roundedBorder)
                TextField("端口", text: draft.manualPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 64)
            }
            TextField("用户名 (可选)", text: draft.manualUser)
                .textFieldStyle(.roundedBorder)
            TextField("私钥路径 (可选，如 ~/.ssh/id_ed25519)", text: draft.manualIdentityFile)
                .textFieldStyle(.roundedBorder)
        }
    }

    @ViewBuilder
    private func passwordField(
        title: String,
        placeholder: String,
        password: Binding<String>,
        clearSaved: Binding<Bool>,
        hasSavedPassword: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if hasSavedPassword && !clearSaved.wrappedValue {
                    Button("清除已存密码") {
                        clearSaved.wrappedValue = true
                        password.wrappedValue = ""
                    }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                }
            }
            let placeholderText = (hasSavedPassword && !clearSaved.wrappedValue)
                ? "已保存到 Keychain，留空保持不变"
                : placeholder
            SecureField(placeholderText, text: password)
                .textFieldStyle(.roundedBorder)
                .onChange(of: password.wrappedValue) { _, newValue in
                    if !newValue.isEmpty {
                        clearSaved.wrappedValue = false
                    }
                }
        }
    }

    private var actionButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("保存配置") {
                    _ = saveDraft()
                }
                .controlSize(.small)

                Button("安装服务并启动") {
                    if saveDraft() != nil {
                        Task { await manager.installAllAndStart() }
                    }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(manager.state.isBusy)

                Button("仅启动隧道") {
                    if saveDraft() != nil {
                        Task { await manager.startTunnel() }
                    }
                }
                .controlSize(.small)
                .disabled(manager.state.isBusy || manager.state.isTunnelRunning)

                Button("停止") {
                    Task { await manager.stopTunnel() }
                }
                .controlSize(.small)
                .tint(.red)
                .disabled(manager.state.isBusy || !manager.state.isActive)
            }
            HStack(spacing: 8) {
                Button("导出 Windows 安装包") {
                    exportWindowsInstaller()
                }
                .controlSize(.small)
                Spacer()
                Button("清空日志") {
                    manager.clearLogs()
                }
                .controlSize(.small)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("日志")
                .font(.caption)
                .foregroundStyle(.secondary)
            if manager.logs.isEmpty {
                Text("暂无日志")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(manager.logs.suffix(30).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 130)
            }
        }
        .padding(8)
        .background(.black.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    private var statusColor: Color {
        switch manager.state {
        case .running:
            return .green
        case .connecting, .busy:
            return .orange
        case .failed:
            return .red
        case .stopped:
            return .secondary
        }
    }

    @discardableResult
    private func saveDraft() -> PiBridgeConfig? {
        validationError = nil
        do {
            let config = try buildConfig()
            let effectiveServerPassword = serverPassword.isEmpty ? nil : serverPassword
            let effectiveClearServer = effectiveServerPassword == nil ? clearServerPassword : false
            let effectiveWindowsPassword = windowsPassword.isEmpty ? nil : windowsPassword
            let effectiveClearWindows = effectiveWindowsPassword == nil ? clearWindowsPassword : false
            manager.saveConfig(
                config,
                serverPassword: effectiveServerPassword,
                clearServerPassword: effectiveClearServer,
                windowsPassword: effectiveWindowsPassword,
                clearWindowsPassword: effectiveClearWindows
            )
            serverPassword = ""
            windowsPassword = ""
            clearServerPassword = false
            clearWindowsPassword = false
            return config
        } catch {
            validationError = error.localizedDescription
            return nil
        }
    }

    private func buildConfig() throws -> PiBridgeConfig {
        let serverMode = try server.buildConnectionMode()
        let tag = deviceTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PiBridgeConfig.isValidTag(tag) else {
            throw PiBridgeValidationError("设备名只能包含字母、数字、下划线和短横线，长度 1-48")
        }

        var windowsMode: ConnectionMode?
        if enableWindows {
            windowsMode = try windows.buildConnectionMode()
            let winTag = windowsTag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard PiBridgeConfig.isValidTag(winTag) else {
                throw PiBridgeValidationError("Windows 设备名只能包含字母、数字、下划线和短横线，长度 1-48")
            }
        }
        let existing = manager.config
        let winTag = windowsTag.trimmingCharacters(in: .whitespacesAndNewlines)
        return PiBridgeConfig(
            id: existing?.id ?? UUID(),
            connectionMode: serverMode,
            deviceTag: tag,
            previewForward: previewForward,
            autoStartTunnel: autoStartTunnel,
            usesPassword: existing?.usesPassword ?? false,
            windowsConnectionMode: windowsMode,
            windowsTag: winTag.isEmpty ? "win" : winTag,
            windowsAutoStart: windowsAutoStart,
            windowsUsesPassword: existing?.windowsUsesPassword ?? false
        )
    }

    private func exportWindowsInstaller() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "导出到此目录"
        panel.message = "选择 Windows 安装包导出目录"
        panel.level = .floating
        NSApplication.shared.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                manager.exportWindowsInstaller(to: url.appendingPathComponent("ChannelHelper-PiClipboard-Windows", isDirectory: true))
            }
        }
    }
}
