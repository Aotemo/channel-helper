import AppKit
import Foundation
import Observation

@MainActor
@Observable
public final class TunnelManager {
    public private(set) var sshHosts: [SSHHostConfig] = []
    public private(set) var tunnels: [TunnelConfig] = []
    public private(set) var states: [UUID: TunnelState] = [:]
    public private(set) var logs: [UUID: [String]] = [:]
    public private(set) var launchAtLoginEnabled: Bool = false
    public private(set) var launchAtLoginError: String?
    public private(set) var persistenceError: String?
    public private(set) var keychainError: String?
    public var onSystemWakeOrNetworkChange: (@MainActor (String) -> Void)?

    private var handles: [UUID: SSHProcessHandle] = [:]
    private var stoppingHandles: [UUID: [SSHProcessHandle]] = [:]
    private var startTasks: [UUID: Task<Void, Never>] = [:]
    private var monitorTasks: [UUID: Task<Void, Never>] = [:]
    private var reconnectTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingBrowserURLs: [UUID: URL] = [:]
    private var manuallyStopped: Set<UUID> = []
    private var reconnectAttempts: [UUID: Int] = [:]
    private var hadConnected: Set<UUID> = []
    private var failedWithAuthError: Set<UUID> = []
    private var lastSessionErrors: [UUID: String] = [:]
    private var systemMonitor: SystemMonitor?
    private var didShutdown = false

    private let maxReconnectAttempts = 5
    private let maxLogLines = 80
    private let readinessTimeoutIterations = 120 // 30 seconds (120 * 250ms)

    public init() {
        ActivePIDRegistry.reapOrphanedSSHProcesses()
        reloadSSHConfig()
        let loadResult = TunnelPersistence.loadWithDiagnostics()
        tunnels = loadResult.tunnels
        persistenceError = loadResult.errorMessage
        for tunnel in tunnels {
            states[tunnel.id] = .stopped
        }
        refreshLaunchAtLoginStatus()

        let monitor = SystemMonitor { [weak self] trigger in
            self?.handleSystemWakeOrNetworkChange(trigger: trigger)
        }
        self.systemMonitor = monitor
        monitor.start()
    }

    public var activeCount: Int {
        states.values.filter { $0.isRunning }.count
    }

    public var connectedCount: Int {
        states.values.filter { $0.isConnected }.count
    }

    public func state(for id: UUID) -> TunnelState {
        states[id] ?? .stopped
    }

    public func logs(for id: UUID) -> [String] {
        logs[id] ?? []
    }

    public func reloadSSHConfig() {
        sshHosts = SSHConfigParser.loadDefaultConfig()
    }

    public func refreshLaunchAtLoginStatus() {
        launchAtLoginEnabled = LaunchAtLoginManager.isEnabled
        if LaunchAtLoginManager.requiresApproval {
            launchAtLoginError = "请在「系统设置 → 通用 → 登录项」中允许 ChannelHelper"
        } else {
            launchAtLoginError = nil
        }
    }

    public func startAutoConnectTunnels() {
        for tunnel in tunnels where tunnel.autoConnectOnLaunch {
            if !state(for: tunnel.id).isRunning {
                startTunnel(id: tunnel.id, preserveReconnectEligibility: tunnel.autoReconnect)
            }
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            try LaunchAtLoginManager.setEnabled(enabled)
            refreshLaunchAtLoginStatus()
        } catch {
            launchAtLoginEnabled = LaunchAtLoginManager.isEnabled
            let isAppBundle = Bundle.main.bundlePath.hasSuffix(".app")
            if isAppBundle {
                launchAtLoginError = "开机自启设置失败: \(error.localizedDescription)"
            } else {
                launchAtLoginError = "开机自启需以 .app 包方式运行 (\(error.localizedDescription))"
            }
        }
    }

    public func saveTunnel(
        _ config: TunnelConfig,
        password: String?,
        clearSavedPassword: Bool = false
    ) {
        var updated = config
        var keychainFailureMessage: String?

        if let password, !password.isEmpty {
            do {
                try KeychainStore.save(password: password, for: updated.id)
                updated.usesPassword = true
                keychainError = nil
            } catch {
                let message = "保存密码到 Keychain 失败: \(error.localizedDescription)"
                keychainFailureMessage = message
                keychainError = message
            }
        } else if clearSavedPassword {
            KeychainStore.delete(for: updated.id)
            updated.usesPassword = false
            keychainError = nil
        }

        failedWithAuthError.remove(updated.id)

        if let index = tunnels.firstIndex(where: { $0.id == updated.id }) {
            tunnels[index] = updated
        } else {
            tunnels.insert(updated, at: 0)
            states[updated.id] = .stopped
        }

        if let keychainFailureMessage {
            appendLog(id: updated.id, line: keychainFailureMessage)
        }
        persistTunnels()
    }

