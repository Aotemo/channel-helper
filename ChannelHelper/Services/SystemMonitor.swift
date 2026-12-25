import AppKit
import Foundation
import Network

@MainActor
final class SystemMonitor {
    struct ReconnectTrigger: Sendable {
        let reason: String
        let includeFailed: Bool
    }

    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.channelhelper.network-monitor")
    private var wakeObserver: NSObjectProtocol?
    private var lastIsSatisfied: Bool?
    private var lastRouteSignature: String?
    private var debounceTask: Task<Void, Never>?
    private let onReconnectTrigger: @MainActor (ReconnectTrigger) -> Void

    init(onReconnectTrigger: @escaping @MainActor (ReconnectTrigger) -> Void) {
        self.onReconnectTrigger = onReconnectTrigger
    }

    func start() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleTrigger(
                    reason: "系统从休眠唤醒",
                    includeFailed: true,
                    delayMilliseconds: 2000
                )
            }
        }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let primaryInterface = path.availableInterfaces.first?.name ?? ""
            let gateways = path.gateways.map(\.debugDescription).sorted().joined(separator: ",")
            let routeSignature = "\(primaryInterface)|\(gateways)"
            let isSatisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.handleNetworkUpdate(isSatisfied: isSatisfied, routeSignature: routeSignature)
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        pathMonitor.cancel()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func handleNetworkUpdate(isSatisfied: Bool, routeSignature: String) {
        guard let wasSatisfied = lastIsSatisfied else {
            lastIsSatisfied = isSatisfied
            lastRouteSignature = routeSignature
            return
        }

        lastIsSatisfied = isSatisfied

        guard isSatisfied else {
            return
        }

        if !wasSatisfied {
            lastRouteSignature = routeSignature
            scheduleTrigger(
                reason: "网络已恢复",
                includeFailed: true,
                delayMilliseconds: 1200
            )
            return
        }

        if routeSignature != lastRouteSignature {
            lastRouteSignature = routeSignature
            scheduleTrigger(
                reason: "默认网络路由已切换",
                includeFailed: true,
                delayMilliseconds: 1500
            )
        }
    }

    private func scheduleTrigger(reason: String, includeFailed: Bool, delayMilliseconds: Int) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self else { return }
            self.onReconnectTrigger(ReconnectTrigger(reason: reason, includeFailed: includeFailed))
        }
    }
}
