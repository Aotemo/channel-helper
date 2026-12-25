import Foundation

public enum TunnelState: Equatable, Sendable {
    case stopped
    case connecting
    case connected(pid: Int32, since: Date)
    case reconnecting(attempt: Int, lastError: String?)
    case failed(String)

    public var isRunning: Bool {
        switch self {
        case .connecting, .connected, .reconnecting:
            return true
        case .stopped, .failed:
            return false
        }
    }

    public var isConnected: Bool {
        if case .connected = self {
            return true
        }
        return false
    }

    public var statusText: String {
        switch self {
        case .stopped:
            return "未连接"
        case .connecting:
            return "连接中..."
        case .connected(let pid, _):
            return "已连接 (PID \(pid))"
        case .reconnecting(let attempt, _):
            return "重连中 (#\(attempt))"
        case .failed(let message):
            return "失败: \(message)"
        }
    }
}
