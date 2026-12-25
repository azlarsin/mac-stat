import Foundation
import IOKit.pwr_mgt
import notify

/// The app runs as a native arm64 process on Apple Silicon. On that platform
/// macOS commonly does not publish CPU_Speed_Limit, but does expose thermal
/// pressure through ProcessInfo.
let isAppleSilicon: Bool = {
#if arch(arm64)
    true
#else
    false
#endif
}()

enum ThermalPressure: Equatable {
    case nominal
    case fair
    case serious
    case critical

    var popoverText: String {
        switch self {
        case .nominal:  return String(localized: "Normal")
        case .fair:     return String(localized: "Fair")
        case .serious:  return String(localized: "Serious")
        case .critical: return String(localized: "Critical")
        }
    }

    var isLimited: Bool {
        self == .serious || self == .critical
    }
}

struct ThermInfo {
    var cpuSpeedLimit: Int?
    var availableCPUs: Int?
    var thermalPressure: ThermalPressure = .nominal
    var isLowPowerModeEnabled = false
}

func readThermInfo() -> ThermInfo {
    var info = ThermInfo()
    let processInfo = ProcessInfo.processInfo
    info.thermalPressure = switch processInfo.thermalState {
    case .nominal:  .nominal
    case .fair:     .fair
    case .serious:  .serious
    case .critical: .critical
    @unknown default: .nominal
    }
    info.isLowPowerModeEnabled = processInfo.isLowPowerModeEnabled

    // Power limits are optional on Apple Silicon. Reading them in-process
    // also preserves numeric speed limits on Macs that publish them.
    var raw: Unmanaged<CFDictionary>?
    if IOPMCopyCPUPowerStatus(&raw) == kIOReturnSuccess,
       let status = raw?.takeRetainedValue() as? [String: Any] {
        info.cpuSpeedLimit = status[kIOPMCPUPowerLimitProcessorSpeedKey] as? Int
        info.availableCPUs = status[kIOPMCPUPowerLimitProcessorCountKey] as? Int
    }
    return info
}

final class ThermalObserver {
    private var observers: [NSObjectProtocol] = []
    private var powerToken: Int32?

    init(onChange: @escaping () -> Void) {
        for name in [ProcessInfo.thermalStateDidChangeNotification,
                     Notification.Name.NSProcessInfoPowerStateDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil,
                                                                     queue: .main) { _ in onChange() })
        }
        var token: Int32 = 0
        if notify_register_dispatch(kIOPMCPUPowerNotificationKey, &token, .main, { _ in onChange() }) == NOTIFY_STATUS_OK {
            powerToken = token
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        if let powerToken { notify_cancel(powerToken) }
    }
}
