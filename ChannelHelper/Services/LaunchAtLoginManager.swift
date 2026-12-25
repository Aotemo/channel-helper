import Foundation
import ServiceManagement

@MainActor
public enum LaunchAtLoginManager {
    public static var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    public static var isEnabled: Bool {
        status == .enabled
    }

    public static var requiresApproval: Bool {
        status == .requiresApproval
    }

    public static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            if status != .enabled {
                try SMAppService.mainApp.register()
            }
        } else {
            if status == .enabled || status == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
        }
    }
}
