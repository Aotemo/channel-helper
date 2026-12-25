import Foundation

public struct PiBridgeLoadResult: Sendable {
    public let config: PiBridgeConfig?
    public let errorMessage: String?

    public init(config: PiBridgeConfig?, errorMessage: String? = nil) {
        self.config = config
        self.errorMessage = errorMessage
    }
}

public enum PiBridgePersistence {
    public static var defaultStorageURL: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSTemporaryDirectory())

        return appSupport
            .appendingPathComponent("ChannelHelper", isDirectory: true)
            .appendingPathComponent("pi-bridge.json")
    }

    public static func load(from url: URL = defaultStorageURL) -> PiBridgeConfig? {
        loadWithDiagnostics(from: url).config
    }

    public static func loadWithDiagnostics(from url: URL = defaultStorageURL) -> PiBridgeLoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return PiBridgeLoadResult(config: nil)
        }
        do {
            let data = try Data(contentsOf: url)
            let config = try JSONDecoder().decode(PiBridgeConfig.self, from: data)
            return PiBridgeLoadResult(config: config)
        } catch {
            let backupName = backupCorruptedFile(at: url)
            let detail: String
            if let backupName {
                detail = "Pi 桥接配置损坏，已备份至 \(backupName)"
            } else {
                detail = "读取 Pi 桥接配置失败: \(error.localizedDescription)"
            }
            return PiBridgeLoadResult(config: nil, errorMessage: detail)
        }
    }

    public static func save(_ config: PiBridgeConfig, to url: URL = defaultStorageURL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
    }

    public static func delete(from url: URL = defaultStorageURL) {
        try? FileManager.default.removeItem(at: url)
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
