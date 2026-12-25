import Darwin
import Foundation

public enum PortChecker {
    /// Normalizes a local bind address string for comparison and socket checks.
    public static func normalizedBindAddress(_ bindAddress: String) -> String {
        let trimmed = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if trimmed.isEmpty || trimmed == "*" {
            return "0.0.0.0"
        }
        return trimmed
    }

    /// Returns true if two local bindings conflict on the same host port.
    public static func bindingsConflict(
        addressA: String,
        portA: Int,
        addressB: String,
        portB: Int
    ) -> Bool {
        guard portA == portB else { return false }
        let normA = normalizedBindAddress(addressA)
        let normB = normalizedBindAddress(addressB)
        if normA == normB { return true }
        let aIsIPv6 = normA.contains(":")
        let bIsIPv6 = normB.contains(":")
        if aIsIPv6 != bIsIPv6 { return false }
        if aIsIPv6 {
            return normA == "::" || normB == "::"
        }
        return normA == "0.0.0.0" || normB == "0.0.0.0"
    }

    public enum PortBindStatus: Equatable, Sendable {
        case available
        case inUse
        case permissionDenied
        case unavailable
    }

    /// Returns true if the local TCP port is currently free to bind on the given address
    /// without conflicting with wildcard/loopback listeners on the same address family.
    public static func isPortAvailable(bindAddress: String, port: Int) -> Bool {
        portBindStatus(bindAddress: bindAddress, port: port) == .available
    }

    public static func portBindStatus(bindAddress: String, port: Int) -> PortBindStatus {
        guard (1...65535).contains(port) else { return .unavailable }
        let normalized = normalizedBindAddress(bindAddress)

        let primary = checkBindExact(normalizedAddress: normalized, port: port)
        guard primary == .available else { return primary }

        let companionAddress: String
        if normalized.contains(":") {
            companionAddress = (normalized == "::") ? "::1" : "::"
        } else {
            companionAddress = (normalized == "0.0.0.0") ? "127.0.0.1" : "0.0.0.0"
        }
        return checkBindExact(normalizedAddress: companionAddress, port: port)
    }

    /// Returns true if a listener is currently bound to the exact `(bindAddress, port)` (EADDRINUSE).
    public static func isPortBound(bindAddress: String, port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        let normalized = normalizedBindAddress(bindAddress)
        return checkBindExact(normalizedAddress: normalized, port: port) == .inUse
    }

    /// Finds a free local TCP port near `preferredPort`, avoiding `excluding`.
    public static func findAvailablePort(
        bindAddress: String = "127.0.0.1",
        preferredPort: Int? = nil,
        excluding: Set<Int> = []
    ) -> Int? {
        let start = max(1024, min(65000, preferredPort ?? 18080))
        for candidate in start..<min(start + 200, 65535) {
            if excluding.contains(candidate) { continue }
            if isPortAvailable(bindAddress: bindAddress, port: candidate) {
                return candidate
            }
        }
        return allocateEphemeralPort(bindAddress: bindAddress, excluding: excluding)
    }

    private static func checkBindExact(normalizedAddress: String, port: Int) -> PortBindStatus {
        if normalizedAddress.contains(":") {
            return checkBindIPv6(address: normalizedAddress, port: port)
        }
        return checkBindIPv4(address: normalizedAddress, port: port)
    }

    private static func mapBindErrno(_ code: Int32) -> PortBindStatus {
        switch code {
        case EADDRINUSE:
            return .inUse
        case EACCES, EPERM:
            return .permissionDenied
        default:
            return .unavailable
        }
    }

    private static func checkBindIPv4(address: String, port: Int) -> PortBindStatus {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unavailable }
        defer { close(fd) }

        // Match OpenSSH's SO_REUSEADDR behavior so TIME_WAIT sockets from a
        // recently closed tunnel do not trigger false-positive port conflicts,
        // while active LISTEN sockets on the same address still fail with EADDRINUSE.
        var reuseAddr: Int32 = 1
        _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuseAddr,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)

        if inet_pton(AF_INET, address, &addr.sin_addr) != 1 {
            addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult == 0 {
            return .available
        }
        return mapBindErrno(errno)
    }

    private static func checkBindIPv6(address: String, port: Int) -> PortBindStatus {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unavailable }
        defer { close(fd) }

        var reuseAddr: Int32 = 1
        _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuseAddr,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var ipv6Only: Int32 = 1
        _ = setsockopt(
            fd,
            IPPROTO_IPV6,
            IPV6_V6ONLY,
            &ipv6Only,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = in_port_t(UInt16(port).bigEndian)

        if inet_pton(AF_INET6, address, &addr.sin6_addr) != 1 {
            addr.sin6_addr = in6addr_loopback
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if bindResult == 0 {
            return .available
        }
        return mapBindErrno(errno)
    }

    private static func allocateEphemeralPort(bindAddress: String, excluding: Set<Int>) -> Int? {
        for _ in 0..<10 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }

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
            guard bindResult == 0 else {
                close(fd)
                continue
            }

            var boundAddr = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    getsockname(fd, sockPtr, &length)
                }
            }
            close(fd)

            if nameResult == 0 {
                let port = Int(UInt16(bigEndian: boundAddr.sin_port))
                if port > 0
                    && !excluding.contains(port)
                    && isPortAvailable(bindAddress: bindAddress, port: port) {
                    return port
                }
            }
        }
        return nil
    }
}
