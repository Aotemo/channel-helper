import Darwin
import Foundation

public enum SSHLaunchError: LocalizedError {
    case emptyForwards
    case invalidPort(String)
    case invalidHost(String)
    case duplicateLocalPort(String, Int)
    case missingHost
    case portAlreadyInUse(String, Int)
    case privilegedPortDenied(String, Int)
    case askPassSetupFailed(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyForwards:
            return "请至少配置一组端口转发"
        case .invalidPort(let detail):
            return "端口无效: \(detail)"
        case .invalidHost(let detail):
            return "主机或地址无效: \(detail)"
        case .duplicateLocalPort(let addr, let port):
            return "同一隧道中存在冲突的本地端口 \(addr):\(port)"
        case .missingHost:
            return "未指定远程服务器"
        case .portAlreadyInUse(let addr, let port):
            return "本地端口 \(addr):\(port) 已被占用"
        case .privilegedPortDenied(let addr, let port):
            return "无权限监听本地端口 \(addr):\(port)（1024 以下端口需要管理员权限）"
        case .askPassSetupFailed(let detail):
            return "密码认证初始化失败: \(detail)"
        case .launchFailed(let detail):
            return "启动 ssh 失败: \(detail)"
        }
    }
}

public enum ActivePIDRegistry {
    private struct Snapshot: Codable {
        var ownerPID: Int32
        var sshPIDs: [Int32]
    }

    private static let lock = NSLock()

