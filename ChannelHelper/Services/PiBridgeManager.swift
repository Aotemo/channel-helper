import AppKit
import Foundation
import Observation

public enum PiBridgeState: Equatable, Sendable {
    case stopped
    case busy(String)
    case connecting
    case running(port: Int, pid: Int32)
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .busy, .connecting, .running:
            return true
        case .stopped, .failed:
            return false
        }
    }

    public var isTunnelRunning: Bool {
        if case .running = self { return true }
        return false
    }

    public var isBusy: Bool {
        if case .busy = self { return true }
        return false
    }

    public var statusText: String {
        switch self {
        case .stopped:
            return "未启动"
        case .busy(let phase):
            return phase
        case .connecting:
            return "正在建立隧道..."
        case .running(let port, let pid):
            return "运行中 (127.0.0.1:\(port) -> 本机 18944, PID \(pid))"
        case .failed(let message):
            return "失败: \(message)"
        }
    }
}

@MainActor
@Observable
public final class PiBridgeManager {
    public private(set) var config: PiBridgeConfig?
    public private(set) var sshHosts: [SSHHostConfig] = []
    public private(set) var state: PiBridgeState = .stopped
    public private(set) var logs: [String] = []
    public private(set) var lastError: String?
    public private(set) var persistenceError: String?
    public private(set) var keychainError: String?

    private var handle: SSHProcessHandle?
    private var controlPath: String?
    private var allocatedPort: Int?
    private let maxLogLines = 120

    public init() {
        reloadSSHConfig()
        let loaded = PiBridgePersistence.loadWithDiagnostics()
        config = loaded.config
        persistenceError = loaded.errorMessage
    }

    public var isRunningTunnel: Bool {
        state.isTunnelRunning
    }

    public func reloadSSHConfig() {
        sshHosts = SSHConfigParser.loadDefaultConfig()
    }

    public func clearLogs() {
        logs = []
    }

    public func saveConfig(
        _ updated: PiBridgeConfig,
        serverPassword: String?,
        clearServerPassword: Bool,
        windowsPassword: String?,
        clearWindowsPassword: Bool
    ) {
        var value = updated
        keychainError = nil

        if let password = serverPassword, !password.isEmpty {
            do {
                try KeychainStore.save(password: password, for: value.id, service: KeychainStore.piBridgeService)
                value.usesPassword = true
            } catch {
                let message = "保存 Linux SSH 密码失败: \(error.localizedDescription)"
                keychainError = message
                appendLog(message)
            }
        } else if clearServerPassword {
            KeychainStore.delete(for: value.id, service: KeychainStore.piBridgeService)
            value.usesPassword = false
        }

        if let password = windowsPassword, !password.isEmpty {
            do {
                try KeychainStore.save(password: password, for: value.id, service: KeychainStore.piBridgeWindowsService)
                value.windowsUsesPassword = true
            } catch {
                let message = "保存 Windows SSH 密码失败: \(error.localizedDescription)"
                keychainError = message
                appendLog(message)
            }
        } else if clearWindowsPassword {
            KeychainStore.delete(for: value.id, service: KeychainStore.piBridgeWindowsService)
            value.windowsUsesPassword = false
        }

        config = value
        persistConfig()
    }

    public func autoStartIfNeeded() async {
        guard let config, config.autoStartTunnel else { return }
        await startTunnel()
    }