    public func deleteTunnel(id: UUID) {
        stopTunnel(id: id)
        KeychainStore.delete(for: id)
        tunnels.removeAll { $0.id == id }
        states.removeValue(forKey: id)
        logs.removeValue(forKey: id)
        manuallyStopped.remove(id)
        failedWithAuthError.remove(id)
        hadConnected.remove(id)
        reconnectAttempts.removeValue(forKey: id)
        lastSessionErrors.removeValue(forKey: id)
        pendingBrowserURLs.removeValue(forKey: id)
        persistTunnels()
    }

    public func openInBrowser(tunnelID: UUID, rule: PortForwardRule) {
        guard rule.direction == .local, let url = URL(string: rule.browserURLString) else { return }
        if state(for: tunnelID).isConnected {
            NSWorkspace.shared.open(url)
            return
        }
        pendingBrowserURLs[tunnelID] = url
        if !state(for: tunnelID).isRunning {
            startTunnel(id: tunnelID)
        }
    }

    public func startTunnel(
        id: UUID,
        passwordOverride: String? = nil,
        preserveReconnectEligibility: Bool = false
    ) {
        guard let config = tunnels.first(where: { $0.id == id }) else { return }

        startTasks[id]?.cancel()
        startTasks.removeValue(forKey: id)
        reconnectTasks[id]?.cancel()
        reconnectTasks.removeValue(forKey: id)
        monitorTasks[id]?.cancel()
        monitorTasks.removeValue(forKey: id)

        if let existingHandle = handles.removeValue(forKey: id) {
            stoppingHandles[id, default: []].append(existingHandle)
        }

        manuallyStopped.remove(id)
        reconnectAttempts[id] = 0
        lastSessionErrors.removeValue(forKey: id)

        if preserveReconnectEligibility {
            hadConnected.insert(id)
        } else {
            hadConnected.remove(id)
            failedWithAuthError.remove(id)
        }

        states[id] = .connecting

        let pendingStops = stoppingHandles[id] ?? []
        if !pendingStops.isEmpty {
            startTasks[id] = Task { [weak self] in
                for handle in pendingStops {
                    await handle.terminateAndWait()
                }
                guard !Task.isCancelled, let self, !self.manuallyStopped.contains(id) else { return }

                self.stoppingHandles[id]?.removeAll { !$0.isRunning }
                if self.stoppingHandles[id]?.isEmpty == true {
                    self.stoppingHandles.removeValue(forKey: id)
                }

                guard let latestConfig = self.tunnels.first(where: { $0.id == id }) else { return }

                // Give the kernel a short window to release listening sockets after ssh exits.
                for _ in 0..<10 {
                    let allFree = latestConfig.forwards.allSatisfy {
                        PortChecker.isPortAvailable(bindAddress: $0.localBindAddress, port: $0.localPort)
                    }
                    if allFree { break }
                    try? await Task.sleep(for: .milliseconds(100))
                    if Task.isCancelled || self.manuallyStopped.contains(id) { return }
                }

                self.startTasks.removeValue(forKey: id)
                guard let currentConfig = self.tunnels.first(where: { $0.id == id }) else { return }
                self.launchAttempt(config: currentConfig, passwordOverride: passwordOverride)
            }
        } else {
            launchAttempt(config: config, passwordOverride: passwordOverride)
        }
    }

    public func stopTunnel(id: UUID) {
        manuallyStopped.insert(id)
        pendingBrowserURLs.removeValue(forKey: id)
        startTasks[id]?.cancel()
        startTasks.removeValue(forKey: id)
        reconnectTasks[id]?.cancel()
        reconnectTasks.removeValue(forKey: id)
        monitorTasks[id]?.cancel()
        monitorTasks.removeValue(forKey: id)
        reconnectAttempts.removeValue(forKey: id)
        hadConnected.remove(id)
        lastSessionErrors.removeValue(forKey: id)

        if let handle = handles.removeValue(forKey: id) {
            stoppingHandles[id, default: []].append(handle)
            handle.terminate()
            appendLog(id: id, line: "已手动关闭隧道")
        }
        if let pending = stoppingHandles[id] {
            for handle in pending where handle.isRunning {
                handle.terminate()
            }
        }
        states[id] = .stopped
    }

    public func stopAllTunnels() {
        let activeIDs = Array(
            Set(handles.keys)
                .union(stoppingHandles.keys)
                .union(startTasks.keys)
                .union(reconnectTasks.keys)
                .union(monitorTasks.keys)
        )
        for id in activeIDs {
            stopTunnel(id: id)
        }
    }

