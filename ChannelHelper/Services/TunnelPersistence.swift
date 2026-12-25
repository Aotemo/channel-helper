import Foundation

public struct TunnelLoadResult: Sendable {
    public let tunnels: [TunnelConfig]
    public let errorMessage: String?

    public init(tunnels: [TunnelConfig], errorMessage: String? = nil) {
        self.tunnels = tunnels
        self.errorMessage = errorMessage
    }
}

public enum TunnelPersistence {
    public static var defaultStorageURL: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSTemporaryDirectory())

        return appSupport
            .appendingPathComponent("ChannelHelper", isDirectory: true)
            .appendingPathComponent("tunnels.json")
    }

    public static func load(from url: URL = defaultStorageURL) -> [TunnelConfig] {
        loadWithDiagnostics(from: url).tunnels
    }

    public static func loadWithDiagnostics(from url: URL = defaultStorageURL) -> TunnelLoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return TunnelLoadResult(tunnels: [])
        }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            let tunnels = try decoder.decode([TunnelConfig].self, from: data)
            return TunnelLoadResult(tunnels: tunnels)
        } catch {
            let backupName = backupCorruptedFile(at: url)
            let detail: String
            if let backupName {
                detail = "配置文件损坏，已备份至 \(backupName)"
            } else {
                detail = "读取配置文件失败: \(error.localizedDescription)"
            }
            return TunnelLoadResult(tunnels: [], errorMessage: detail)
        }
    }

    public static func save(_ tunnels: [TunnelConfig], to url: URL = defaultStorageURL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(tunnels)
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
