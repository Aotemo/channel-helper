import AppKit
import Darwin
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let tunnelManager = TunnelManager()
    let syncManager = SyncManager()
    let piBridgeManager = PiBridgeManager()
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        installSignalHandlers()
        tunnelManager.onSystemWakeOrNetworkChange = { [weak self] reason in
            self?.syncManager.handleSystemWakeOrNetworkChange(reason: reason)
        }
        tunnelManager.startAutoConnectTunnels()
        syncManager.startAutoStartTasks()
        Task { @MainActor in
            await piBridgeManager.autoStartIfNeeded()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        piBridgeManager.shutdown()
        syncManager.shutdown()
        tunnelManager.shutdown()
    }

    private func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.piBridgeManager.shutdown()
                self?.syncManager.shutdown()
                self?.tunnelManager.shutdown()
                NSApplication.shared.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }
}

@main
struct ChannelHelperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    private var activeIndicatorCount: Int {
        appDelegate.tunnelManager.connectedCount
            + appDelegate.syncManager.activeCount
            + (appDelegate.piBridgeManager.state.isActive ? 1 : 0)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(
                manager: appDelegate.tunnelManager,
                syncManager: appDelegate.syncManager,
                piBridgeManager: appDelegate.piBridgeManager
            )
        } label: {
            HStack(spacing: 4) {
                Image(
                    systemName: appDelegate.syncManager.syncingCount > 0
                        ? "arrow.triangle.2.circlepath"
                        : (activeIndicatorCount > 0
                            ? "point.3.filled.connected.trianglepath.dotted"
                            : "point.3.connected.trianglepath.dotted")
                )
                if activeIndicatorCount > 0 {
                    Text("\(activeIndicatorCount)")
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}
