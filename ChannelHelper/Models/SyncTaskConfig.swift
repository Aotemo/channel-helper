import Foundation

public enum SyncDirection: String, Codable, Hashable, Sendable, CaseIterable {
    case upload
    case download
    case bidirectional

    public var title: String {
        switch self {
        case .upload:
            return "上传"
        case .download:
            return "下载"
        case .bidirectional:
            return "双向"
        }
    }

    public var detailLabel: String {
        switch self {
        case .upload:
            return "本地 → 远端"
        case .download:
            return "远端 → 本地"
        case .bidirectional:
            return "本地 ↔ 远端"
        }
    }

    public var arrowSymbol: String {
        switch self {
        case .upload:
            return "→"
        case .download:
            return "←"
        case .bidirectional:
            return "↔"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .upload:
            return "arrow.up.circle"
        case .download:
            return "arrow.down.circle"
        case .bidirectional:
            return "arrow.up.arrow.down.circle"
        }
    }
}

public enum SyncTriggerMode: String, Codable, Hashable, Sendable, CaseIterable {
    case manual
    case interval
    case watch

    public var title: String {
        switch self {
        case .manual:
            return "手动"
        case .interval:
            return "定时"
        case .watch:
            return "改动监听"
        }
    }
}

public struct SyncTaskConfig: Identifiable, Codable, Hashable, Sendable {
    public static let defaultExcludePatterns: [String] = [
        ".DS_Store",
        "._*"
    ]

    public static let commonExcludePresets: [String] = [
        ".git",
        "node_modules",
        ".build",
        "__pycache__",
        ".venv",
        "*.log",
        "dist",
        "target"
    ]

    public static let presetIntervalsSeconds: [Int] = [15, 30, 60, 300, 900, 1800]

    public var id: UUID
    public var name: String
    public var connectionMode: ConnectionMode
    public var localPath: String
    public var remotePath: String
    public var direction: SyncDirection
    public var triggerMode: SyncTriggerMode
    public var intervalSeconds: Int
    public var remotePollIntervalSeconds: Int
    public var deleteExtraneous: Bool
    public var excludePatterns: [String]
    public var respectGitignore: Bool
    public var autoStartOnLaunch: Bool
    public var usesPassword: Bool

    public init(
        id: UUID = UUID(),
        name: String = "",
        connectionMode: ConnectionMode,
        localPath: String,
        remotePath: String,
        direction: SyncDirection = .upload,
        triggerMode: SyncTriggerMode = .manual,
        intervalSeconds: Int = 60,
        remotePollIntervalSeconds: Int = 30,
        deleteExtraneous: Bool = false,
        excludePatterns: [String] = SyncTaskConfig.defaultExcludePatterns,
        respectGitignore: Bool = false,
        autoStartOnLaunch: Bool = false,
        usesPassword: Bool = false
    ) {
        self.id = id
        self.name = name
        self.connectionMode = connectionMode
        self.localPath = localPath
        self.remotePath = remotePath
        self.direction = direction
        self.triggerMode = triggerMode
        self.intervalSeconds = max(5, intervalSeconds)
        self.remotePollIntervalSeconds = max(5, remotePollIntervalSeconds)
        self.deleteExtraneous = deleteExtraneous
        self.excludePatterns = excludePatterns
        self.respectGitignore = respectGitignore
        self.autoStartOnLaunch = autoStartOnLaunch
        self.usesPassword = usesPassword
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case connectionMode
        case localPath
        case remotePath
        case direction
        case triggerMode
        case intervalSeconds
        case remotePollIntervalSeconds
        case deleteExtraneous
        case excludePatterns
        case respectGitignore
        case autoStartOnLaunch
        case usesPassword
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        connectionMode = try container.decode(ConnectionMode.self, forKey: .connectionMode)
        localPath = try container.decode(String.self, forKey: .localPath)
        remotePath = try container.decode(String.self, forKey: .remotePath)
        direction = try container.decodeIfPresent(SyncDirection.self, forKey: .direction) ?? .upload
        triggerMode = try container.decodeIfPresent(SyncTriggerMode.self, forKey: .triggerMode) ?? .manual
        intervalSeconds = max(5, try container.decodeIfPresent(Int.self, forKey: .intervalSeconds) ?? 60)
        remotePollIntervalSeconds = max(5, try container.decodeIfPresent(Int.self, forKey: .remotePollIntervalSeconds) ?? 30)
        deleteExtraneous = try container.decodeIfPresent(Bool.self, forKey: .deleteExtraneous) ?? false
        excludePatterns = try container.decodeIfPresent([String].self, forKey: .excludePatterns) ?? Self.defaultExcludePatterns
        respectGitignore = try container.decodeIfPresent(Bool.self, forKey: .respectGitignore) ?? false
        autoStartOnLaunch = try container.decodeIfPresent(Bool.self, forKey: .autoStartOnLaunch) ?? false
        usesPassword = try container.decodeIfPresent(Bool.self, forKey: .usesPassword) ?? false
    }

