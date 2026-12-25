import Darwin
import Foundation

public enum RsyncError: LocalizedError {
    case invalidLocalPath(String)
    case localDirectoryMissing(String)
    case invalidRemotePath(String)
    case remoteRsyncNotInstalled
    case authenticationFailed(String)
    case cancelled
    case processFailed(exitCode: Int32, detail: String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidLocalPath(let detail):
            return "本地目录无效: \(detail)"
        case .localDirectoryMissing(let path):
            return "本地目录不存在: \(path)"
        case .invalidRemotePath(let detail):
            return "远程目录无效: \(detail)"
        case .remoteRsyncNotInstalled:
            return "远程服务器未安装 rsync（请在远端执行 apt install rsync 或 yum install rsync）"
        case .authenticationFailed(let detail):
            return "SSH 认证失败: \(detail)"
        case .cancelled:
            return "同步已取消"
        case .processFailed(let exitCode, let detail):
            return detail.isEmpty ? "rsync 退出异常 (code \(exitCode))" : detail
        case .launchFailed(let detail):
            return "启动同步进程失败: \(detail)"
        }
    }

    public var isAuthFailure: Bool {
        if case .authenticationFailed = self {
            return true
        }
        return false
    }
}

public enum RsyncTransferDirection: Sendable {
    case upload
    case download

    public var label: String {
        switch self {
        case .upload:
            return "上传"
        case .download:
            return "下载"
        }
    }
}

public struct SyncExecutionOutcome: Sendable {
    public let items: [SyncDryRunItem]
    public let summary: SyncRunSummary
}

