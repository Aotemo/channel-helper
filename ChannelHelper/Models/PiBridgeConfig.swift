import Foundation

public struct PiBridgeConfig: Codable, Hashable, Sendable {
    public var id: UUID
    public var connectionMode: ConnectionMode
    public var deviceTag: String
    public var previewForward: Bool
    public var autoStartTunnel: Bool
    public var usesPassword: Bool
    public var windowsConnectionMode: ConnectionMode?
    public var windowsTag: String
    public var windowsAutoStart: Bool
    public var windowsUsesPassword: Bool

    public init(
        id: UUID = UUID(),
        connectionMode: ConnectionMode,
        deviceTag: String = "default",
        previewForward: Bool = true,
        autoStartTunnel: Bool = false,
        usesPassword: Bool = false,
        windowsConnectionMode: ConnectionMode? = nil,
        windowsTag: String = "win",
        windowsAutoStart: Bool = true,
        windowsUsesPassword: Bool = false
    ) {
        self.id = id
        self.connectionMode = connectionMode
        self.deviceTag = deviceTag
        self.previewForward = previewForward
        self.autoStartTunnel = autoStartTunnel
        self.usesPassword = usesPassword
        self.windowsConnectionMode = windowsConnectionMode
        self.windowsTag = windowsTag
        self.windowsAutoStart = windowsAutoStart
        self.windowsUsesPassword = windowsUsesPassword
    }

    public static func isValidTag(_ tag: String) -> Bool {
        guard !tag.isEmpty, tag.unicodeScalars.count <= 48 else { return false }
        return tag.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar.value == 95
                || scalar.value == 45
        }
    }

    public static func peerLabel(for connectionMode: ConnectionMode) -> String {
        let raw: String
        switch connectionMode {
        case .sshConfig(let alias):
            raw = alias
        case .manual(let server):
            raw = server.host
        }
        let scalars = raw.unicodeScalars.map { scalar -> Character in
            let value = scalar.value
            let allowed = (value >= 48 && value <= 57)
                || (value >= 65 && value <= 90)
                || (value >= 97 && value <= 122)
                || value == 95 || value == 64 || value == 46 || value == 45
            return allowed ? Character(String(scalar)) : "-"
        }
        var label = String(scalars)
        while label.hasPrefix(".") || label.hasPrefix("-") {
            label.removeFirst()
        }
        if label.isEmpty {
            label = "pi-server"
        }
        if label.count > 128 {
            label = String(label.prefix(128))
        }
        return label
    }

    public var serverLabel: String {
        Self.peerLabel(for: connectionMode)
    }
}
