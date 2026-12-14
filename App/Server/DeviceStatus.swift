import DoubleKit
import UIKit

/// The iPad's own battery and thermal state for `status.ipad`.
enum DeviceStatus {
    @MainActor
    static func current() -> IPadStatus {
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        let level = device.batteryLevel
        let state = device.batteryState
        return IPadStatus(
            thermalState: ProcessInfo.processInfo.thermalState,
            battery: level >= 0 ? Double(level) : nil,
            charging: state == .charging || state == .full
        )
    }
}