    private static var fileURL: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSTemporaryDirectory())

        return appSupport
            .appendingPathComponent("ChannelHelper", isDirectory: true)
            .appendingPathComponent("active-pids.json")
    }

    public static func record(pid: Int32) {
        guard pid > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        var snapshot = loadUnlocked()
        var pids = Set(snapshot.sshPIDs)
        pids.insert(pid)
        snapshot.ownerPID = getpid()
        snapshot.sshPIDs = Array(pids)
        saveUnlocked(snapshot)
    }

    public static func remove(pid: Int32) {
        guard pid > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        var snapshot = loadUnlocked()
        var pids = Set(snapshot.sshPIDs)
        if pids.remove(pid) != nil {
            snapshot.ownerPID = getpid()
            snapshot.sshPIDs = Array(pids)
            saveUnlocked(snapshot)
        }
    }

    public static func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Terminates any lingering ssh processes left behind by a previous abnormal exit.
    /// Does nothing if another ChannelHelper instance is still alive and owns the registry.
    public static func reapOrphanedSSHProcesses() {
        let currentPID = getpid()
        lock.lock()
        let snapshot = loadUnlocked()
        if snapshot.ownerPID > 0
            && snapshot.ownerPID != currentPID
            && kill(snapshot.ownerPID, 0) == 0
            && isChannelHelperProcess(pid: snapshot.ownerPID) {
            lock.unlock()
            return
        }
        saveUnlocked(Snapshot(ownerPID: currentPID, sshPIDs: []))
        lock.unlock()

        var remaining: [Int32] = []
        for pid in Set(snapshot.sshPIDs) where pid > 0 {
            guard kill(pid, 0) == 0 else { continue }
            guard isManagedProcess(pid: pid) else { continue }
            terminateProcessTree(pid: pid, signal: SIGTERM)
            remaining.append(pid)
        }

        guard !remaining.isEmpty else { return }

        let deadline = Date().addingTimeInterval(0.35)
        while Date() < deadline {
            remaining.removeAll { kill($0, 0) != 0 }
            if remaining.isEmpty { return }
            Thread.sleep(forTimeInterval: 0.05)
        }

        for pid in remaining where kill(pid, 0) == 0 && isManagedProcess(pid: pid) {
            terminateProcessTree(pid: pid, signal: SIGKILL)
        }
    }

    static func terminateProcessTree(pid: Int32, signal: Int32) {
        guard pid > 0 else { return }
        // Collect full descendant tree (including grandchildren like rsync -> ssh -> ProxyCommand)
        // and signal children before parent so reparented grandchildren are not missed.
        let descendants = descendantPIDs(of: pid)
        for childPID in descendants.reversed() {
            kill(childPID, signal)
        }
        if getpgid(pid) == pid {
            kill(-pid, signal)
        }
        kill(pid, signal)
    }

    static func descendantPIDs(of rootPID: Int32) -> [Int32] {
        guard rootPID > 0 else { return [] }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-ax", "-o", "pid=,ppid="]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            try? pipe.fileHandleForWriting.close()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            try? pipe.fileHandleForReading.close()
            proc.waitUntilExit()

            var childrenByParent: [Int32: [Int32]] = [:]
            let output = String(decoding: data, as: UTF8.self)
            for line in output.components(separatedBy: .newlines) {
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 2,
                      let pid = Int32(parts[0]),
                      let ppid = Int32(parts[1]) else {
                    continue
                }
                childrenByParent[ppid, default: []].append(pid)
            }

            var result: [Int32] = []
            var visited: Set<Int32> = [rootPID]
            var queue: [Int32] = [rootPID]
            var idx = 0
            while idx < queue.count {
                let current = queue[idx]
                idx += 1
                for child in childrenByParent[current] ?? [] where visited.insert(child).inserted {
                    result.append(child)
                    queue.append(child)
                }
            }
            return result
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            return []
        }
    }

    private static func processCommandName(pid: Int32) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-p", String(pid), "-o", "comm="]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            try? pipe.fileHandleForReading.close()
            let comm = (String(data: data, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return comm.isEmpty ? nil : (comm as NSString).lastPathComponent
        } catch {
            try? pipe.fileHandleForReading.close()
            return nil
        }
    }

    private static func isManagedProcess(pid: Int32) -> Bool {
        guard let name = processCommandName(pid: pid) else { return false }
        return name == "ssh" || name == "rsync"
    }

    private static func isChannelHelperProcess(pid: Int32) -> Bool {
        processCommandName(pid: pid) == "ChannelHelper"
    }

    private static func loadUnlocked() -> Snapshot {
        guard let data = try? Data(contentsOf: fileURL) else {
            return Snapshot(ownerPID: 0, sshPIDs: [])
        }
        if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            return snapshot
        }
        // Migrate legacy flat [Int32] format.
        if let legacyList = try? JSONDecoder().decode([Int32].self, from: data) {
            return Snapshot(ownerPID: 0, sshPIDs: legacyList)
        }
        return Snapshot(ownerPID: 0, sshPIDs: [])
    }

    private static func saveUnlocked(_ snapshot: Snapshot) {
        let url = fileURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

public final class SSHProcessHandle: @unchecked Sendable {
    public let process: Process
    public var pid: Int32 { process.processIdentifier }
    public var isRunning: Bool { process.isRunning }
    private let tempFiles: [URL]
    private let lock = NSLock()
    private var cleanedUp = false

    fileprivate init(process: Process, tempFiles: [URL]) {
        self.process = process
        self.tempFiles = tempFiles
    }

    public func cleanupAskPassFiles() {
        lock.lock()
        defer { lock.unlock() }
        guard !cleanedUp else { return }
        cleanedUp = true
        for url in tempFiles {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func terminate() {
        cleanupAskPassFiles()
        let pidToCheck = process.processIdentifier
        guard process.isRunning else { return }

        if pidToCheck > 0 {
            ActivePIDRegistry.terminateProcessTree(pid: pidToCheck, signal: SIGTERM)
        }
        if process.isRunning {
            process.terminate()
        }

        if pidToCheck > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.process.isRunning, self.process.processIdentifier == pidToCheck else {
                    return
                }
                ActivePIDRegistry.terminateProcessTree(pid: pidToCheck, signal: SIGKILL)
            }
        }
    }

    public func terminateAndWait(timeoutMilliseconds: Int = 2000) async {
        terminate()
        let deadline = Date().addingTimeInterval(Double(timeoutMilliseconds) / 1000.0)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning {
            let pidToKill = process.processIdentifier
            if pidToKill > 0 {
                ActivePIDRegistry.terminateProcessTree(pid: pidToKill, signal: SIGKILL)
            }
            let killDeadline = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < killDeadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        if !process.isRunning, process.processIdentifier > 0 {
            ActivePIDRegistry.remove(pid: process.processIdentifier)
        }
    }

    /// Synchronously terminates multiple handles in parallel for app shutdown.
    public static func terminateAllSynchronously(_ handles: [SSHProcessHandle], timeoutMilliseconds: Int = 800) {
        guard !handles.isEmpty else { return }
        for handle in handles {
            handle.cleanupAskPassFiles()
            if handle.process.isRunning {
                let pid = handle.process.processIdentifier
                if pid > 0 {
                    ActivePIDRegistry.terminateProcessTree(pid: pid, signal: SIGTERM)
                }
                handle.process.terminate()
            }
        }

        let deadline = Date().addingTimeInterval(Double(timeoutMilliseconds) / 1000.0)
        while Date() < deadline {
            if handles.allSatisfy({ !$0.process.isRunning }) {
                break
            }
            Thread.sleep(forTimeInterval: 0.04)
        }

        let stubborn = handles.filter { $0.process.isRunning }
        for handle in stubborn {
            let pid = handle.process.processIdentifier
            if pid > 0 {
                ActivePIDRegistry.terminateProcessTree(pid: pid, signal: SIGKILL)
            }
        }

        if !stubborn.isEmpty {
            let killDeadline = Date().addingTimeInterval(0.25)
            while Date() < killDeadline {
                if stubborn.allSatisfy({ !$0.process.isRunning }) {
                    break
                }
                Thread.sleep(forTimeInterval: 0.03)
            }
        }

        for handle in handles where !handle.process.isRunning && handle.process.processIdentifier > 0 {
            ActivePIDRegistry.remove(pid: handle.process.processIdentifier)
        }
    }
}

public enum SSHProcessRunner {
    private static var askPassBaseDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("channel-helper-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }

    public static func cleanupTempDirectory() {
        try? FileManager.default.removeItem(at: askPassBaseDirectory)
    }

    public static func hasLocalPortConflict(_ a: PortForwardRule, _ b: PortForwardRule) -> Bool {
        guard a.direction == b.direction else { return false }
        if a.direction == .remote && (a.localPort == 0 || b.localPort == 0) { return false }
        return PortChecker.bindingsConflict(
            addressA: a.localBindAddress,
            portA: a.localPort,
            addressB: b.localBindAddress,
            portB: b.localPort
        )
    }

    public static func validate(config: TunnelConfig) throws {
        guard !config.forwards.isEmpty else {
            throw SSHLaunchError.emptyForwards
        }

        for (index, rule) in config.forwards.enumerated() {
            if rule.direction == .remote {
                guard (0...65535).contains(rule.localPort) else {
                    throw SSHLaunchError.invalidPort("远程监听端口必须在 0-65535 之间")
                }
            } else {
                guard (1...65535).contains(rule.localPort) else {
                    throw SSHLaunchError.invalidPort("本地端口必须在 1-65535 之间")
                }
            }
            guard (1...65535).contains(rule.remotePort) else {
                throw SSHLaunchError.invalidPort("远程端口必须在 1-65535 之间")
            }
            let trimmedBind = rule.localBindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedBind.contains(where: \.isWhitespace) {
                throw SSHLaunchError.invalidHost("本地监听地址不能包含空白字符")
            }
            let trimmedRemote = rule.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedRemote.isEmpty || trimmedRemote.contains(where: \.isWhitespace) {
                throw SSHLaunchError.invalidHost("远程主机地址不能为空或包含空白字符")
            }
            for previous in config.forwards[..<index] {
                if hasLocalPortConflict(previous, rule) {
                    throw SSHLaunchError.duplicateLocalPort(rule.localBindAddress, rule.localPort)
                }
            }
        }

        try validateConnectionMode(config.connectionMode)
    }

    public static func validateConnectionMode(_ connectionMode: ConnectionMode) throws {
        switch connectionMode {
        case .sshConfig(let alias):
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                throw SSHLaunchError.missingHost
            }
            if trimmed.hasPrefix("-") || trimmed.contains(where: \.isWhitespace) {
                throw SSHLaunchError.invalidHost("SSH 主机别名格式无效")
            }
        case .manual(let server):
            let trimmedHost = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedHost.isEmpty {
                throw SSHLaunchError.missingHost
            }
            if trimmedHost.hasPrefix("-") || trimmedHost.contains(where: \.isWhitespace) {
                throw SSHLaunchError.invalidHost("远程主机地址不能以 '-' 开头或包含空白字符")
            }
            let trimmedUser = server.user.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedUser.hasPrefix("-") || trimmedUser.contains(where: \.isWhitespace) {
                throw SSHLaunchError.invalidHost("用户名不能以 '-' 开头或包含空白字符")
            }
            if !(1...65535).contains(server.port) {
                throw SSHLaunchError.invalidPort("SSH 端口必须在 1-65535 之间")
            }
        }
    }

    public static func buildSSHConnectionOptions(
        for connectionMode: ConnectionMode,
        useAskPass: Bool,
        connectTimeout: Int = 15,
        includeKeepAlive: Bool = true
    ) -> (options: [String], target: String) {
        var options: [String] = []
        if includeKeepAlive {
            options.append(contentsOf: [
                "-o", "ServerAliveInterval=15",
                "-o", "ServerAliveCountMax=3"
            ])
        }
        options.append(contentsOf: [
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ConnectTimeout=\(connectTimeout)"
        ])

        if useAskPass {
            options.append(contentsOf: [
                "-o", "NumberOfPasswordPrompts=1"
            ])
        } else {
            options.append(contentsOf: [
                "-o", "BatchMode=yes"
            ])
        }

        switch connectionMode {
        case .sshConfig(let alias):
            return (options, alias.trimmingCharacters(in: .whitespacesAndNewlines))
        case .manual(let server):
            if server.port != 22 {
                options.append(contentsOf: ["-p", String(server.port)])
            }
            let identity = server.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !identity.isEmpty {
                let expanded = (identity as NSString).expandingTildeInPath
                options.append(contentsOf: ["-i", expanded, "-o", "IdentitiesOnly=yes"])
            }
            let user = server.user.trimmingCharacters(in: .whitespacesAndNewlines)
            let host = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
            let target = user.isEmpty ? host : "\(user)@\(host)"
            return (options, target)
        }
    }

    public static func shellQuote(_ arg: String) -> String {
        if arg.isEmpty {
            return "''"
        }
        let needsQuoting = arg.hasPrefix("~") || arg.contains(where: { ch in
            ch.isWhitespace || Self.shellMetaCharacters.contains(ch)
        })
        if needsQuoting {
            let safe = arg.replacingOccurrences(of: "'", with: "'\\''")
            return "'\(safe)'"
        }
        return arg
    }

    private static let shellMetaCharacters: Set<Character> = [
        "'", "\"", "\\", "$", "`",
        "*", "?", "[", "]", "{", "}",
        ";", "&", "|", "<", ">", "(", ")",
        "#", "!"
    ]

    public static func buildArguments(
        for config: TunnelConfig,
        useAskPass: Bool,
        controlPath: String? = nil
    ) -> [String] {
        var args: [String] = ["-N", "-T"]

        for rule in config.forwards {
            args.append(contentsOf: [rule.direction.sshFlag, rule.forwardSpec])
        }

        args.append(contentsOf: [
            "-o", "ExitOnForwardFailure=yes"
        ])
        if let controlPath {
            args.append(contentsOf: [
                "-o", "ControlMaster=yes",
                "-o", "ControlPath=\(controlPath)",
                "-o", "ControlPersist=no"
            ])
        }

        let (options, target) = buildSSHConnectionOptions(
            for: config.connectionMode,
            useAskPass: useAskPass
        )
        args.append(contentsOf: options)
        args.append("--")
        args.append(target)

        return args
    }

    /// Returns a copy-ready shell command for terminal troubleshooting (never includes passwords).
    public static func displayCommand(for config: TunnelConfig) -> String {
        let args = buildArguments(for: config, useAskPass: config.usesPassword, controlPath: nil)
        let escaped = args.map(shellQuote)
        return (["ssh"] + escaped).joined(separator: " ")
    }

    public static func launch(
        config: TunnelConfig,
        password: String?,
        onLog: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32, Int32, [String]) -> Void,
        controlPath: String? = nil
    ) throws -> SSHProcessHandle {
        try validate(config: config)

        for rule in config.forwards where rule.direction == .local {
            switch PortChecker.portBindStatus(bindAddress: rule.localBindAddress, port: rule.localPort) {
            case .available:
                break
            case .inUse:
                throw SSHLaunchError.portAlreadyInUse(rule.localBindAddress, rule.localPort)
            case .permissionDenied:
                throw SSHLaunchError.privilegedPortDenied(rule.localBindAddress, rule.localPort)
            case .unavailable:
                throw SSHLaunchError.invalidHost("无法监听本地地址 \(rule.localBindAddress):\(rule.localPort)")
            }
        }

        let effectivePassword = password?.isEmpty == false ? password : nil
        let useAskPass = effectivePassword != nil
        let args = buildArguments(for: config, useAskPass: useAskPass, controlPath: controlPath)

        let (environment, tempFiles) = try prepareAskPassEnvironment(password: effectivePassword)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = args
        process.environment = environment

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        process.standardInput = FileHandle.nullDevice

        let handle = SSHProcessHandle(process: process, tempFiles: tempFiles)
        let pipeReader = PipeReader(readHandle: outputPipe.fileHandleForReading)
        let writeHandle = outputPipe.fileHandleForWriting
        let drainGroup = DispatchGroup()
        let pidTracker = ProcessPIDTracker()

        process.terminationHandler = { proc in
            let exitedPID = proc.processIdentifier
            let exitCode = proc.terminationStatus
            pidTracker.markExited(pid: exitedPID)
            DispatchQueue.global(qos: .utility).async {
                // Wait briefly for the pipe reader to drain any final stderr lines before notifying exit.
                _ = drainGroup.wait(timeout: .now() + 0.5)
                handle.cleanupAskPassFiles()
                onExit(exitedPID, exitCode, pipeReader.recentLines)
            }
        }

        drainGroup.enter()
        do {
            try process.run()
            // Close the parent's copy of the write end so readHandle receives EOF as soon as ssh exits.
            try? writeHandle.close()

            let childPID = process.processIdentifier
            if childPID > 0 {
                pidTracker.recordIfRunning(pid: childPID)
            }

            DispatchQueue.global(qos: .utility).async {
                defer {
                    pipeReader.close()
                    drainGroup.leave()
                }
                pipeReader.drain(onLog: onLog)
            }
        } catch {
            drainGroup.leave()
            try? writeHandle.close()
            pipeReader.close()
            handle.cleanupAskPassFiles()
            throw SSHLaunchError.launchFailed(error.localizedDescription)
        }

        return handle
    }

    /// Coordinates ActivePIDRegistry record/remove so a fast-exiting process can never
    /// execute `remove(pid)` before `record(pid)` and leave a stale PID on disk.
    final class ProcessPIDTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var didExit = false

        func recordIfRunning(pid: Int32) {
            guard pid > 0 else { return }
            lock.lock()
            let exited = didExit
            if !exited {
                ActivePIDRegistry.record(pid: pid)
            }
            lock.unlock()
        }

        func markExited(pid: Int32) {
            lock.lock()
            didExit = true
            if pid > 0 {
                ActivePIDRegistry.remove(pid: pid)
            }
            lock.unlock()
        }
    }

    private final class PipeReader: @unchecked Sendable {
        private let readHandle: FileHandle
        private let lock = NSLock()
        private var _recentLines: [String] = []
        private let maxRecentLines = 50

        init(readHandle: FileHandle) {
            self.readHandle = readHandle
        }

        var recentLines: [String] {
            lock.lock()
            defer { lock.unlock() }
            return _recentLines
        }

        func close() {
            try? readHandle.close()
        }

        func drain(onLog: @Sendable (String) -> Void) {
            var buffer = Data()
            let newline = UInt8(ascii: "\n")

            while true {
                let chunk = readHandle.availableData
                if chunk.isEmpty {
                    break
                }
                buffer.append(chunk)

                while let newlineIndex = buffer.firstIndex(of: newline) {
                    let lineData = buffer[..<newlineIndex]
                    buffer.removeSubrange(...newlineIndex)
                    recordAndEmit(lineData, onLog: onLog)
                }
            }

            if !buffer.isEmpty {
                recordAndEmit(buffer, onLog: onLog)
            }
        }

        private func recordAndEmit(_ data: Data, onLog: @Sendable (String) -> Void) {
            let decoded = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !decoded.isEmpty else { return }
            lock.lock()
            _recentLines.append(decoded)
            if _recentLines.count > maxRecentLines {
                _recentLines.removeFirst(_recentLines.count - maxRecentLines)
            }
            lock.unlock()
            onLog(decoded)
        }
    }

    static func createAskPassFiles(password: String) throws -> (URL, URL) {
        let baseDir = askPassBaseDirectory

        do {
            try FileManager.default.createDirectory(
                at: baseDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDir.path)

            let token = UUID().uuidString
            let passURL = baseDir.appendingPathComponent("p-\(token)")
            let scriptURL = baseDir.appendingPathComponent("a-\(token).sh")

            try Data(password.utf8).write(to: passURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passURL.path)

            let script = "#!/bin/sh\nexec /bin/cat \"$CHANNEL_HELPER_PASS_FILE\"\n"
            try Data(script.utf8).write(to: scriptURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            return (scriptURL, passURL)
        } catch {
            throw SSHLaunchError.askPassSetupFailed(error.localizedDescription)
        }
    }

    static func prepareAskPassEnvironment(password: String?) throws -> (environment: [String: String], tempFiles: [URL]) {
        var environment = ProcessInfo.processInfo.environment
        guard let secret = password, !secret.isEmpty else {
            return (environment, [])
        }
        let (scriptURL, passURL) = try createAskPassFiles(password: secret)
        environment["SSH_ASKPASS"] = scriptURL.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment["CHANNEL_HELPER_PASS_FILE"] = passURL.path
        environment["DISPLAY"] = environment["DISPLAY"] ?? ":0"
        return (environment, [scriptURL, passURL])
    }
}