    public func installAllAndStart() async {
        guard let config else {
            state = .failed("请先保存 Pi Bridge 配置")
            return
        }
        guard !state.isBusy, state != .connecting else { return }
        if handle != nil {
            await terminateHandle(unregister: true)
        }

        lastError = nil
        state = .busy("准备安装服务...")
        let onLog: @Sendable (String) -> Void = { [weak self] line in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.appendLog(line)
                }
            }
        }

        do {
            guard PiBridgeConfig.isValidTag(config.deviceTag) else {
                throw PiBridgeError.failed("macOS 设备名无效: \(config.deviceTag)")
            }
            if config.windowsConnectionMode != nil {
                guard PiBridgeConfig.isValidTag(config.windowsTag) else {
                    throw PiBridgeError.failed("Windows 设备名无效: \(config.windowsTag)")
                }
            }
            let serverPassword = try resolveServerPassword(config)

            state = .busy("安装 Linux 远端服务...")
            try await PiBridgeService.installLinuxServices(
                connectionMode: config.connectionMode,
                password: serverPassword,
                onLog: onLog
            )

            state = .busy("配对 macOS 与 Linux...")
            let macKey = PiBridgeService.randomKey()
            let macKeyHex = PiBridgeService.hexString(macKey)
            try await PiBridgeService.pairRemote(
                connectionMode: config.connectionMode,
                password: serverPassword,
                tag: config.deviceTag,
                keyHex: macKeyHex
            )

            state = .busy("安装 macOS 本机服务...")
            let macLabel = config.serverLabel
            try await Task.detached(priority: .userInitiated) {
                try PiBridgeService.installLocalMacService(
                    peerKey: macKey,
                    serverLabel: macLabel,
                    onLog: onLog
                )
            }.value

            if let windowsMode = config.windowsConnectionMode {
                state = .busy("安装 Windows 客户端服务...")
                let windowsPassword = try resolveWindowsPassword(config)
                let windowsKey = PiBridgeService.randomKey()
                let windowsKeyHex = PiBridgeService.hexString(windowsKey)
                try await PiBridgeService.pairRemote(
                    connectionMode: config.connectionMode,
                    password: serverPassword,
                    tag: config.windowsTag,
                    keyHex: windowsKeyHex
                )
                try await PiBridgeService.installWindowsService(
                    connectionMode: windowsMode,
                    password: windowsPassword,
                    serverLabel: macLabel,
                    keyHex: windowsKeyHex,
                    autoStart: config.windowsAutoStart,
                    onLog: onLog
                )
            }

            try await startTunnelInternal(config: config, serverPassword: serverPassword)
        } catch {
            let message = error.localizedDescription
            lastError = message
            appendLog("安装/启动失败: \(message)")
            await cleanupFailedStart()
            state = .failed(message)
        }
    }

    public func installWindowsServiceOnly() async {
        guard let config, let windowsMode = config.windowsConnectionMode else {
            state = .failed("请先保存配置并启用 Windows 客户端")
            return
        }
        guard !state.isBusy else { return }
        let previousState: PiBridgeState? = state.isTunnelRunning ? state : nil
        lastError = nil
        state = .busy("安装 Windows 客户端服务...")
        let onLog: @Sendable (String) -> Void = { [weak self] line in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.appendLog(line)
                }
            }
        }
        do {
            guard PiBridgeConfig.isValidTag(config.windowsTag) else {
                throw PiBridgeError.failed("Windows 设备名无效: \(config.windowsTag)")
            }
            let serverPassword = try resolveServerPassword(config)
            let windowsPassword = try resolveWindowsPassword(config)
            let windowsKey = PiBridgeService.randomKey()
            let windowsKeyHex = PiBridgeService.hexString(windowsKey)
            try await PiBridgeService.pairRemote(
                connectionMode: config.connectionMode,
                password: serverPassword,
                tag: config.windowsTag,
                keyHex: windowsKeyHex
            )
            try await PiBridgeService.installWindowsService(
                connectionMode: windowsMode,
                password: windowsPassword,
                serverLabel: config.serverLabel,
                keyHex: windowsKeyHex,
                autoStart: config.windowsAutoStart,
                onLog: onLog
            )
            state = previousState ?? .stopped
        } catch {
            let message = error.localizedDescription
            lastError = message
            appendLog("安装 Windows 服务失败: \(message)")
            state = previousState ?? .failed(message)
        }
    }

    public func startTunnel() async {
        guard let config else {
            state = .failed("请先保存 Pi Bridge 配置")
            return
        }
        guard !state.isActive else { return }
        lastError = nil
        do {
            let serverPassword = try resolveServerPassword(config)
            if handle != nil {
                await terminateHandle(unregister: true)
            }
            try await startTunnelInternal(config: config, serverPassword: serverPassword)
        } catch {
            let message = error.localizedDescription
            lastError = message
            appendLog("启动隧道失败: \(message)")
            await cleanupFailedStart()
            state = .failed(message)
        }
    }

    public func stopTunnel() async {
        guard !state.isBusy else { return }
        await terminateHandle(unregister: true)
        state = .stopped
        appendLog("已停止 Pi Bridge 隧道")
    }

    public func exportWindowsInstaller(to directory: URL) {
        do {
            try PiBridgeService.exportWindowsInstaller(to: directory)
            appendLog("已导出 Windows 安装包到 \(directory.path)")
            lastError = nil
        } catch {
            let message = error.localizedDescription
            lastError = message
            appendLog("导出 Windows 安装包失败: \(message)")
        }
    }

    public func shutdown() {
        handle?.terminate()
        handle = nil
        if let controlPath {
            try? FileManager.default.removeItem(atPath: controlPath)
        }
        controlPath = nil
        allocatedPort = nil
        state = .stopped
    }

    // MARK: - Tunnel lifecycle

    private func startTunnelInternal(config: PiBridgeConfig, serverPassword: String?) async throws {
        guard PiBridgeConfig.isValidTag(config.deviceTag) else {
            throw PiBridgeError.failed("设备名无效: \(config.deviceTag)")
        }
        guard PortChecker.isPortBound(bindAddress: "127.0.0.1", port: 18944) else {
            throw PiBridgeError.failed("本机 Pi Clipboard 服务未运行（127.0.0.1:18944 未监听），请先安装或启动本机服务")
        }

        var forwards: [PortForwardRule] = []
        if config.previewForward {
            forwards.append(PortForwardRule(
                localBindAddress: "127.0.0.1",
                localPort: 18943,
                remoteHost: "127.0.0.1",
                remotePort: 18943,
                browserScheme: .http,
                direction: .local
            ))
        }
        forwards.append(PortForwardRule(
            localBindAddress: "127.0.0.1",
            localPort: 0,
            remoteHost: "127.0.0.1",
            remotePort: 18944,
            browserScheme: .http,
            direction: .remote
        ))

        let tunnelConfig = TunnelConfig(
            name: "Pi Bridge",
            connectionMode: config.connectionMode,
            forwards: forwards,
            autoReconnect: false,
            autoConnectOnLaunch: false,
            usesPassword: config.usesPassword
        )
        try SSHProcessRunner.validate(config: tunnelConfig)

        let socketPath = "/tmp/ch-pi-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        try? FileManager.default.removeItem(atPath: socketPath)

        state = .connecting
        let capture = AllocatedPortCapture()
        let onLog: @Sendable (String) -> Void = { [weak self] line in
            if let port = PiBridgeService.parseAllocatedPort(line) {
                capture.set(port)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.appendLog(line)
                }
            }
        }
        let onExit: @Sendable (Int32, Int32, [String]) -> Void = { [weak self] pid, code, lines in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleTunnelExit(pid: pid, exitCode: code, recentLines: lines)
                }
            }
        }

        let tunnelHandle: SSHProcessHandle
        do {
            tunnelHandle = try SSHProcessRunner.launch(
                config: tunnelConfig,
                password: serverPassword,
                onLog: onLog,
                onExit: onExit,
                controlPath: socketPath
            )
        } catch {
            try? FileManager.default.removeItem(atPath: socketPath)
            throw error
        }
        handle = tunnelHandle
        controlPath = socketPath
        allocatedPort = nil

        do {
            var remotePort: Int?
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                if let captured = capture.port {
                    remotePort = captured
                    break
                }
                if !tunnelHandle.isRunning {
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard tunnelHandle.isRunning else {
                throw PiBridgeError.failed("SSH 隧道进程提前退出，无法分配远程端口")
            }
            guard let remotePort else {
                throw PiBridgeError.failed("SSH 未返回反向转发端口；请确认服务器允许 RemoteForward 且未禁用端口转发")
            }

            if config.previewForward {
                for _ in 0..<30 {
                    if PortChecker.isPortBound(bindAddress: "127.0.0.1", port: 18943) {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }

            var registered = false
            var registerError: Error?
            for _ in 0..<5 {
                do {
                    try await PiBridgeService.registerRemoteRoute(
                        connectionMode: config.connectionMode,
                        tag: config.deviceTag,
                        port: remotePort,
                        controlPath: socketPath
                    )
                    registered = true
                    break
                } catch {
                    registerError = error
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            guard registered else {
                throw PiBridgeError.failed("注册 ChannelHelper 托管路由失败: \(registerError?.localizedDescription ?? "未知错误")")
            }

            allocatedPort = remotePort
            state = .running(port: remotePort, pid: tunnelHandle.pid)
            appendLog("隧道已建立: 127.0.0.1:\(remotePort) -> 本机 18944（设备 \(config.deviceTag)）")
        } catch {
            await cleanupFailedStart()
            throw error
        }
    }

    private func handleTunnelExit(pid: Int32, exitCode: Int32, recentLines: [String]) {
        guard let current = handle, current.pid == pid else { return }
        handle = nil
        if let controlPath {
            try? FileManager.default.removeItem(atPath: controlPath)
        }
        controlPath = nil
        allocatedPort = nil
        let detail = recentLines.last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        let message = detail.map { "SSH 隧道退出 (code \(exitCode)): \($0)" } ?? "SSH 隧道进程退出 (code \(exitCode))"
        lastError = message
        appendLog(message)
        state = .failed(message)
    }

    private func terminateHandle(unregister: Bool) async {
        let currentHandle = handle
        let path = controlPath
        let tag = config?.deviceTag
        let connection = config?.connectionMode
        handle = nil
        controlPath = nil
        allocatedPort = nil

        if unregister, let path, let tag, let connection {
            _ = try? await PiBridgeService.unregisterRemoteRoute(
                connectionMode: connection,
                tag: tag,
                controlPath: path
            )
        }
        if let currentHandle {
            currentHandle.terminate()
            await currentHandle.terminateAndWait(timeoutMilliseconds: 1500)
        }
        if let path {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    private func cleanupFailedStart() async {
        if handle != nil || controlPath != nil {
            await terminateHandle(unregister: false)
        }
    }

    // MARK: - Credentials

    private func resolveServerPassword(_ config: PiBridgeConfig) throws -> String? {
        try resolvePassword(for: config, service: KeychainStore.piBridgeService, usesPassword: config.usesPassword)
    }

    private func resolveWindowsPassword(_ config: PiBridgeConfig) throws -> String? {
        try resolvePassword(for: config, service: KeychainStore.piBridgeWindowsService, usesPassword: config.windowsUsesPassword)
    }

    private func resolvePassword(for config: PiBridgeConfig, service: String, usesPassword: Bool) throws -> String? {
        guard usesPassword else { return nil }
        switch KeychainStore.loadResult(for: config.id, service: service) {
        case .success(let secret):
            if secret == nil {
                appendLog("未在 Keychain 中找到已存密码，将尝试密钥认证")
            }
            return secret
        case .failure(let error):
            throw PiBridgeError.failed("读取 Keychain 密码失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Persistence and logging

    private func persistConfig() {
        guard let config else { return }
        do {
            try PiBridgePersistence.save(config)
            persistenceError = nil
        } catch {
            persistenceError = "保存 Pi 桥接配置失败: \(error.localizedDescription)"
        }
    }

    private func appendLog(_ line: String) {
        let timestamp = Self.timeFormatter.string(from: Date())
        logs.append("[\(timestamp)] \(line)")
        if logs.count > maxLogLines {
            logs.removeFirst(logs.count - maxLogLines)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

private final class AllocatedPortCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedPort: Int?

    func set(_ port: Int) {
        lock.lock()
        if storedPort == nil {
            storedPort = port
        }
        lock.unlock()
    }

    var port: Int? {
        lock.lock()
        defer { lock.unlock() }
        return storedPort
    }
}
