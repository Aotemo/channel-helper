import Darwin
import Foundation

public enum PiBridgeError: LocalizedError, Sendable {
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .failed(let message):
            return message
        }
    }
}

public enum PiBridgeService {
    private struct LocalProcessResult {
        let status: Int32
        let output: String
    }

    private struct WindowsPayload: Codable {
        let clipboard: String
        let installer: String
        let key: String
        let label: String
        let autoStart: Bool
    }

    public static func randomKey() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: 0...255)
        }
        return Data(bytes)
    }

    public static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func parseAllocatedPort(_ line: String) -> Int? {
        guard let match = line.range(
            of: #"Allocated port \d+ for remote forward"#,
            options: .regularExpression
        ) else {
            return nil
        }
        let parts = String(line[match]).split(separator: " ")
        guard parts.count >= 3, let port = Int(parts[2]), (1...65535).contains(port) else {
            return nil
        }
        return port
    }

    public static func piBridgeResourcesURL() throws -> URL {
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("PiBridge", isDirectory: true) else {
            throw PiBridgeError.failed("应用包缺少 PiBridge 资源目录")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw PiBridgeError.failed("应用包缺少 PiBridge 资源目录: \(root.path)")
        }
        return root
    }

    // MARK: - macOS local service

    public static func installLocalMacService(
        peerKey: Data,
        serverLabel: String,
        onLog: @escaping @Sendable (String) -> Void
    ) throws {
        guard peerKey.count == 32 else {
            throw PiBridgeError.failed("配对密钥长度无效")
        }
        guard !serverLabel.isEmpty else {
            throw PiBridgeError.failed("服务器标签无效")
        }

        let fm = FileManager.default
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let base = home
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent("PiClipboard", isDirectory: true)
        let peers = base.appendingPathComponent("peers", isDirectory: true)
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let label = "local.pi.clipboard"
        let plistURL = launchAgents.appendingPathComponent("\(label).plist")
        let binaryURL = base.appendingPathComponent("pi-clipboard")
        let domain = "gui/\(getuid())"

        let sourceURL = try piBridgeResourcesURL().appendingPathComponent("macos/Clipboard.swift")
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw PiBridgeError.failed("应用包缺少 macOS Clipboard.swift")
        }

        try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: peers, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: peers.path)

        let loaded = (try? runLocal(
            executablePath: "/bin/launchctl",
            arguments: ["print", "\(domain)/\(label)"]
        ).status) == 0
        if !loaded && PortChecker.isPortBound(bindAddress: "127.0.0.1", port: 18944) {
            throw PiBridgeError.failed("本机端口 18944 已被其他进程占用，无法启动 Pi Clipboard")
        }

        let work = base.appendingPathComponent("install-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }

        let compiledURL = work.appendingPathComponent("pi-clipboard")
        onLog("编译 macOS Pi Clipboard 服务...")
        let compile = try runLocal(
            executablePath: "/usr/bin/xcrun",
            arguments: [
                "swiftc", "-swift-version", "5",
                sourceURL.path, "-o", compiledURL.path
            ],
            timeoutSeconds: 180
        )
        guard compile.status == 0 else {
            throw PiBridgeError.failed("编译 macOS Pi Clipboard 失败: \(compile.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        let peerURL = peers.appendingPathComponent("\(serverLabel).key")
        try peerKey.write(to: peerURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: peerURL.path)

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [binaryURL.path],
            "KeepAlive": true,
            "LimitLoadToSessionType": "Aqua"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let plistStage = work.appendingPathComponent("service.plist")
        try plistData.write(to: plistStage, options: .atomic)

        if loaded {
            _ = try? runLocal(executablePath: "/bin/launchctl", arguments: ["bootout", "\(domain)/\(label)"])
            for _ in 0..<20 {
                let printed = (try? runLocal(
                    executablePath: "/bin/launchctl",
                    arguments: ["print", "\(domain)/\(label)"]
                ).status) == 0
                if !printed { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: compiledURL.path)
        try replaceItem(at: binaryURL, with: compiledURL)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)
        try replaceItem(at: plistURL, with: plistStage)

        let bootstrap = try runLocal(
            executablePath: "/bin/launchctl",
            arguments: ["bootstrap", domain, plistURL.path]
        )
        guard bootstrap.status == 0 else {
            throw PiBridgeError.failed("启动 macOS Pi Clipboard 失败: \(bootstrap.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        var bound = false
        for _ in 0..<50 {
            if PortChecker.isPortBound(bindAddress: "127.0.0.1", port: 18944) {
                bound = true
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard bound else {
            throw PiBridgeError.failed("Pi Clipboard 已加载但 127.0.0.1:18944 未在监听")
        }
        onLog("macOS 本机 Pi Clipboard 服务已启动，配对标签 \(serverLabel)")
    }

    // MARK: - Linux remote service

    public static func installLinuxServices(
        connectionMode: ConnectionMode,
        password: String?,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws {
        let tarData = try makeLinuxArchive()
        let script = """
        set -euo pipefail
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        tar -xzf - -C "$tmp"
        bash "$tmp/linux/install-remote.sh"
        """
        let remoteCommand = "bash -c " + SSHProcessRunner.shellQuote(script)
        onLog("上传并安装 Linux 远端 Pi Bridge 服务...")
        let result = try await SSHCommandRunner.runChecked(
            connectionMode: connectionMode,
            password: password,
            remoteCommand: remoteCommand,
            stdin: tarData,
            timeoutSeconds: 180
        )
        let summary = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty {
            onLog(summary)
        }
    }

    public static func pairRemote(
        connectionMode: ConnectionMode,
        password: String?,
        tag: String,
        keyHex: String,
        controlPath: String? = nil
    ) async throws {
        guard PiBridgeConfig.isValidTag(tag) else {
            throw PiBridgeError.failed("设备名无效: \(tag)")
        }
        guard keyHex.count == 64 else {
            throw PiBridgeError.failed("配对密钥格式无效")
        }
        let command = "env LC_PI_BRIDGE=\(SSHProcessRunner.shellQuote(tag)) \"$HOME/.local/bin/pi_bridge.py\" --pair"
        _ = try await SSHCommandRunner.runChecked(
            connectionMode: connectionMode,
            password: password,
            remoteCommand: command,
            stdin: Data((keyHex + "\n").utf8),
            controlPath: controlPath,
            timeoutSeconds: 60
        )
    }

    public static func registerRemoteRoute(
        connectionMode: ConnectionMode,
        tag: String,
        port: Int,
        controlPath: String
    ) async throws {
        guard PiBridgeConfig.isValidTag(tag) else {
            throw PiBridgeError.failed("设备名无效: \(tag)")
        }
        guard (1...65535).contains(port) else {
            throw PiBridgeError.failed("远端端口无效: \(port)")
        }
        let command = "\"$HOME/.local/bin/pi_bridge.py\" --register-route \(SSHProcessRunner.shellQuote(tag)) \(port)"
        _ = try await SSHCommandRunner.runChecked(
            connectionMode: connectionMode,
            password: nil,
            remoteCommand: command,
            controlPath: controlPath,
            timeoutSeconds: 30
        )
    }

    public static func unregisterRemoteRoute(
        connectionMode: ConnectionMode,
        tag: String,
        controlPath: String
    ) async throws {
        guard PiBridgeConfig.isValidTag(tag) else { return }
        let command = "\"$HOME/.local/bin/pi_bridge.py\" --unregister-route \(SSHProcessRunner.shellQuote(tag))"
        _ = try await SSHCommandRunner.runChecked(
            connectionMode: connectionMode,
            password: nil,
            remoteCommand: command,
            controlPath: controlPath,
            timeoutSeconds: 20
        )
    }

    // MARK: - Windows remote service

    public static func installWindowsService(
        connectionMode: ConnectionMode,
        password: String?,
        serverLabel: String,
        keyHex: String,
        autoStart: Bool,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws {
        guard keyHex.count == 64 else {
            throw PiBridgeError.failed("Windows 配对密钥格式无效")
        }
        let resources = try piBridgeResourcesURL()
        let clipboardURL = resources.appendingPathComponent("windows/Clipboard.cs")
        let installerURL = resources.appendingPathComponent("windows/install-remote.ps1")
        let clipboardData = try Data(contentsOf: clipboardURL)
        let installerData = try Data(contentsOf: installerURL)

        let payload = WindowsPayload(
            clipboard: clipboardData.base64EncodedString(),
            installer: installerData.base64EncodedString(),
            key: keyHex,
            label: serverLabel,
            autoStart: autoStart
        )
        let jsonData = try JSONEncoder().encode(payload)

        let bootstrap = """
        $ErrorActionPreference = 'Stop'
        $data = [Console]::In.ReadToEnd() | ConvertFrom-Json
        $work = Join-Path $env:TEMP ('ch-pi-' + [guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $work | Out-Null
        try {
            [IO.File]::WriteAllBytes((Join-Path $work 'Clipboard.cs'), [Convert]::FromBase64String($data.clipboard))
            [IO.File]::WriteAllBytes((Join-Path $work 'install-remote.ps1'), [Convert]::FromBase64String($data.installer))
            $env:CH_PI_KEY_HEX = $data.key
            $env:CH_PI_HOST = $data.label
            $env:CH_PI_AUTOSTART = if ($data.autoStart) { '1' } else { '0' }
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'install-remote.ps1')
            if ($LASTEXITCODE -ne 0) { throw 'Pi Clipboard installer failed.' }
        } finally {
            Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
        """
        guard let encodedData = bootstrap.data(using: .utf16LittleEndian) else {
            throw PiBridgeError.failed("无法编码 Windows 安装脚本")
        }
        let encoded = encodedData.base64EncodedString()
        let remoteCommand = "powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand \(encoded)"

        onLog("上传并安装 Windows Pi Clipboard 服务...")
        let result = try await SSHCommandRunner.runChecked(
            connectionMode: connectionMode,
            password: password,
            remoteCommand: remoteCommand,
            stdin: jsonData,
            timeoutSeconds: 300
        )
        let summary = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty {
            onLog(summary)
        }
    }

    public static func exportWindowsInstaller(to directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let resources = try piBridgeResourcesURL().appendingPathComponent("windows", isDirectory: true)
        for name in ["Clipboard.cs", "install.ps1", "install-remote.ps1"] {
            let source = resources.appendingPathComponent(name)
            let destination = directory.appendingPathComponent(name)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: source, to: destination)
        }
        let readme = """
        Windows 客户端安装说明
        1. 在 Windows 上打开 PowerShell，进入本目录。
        2. 配对并安装：powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\\install.ps1 <SSH别名> -AutoStart
        3. 在 SSH 客户端的 ~/.ssh/config 中为该主机添加：
           RemoteForward 127.0.0.1:0 127.0.0.1:18944
           ControlPath none
        4. 若使用独立设备名，设置 SetEnv LC_PI_BRIDGE=<设备名> 并确认服务端接受 LC_* 环境变量。
        """
        try Data(readme.utf8).write(to: directory.appendingPathComponent("README.txt"), options: .atomic)
    }

    // MARK: - Helpers

    private static func makeLinuxArchive() throws -> Data {
        let resources = try piBridgeResourcesURL()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-czf", "-", "-C", resources.path, "linux"]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let errorData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            guard process.terminationStatus == 0 else {
                let detail = String(decoding: errorData, as: UTF8.self)
                throw PiBridgeError.failed("打包 Linux 资源失败: \(detail)")
            }
            return data
        } catch {
            try? stdoutPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForWriting.close()
            throw error
        }
    }

    private static func replaceItem(at destination: URL, with source: URL) throws {
        let result = source.path.withCString { sourcePath in
            destination.path.withCString { destinationPath in
                Darwin.rename(sourcePath, destinationPath)
            }
        }
        guard result == 0 else {
            let detail = String(cString: strerror(errno))
            throw PiBridgeError.failed("替换文件失败 \(destination.path): \(detail)")
        }
    }

    private static func runLocal(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: Double = 30
    ) throws -> LocalProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let timedOut = LockedFlag()
        let control = LocalProcessControl(process: process)
        do {
            try process.run()
            try? pipe.fileHandleForWriting.close()
            let killWork = DispatchWorkItem {
                if control.isRunning {
                    timedOut.set(true)
                    control.terminate()
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: killWork)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            killWork.cancel()
            try? pipe.fileHandleForReading.close()
            if timedOut.value {
                throw PiBridgeError.failed("执行 \(executablePath) 超时")
            }
            let output = String(decoding: data, as: UTF8.self)
            return LocalProcessResult(status: process.terminationStatus, output: output)
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            throw error
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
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

private final class LocalProcessControl: @unchecked Sendable {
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
