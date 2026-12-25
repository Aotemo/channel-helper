import Foundation

public struct SSHCommandResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String

    public init(status: Int32, stdout: String, stderr: String) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum SSHCommandError: LocalizedError, Sendable {
    case setupFailed(String)
    case timedOut(String)
    case failed(status: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .setupFailed(let detail):
            return "初始化 SSH 命令失败: \(detail)"
        case .timedOut(let detail):
            return detail.isEmpty ? "SSH 命令超时" : "SSH 命令超时: \(detail)"
        case .failed(let status, let message):
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "SSH 命令失败 (exit \(status))" : "SSH 命令失败 (exit \(status)): \(detail)"
        }
    }
}

public enum SSHCommandRunner {
    public static func run(
        connectionMode: ConnectionMode,
        password: String?,
        remoteCommand: String,
        stdin: Data? = nil,
        controlPath: String? = nil,
        timeoutSeconds: Double = 180
    ) async throws -> SSHCommandResult {
        let effectivePassword = password?.isEmpty == false ? password : nil
        let (environment, askPassFiles) = try SSHProcessRunner.prepareAskPassEnvironment(password: effectivePassword)
        var cleanupFiles = askPassFiles
        var stdinFileHandle: FileHandle?

        let (options, target) = SSHProcessRunner.buildSSHConnectionOptions(
            for: connectionMode,
            useAskPass: effectivePassword != nil,
            connectTimeout: 15,
            includeKeepAlive: true
        )
        var arguments: [String] = ["-T"]
        if let controlPath {
            arguments.append(contentsOf: ["-S", controlPath])
        }
        arguments.append(contentsOf: options)
        arguments.append(contentsOf: ["--", target, remoteCommand])

        if let stdin {
            let inputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("channel-helper-ssh-\(UUID().uuidString).in")
            do {
                try stdin.write(to: inputURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: inputURL.path)
                guard let handle = FileHandle(forReadingAtPath: inputURL.path) else {
                    throw SSHCommandError.setupFailed("无法打开 SSH 标准输入临时文件")
                }
                stdinFileHandle = handle
                cleanupFiles.append(inputURL)
            } catch {
                for url in cleanupFiles { try? FileManager.default.removeItem(at: url) }
                throw SSHCommandError.setupFailed(error.localizedDescription)
            }
        }

        let cleanupPaths = cleanupFiles
        let inputBox = OptionalFileHandleBox(handle: stdinFileHandle)

        do {
            return try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                process.arguments = arguments
                process.environment = environment
                if let handle = inputBox.handle {
                    process.standardInput = handle
                } else {
                    process.standardInput = FileHandle.nullDevice
                }

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                let stdoutReader = DataPipeReader(handle: stdoutPipe.fileHandleForReading)
                let stderrReader = DataPipeReader(handle: stderrPipe.fileHandleForReading)

                let stdoutCollector = ByteCollector()
                let stderrCollector = ByteCollector()
                let timedOut = LockedBool()
                let drainGroup = DispatchGroup()
                let processControl = ProcessControl(process: process)

                let timeoutWork = DispatchWorkItem {
                    if processControl.isRunning {
                        timedOut.set(true)
                        processControl.terminate()
                    }
                }
                let timeoutControl = CancellableWorkItem(timeoutWork)
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeoutSeconds,
                    execute: timeoutWork
                )

                process.terminationHandler = { proc in
                    timeoutControl.cancel()
                    let exitCode = proc.terminationStatus
                    let wasTimedOut = timedOut.value
                    DispatchQueue.global(qos: .utility).async {
                        _ = drainGroup.wait(timeout: .now() + 1.0)
                        inputBox.close()
                        for url in cleanupPaths { try? FileManager.default.removeItem(at: url) }
                        let stdout = String(decoding: stdoutCollector.value, as: UTF8.self)
                        let stderr = String(decoding: stderrCollector.value, as: UTF8.self)
                        if wasTimedOut {
                            continuation.resume(throwing: SSHCommandError.timedOut(stderr))
                        } else {
                            continuation.resume(returning: SSHCommandResult(
                                status: exitCode,
                                stdout: stdout,
                                stderr: stderr
                            ))
                        }
                    }
                }

                drainGroup.enter()
                drainGroup.enter()
                do {
                    try process.run()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()

                    DispatchQueue.global(qos: .utility).async {
                        defer {
                            stdoutReader.close()
                            drainGroup.leave()
                        }
                        stdoutCollector.set(stdoutReader.readToEnd())
                    }
                    DispatchQueue.global(qos: .utility).async {
                        defer {
                            stderrReader.close()
                            drainGroup.leave()
                        }
                        stderrCollector.set(stderrReader.readToEnd())
                    }
                } catch {
                    drainGroup.leave()
                    drainGroup.leave()
                    timeoutControl.cancel()
                    stdoutReader.close()
                    stderrReader.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    inputBox.close()
                    for url in cleanupPaths { try? FileManager.default.removeItem(at: url) }
                    continuation.resume(throwing: SSHCommandError.setupFailed(error.localizedDescription))
                }
            }
        } catch {
            inputBox.close()
            for url in cleanupPaths { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    public static func runChecked(
        connectionMode: ConnectionMode,
        password: String?,
        remoteCommand: String,
        stdin: Data? = nil,
        controlPath: String? = nil,
        timeoutSeconds: Double = 180
    ) async throws -> SSHCommandResult {
        let result = try await run(
            connectionMode: connectionMode,
            password: password,
            remoteCommand: remoteCommand,
            stdin: stdin,
            controlPath: controlPath,
            timeoutSeconds: timeoutSeconds
        )
        guard result.status == 0 else {
            let message = result.stderr.isEmpty ? result.stdout : result.stderr
            throw SSHCommandError.failed(status: result.status, message: message)
        }
        return result
    }
}

private final class ByteCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    func set(_ value: Bool) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private final class DataPipeReader: @unchecked Sendable {
    private let handle: FileHandle

    init(handle: FileHandle) {
        self.handle = handle
    }

    func readToEnd() -> Data {
        handle.readDataToEndOfFile()
    }

    func close() {
        try? handle.close()
    }
}

private final class OptionalFileHandleBox: @unchecked Sendable {
    let handle: FileHandle?

    init(handle: FileHandle?) {
        self.handle = handle
    }

    func close() {
        try? handle?.close()
    }
}

private final class ProcessControl: @unchecked Sendable {
    private let process: Process

    init(process: Process) {
        self.process = process
    }

    var isRunning: Bool {
        process.isRunning
    }

    func terminate() {
        process.terminate()
    }
}

private final class CancellableWorkItem: @unchecked Sendable {
    private let item: DispatchWorkItem

    init(_ item: DispatchWorkItem) {
        self.item = item
    }

    func cancel() {
        item.cancel()
    }
}
