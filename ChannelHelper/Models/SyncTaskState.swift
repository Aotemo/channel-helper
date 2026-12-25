import Foundation

public struct SyncRunSummary: Equatable, Sendable {
    public let timestamp: Date
    public let addedCount: Int
    public let updatedCount: Int
    public let deletedCount: Int
    public let message: String

    public init(
        timestamp: Date = Date(),
        addedCount: Int,
        updatedCount: Int,
        deletedCount: Int,
        message: String? = nil
    ) {
        self.timestamp = timestamp
        self.addedCount = addedCount
        self.updatedCount = updatedCount
        self.deletedCount = deletedCount
        if let message {
            self.message = message
        } else {
            let total = addedCount + updatedCount + deletedCount
            if total == 0 {
                self.message = "无文件变更"
            } else {
                var parts: [String] = []
                if addedCount > 0 { parts.append("+\(addedCount)") }
                if updatedCount > 0 { parts.append("~\(updatedCount)") }
                if deletedCount > 0 { parts.append("-\(deletedCount)") }
                self.message = "变更 \(parts.joined(separator: " "))"
            }
        }
    }

    public var totalChangedCount: Int {
        addedCount + updatedCount + deletedCount
    }
}

public struct SyncDryRunItem: Identifiable, Equatable, Sendable {
    public enum Action: String, Equatable, Sendable {
        case added
        case updated
        case deleted
        case directory

        public var symbol: String {
            switch self {
            case .added:
                return "+"
            case .updated:
                return "~"
            case .deleted:
                return "-"
            case .directory:
                return "D"
            }
        }

        public var label: String {
            switch self {
            case .added:
                return "新增"
            case .updated:
                return "更新"
            case .deleted:
                return "删除"
            case .directory:
                return "目录"
            }
        }
    }

    public let id: UUID
    public let action: Action
    public let directionLabel: String
    public let path: String

    public init(
        id: UUID = UUID(),
        action: Action,
        directionLabel: String,
        path: String
    ) {
        self.id = id
        self.action = action
        self.directionLabel = directionLabel
        self.path = path
    }
}

public struct SyncDryRunResult: Equatable, Sendable {
    public let items: [SyncDryRunItem]
    public let executedAt: Date

    public init(items: [SyncDryRunItem], executedAt: Date = Date()) {
        self.items = items
        self.executedAt = executedAt
    }

    public var addedCount: Int {
        items.filter { $0.action == .added }.count
    }

    public var updatedCount: Int {
        items.filter { $0.action == .updated }.count
    }

    public var deletedCount: Int {
        items.filter { $0.action == .deleted }.count
    }

    public var summaryText: String {
        if items.isEmpty {
            return "无待同步变更"
        }
        var parts: [String] = []
        if addedCount > 0 { parts.append("新增 \(addedCount)") }
        if updatedCount > 0 { parts.append("更新 \(updatedCount)") }
        if deletedCount > 0 { parts.append("删除 \(deletedCount)") }
        let dirCount = items.filter { $0.action == .directory }.count
        if dirCount > 0 && parts.isEmpty {
            parts.append("目录 \(dirCount)")
        }
        return parts.joined(separator: "，")
    }
}

public enum SyncTaskState: Equatable, Sendable {
    case idle
    case watching(nextPollAt: Date?)
    case scheduled(nextRunAt: Date)
    case syncing(phase: String)
    case failed(message: String, isAutoActive: Bool)

    public var isSyncing: Bool {
        if case .syncing = self {
            return true
        }
        return false
    }

    public var isActive: Bool {
        switch self {
        case .watching, .scheduled, .syncing:
            return true
        case .failed(_, let isAutoActive):
            return isAutoActive
        case .idle:
            return false
        }
    }

    public var statusText: String {
        switch self {
        case .idle:
            return "待机"
        case .watching(let nextPollAt):
            if let nextPollAt {
                return "监听中 (下次轮询 \(Self.formatClockTime(nextPollAt)))"
            }
            return "监听本地改动中"
        case .scheduled(let nextRunAt):
            return "定时运行中 (下次 \(Self.formatClockTime(nextRunAt)))"
        case .syncing(let phase):
            return phase
        case .failed(let message, let isAutoActive):
            return isAutoActive ? "上次失败 (自动重试中): \(message)" : "失败: \(message)"
        }
    }

    private static func formatClockTime(_ date: Date) -> String {
        date.formatted(
            .dateTime
                .hour(.twoDigits(amPM: .omitted))
                .minute(.twoDigits)
                .second(.twoDigits)
        )
    }
}
