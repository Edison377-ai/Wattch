import Foundation

/// 清理已删除的「放电模式」留下的 root 助手与免密授权。
///
/// 2.9 及更早版本为了切断电源适配器，会安装 `/usr/local/libexec/batterypower-smc`
/// 并写入 `/etc/sudoers.d/batterypower-smc`（只放行 adapter-off / adapter-on）。
/// 放电模式已经移除，这两处残留既没用、又留着一条可以切断供电的免密入口，
/// 所以提供一次性的清理入口：存在才显示，点一下授权后删除。
@MainActor
public final class HelperCleanup: ObservableObject {
    public static let shared = HelperCleanup()

    public static let helperPath = "/usr/local/libexec/batterypower-smc"
    public static let sudoersPath = "/etc/sudoers.d/batterypower-smc"

    /// 机器上是否还有残留（助手文件或 sudoers 条目）。
    @Published public private(set) var isInstalled = false
    @Published public private(set) var isWorking = false
    @Published public private(set) var errorText: String?

    private init() {
        refresh()
    }

    public func refresh() {
        let manager = FileManager.default
        isInstalled = manager.fileExists(atPath: Self.helperPath)
            || manager.fileExists(atPath: Self.sudoersPath)
    }

    /// 弹一次管理员授权，删除残留的助手与 sudoers 条目。
    public func remove() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }

        let script = """
        #!/bin/sh
        if [ -f '\(Self.sudoersPath)' ]; then /bin/rm -f '\(Self.sudoersPath)' || exit 21; fi
        if [ -f '\(Self.helperPath)' ]; then /bin/rm -f '\(Self.helperPath)' || exit 22; fi
        exit 0
        """
        let path = NSTemporaryDirectory() + "batterypower-cleanup-\(UUID().uuidString).sh"
        do {
            try script.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        } catch {
            errorText = "无法写入临时脚本"
            return
        }
        defer { try? FileManager.default.removeItem(atPath: path) }

        let command = "do shell script \"/bin/sh '\(path)'\" with administrator privileges"
        let result = await Self.run("/usr/bin/osascript", ["-e", command])
        refresh()

        if result.code == 0, !isInstalled {
            errorText = nil
            return
        }
        if result.stderr.contains("-128") || result.stderr.lowercased().contains("cancel") {
            errorText = "已取消授权"
        } else if isInstalled {
            errorText = "清理未完成，稍后可再试一次"
        } else {
            errorText = nil
        }
    }

    private static func run(_ executable: String, _ arguments: [String]) async -> (code: Int32, stderr: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                let errorPipe = Pipe()
                process.standardOutput = FileHandle.nullDevice
                process.standardError = errorPipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: (-1, error.localizedDescription))
                    return
                }
                // 与主进程一样：先开始读管道，再等退出，避免输出超缓冲时互锁。
                var data = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    data = errorPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                process.waitUntilExit()
                group.wait()
                continuation.resume(
                    returning: (
                        process.terminationStatus,
                        String(data: data, encoding: .utf8) ?? ""
                    )
                )
            }
        }
    }
}
