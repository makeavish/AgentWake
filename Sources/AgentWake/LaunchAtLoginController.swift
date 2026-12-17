import Foundation
import ServiceManagement

enum LaunchAtLoginController {
    enum DisplayState {
        case off
        case on
        case needsApproval
        case unknown
    }

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static var displayState: DisplayState {
        switch SMAppService.mainApp.status {
        case .enabled:
            return .on
        case .requiresApproval:
            return .needsApproval
        case .notRegistered, .notFound:
            return .off
        @unknown default:
            return .unknown
        }
    }

    static var statusText: String {
        switch displayState {
        case .on:
            return "On"
        case .needsApproval:
            return "Needs approval in Login Items"
        case .unknown:
            return "Unknown"
        case .off:
            return ""
        }
    }

    static func setEnabled(_ isEnabled: Bool) throws {
        if isEnabled {
            do {
                try SMAppService.mainApp.register()
            } catch where displayState == .needsApproval {
                // macOS can reject re-registration of a disabled item. The
                // login row directs the user to approval in System Settings.
                return
            }
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