public final class RsyncCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var _isCancelled = false
    private var currentProcess: Process?
    private var tempFiles: [URL] = []

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCancelled
    }

    fileprivate func attach(process: Process, tempFiles: [URL]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if _isCancelled {
            for url in tempFiles {
                try? FileManager.default.removeItem(at: url)
            }
            return false
        }
        self.currentProcess = process
        self.tempFiles = tempFiles
        return true
    }

    fileprivate func detach() {
        lock.lock()
        let files = tempFiles
        tempFiles = []
        currentProcess = nil
        lock.unlock()
        for url in files {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public var isRunning: Bool {
        lock.lock()
        let running = currentProcess?.isRunning == true
        lock.unlock()
        return running
    }

    public func cancel() {
        lock.lock()
        _isCancelled = true
        let process = currentProcess
        let files = tempFiles
        tempFiles = []
        lock.unlock()

        for url in files {
            try? FileManager.default.removeItem(at: url)
        }

        guard let process, process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 0 {
            ActivePIDRegistry.terminateProcessTree(pid: pid, signal: SIGTERM)
        }
        process.terminate()
        if pid > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillRunning = self.currentProcess?.isRunning == true
                    && self.currentProcess?.processIdentifier == pid
                self.lock.unlock()
                if stillRunning {
                    ActivePIDRegistry.terminateProcessTree(pid: pid, signal: SIGKILL)
                }
            }
        }
    }

    public func cancelAndWait(timeoutMilliseconds: Int = 2000) async {
        cancel()
        let deadline = Date().addingTimeInterval(Double(timeoutMilliseconds) / 1000.0)
        while isRunning && Date() < deadline {
            if Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if isRunning {
            let pid = lock.withLock { currentProcess?.processIdentifier ?? 0 }
            if pid > 0 {
                ActivePIDRegistry.terminateProcessTree(pid: pid, signal: SIGKILL)
            }
            let killDeadline = Date().addingTimeInterval(0.5)
            while isRunning && Date() < killDeadline {
                if Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    public static func terminateAllSynchronously(
        _ tokens: [RsyncCancellationToken],
        timeoutMilliseconds: Int = 800
    ) {
        guard !tokens.isEmpty else { return }
        var processes: [Process] = []
        for token in tokens {
            token.lock.lock()
            token._isCancelled = true
            let process = token.currentProcess
            let files = token.tempFiles
            token.tempFiles = []
            token.lock.unlock()

            for url in files {
                try? FileManager.default.removeItem(at: url)
            }
            if let process, process.isRunning {
                processes.append(process)
                let pid = process.processIdentifier
                if pid > 0 {
                    ActivePIDRegistry.terminateProcessTree(pid: pid, signal: SIGTERM)
                }
                process.terminate()
            }
        }

        guard !processes.isEmpty else { return }
        let deadline = Date().addingTimeInterval(Double(timeoutMilliseconds) / 1000.0)
        while Date() < deadline {
            if processes.allSatisfy({ !$0.isRunning }) {
                break
            }
            Thread.sleep(forTimeInterval: 0.04)
        }

        let stubborn = processes.filter { $0.isRunning }
        for process in stubborn {
            let pid = process.processIdentifier
            if pid > 0 {
                ActivePIDRegistry.terminateProcessTree(pid: pid, signal: SIGKILL)
            }
        }

        if !stubborn.isEmpty {
            let killDeadline = Date().addingTimeInterval(0.25)
            while Date() < killDeadline {
                if stubborn.allSatisfy({ !$0.isRunning }) {
                    break
                }
                Thread.sleep(forTimeInterval: 0.03)
            }
        }

        for process in processes where !process.isRunning && process.processIdentifier > 0 {
            ActivePIDRegistry.remove(pid: process.processIdentifier)
        }
    }
}

public enum RsyncProcessRunner {
    public static func validate(config: SyncTaskConfig) throws {
        try SSHProcessRunner.validateConnectionMode(config.connectionMode)

        let local = config.expandedLocalPath
        guard !local.isEmpty else {
            throw RsyncError.invalidLocalPath("请选择本地文件夹")
        }

        let remote = config.normalizedRemotePath
        guard !remote.isEmpty else {
            throw RsyncError.invalidRemotePath("请填写远程文件夹路径")
        }
        guard !remote.contains("\n"), !remote.contains("\r"), !remote.contains("\0") else {
            throw RsyncError.invalidRemotePath("远程路径不能包含换行符")
        }

        if config.direction == .upload {
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: local, isDirectory: &isDir)
            if !exists || !isDir.boolValue {
                throw RsyncError.localDirectoryMissing(local)
            }
        }
    }

    public static func normalizedLocalDirectory(_ path: String) -> String {
        let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        if expanded == "/" {
            return "/"
        }
        return expanded.hasSuffix("/") ? expanded : expanded + "/"
    }

    public static func formatRemoteDirectorySpec(target: String, remotePath: String) -> String {
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let withSlash: String
        if trimmed == "/" {
            withSlash = "/"
        } else if trimmed == "~" {
            withSlash = "~/"
        } else {
            withSlash = trimmed.hasSuffix("/") ? trimmed : trimmed + "/"
        }

        let escapedPath: String
        if withSlash.hasPrefix("~/") {
            let suffix = String(withSlash.dropFirst(2))
            escapedPath = "~/" + escapeRemoteRsyncPathComponent(suffix)
        } else {
            escapedPath = escapeRemoteRsyncPathComponent(withSlash)
        }
        return "\(target):\(escapedPath)"
    }

    public static func buildSSHTransportCommand(
        for connectionMode: ConnectionMode,
        useAskPass: Bool
    ) -> String {
        let (options, _) = SSHProcessRunner.buildSSHConnectionOptions(
            for: connectionMode,
            useAskPass: useAskPass
        )
        let quotedOptions = options.map(SSHProcessRunner.shellQuote)
        return (["/usr/bin/ssh"] + quotedOptions).joined(separator: " ")
    }

    public static func buildArguments(
        for config: SyncTaskConfig,
        transferDirection: RsyncTransferDirection,
        updateOnly: Bool,
        dryRun: Bool,
        useAskPass: Bool
    ) -> [String] {
        var args: [String] = ["-az", "--itemize-changes"]
        if dryRun {
            args.append("-n")
        }
        if updateOnly {
            args.append("-u")
        }
        if !updateOnly && config.effectiveDeleteExtraneous {
            args.append("--delete")
        }

        for rawPattern in config.excludePatterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            if !pattern.isEmpty {
                args.append("--exclude=\(pattern)")
            }
        }

        if config.respectGitignore {
            args.append(contentsOf: ["-f", ":- .gitignore"])
        }

        let (_, target) = SSHProcessRunner.buildSSHConnectionOptions(
            for: config.connectionMode,
            useAskPass: useAskPass
        )
        let sshCommand = buildSSHTransportCommand(
            for: config.connectionMode,
            useAskPass: useAskPass
        )
        args.append(contentsOf: ["-e", sshCommand])

        let localDir = normalizedLocalDirectory(config.localPath)
        let remoteDir = formatRemoteDirectorySpec(target: target, remotePath: config.remotePath)

        args.append("--")
        switch transferDirection {
        case .upload:
            args.append(localDir)
            args.append(remoteDir)
        case .download:
            args.append(remoteDir)
            args.append(localDir)
        }

        return args
    }

    public static func displayCommand(for config: SyncTaskConfig) -> String {
        func formatSingle(direction: RsyncTransferDirection, updateOnly: Bool) -> String {
            let args = buildArguments(
                for: config,
                transferDirection: direction,
                updateOnly: updateOnly,
                dryRun: false,
                useAskPass: config.usesPassword
            )
            return (["rsync"] + args.map(SSHProcessRunner.shellQuote)).joined(separator: " ")
        }

        switch config.direction {
        case .upload:
            return formatSingle(direction: .upload, updateOnly: false)
        case .download:
            return formatSingle(direction: .download, updateOnly: false)
        case .bidirectional:
            let push = formatSingle(direction: .upload, updateOnly: true)
            let pull = formatSingle(direction: .download, updateOnly: true)
            return "\(push) && \(pull)"
        }
    }

    public static func parseItemizeLine(
        _ rawLine: String,
        directionLabel: String
    ) -> SyncDryRunItem? {
        let trimmedRight = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        guard !trimmedRight.isEmpty else { return nil }

        if trimmedRight.hasPrefix("*deleting") {
            let remainder = trimmedRight.dropFirst("*deleting".count)
                .trimmingCharacters(in: .whitespaces)
            guard !remainder.isEmpty else { return nil }
            return SyncDryRunItem(
                action: .deleted,
                directionLabel: directionLabel,
                path: remainder
            )
        }

        guard let spaceIndex = trimmedRight.firstIndex(of: " ") else {
            return nil
        }
        let code = String(trimmedRight[..<spaceIndex])
        let path = String(trimmedRight[trimmedRight.index(after: spaceIndex)...])
        guard (9...11).contains(code.count), !path.isEmpty else {
            return nil
        }

        let chars = Array(code)
        let updateType = chars[0]
        let fileType = chars[1]
        guard ["<", ">", "c", "h", "."].contains(updateType),
              ["f", "d", "L", "D", "S"].contains(fileType) else {
            return nil
        }

        if path == "./" || path == "." {
            return nil
        }

        let isNew = code.dropFirst(2).allSatisfy { $0 == "+" }
        if fileType == "d" {
            if isNew || updateType == "c" {
                return SyncDryRunItem(
                    action: .directory,
                    directionLabel: directionLabel,
                    path: path
                )
            }
            return nil
        }

        if isNew {
            return SyncDryRunItem(
                action: .added,
                directionLabel: directionLabel,
                path: path
            )
        }

        if updateType == ">" || updateType == "<" || updateType == "c" || updateType == "h" {
            return SyncDryRunItem(
                action: .updated,
                directionLabel: directionLabel,
                path: path
            )
        }

        return nil
    }

    public static func runSync(
        config: SyncTaskConfig,
        password: String?,
        dryRun: Bool = false,
        cancellationToken: RsyncCancellationToken = RsyncCancellationToken(),
        onPhase: @escaping @Sendable (String) -> Void = { _ in },
        onLog: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SyncExecutionOutcome {
        try validate(config: config)
        if cancellationToken.isCancelled {
            throw RsyncError.cancelled
        }

        let effectivePassword = password?.isEmpty == false ? password : nil

        if !dryRun && (config.direction == .download || config.direction == .bidirectional) {
            try ensureLocalDirectoryExists(config.expandedLocalPath)
        }

        var allItems: [SyncDryRunItem] = []

        switch config.direction {
        case .upload:
            if !dryRun {
                onPhase("检查远端目录...")
                try await ensureRemoteDirectoryExists(
                    connectionMode: config.connectionMode,
                    remotePath: config.normalizedRemotePath,
                    password: effectivePassword,
                    cancellationToken: cancellationToken
                )
            }
            let uploadPrefix = dryRun ? "试运行预览 · 上传" : "正在上传"
            onPhase("\(uploadPrefix)...")
            let items = try await runSinglePass(
                config: config,
                transferDirection: .upload,
                updateOnly: false,
                dryRun: dryRun,
                password: effectivePassword,
                cancellationToken: cancellationToken,
                phasePrefix: uploadPrefix,
                onPhase: onPhase,
                onLog: onLog
            )
            allItems.append(contentsOf: items)

        case .download:
            let downloadPrefix = dryRun ? "试运行预览 · 下载" : "正在下载"
            onPhase("\(downloadPrefix)...")
            let items = try await runSinglePass(
                config: config,
                transferDirection: .download,
                updateOnly: false,
                dryRun: dryRun,
                password: effectivePassword,
                cancellationToken: cancellationToken,
                phasePrefix: downloadPrefix,
                onPhase: onPhase,
                onLog: onLog
            )
            allItems.append(contentsOf: items)

        case .bidirectional:
            if !dryRun {
                onPhase("检查远端目录...")
                try await ensureRemoteDirectoryExists(
                    connectionMode: config.connectionMode,
                    remotePath: config.normalizedRemotePath,
                    password: effectivePassword,
                    cancellationToken: cancellationToken
                )
            }

            let localExists: Bool = {
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: config.expandedLocalPath, isDirectory: &isDir)
                    && isDir.boolValue
            }()

            if !dryRun || localExists {
                let pushPrefix = dryRun ? "试运行预览 · 双向上传" : "双向同步 · 上传中"
                onPhase("\(pushPrefix)...")
                let uploaded = try await runSinglePass(
                    config: config,
                    transferDirection: .upload,
                    updateOnly: true,
                    dryRun: dryRun,
                    password: effectivePassword,
                    cancellationToken: cancellationToken,
                    phasePrefix: pushPrefix,
                    onPhase: onPhase,
                    onLog: onLog
                )
                allItems.append(contentsOf: uploaded)
            }

            if cancellationToken.isCancelled {
                throw RsyncError.cancelled
            }

            let pullPrefix = dryRun ? "试运行预览 · 双向下载" : "双向同步 · 下载中"
            onPhase("\(pullPrefix)...")
            let downloaded = try await runSinglePass(
                config: config,
                transferDirection: .download,
                updateOnly: true,
                dryRun: dryRun,
                ignoreMissingSourceDirectory: dryRun && localExists,
                password: effectivePassword,
                cancellationToken: cancellationToken,
                phasePrefix: pullPrefix,
                onPhase: onPhase,
                onLog: onLog
            )
            allItems.append(contentsOf: downloaded)
        }

        let added = allItems.filter { $0.action == .added }.count
        let updated = allItems.filter { $0.action == .updated }.count
        let deleted = allItems.filter { $0.action == .deleted }.count
        let summary = SyncRunSummary(
            addedCount: added,
            updatedCount: updated,
            deletedCount: deleted
        )
        return SyncExecutionOutcome(items: allItems, summary: summary)
    }

    private static func ensureLocalDirectoryExists(_ path: String) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir) {
            if !isDir.boolValue {
                throw RsyncError.invalidLocalPath("路径不是文件夹: \(path)")
            }
            return
        }
        do {
            try FileManager.default.createDirectory(
                atPath: path,
                withIntermediateDirectories: true
            )
        } catch {
            throw RsyncError.invalidLocalPath("无法创建本地目录: \(error.localizedDescription)")
        }
    }

    private static func ensureRemoteDirectoryExists(
        connectionMode: ConnectionMode,
        remotePath: String,
        password: String?,
        cancellationToken: RsyncCancellationToken
    ) async throws {
        let useAskPass = password != nil
        let (options, target) = SSHProcessRunner.buildSSHConnectionOptions(
            for: connectionMode,
            useAskPass: useAskPass,
            includeKeepAlive: false
        )
        let mkdirCommand = buildRemoteMkdirCommand(for: remotePath)
        var args = options
        args.append("--")
        args.append(target)
        args.append(mkdirCommand)

        let result = try await runProcess(
            executablePath: "/usr/bin/ssh",
            arguments: args,
            password: password,
            cancellationToken: cancellationToken,
            onStdoutLine: { _ in },
            onStderrLine: { _ in }
        )

        if cancellationToken.isCancelled {
            throw RsyncError.cancelled
        }
        if result.exitCode != 0 {
            let detail = result.lastErrorLine ?? "无法创建远端目录 \(remotePath)"
            if isAuthError(detail) {
                throw RsyncError.authenticationFailed(detail)
            }
            throw RsyncError.processFailed(exitCode: result.exitCode, detail: detail)
        }
    }

    static func buildRemoteMkdirCommand(for remotePath: String) -> String {
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let shellExpr: String
        if trimmed == "~" {
            shellExpr = "\"$HOME\""
        } else if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            shellExpr = "\"$HOME\"/" + singleQuoteForPOSIXShell(suffix)
        } else {
            shellExpr = singleQuoteForPOSIXShell(trimmed)
        }
        return "mkdir -p -- \(shellExpr)"
    }

    private static func runSinglePass(
        config: SyncTaskConfig,
        transferDirection: RsyncTransferDirection,
        updateOnly: Bool,
        dryRun: Bool,
        ignoreMissingSourceDirectory: Bool = false,
        password: String?,
        cancellationToken: RsyncCancellationToken,
        phasePrefix: String,
        onPhase: @escaping @Sendable (String) -> Void,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws -> [SyncDryRunItem] {
        let args = buildArguments(
            for: config,
            transferDirection: transferDirection,
            updateOnly: updateOnly,
            dryRun: dryRun,
            useAskPass: password != nil
        )

        let collector = ItemCollector(directionLabel: transferDirection.label)
        let result = try await runProcess(
            executablePath: "/usr/bin/rsync",
            arguments: args,
            password: password,
            cancellationToken: cancellationToken,
            onStdoutLine: { line in
                if let item = parseItemizeLine(line, directionLabel: transferDirection.label) {
                    let fileCount = collector.append(item)
                    if !dryRun {
                        if item.action != .directory {
                            onPhase("\(phasePrefix) (已处理 \(fileCount) 个文件)...")
                        }
                        onLog("[\(item.directionLabel)] \(item.action.symbol) \(item.path)")
                    }
                }
            },
            onStderrLine: { line in
                onLog(line)
            }
        )

        if cancellationToken.isCancelled {
            throw RsyncError.cancelled
        }

        if result.exitCode != 0 {
            let combinedError = result.allErrorLines.joined(separator: "\n")
            if ignoreMissingSourceDirectory,
               result.exitCode == 23,
               isMissingDirectoryError(combinedError) {
                return []
            }
            if result.exitCode == 127 || isRemoteRsyncMissing(combinedError) {
                throw RsyncError.remoteRsyncNotInstalled
            }
            let authLine = result.allErrorLines.last(where: isAuthError)
            let detail = authLine ?? result.lastErrorLine ?? "rsync 退出异常 (code \(result.exitCode))"
            if isAuthError(combinedError) {
                throw RsyncError.authenticationFailed(detail)
            }
            throw RsyncError.processFailed(exitCode: result.exitCode, detail: detail)
        }

        return collector.items
    }

    private struct ProcessRunResult: Sendable {
        let exitCode: Int32
        let allErrorLines: [String]
        let lastErrorLine: String?
    }

    private static func runProcess(
        executablePath: String,
        arguments: [String],
        password: String?,
        cancellationToken: RsyncCancellationToken,
        onStdoutLine: @escaping @Sendable (String) -> Void,
        onStderrLine: @escaping @Sendable (String) -> Void
    ) async throws -> ProcessRunResult {
        let (environment, tempFiles) = try SSHProcessRunner.prepareAskPassEnvironment(password: password)

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            process.environment = environment
            process.standardInput = FileHandle.nullDevice

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            guard cancellationToken.attach(process: process, tempFiles: tempFiles) else {
                try? stdoutPipe.fileHandleForReading.close()
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForWriting.close()
                continuation.resume(throwing: RsyncError.cancelled)
                return
            }

            let stdoutReader = PipeLineReader(handle: stdoutPipe.fileHandleForReading)
            let stderrReader = PipeLineReader(handle: stderrPipe.fileHandleForReading)
            let errorCollector = LineCollector()
            let drainGroup = DispatchGroup()
            let pidTracker = SSHProcessRunner.ProcessPIDTracker()

            process.terminationHandler = { proc in
                let exitedPID = proc.processIdentifier
                let exitCode = proc.terminationStatus
                pidTracker.markExited(pid: exitedPID)
                DispatchQueue.global(qos: .utility).async {
                    _ = drainGroup.wait(timeout: .now() + 1.0)
                    cancellationToken.detach()
                    let lines = errorCollector.lines
                    continuation.resume(
                        returning: ProcessRunResult(
                            exitCode: exitCode,
                            allErrorLines: lines,
                            lastErrorLine: lines.last
                        )
                    )
                }
            }

            drainGroup.enter()
            drainGroup.enter()
            do {
                try process.run()
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()

                let childPID = process.processIdentifier
                if childPID > 0 {
                    pidTracker.recordIfRunning(pid: childPID)
                }

                DispatchQueue.global(qos: .utility).async {
                    defer {
                        stdoutReader.close()
                        drainGroup.leave()
                    }
                    stdoutReader.drain(onLine: onStdoutLine)
                }

                DispatchQueue.global(qos: .utility).async {
                    defer {
                        stderrReader.close()
                        drainGroup.leave()
                    }
                    stderrReader.drain { line in
                        errorCollector.append(line)
                        onStderrLine(line)
                    }
                }
            } catch {
                drainGroup.leave()
                drainGroup.leave()
                stdoutReader.close()
                try? stdoutPipe.fileHandleForWriting.close()
                stderrReader.close()
                try? stderrPipe.fileHandleForWriting.close()
                cancellationToken.detach()
                continuation.resume(throwing: RsyncError.launchFailed(error.localizedDescription))
            }
        }
    }

    private final class PipeLineReader: @unchecked Sendable {
        private let handle: FileHandle

        init(handle: FileHandle) {
            self.handle = handle
        }

        func close() {
            try? handle.close()
        }

        func drain(onLine: @Sendable (String) -> Void) {
            var buffer = Data()
            let newline = UInt8(ascii: "\n")

            while true {
                let chunk = handle.availableData
                if chunk.isEmpty {
                    break
                }
                buffer.append(chunk)
                while let idx = buffer.firstIndex(of: newline) {
                    let lineData = buffer[..<idx]
                    buffer.removeSubrange(...idx)
                    let decoded = String(decoding: lineData, as: UTF8.self)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                    if !decoded.isEmpty {
                        onLine(decoded)
                    }
                }
            }

            if !buffer.isEmpty {
                let decoded = String(decoding: buffer, as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                if !decoded.isEmpty {
                    onLine(decoded)
                }
            }
        }
    }

    private static func escapeRemoteRsyncPathComponent(_ path: String) -> String {
        let specialChars = CharacterSet(charactersIn: " \t'\"\\$`()&;|<>?*[]{}!#")
        var result = ""
        for scalar in path.unicodeScalars {
            if specialChars.contains(scalar) {
                result.append("\\")
            }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    private static func singleQuoteForPOSIXShell(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    private static func isRemoteRsyncMissing(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("rsync: command not found")
            || lowered.contains("rsync: not found")
            || (lowered.contains("command not found") && lowered.contains("rsync"))
    }

    private static func isAuthError(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("permission denied")
            || lowered.contains("authentication failed")
            || lowered.contains("too many authentication failures")
            || lowered.contains("host key verification failed")
    }

    private static func isMissingDirectoryError(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("no such file or directory")
            || lowered.contains("change_dir")
    }

    private final class ItemCollector: @unchecked Sendable {
        let directionLabel: String
        private let lock = NSLock()
        private var _items: [SyncDryRunItem] = []
        private var _fileCount: Int = 0

        init(directionLabel: String) {
            self.directionLabel = directionLabel
        }

        @discardableResult
        func append(_ item: SyncDryRunItem) -> Int {
            lock.lock()
            _items.append(item)
            if item.action != .directory {
                _fileCount += 1
            }
            let count = _fileCount
            lock.unlock()
            return count
        }

        var items: [SyncDryRunItem] {
            lock.lock()
            defer { lock.unlock() }
            return _items
        }
    }

    private final class LineCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []

        func append(_ line: String) {
            lock.lock()
            _lines.append(line)
            lock.unlock()
        }

        var lines: [String] {
            lock.lock()
            defer { lock.unlock() }
            return _lines
        }
    }
}