    public func shutdown() {
        guard !didShutdown else { return }
        didShutdown = true

        systemMonitor?.stop()
        for task in startTasks.values { task.cancel() }
        for task in reconnectTasks.values { task.cancel() }
        for task in monitorTasks.values { task.cancel() }
        startTasks.removeAll()
        reconnectTasks.removeAll()
        monitorTasks.removeAll()
        pendingBrowserURLs.removeAll()

        var allHandles: [SSHProcessHandle] = Array(handles.values)
        for list in stoppingHandles.values {
            allHandles.append(contentsOf: list)
        }
        handles.removeAll()
        stoppingHandles.removeAll()
        for id in states.keys {
            states[id] = .stopped
        }

        SSHProcessHandle.terminateAllSynchronously(allHandles)
        SSHProcessRunner.cleanupTempDirectory()
    }

    public func clearLogs(for id: UUID) {
        logs[id] = []
    }

    private func handleSystemWakeOrNetworkChange(trigger: SystemMonitor.ReconnectTrigger) {
        onSystemWakeOrNetworkChange?(trigger.reason)
        for tunnel in tunnels where tunnel.autoReconnect {
            guard !manuallyStopped.contains(tunnel.id) else { continue }
            let currentState = state(for: tunnel.id)
            switch currentState {
            case .connected, .connecting, .reconnecting:
                appendLog(id: tunnel.id, line: "\(trigger.reason)，正在快速重连...")
                startTunnel(id: tunnel.id, preserveReconnectEligibility: true)
            case .failed:
                if trigger.includeFailed && !failedWithAuthError.contains(tunnel.id) {
                    appendLog(id: tunnel.id, line: "\(trigger.reason)，正在尝试恢复连接...")
                    startTunnel(id: tunnel.id, preserveReconnectEligibility: true)
                }
            case .stopped:
                break
            }
        }
    }

