import Darwin
import Foundation
import Testing
@testable import ChannelHelper

@Suite("SSHConfigParser")
struct SSHConfigParserTests {
    @Test("Parses hosts, ignores wildcards and negations, preserves first-match semantics")
    func parsesBasicConfig() {
        let sample = """
        # Global defaults
        Host *
            ServerAliveInterval 60

        Host prod-api prod-backup !prod-excluded *.internal
            HostName 10.0.1.10
            User deploy
            Port 2222
            IdentityFile ~/.ssh/id_prod
            ProxyJump bastion

        Host prod-api
            HostName 10.0.1.99
            Port 2200
        """

        let hosts = SSHConfigParser.parse(content: sample)
        #expect(hosts.count == 2)

        let api = hosts[0]
        #expect(api.alias == "prod-api")
        #expect(api.hostName == "10.0.1.10")
        #expect(api.user == "deploy")
        #expect(api.port == 2222)
        #expect(api.identityFile == "~/.ssh/id_prod")
        #expect(api.proxyJump == "bastion")

        let backup = hosts[1]
        #expect(backup.alias == "prod-backup")
        #expect(backup.hostName == "10.0.1.10")
    }

    @Test("Handles Include files, Match blocks, and Key=Value syntax")
    func parsesIncludeAndMatchBlocks() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("channel-helper-ssh-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let includedFile = tempDir.appendingPathComponent("extra.conf")
        try """
        Host extra-db
            HostName=10.10.0.5
            User="db admin"
            Port=2202
        """.write(to: includedFile, atomically: true, encoding: .utf8)

        let mainFile = tempDir.appendingPathComponent("config")
        try """
        Include \(tempDir.path)/*.conf

        Match host *.corp
            User ignored-user

        Host app-server
            HostName 10.10.0.6
        """.write(to: mainFile, atomically: true, encoding: .utf8)

        let hosts = SSHConfigParser.parseFile(at: mainFile.path)
        #expect(hosts.count == 2)
        #expect(hosts[0].alias == "extra-db")
        #expect(hosts[0].hostName == "10.10.0.5")
        #expect(hosts[0].user == "db admin")
        #expect(hosts[0].port == 2202)
        #expect(hosts[1].alias == "app-server")
        #expect(hosts[1].hostName == "10.10.0.6")
        #expect(hosts[1].user == nil)
    }
}

