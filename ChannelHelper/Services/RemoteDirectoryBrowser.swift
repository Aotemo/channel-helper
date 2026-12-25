import Darwin
import Foundation

public struct RemoteDirectoryListing: Equatable, Sendable {
    public let resolvedPath: String
    public let parentPath: String?
    public let directories: [String]

    public init(resolvedPath: String, parentPath: String?, directories: [String]) {
        self.resolvedPath = resolvedPath
        self.parentPath = parentPath
        self.directories = directories
    }
}

public enum RemoteBrowserError: LocalizedError {
    case directoryNotAccessible(String)
    case cancelled
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .directoryNotAccessible(let path):
            return "无法访问远端目录: \(path)"
        case .cancelled:
            return "已取消读取远端目录"
        case .commandFailed(let detail):
            return detail
        }
    }
}

public enum RemoteDirectoryBrowser {
    private static let pwdPrefix = "__CH_PWD__:"
    private static let dirPrefix = "__CH_DIR__:"

    private final class CancellationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var process: Process?
        private var tempFiles: [URL] = []

        func attach(process: Process, tempFiles: [URL]) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled {
                for url in tempFiles {
                    try? FileManager.default.removeItem(at: url)
                }
                return false
            }
            self.process = process
            self.tempFiles = tempFiles
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let proc = process
            let files = tempFiles
            tempFiles = []
            lock.unlock()

            for url in files {
                try? FileManager.default.removeItem(at: url)
            }
            if let proc, proc.isRunning {
                let pid = proc.processIdentifier
                if pid > 0 {
                    ActivePIDRegistry.terminateProcessTree(pid: pid, signal: SIGTERM)
                }
                proc.terminate()
            }
        }

        func cleanup() {
            lock.lock()
            let files = tempFiles
            tempFiles = []
            process = nil
            lock.unlock()
            for url in files {
                try? FileManager.default.removeItem(at: url)
            }
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    public static func listDirectories(
        connectionMode: ConnectionMode,
        password: String?,
        path: String,
        includeHidden: Bool = false
    ) async throws -> RemoteDirectoryListing {
        try SSHProcessRunner.validateConnectionMode(connectionMode)
        if Task.isCancelled {
            throw RemoteBrowserError.cancelled
        }

        let effectivePassword = password?.isEmpty == false ? password : nil
        let (options, target) = SSHProcessRunner.buildSSHConnectionOptions(
            for: connectionMode,
            useAskPass: effectivePassword != nil,
            connectTimeout: 12,
            includeKeepAlive: false
        )
        let script = buildListScript(path: path, includeHidden: includeHidden)

        var args = options
        args.append("--")
        args.append(target)
        args.append(script)

        let (environment, tempFiles) = try SSHProcessRunner.prepareAskPassEnvironment(password: effectivePassword)
        let sshArgs = args
        let cancelBox = CancellationBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                process.arguments = sshArgs
                process.environment = environment
                process.standardInput = FileHandle.nullDevice

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                guard cancelBox.attach(process: process, tempFiles: tempFiles) else {
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    continuation.resume(throwing: RemoteBrowserError.cancelled)
                    return
                }

                final class DataBox: @unchecked Sendable {
                    var data = Data()
                }
                let stdoutBox = DataBox()
                let stderrBox = DataBox()
                let drainGroup = DispatchGroup()
                let pidTracker = SSHProcessRunner.ProcessPIDTracker()

                process.terminationHandler = { proc in
                    let exitedPID = proc.processIdentifier
                    let status = proc.terminationStatus
                    pidTracker.markExited(pid: exitedPID)
                    DispatchQueue.global(qos: .userInitiated).async {
                        _ = drainGroup.wait(timeout: .now() + 1.0)
                        cancelBox.cleanup()

                        if cancelBox.isCancelled {
                            continuation.resume(throwing: RemoteBrowserError.cancelled)
                            return
                        }

                        let stdout = String(decoding: stdoutBox.data, as: UTF8.self)
                        let stderr = String(decoding: stderrBox.data, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)

                        if status != 0 {
                            if status == 42 {
                                continuation.resume(
                                    throwing: RemoteBrowserError.directoryNotAccessible(path.isEmpty ? "~" : path)
                                )
                            } else {
                                let msg = stderr.isEmpty
                                    ? "连接远端失败 (code \(status))"
                                    : stderr.components(separatedBy: .newlines).last ?? stderr
                                continuation.resume(throwing: RemoteBrowserError.commandFailed(msg))
                            }
                            return
                        }

                        continuation.resume(returning: parseListingOutput(stdout))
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

                    // Drain stdout and stderr concurrently to avoid pipe-buffer deadlocks.
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer {
                            try? stdoutPipe.fileHandleForReading.close()
                            drainGroup.leave()
                        }
                        stdoutBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer {
                            try? stderrPipe.fileHandleForReading.close()
                            drainGroup.leave()
                        }
                        stderrBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    }
                } catch {
                    drainGroup.leave()
                    drainGroup.leave()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    cancelBox.cleanup()
                    continuation.resume(
                        throwing: RemoteBrowserError.commandFailed("启动 ssh 失败: \(error.localizedDescription)")
                    )
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    static func buildListScript(path: String, includeHidden: Bool) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePath = trimmed.isEmpty ? "~" : trimmed
        let quotedPath = "'" + effectivePath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let globClause = includeHidden ? "* .*" : "*"

        let innerScript = """
        case "$1" in
            ""|"~") target="$HOME" ;;
            "~/"*) target="$HOME/${1#~/}" ;;
            *) target="$1" ;;
        esac
        cd -- "$target" 2>/dev/null || exit 42
        printf "%s%s\\n" "\(pwdPrefix)" "$(pwd -P)"
        for entry in \(globClause); do
            [ "$entry" = "." ] && continue
            [ "$entry" = ".." ] && continue
            if [ -d "$entry" ]; then
                printf "%s%s\\n" "\(dirPrefix)" "$entry"
            fi
        done
        exit 0
        """

        return "/bin/sh -c '\(innerScript)' _ \(quotedPath)"
    }

    static func parseListingOutput(_ output: String) -> RemoteDirectoryListing {
        var resolvedPath = "/"
        var dirs: [String] = []

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.hasPrefix(pwdPrefix) {
                resolvedPath = String(line.dropFirst(pwdPrefix.count))
            } else if line.hasPrefix(dirPrefix) {
                let name = String(line.dropFirst(dirPrefix.count))
                if !name.isEmpty && name != "." && name != ".." {
                    dirs.append(name)
                }
            }
        }

        let parentPath: String?
        if resolvedPath == "/" || resolvedPath.isEmpty {
            parentPath = nil
        } else {
            let parent = (resolvedPath as NSString).deletingLastPathComponent
            parentPath = parent.isEmpty ? "/" : parent
        }

        return RemoteDirectoryListing(
            resolvedPath: resolvedPath,
            parentPath: parentPath,
            directories: dirs.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        )
    }
}