    public var expandedLocalPath: String {
        let trimmed = localPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (trimmed as NSString).expandingTildeInPath
    }

    public var normalizedRemotePath: String {
        remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var effectiveDeleteExtraneous: Bool {
        direction != .bidirectional && deleteExtraneous
    }

    public var supportsAutoSync: Bool {
        triggerMode != .manual
    }

    public var needsLocalWatcher: Bool {
        triggerMode == .watch && (direction == .upload || direction == .bidirectional)
    }

    public var needsRemotePolling: Bool {
        triggerMode == .watch && (direction == .download || direction == .bidirectional)
    }

    public var activeIntervalSeconds: Int {
        switch triggerMode {
        case .manual:
            return 0
        case .interval:
            return max(5, intervalSeconds)
        case .watch:
            return max(5, remotePollIntervalSeconds)
        }
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        let localFolder = URL(fileURLWithPath: expandedLocalPath).lastPathComponent
        let label = localFolder.isEmpty ? expandedLocalPath : localFolder
        return "\(label) \(direction.arrowSymbol) \(connectionMode.displayTarget)"
    }

    public var pathSummary: String {
        let shortLocal = Self.abbreviateHomePath(expandedLocalPath)
        return "\(shortLocal) \(direction.arrowSymbol) \(connectionMode.displayTarget):\(normalizedRemotePath)"
    }

    public var triggerSummary: String {
        switch triggerMode {
        case .manual:
            return "手动同步"
        case .interval:
            return "每 \(Self.formatInterval(intervalSeconds))同步"
        case .watch:
            if direction == .upload {
                return "实时监听本地"
            }
            if direction == .download {
                return "远端轮询(\(Self.formatInterval(remotePollIntervalSeconds)))"
            }
            return "本地监听 + 远端(\(Self.formatInterval(remotePollIntervalSeconds)))"
        }
    }

    public func hasSameSyncParameters(as other: SyncTaskConfig) -> Bool {
        connectionMode == other.connectionMode
            && expandedLocalPath == other.expandedLocalPath
            && normalizedRemotePath == other.normalizedRemotePath
            && direction == other.direction
            && triggerMode == other.triggerMode
            && intervalSeconds == other.intervalSeconds
            && remotePollIntervalSeconds == other.remotePollIntervalSeconds
            && effectiveDeleteExtraneous == other.effectiveDeleteExtraneous
            && excludePatterns == other.excludePatterns
            && respectGitignore == other.respectGitignore
            && usesPassword == other.usesPassword
    }

    public static func formatInterval(_ seconds: Int) -> String {
        if seconds < 60 {
            return "\(seconds)秒"
        }
        if seconds % 3600 == 0 {
            return "\(seconds / 3600)小时"
        }
        if seconds % 60 == 0 {
            return "\(seconds / 60)分钟"
        }
        let mins = seconds / 60
        let secs = seconds % 60
        return "\(mins)分\(secs)秒"
    }

    public static func abbreviateHomePath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}