@Suite("TunnelConfig")
struct TunnelConfigTests {
    @Test("Decodes legacy single-port JSON into forwards array")
    func migratesLegacySinglePortJSON() throws {
        let json = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy",
          "connectionMode": { "sshConfig": { "alias": "dev-box" } },
          "localBindAddress": "127.0.0.1",
          "localPort": 8443,
          "remoteHost": "127.0.0.1",
          "remotePort": 443,
          "autoReconnect": true,
          "usesPassword": false
        }
        """
        let decoded = try JSONDecoder().decode(TunnelConfig.self, from: Data(json.utf8))
        #expect(decoded.forwards.count == 1)
        #expect(decoded.forwards[0].localPort == 8443)
        #expect(decoded.forwards[0].remotePort == 443)
        #expect(decoded.forwards[0].browserScheme == .https)
        #expect(decoded.forwards[0].browserURLString == "https://127.0.0.1:8443")
        #expect(decoded.forwards[0].direction == .local)
    }

    @Test("Round-trips remote forward direction and default dynamic remote port")
    func roundTripsRemoteForward() throws {
        let rule = PortForwardRule(
            localBindAddress: "127.0.0.1",
            localPort: 0,
            remoteHost: "127.0.0.1",
            remotePort: 18944,
            direction: .remote
        )
        #expect(rule.forwardSpec == "127.0.0.1:0:127.0.0.1:18944")
        #expect(rule.summaryText == "R 127.0.0.1:0 -> 127.0.0.1:18944")

        let data = try JSONEncoder().encode(rule)
        let decoded = try JSONDecoder().decode(PortForwardRule.self, from: data)
        #expect(decoded == rule)
        #expect(decoded.direction == .remote)
    }

    @Test("Brackets IPv6 addresses in forwardSpec and browserURLString")
    func bracketsIPv6Addresses() {
        let rule = PortForwardRule(
            localBindAddress: "::1",
            localPort: 8080,
            remoteHost: "::1",
            remotePort: 3000
        )
        #expect(rule.forwardSpec == "[::1]:8080:[::1]:3000")
        #expect(rule.browserURLString == "http://[::1]:8080")
    }

    @Test("Compares connection parameters independently of metadata")
    func comparesConnectionParameters() {
        let base = TunnelConfig(
            name: "Web",
            connectionMode: .sshConfig(alias: "dev-box"),
            forwards: [PortForwardRule(localPort: 8080, remotePort: 3000, browserScheme: .http)],
            autoReconnect: true,
            autoConnectOnLaunch: false
        )
        var metadataOnlyChange = base
        metadataOnlyChange.name = "Web Renamed"
        metadataOnlyChange.autoConnectOnLaunch = true
        metadataOnlyChange.forwards[0].browserScheme = .https
        #expect(base.hasSameConnectionParameters(as: metadataOnlyChange))

        var portChange = base
        portChange.forwards[0].localPort = 8081
        #expect(!base.hasSameConnectionParameters(as: portChange))
    }
}

@Suite("SSHProcessRunner")
struct SSHProcessRunnerTests {
    @Test("Builds ssh arguments for multi-port SSH Config host without password")
    func buildsArgsForMultiPortSSHConfigKeyAuth() {
        let config = TunnelConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            forwards: [
                PortForwardRule(localPort: 8080, remotePort: 3000),
                PortForwardRule(localPort: 5432, remotePort: 5432)
            ]
        )

        let args = SSHProcessRunner.buildArguments(for: config, useAskPass: false)
        #expect(args.contains("-N"))
        #expect(args.contains("-T"))
        #expect(args.contains("127.0.0.1:8080:127.0.0.1:3000"))
        #expect(args.contains("127.0.0.1:5432:127.0.0.1:5432"))
        #expect(args.contains("BatchMode=yes"))
        #expect(Array(args.suffix(2)) == ["--", "dev-box"])

        let cmd = SSHProcessRunner.displayCommand(for: config)
        #expect(cmd.hasPrefix("ssh -N -T -L 127.0.0.1:8080:127.0.0.1:3000 -L 127.0.0.1:5432:127.0.0.1:5432"))
    }

    @Test("Builds ssh arguments for manual server with password")
    func buildsArgsForManualPasswordAuth() {
        let config = TunnelConfig(
            connectionMode: .manual(
                ManualServerConfig(host: "192.168.1.50", port: 2222, user: "ubuntu")
            ),
            localBindAddress: "0.0.0.0",
            localPort: 5432,
            remoteHost: "127.0.0.1",
            remotePort: 5432,
            usesPassword: true
        )

        let args = SSHProcessRunner.buildArguments(for: config, useAskPass: true)
        #expect(args.contains("NumberOfPasswordPrompts=1"))
        #expect(!args.contains("BatchMode=yes"))
        #expect(args.contains("-p"))
        #expect(args.contains("2222"))
        #expect(Array(args.suffix(2)) == ["--", "ubuntu@192.168.1.50"])
    }

    @Test("Builds remote forward arguments and control master for managed tunnels")
    func buildsRemoteForwardWithControlPath() {
        let config = TunnelConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            forwards: [
                PortForwardRule(
                    localBindAddress: "127.0.0.1",
                    localPort: 0,
                    remoteHost: "127.0.0.1",
                    remotePort: 18944,
                    direction: .remote
                )
            ]
        )
        let args = SSHProcessRunner.buildArguments(
            for: config,
            useAskPass: false,
            controlPath: "/tmp/ch-test.sock"
        )
        #expect(args.contains("-R"))
        #expect(args.contains("127.0.0.1:0:127.0.0.1:18944"))
        #expect(args.contains("ControlMaster=yes"))
        #expect(args.contains("ControlPath=/tmp/ch-test.sock"))
        #expect(!args.contains("-L"))
    }

    @Test("Allows remote port 0 while rejecting invalid local port 0")
    func validatesRemoteDynamicPort() {
        let remote = TunnelConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            forwards: [
                PortForwardRule(localPort: 0, remotePort: 18944, direction: .remote)
            ]
        )
        #expect(throws: Never.self) {
            try SSHProcessRunner.validate(config: remote)
        }

        let localZero = TunnelConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            localPort: 0,
            remotePort: 80
        )
        #expect(throws: SSHLaunchError.self) {
            try SSHProcessRunner.validate(config: localZero)
        }
    }

    @Test("Rejects duplicate local ports within the same tunnel")
    func rejectsDuplicateLocalPorts() {
        let config = TunnelConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            forwards: [
                PortForwardRule(localPort: 8080, remotePort: 80),
                PortForwardRule(localPort: 8080, remotePort: 81)
            ]
        )

        #expect(throws: SSHLaunchError.self) {
            try SSHProcessRunner.validate(config: config)
        }
    }

    @Test("Rejects wildcard and loopback overlap on the same local port")
    func rejectsWildcardAndLoopbackConflict() {
        let config = TunnelConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            forwards: [
                PortForwardRule(localBindAddress: "0.0.0.0", localPort: 8080, remotePort: 80),
                PortForwardRule(localBindAddress: "127.0.0.1", localPort: 8080, remotePort: 81)
            ]
        )

        #expect(throws: SSHLaunchError.self) {
            try SSHProcessRunner.validate(config: config)
        }
    }

    @Test("Rejects option-like hosts and invalid remote hosts")
    func rejectsUnsafeHosts() {
        let dashAlias = TunnelConfig(
            connectionMode: .sshConfig(alias: "-oProxyCommand=id"),
            localPort: 8080,
            remotePort: 80
        )
        #expect(throws: SSHLaunchError.self) {
            try SSHProcessRunner.validate(config: dashAlias)
        }

        let emptyRemote = TunnelConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            localPort: 8080,
            remoteHost: "   ",
            remotePort: 80
        )
        #expect(throws: SSHLaunchError.self) {
            try SSHProcessRunner.validate(config: emptyRemote)
        }
    }
}

@Suite("PortChecker")
struct PortCheckerTests {
    @Test("Finds an available local port")
    func findsAvailablePort() {
        let port = PortChecker.findAvailablePort(preferredPort: 49152, excluding: [49152])
        #expect(port != nil)
        #expect(port != 49152)
    }

    @Test("Detects active wildcard listener as conflicting with both 0.0.0.0 and 127.0.0.1")
    func detectsActiveListenerConflict() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bindResult == 0)
        try #require(listen(fd, 1) == 0)

        var boundAddr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &length)
            }
        }
        try #require(nameResult == 0)
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        try #require(port > 0)

        #expect(PortChecker.isPortBound(bindAddress: "0.0.0.0", port: port))
        #expect(!PortChecker.isPortAvailable(bindAddress: "0.0.0.0", port: port))
        #expect(!PortChecker.isPortAvailable(bindAddress: "127.0.0.1", port: port))
    }
}

@Suite("TunnelPersistence")
struct TunnelPersistenceTests {
    @Test("Backs up corrupted JSON and reports diagnostic error")
    func backsUpCorruptedFile() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("channel-helper-persist-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("tunnels.json")
        try "{ not valid json".write(to: fileURL, atomically: true, encoding: .utf8)

        let result = TunnelPersistence.loadWithDiagnostics(from: fileURL)
        #expect(result.tunnels.isEmpty)
        #expect(result.errorMessage != nil)

        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(files.contains { $0.hasPrefix("tunnels.json.corrupted-") })
    }
}

@Suite("SyncTaskConfig")
struct SyncTaskConfigTests {
    @Test("Disables deleteExtraneous when bidirectional and round-trips JSON")
    func enforcesBidirectionalSafetyAndCodable() throws {
        let task = SyncTaskConfig(
            name: "Project Sync",
            connectionMode: .sshConfig(alias: "dev-box"),
            localPath: "~/Projects/demo",
            remotePath: "~/workspace/demo",
            direction: .bidirectional,
            triggerMode: .watch,
            intervalSeconds: 120,
            remotePollIntervalSeconds: 30,
            deleteExtraneous: true,
            excludePatterns: [".DS_Store", ".git"],
            respectGitignore: true,
            autoStartOnLaunch: true,
            usesPassword: false
        )

        #expect(!task.effectiveDeleteExtraneous)
        #expect(task.needsLocalWatcher)
        #expect(task.needsRemotePolling)
        #expect(task.activeIntervalSeconds == 30)

        let data = try JSONEncoder().encode(task)
        let decoded = try JSONDecoder().decode(SyncTaskConfig.self, from: data)
        #expect(decoded == task)
    }

    @Test("Formats intervals cleanly")
    func formatsIntervals() {
        #expect(SyncTaskConfig.formatInterval(15) == "15秒")
        #expect(SyncTaskConfig.formatInterval(60) == "1分钟")
        #expect(SyncTaskConfig.formatInterval(90) == "1分30秒")
        #expect(SyncTaskConfig.formatInterval(3600) == "1小时")
    }
}

@Suite("RsyncProcessRunner")
struct RsyncProcessRunnerTests {
    @Test("Builds upload arguments with delete, excludes, gitignore, and ssh transport")
    func buildsUploadArguments() {
        let config = SyncTaskConfig(
            connectionMode: .manual(
                ManualServerConfig(host: "10.0.0.8", port: 2222, user: "deploy", identityFile: "~/.ssh/id_ed25519")
            ),
            localPath: "/tmp/local-dir",
            remotePath: "~/remote dir",
            direction: .upload,
            deleteExtraneous: true,
            excludePatterns: [".DS_Store", "node_modules"],
            respectGitignore: true
        )

        let args = RsyncProcessRunner.buildArguments(
            for: config,
            transferDirection: .upload,
            updateOnly: false,
            dryRun: true,
            useAskPass: false
        )

        #expect(args.contains("-az"))
        #expect(args.contains("--itemize-changes"))
        #expect(args.contains("-n"))
        #expect(args.contains("--delete"))
        #expect(!args.contains("-u"))
        #expect(args.contains("--exclude=.DS_Store"))
        #expect(args.contains("--exclude=node_modules"))
        #expect(args.contains("-f"))
        #expect(args.contains(":- .gitignore"))
        #expect(Array(args.suffix(3)) == ["--", "/tmp/local-dir/", "deploy@10.0.0.8:~/remote\\ dir/"])

        let cmd = RsyncProcessRunner.displayCommand(for: config)
        #expect(cmd.hasPrefix("rsync "))
        #expect(cmd.contains("--delete"))
    }

    @Test("Builds bidirectional display command as two update-only passes without delete")
    func buildsBidirectionalCommand() {
        let config = SyncTaskConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            localPath: "/tmp/demo",
            remotePath: "/srv/demo",
            direction: .bidirectional,
            deleteExtraneous: true
        )

        let cmd = RsyncProcessRunner.displayCommand(for: config)
        #expect(cmd.contains(" && "))
        #expect(cmd.contains(" -u "))
        #expect(!cmd.contains("--delete"))
    }

    @Test("Builds safe POSIX mkdir commands for tilde and quoted paths")
    func buildsRemoteMkdirCommand() {
        #expect(RsyncProcessRunner.buildRemoteMkdirCommand(for: "~") == "mkdir -p -- \"$HOME\"")
        #expect(RsyncProcessRunner.buildRemoteMkdirCommand(for: "~/my app") == "mkdir -p -- \"$HOME\"/'my app'")
        #expect(RsyncProcessRunner.buildRemoteMkdirCommand(for: "/srv/a'b") == "mkdir -p -- '/srv/a'\\''b'")
    }

    @Test("Parses both openrsync (9-char) and GNU rsync (11-char) itemize output")
    func parsesItemizeOutput() {
        let addedOpen = RsyncProcessRunner.parseItemizeLine(">f+++++++ src/main.swift", directionLabel: "上传")
        #expect(addedOpen?.action == .added)
        #expect(addedOpen?.path == "src/main.swift")

        let addedGNU = RsyncProcessRunner.parseItemizeLine("<f+++++++++ README.md", directionLabel: "下载")
        #expect(addedGNU?.action == .added)
        #expect(addedGNU?.path == "README.md")

        let updatedOpen = RsyncProcessRunner.parseItemizeLine(">f.s..... a.txt", directionLabel: "上传")
        #expect(updatedOpen?.action == .updated)
        #expect(updatedOpen?.path == "a.txt")

        let deletedOpen = RsyncProcessRunner.parseItemizeLine("*deleting old.txt", directionLabel: "上传")
        #expect(deletedOpen?.action == .deleted)
        #expect(deletedOpen?.path == "old.txt")

        let deletedGNU = RsyncProcessRunner.parseItemizeLine("*deleting   nested/old.txt", directionLabel: "下载")
        #expect(deletedGNU?.action == .deleted)
        #expect(deletedGNU?.path == "nested/old.txt")

        let dirNew = RsyncProcessRunner.parseItemizeLine("cd+++++++ sub/", directionLabel: "上传")
        #expect(dirNew?.action == .directory)

        let rootNoise = RsyncProcessRunner.parseItemizeLine(".d..t.... ./", directionLabel: "上传")
        #expect(rootNoise == nil)
    }

    @Test("Rejects missing local directory on upload")
    func rejectsMissingLocalDirOnUpload() {
        let config = SyncTaskConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            localPath: "/tmp/channel-helper-nonexistent-\(UUID().uuidString)",
            remotePath: "/srv/app",
            direction: .upload
        )
        #expect(throws: RsyncError.self) {
            try RsyncProcessRunner.validate(config: config)
        }
    }
}

@Suite("RemoteDirectoryBrowser")
struct RemoteDirectoryBrowserTests {
    @Test("Parses directory listing while ignoring MOTD noise and sorting names")
    func parsesListingOutput() {
        let raw = """
        Welcome to Ubuntu 24.04 LTS
        Last login: Mon Nov 30 09:00:00
        __CH_PWD__:/home/deploy/projects
        __CH_DIR__:zeta
        __CH_DIR__:Alpha
        __CH_DIR__:beta dir
        """

        let listing = RemoteDirectoryBrowser.parseListingOutput(raw)
        #expect(listing.resolvedPath == "/home/deploy/projects")
        #expect(listing.parentPath == "/home/deploy")
        #expect(listing.directories == ["Alpha", "beta dir", "zeta"])
    }

    @Test("Returns nil parentPath for root directory")
    func handlesRootDirectory() {
        let listing = RemoteDirectoryBrowser.parseListingOutput("__CH_PWD__:/\n__CH_DIR__:srv\n")
        #expect(listing.resolvedPath == "/")
        #expect(listing.parentPath == nil)
        #expect(listing.directories == ["srv"])
    }

    @Test("List script succeeds on empty directories and directories ending with regular files")
    func listScriptSucceedsOnEmptyAndFileEndingDirs() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("channel-helper-browser-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func runScript(path: String, includeHidden: Bool) throws -> (Int32, String) {
            let script = RemoteDirectoryBrowser.buildListScript(path: path, includeHidden: includeHidden)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", script]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        // 1. Empty directory
        let (emptyStatus, emptyOut) = try runScript(path: tempDir.path, includeHidden: false)
        #expect(emptyStatus == 0)
        let emptyListing = RemoteDirectoryBrowser.parseListingOutput(emptyOut)
        #expect(emptyListing.directories.isEmpty)

        // 2. Directory containing subdir + hidden dir + regular file sorting last
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent("alpha dir"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent(".hidden-dir"),
            withIntermediateDirectories: true
        )
        try "hello".write(to: tempDir.appendingPathComponent("zzz-file.pdf"), atomically: true, encoding: .utf8)

        let (visibleStatus, visibleOut) = try runScript(path: tempDir.path, includeHidden: false)
        #expect(visibleStatus == 0)
        let visibleListing = RemoteDirectoryBrowser.parseListingOutput(visibleOut)
        #expect(visibleListing.directories == ["alpha dir"])

        let (hiddenStatus, hiddenOut) = try runScript(path: tempDir.path, includeHidden: true)
        #expect(hiddenStatus == 0)
        let hiddenListing = RemoteDirectoryBrowser.parseListingOutput(hiddenOut)
        #expect(hiddenListing.directories == [".hidden-dir", "alpha dir"])
    }
}

@Suite("SyncPersistence")
struct SyncPersistenceTests {
    @Test("Saves and loads tasks and backs up corrupted JSON")
    func savesLoadsAndBacksUpCorruptedFile() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("channel-helper-sync-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("sync-tasks.json")
        let task = SyncTaskConfig(
            name: "Logs",
            connectionMode: .sshConfig(alias: "prod"),
            localPath: "/tmp/logs",
            remotePath: "/var/log/app",
            direction: .download,
            triggerMode: .interval,
            intervalSeconds: 300
        )

        try SyncPersistence.save([task], to: fileURL)
        let loaded = SyncPersistence.loadWithDiagnostics(from: fileURL)
        #expect(loaded.errorMessage == nil)
        #expect(loaded.tasks == [task])

        try "{ corrupted".write(to: fileURL, atomically: true, encoding: .utf8)
        let corrupted = SyncPersistence.loadWithDiagnostics(from: fileURL)
        #expect(corrupted.tasks.isEmpty)
        #expect(corrupted.errorMessage != nil)

        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(files.contains { $0.hasPrefix("sync-tasks.json.corrupted-") })
    }
}

@Suite("SecurityAndRobustnessFixes")
struct SecurityAndRobustnessFixesTests {
    @Test("shellQuote quotes zsh glob and shell metacharacters while keeping plain args unquoted")
    func quotesGlobAndMetaCharacters() {
        #expect(SSHProcessRunner.shellQuote("--exclude=._*") == "'--exclude=._*'")
        #expect(SSHProcessRunner.shellQuote("--exclude=*.log") == "'--exclude=*.log'")
        #expect(SSHProcessRunner.shellQuote("~/my dir") == "'~/my dir'")
        #expect(SSHProcessRunner.shellQuote("127.0.0.1:8080:127.0.0.1:3000") == "127.0.0.1:8080:127.0.0.1:3000")

        let config = SyncTaskConfig(
            connectionMode: .sshConfig(alias: "dev-box"),
            localPath: "/tmp/demo",
            remotePath: "/srv/demo",
            excludePatterns: [".DS_Store", "._*", "*.log"]
        )
        let cmd = RsyncProcessRunner.displayCommand(for: config)
        #expect(cmd.contains("'--exclude=._*'"))
        #expect(cmd.contains("'--exclude=*.log'"))
    }

    @Test("LocalDirectoryWatcher filters excluded directories, globs, and anchored paths")
    func filtersExcludedWatcherPaths() {
        let root = "/Users/test/project"
        let patterns = [".DS_Store", "._*", ".git", "node_modules", "*.log", "/build/", "docs/*.tmp"]

        #expect(LocalDirectoryWatcher.isPathExcluded("\(root)/.DS_Store", rootPath: root, excludePatterns: patterns))
        #expect(LocalDirectoryWatcher.isPathExcluded("\(root)/src/._foo", rootPath: root, excludePatterns: patterns))
        #expect(LocalDirectoryWatcher.isPathExcluded("\(root)/.git/index.lock", rootPath: root, excludePatterns: patterns))
        #expect(LocalDirectoryWatcher.isPathExcluded("\(root)/web/node_modules/pkg/a.js", rootPath: root, excludePatterns: patterns))
        #expect(LocalDirectoryWatcher.isPathExcluded("\(root)/logs/app.log", rootPath: root, excludePatterns: patterns))
        #expect(LocalDirectoryWatcher.isPathExcluded("\(root)/build/output.o", rootPath: root, excludePatterns: patterns))
        #expect(LocalDirectoryWatcher.isPathExcluded("\(root)/docs/draft.tmp", rootPath: root, excludePatterns: patterns))

        #expect(!LocalDirectoryWatcher.isPathExcluded("\(root)/src/main.swift", rootPath: root, excludePatterns: patterns))
        #expect(!LocalDirectoryWatcher.isPathExcluded("\(root)/sub/build/output.o", rootPath: root, excludePatterns: patterns))
        #expect(!LocalDirectoryWatcher.isPathExcluded("\(root)/docs/readme.md", rootPath: root, excludePatterns: patterns))
    }

    @Test("SyncTaskConfig decodes partial JSON with safe defaults")
    func decodesPartialSyncTaskJSON() throws {
        let minimalJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "connectionMode": { "sshConfig": { "alias": "dev-box" } },
          "localPath": "~/demo",
          "remotePath": "/srv/demo"
        }
        """
        let decoded = try JSONDecoder().decode(SyncTaskConfig.self, from: Data(minimalJSON.utf8))
        #expect(decoded.name == "")
        #expect(decoded.direction == .upload)
        #expect(decoded.triggerMode == .manual)
        #expect(decoded.intervalSeconds == 60)
        #expect(decoded.remotePollIntervalSeconds == 30)
        #expect(decoded.excludePatterns == SyncTaskConfig.defaultExcludePatterns)
        #expect(!decoded.deleteExtraneous)
        #expect(!decoded.usesPassword)
    }

    @Test("PortChecker distinguishes permissionDenied from inUse on privileged ports when non-root")
    func distinguishesPrivilegedPortStatus() {
        if geteuid() != 0 {
            let status = PortChecker.portBindStatus(bindAddress: "127.0.0.1", port: 1)
            #expect(status == .permissionDenied)
            #expect(!PortChecker.isPortBound(bindAddress: "127.0.0.1", port: 1))
            #expect(!PortChecker.isPortAvailable(bindAddress: "127.0.0.1", port: 1))
        }
    }
}


