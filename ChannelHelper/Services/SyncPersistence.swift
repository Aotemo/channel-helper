import Foundation

public struct SyncLoadResult: Sendable {
    public let tasks: [SyncTaskConfig]
    public let errorMessage: String?

    public init(tasks: [SyncTaskConfig], errorMessage: String? = nil) {
        self.tasks = tasks
        self.errorMessage = errorMessage
    }
}

public enum SyncPersistence {
    public static var defaultStorageURL: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSTemporaryDirectory())

        return appSupport
            .appendingPathComponent("ChannelHelper", isDirectory: true)
            .appendingPathComponent("sync-tasks.json")
    }

    public static func load(from url: URL = defaultStorageURL) -> [SyncTaskConfig] {
        loadWithDiagnostics(from: url).tasks
    }

    public static func loadWithDiagnostics(from url: URL = defaultStorageURL) -> SyncLoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return SyncLoadResult(tasks: [])
        }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            let tasks = try decoder.decode([SyncTaskConfig].self, from: data)
            return SyncLoadResult(tasks: tasks)
        } catch {
            let backupName = backupCorruptedFile(at: url)
            let detail: String
            if let backupName {
                detail = "同步配置文件损坏，已备份至 \(backupName)"
            } else {
                detail = "读取同步配置文件失败: \(error.localizedDescription)"
            }
            return SyncLoadResult(tasks: [], errorMessage: detail)
        }
    }

    public static func save(_ tasks: [SyncTaskConfig], to url: URL = defaultStorageURL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(tasks)
        try data.write(to: url, options: .atomic)
    }

    private static func backupCorruptedFile(at url: URL) -> String? {
        let timestamp = Int(Date().timeIntervalSince1970)
        let backupName = "\(url.lastPathComponent).corrupted-\(timestamp)"
        let backupURL = url.deletingLastPathComponent().appendingPathComponent(backupName)
        do {
            if FileManager.default.fileExists(atPath: backupURL.path) {
                try FileManager.default.removeItem(at: backupURL)
            }
            try FileManager.default.copyItem(at: url, to: backupURL)
            return backupName
        } catch {
            return nil
        }
    }
}
