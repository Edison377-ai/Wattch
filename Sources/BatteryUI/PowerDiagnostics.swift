import Foundation

/// 轻量诊断日志：仅在 `BatteryPower.diag` 打开时写文件，默认关闭、零开销。
///
/// ```
/// defaults write local.workbuddy.BatteryPower BatteryPower.diag -bool true
/// ```
enum PowerDiagnostics {
    private static let logPath = "/tmp/batterypower_app.log"
    private static let maxBytes = 512 * 1024

    /// 统一在后台串行队列写入：面板展开时每 1 秒采样一次，文件 IO 不能占用主线程。
    private static let queue = DispatchQueue(
        label: "local.workbuddy.BatteryPower.diagnostics",
        qos: .utility
    )

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: "BatteryPower.diag")
    }

    static func log(_ message: String) {
        guard isEnabled else { return }
        queue.async {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss.SSS"
            let line = "[\(formatter.string(from: Date()))] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }

            let manager = FileManager.default
            if let attrs = try? manager.attributesOfItem(atPath: logPath) {
                // /tmp 下的同名软链接可能把日志写到别处；只接受普通文件。
                if let type = attrs[.type] as? FileAttributeType, type != .typeRegular { return }
                if let size = attrs[.size] as? Int, size > maxBytes {
                    try? manager.removeItem(atPath: logPath)
                }
            }
            if !manager.fileExists(atPath: logPath) {
                manager.createFile(atPath: logPath, contents: data)
                try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logPath)
                return
            }
            guard let handle = FileHandle(forWritingAtPath: logPath) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}