@Suite("PiBridge")
struct PiBridgeServiceTests {
    @Test("Validates device tags and sanitizes peer labels")
    func validatesTagsAndLabels() {
        #expect(PiBridgeConfig.isValidTag("default"))
        #expect(PiBridgeConfig.isValidTag("win_01-a"))
        #expect(!PiBridgeConfig.isValidTag(""))
        #expect(!PiBridgeConfig.isValidTag("bad/tag"))
        #expect(!PiBridgeConfig.isValidTag(String(repeating: "a", count: 49)))

        #expect(PiBridgeConfig.peerLabel(for: .sshConfig(alias: "dev-box")) == "dev-box")
        #expect(PiBridgeConfig.peerLabel(for: .manual(ManualServerConfig(host: "10.0.0.5"))) == "10.0.0.5")
        #expect(PiBridgeConfig.peerLabel(for: .sshConfig(alias: "bad alias/name")) == "bad-alias-name")
    }

    @Test("Parses OpenSSH allocated remote forward port lines")
    func parsesAllocatedPort() {
        #expect(PiBridgeService.parseAllocatedPort(
            "Allocated port 43122 for remote forward to 127.0.0.1:18944"
        ) == 43122)
        #expect(PiBridgeService.parseAllocatedPort("debug1: something else") == nil)
        #expect(PiBridgeService.parseAllocatedPort("Allocated port 0 for remote forward to 127.0.0.1:18944") == nil)
    }

    @Test("Round-trips PiBridge configuration")
    func roundTripsConfig() throws {
        let config = PiBridgeConfig(
            connectionMode: .sshConfig(alias: "linux-box"),
            deviceTag: "default",
            previewForward: true,
            autoStartTunnel: true,
            windowsConnectionMode: .sshConfig(alias: "win-box"),
            windowsTag: "win",
            windowsAutoStart: true
        )
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(PiBridgeConfig.self, from: data)
        #expect(decoded == config)
        #expect(decoded.serverLabel == "linux-box")
    }
}