    private func launchAttempt(config: TunnelConfig, passwordOverride: String? = nil) {
        let id = config.id
        let attempt = reconnectAttempts[id] ?? 0
        lastSessionErrors.removeValue(forKey: id)
        if attempt == 0 {
            states[id] = .connecting
        } else {
            states[id] = .reconnecting(attempt: attempt, lastError: nil)
        }

        let resolvedPassword: String?
        if let passwordOverride, !passwordOverride.isEmpty {
            resolvedPassword = passwordOverride
        } else if config.usesPassword {
            switch KeychainStore.loadResult(for: id) {
            case .success(let secret):
                if secret == nil {
                    appendLog(id: id, line: "未在 Keychain 中找到已存密码，将尝试密钥认证")
                }
                resolvedPassword = secret
            case .failure(let error):
                let message = "读取密码失败: \(error.localizedDescription)"
                pendingBrowserURLs.removeValue(forKey: id)
                appendLog(id: id, line: message)
                states[id] = .failed(message)
                return
            }
        } else {
            resolvedPassword = nil
        }

        appendLog(id: id, line: "正在建立隧道 \(config.forwardsSummary) -> \(config.connectionMode.displayTarget)")

        do {
            let handle = try SSHProcessRunner.launch(
                config: config,
                password: resolvedPassword,
                onLog: { [weak self] line in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.appendLog(id: id, line: line)
                        }
                    }
                },
                onExit: { [weak self] exitedPID, exitCode, recentOutputLines in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.handleProcessExit(
                                id: id,
                                pid: exitedPID,
                                exitCode: exitCode,
                                recentOutputLines: recentOutputLines
                            )
                        }
                    }
                }
            )
            handles[id] = handle
            startReadinessMonitor(config: config, handle: handle)
        } catch {
            let message = error.localizedDescription
            pendingBrowserURLs.removeValue(forKey: id)
            appendLog(id: id, line: message)
            states[id] = .failed(message)
        }
    }

    private func startReadinessMonitor(config: TunnelConfig, handle: SSHProcessHandle) {
        let id = config.id
        let maxIterations = readinessTimeoutIterations
        monitorTasks[id]?.cancel()
        monitorTasks[id] = Task { [weak self] in
            for _ in 0..<maxIterations {
                if Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled { return }
                guard let self, self.handles[id] === handle else { return }
                guard handle.isRunning else { return }

                let localForwards = config.forwards.filter { $0.direction == .local }
                let allBound = localForwards.allSatisfy {
                    PortChecker.isPortBound(bindAddress: $0.localBindAddress, port: $0.localPort)
                }
                if allBound {
                    if config.forwards.contains(where: { $0.direction == .remote }) {
                        try? await Task.sleep(for: .milliseconds(600))
                        if Task.isCancelled { return }
                        guard let self, self.handles[id] === handle, handle.isRunning else { return }
                    }
                    self.markConnected(config: config, handle: handle)
                    return
                }
            }

            guard let self, self.handles[id] === handle, handle.isRunning else { return }
            let timeoutMessage = "连接超时：本地端口未在预期时间内就绪"
            self.lastSessionErrors[id] = timeoutMessage
            self.appendLog(id: id, line: timeoutMessage)
            handle.terminate()
        }
    }

    private func markConnected(config: TunnelConfig, handle: SSHProcessHandle) {
        let id = config.id
        handle.cleanupAskPassFiles()
        hadConnected.insert(id)
        failedWithAuthError.remove(id)
        reconnectAttempts[id] = 0
        lastSessionErrors.removeValue(forKey: id)
        states[id] = .connected(pid: handle.pid, since: Date())
        let endpoints = config.forwards.map(\.localEndpoint).joined(separator: ", ")
        appendLog(id: id, line: "隧道已建立 (本地监听 \(endpoints), PID \(handle.pid))")

        if let pendingURL = pendingBrowserURLs.removeValue(forKey: id) {
            NSWorkspace.shared.open(pendingURL)
        }
    }

    private func handleProcessExit(
        id: UUID,
        pid: Int32,
        exitCode: Int32,
        recentOutputLines: [String]
    ) {
        if var pending = stoppingHandles[id] {
            pending.removeAll { $0.pid == pid }
            if pending.isEmpty {
                stoppingHandles.removeValue(forKey: id)
            } else {
                stoppingHandles[id] = pending
            }
        }

        guard handles[id]?.pid == pid else {
            return
        }

        monitorTasks[id]?.cancel()
        monitorTasks.removeValue(forKey: id)
        handles.removeValue(forKey: id)

        if manuallyStopped.contains(id) {
            states[id] = .stopped
            return
        }

        let sessionError = lastSessionErrors.removeValue(forKey: id)
        let authErrorLine = recentOutputLines.last(where: isAuthenticationError)
        let lastOutputLine = recentOutputLines.last
        let recentError: String
        if let authErrorLine, !authErrorLine.isEmpty {
            recentError = authErrorLine
        } else if let lastOutputLine, !lastOutputLine.isEmpty {
            recentError = lastOutputLine
        } else if let sessionError, !sessionError.isEmpty {
            recentError = sessionError
        } else {
            recentError = "ssh 进程退出 (code \(exitCode))"
        }
        appendLog(id: id, line: "进程退出 (code \(exitCode))")

        guard let config = tunnels.first(where: { $0.id == id }) else {
            states[id] = .stopped
            return
        }

        let isAuthFailure = authErrorLine != nil || isAuthenticationError(recentError)
        if isAuthFailure {
            failedWithAuthError.insert(id)
        }

        let shouldReconnect = config.autoReconnect && !isAuthFailure && hadConnected.contains(id)
        let nextAttempt = (reconnectAttempts[id] ?? 0) + 1

        if shouldReconnect && nextAttempt <= maxReconnectAttempts {
            reconnectAttempts[id] = nextAttempt
            states[id] = .reconnecting(attempt: nextAttempt, lastError: recentError)
            let delaySeconds = min(30, Int(pow(2.0, Double(nextAttempt))))
            appendLog(id: id, line: "连接断开，\(delaySeconds) 秒后尝试第 \(nextAttempt) 次重连...")
            reconnectTasks[id] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delaySeconds))
                guard !Task.isCancelled, let self else { return }
                self.reconnectTasks.removeValue(forKey: id)
                guard !self.manuallyStopped.contains(id) else { return }
                guard let latestConfig = self.tunnels.first(where: { $0.id == id }) else { return }
                self.launchAttempt(config: latestConfig)
            }
        } else {
            pendingBrowserURLs.removeValue(forKey: id)
            states[id] = .failed(recentError)
        }
    }

    private func isAuthenticationError(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("permission denied")
            || lowered.contains("authentication failed")
            || lowered.contains("too many authentication failures")
            || lowered.contains("host key verification failed")
    }

    private func appendLog(id: UUID, line: String) {
        guard tunnels.contains(where: { $0.id == id }) else { return }
        let timestamp = Self.timeFormatter.string(from: Date())
        var list = logs[id] ?? []
        list.append("[\(timestamp)] \(line)")
        if list.count > maxLogLines {
            list.removeFirst(list.count - maxLogLines)
        }
        logs[id] = list
    }

    private func persistTunnels() {
        do {
            try TunnelPersistence.save(tunnels)
            persistenceError = nil
        } catch {
            persistenceError = "保存配置失败: \(error.localizedDescription)"
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
