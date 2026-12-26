import UIKit

struct FeedbackDevice {
    struct Field {
        let name: String
        let value: String

        init(_ name: String, _ value: String) {
            self.name = name
            self.value = value
        }
    }

    let values: [Field]
    let appVersion: String
    let iosVersion: String

    var report: String { values.map { "\($0.name)　\($0.value)" }.joined(separator: "\n") }

    @MainActor
    init() {
        let device = UIDevice.current
        let wasMonitoring = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        defer { device.isBatteryMonitoringEnabled = wasMonitoring }
        let battery: String
        switch device.batteryState {
        case .unplugged: battery = "未充电"
        case .charging: battery = "充电中"
        case .full: battery = "已充满"
        default: battery = "未知"
        }
        let level = device.batteryLevel
        let disk = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        let available = (disk?[.systemFreeSize] as? NSNumber)?.int64Value
        let gb: (Int64) -> String = { String(format: "%.2f GB", Double($0) / 1_000_000_000) }
        appVersion = "\(BeachVersion.current.displayName) (\(BeachVersion.currentBuild))"
        iosVersion = device.systemVersion
        // Keep personal names and identifiers out of both the form and the shared archive.
        values = [
            Field("设备名称", device.localizedModel),
            Field("设备型号", device.model),
            Field("系统名称", device.systemName),
            Field("系统版本", iosVersion),
            Field("应用版本", appVersion),
            Field("电池状态", battery),
            Field("电池电量", level < 0 ? "未知" : "\(Int((level * 100).rounded()))%"),
            Field("总内存", gb(Int64(ProcessInfo.processInfo.physicalMemory))),
            Field("可用磁盘空间", available.map(gb) ?? "未知")
        ]
    }
}
