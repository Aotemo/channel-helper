import Foundation

public struct ManualServerConfig: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public var user: String
    public var identityFile: String

    public init(
        host: String = "",
        port: Int = 22,
        user: String = "",
        identityFile: String = ""
    ) {
        self.host = host
        self.port = port
        self.user = user
        self.identityFile = identityFile
    }

    public var displayTarget: String {
        let userPrefix = user.isEmpty ? "" : "\(user)@"
        let portSuffix = port == 22 ? "" : ":\(port)"
        return "\(userPrefix)\(host)\(portSuffix)"
    }
}

public enum ConnectionMode: Codable, Hashable, Sendable {
    case sshConfig(alias: String)
    case manual(ManualServerConfig)

    public var displayTarget: String {
        switch self {
        case .sshConfig(let alias):
            return alias
        case .manual(let server):
            return server.displayTarget
        }
    }
}

public enum BrowserScheme: String, Codable, Hashable, Sendable, CaseIterable {
    case http
    case https

    public static func defaultScheme(forRemotePort port: Int) -> BrowserScheme {
        (port == 443 || port == 8443) ? .https : .http
    }
}

public struct PortForwardRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var localBindAddress: String
    public var localPort: Int
    public var remoteHost: String
    public var remotePort: Int
    public var browserScheme: BrowserScheme

    public init(
        id: UUID = UUID(),
        localBindAddress: String = "127.0.0.1",
        localPort: Int,
        remoteHost: String = "127.0.0.1",
        remotePort: Int,
        browserScheme: BrowserScheme? = nil
    ) {
        self.id = id
        self.localBindAddress = localBindAddress
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.browserScheme = browserScheme ?? BrowserScheme.defaultScheme(forRemotePort: remotePort)
    }

    public var forwardSpec: String {
        let bind = Self.formatHostForSSH(localBindAddress)
        let remote = Self.formatHostForSSH(remoteHost)
        return "\(bind):\(localPort):\(remote):\(remotePort)"
    }

    public var localEndpoint: String {
        "\(Self.formatHostForSSH(localBindAddress)):\(localPort)"
    }

    public var browserURLString: String {
        let host = (localBindAddress.isEmpty || localBindAddress == "0.0.0.0" || localBindAddress == "*")
            ? "127.0.0.1"
            : Self.formatHostForSSH(localBindAddress)
        return "\(browserScheme.rawValue)://\(host):\(localPort)"
    }

    private static func formatHostForSSH(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(":") && !trimmed.hasPrefix("[") && !trimmed.hasSuffix("]") {
            return "[\(trimmed)]"
        }
        return trimmed
    }
}

public struct TunnelConfig: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var connectionMode: ConnectionMode
    public var forwards: [PortForwardRule]
    public var autoReconnect: Bool
    public var autoConnectOnLaunch: Bool
    public var usesPassword: Bool

    public init(
        id: UUID = UUID(),
        name: String = "",
        connectionMode: ConnectionMode,
        forwards: [PortForwardRule],
        autoReconnect: Bool = true,
        autoConnectOnLaunch: Bool = false,
        usesPassword: Bool = false
    ) {
        self.id = id
        self.name = name
        self.connectionMode = connectionMode
        self.forwards = forwards
        self.autoReconnect = autoReconnect
        self.autoConnectOnLaunch = autoConnectOnLaunch
        self.usesPassword = usesPassword
    }

    public init(
        id: UUID = UUID(),
        name: String = "",
        connectionMode: ConnectionMode,
        localBindAddress: String = "127.0.0.1",
        localPort: Int,
        remoteHost: String = "127.0.0.1",
        remotePort: Int,
        browserScheme: BrowserScheme? = nil,
        autoReconnect: Bool = true,
        autoConnectOnLaunch: Bool = false,
        usesPassword: Bool = false
    ) {
        self.init(
            id: id,
            name: name,
            connectionMode: connectionMode,
            forwards: [
                PortForwardRule(
                    localBindAddress: localBindAddress,
                    localPort: localPort,
                    remoteHost: remoteHost,
                    remotePort: remotePort,
                    browserScheme: browserScheme
                )
            ],
            autoReconnect: autoReconnect,
            autoConnectOnLaunch: autoConnectOnLaunch,
            usesPassword: usesPassword
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case connectionMode
        case forwards
        case autoReconnect
        case autoConnectOnLaunch
        case usesPassword
        // Legacy single-port keys for migrating existing tunnels.json
        case localBindAddress
        case localPort
        case remoteHost
        case remotePort
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        connectionMode = try container.decode(ConnectionMode.self, forKey: .connectionMode)
        autoReconnect = try container.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? true
        autoConnectOnLaunch = try container.decodeIfPresent(Bool.self, forKey: .autoConnectOnLaunch) ?? false
        usesPassword = try container.decodeIfPresent(Bool.self, forKey: .usesPassword) ?? false

        if let decodedForwards = try container.decodeIfPresent([PortForwardRule].self, forKey: .forwards),
           !decodedForwards.isEmpty {
            forwards = decodedForwards
        } else {
            let bindAddress = try container.decodeIfPresent(String.self, forKey: .localBindAddress) ?? "127.0.0.1"
            let localPort = try container.decode(Int.self, forKey: .localPort)
            let remoteHost = try container.decodeIfPresent(String.self, forKey: .remoteHost) ?? "127.0.0.1"
            let remotePort = try container.decode(Int.self, forKey: .remotePort)
            forwards = [
                PortForwardRule(
                    localBindAddress: bindAddress,
                    localPort: localPort,
                    remoteHost: remoteHost,
                    remotePort: remotePort
                )
            ]
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(connectionMode, forKey: .connectionMode)
        try container.encode(forwards, forKey: .forwards)
        try container.encode(autoReconnect, forKey: .autoReconnect)
        try container.encode(autoConnectOnLaunch, forKey: .autoConnectOnLaunch)
        try container.encode(usesPassword, forKey: .usesPassword)
    }

    public var primaryForward: PortForwardRule? {
        forwards.first
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        guard let first = forwards.first else {
            return connectionMode.displayTarget
        }
        if forwards.count == 1 {
            return "\(connectionMode.displayTarget) (:\(first.localPort) -> :\(first.remotePort))"
        }
        return "\(connectionMode.displayTarget) (\(forwards.count) 个端口)"
    }

    public var forwardsSummary: String {
        forwards
            .map { "\($0.localEndpoint) -> \($0.remoteHost):\($0.remotePort)" }
            .joined(separator: ", ")
    }

    /// Returns true if the SSH connection and port-forwarding parameters match `other`
    /// (ignoring display name, browser scheme, and auto-connect preferences).
    public func hasSameConnectionParameters(as other: TunnelConfig) -> Bool {
        connectionMode == other.connectionMode
            && usesPassword == other.usesPassword
            && forwards.map(\.forwardSpec) == other.forwards.map(\.forwardSpec)
    }
}
