import Foundation

public struct SSHHostConfig: Identifiable, Hashable, Sendable {
    public let id: String
    public let alias: String
    public let hostName: String?
    public let user: String?
    public let port: Int?
    public let identityFile: String?
    public let proxyJump: String?
    public let sourceFile: String

    public init(
        alias: String,
        hostName: String? = nil,
        user: String? = nil,
        port: Int? = nil,
        identityFile: String? = nil,
        proxyJump: String? = nil,
        sourceFile: String
    ) {
        self.id = alias
        self.alias = alias
        self.hostName = hostName
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.proxyJump = proxyJump
        self.sourceFile = sourceFile
    }

    public var summary: String {
        var parts: [String] = []
        if let user, !user.isEmpty {
            parts.append("\(user)@\(hostName ?? alias)")
        } else if let hostName, !hostName.isEmpty, hostName != alias {
            parts.append(hostName)
        }
        if let port, port != 22 {
            parts.append(":\(port)")
        }
        return parts.joined()
    }
}
