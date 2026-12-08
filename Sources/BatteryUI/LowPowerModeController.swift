import BatteryCore
import Combine
import Foundation

/// 低电量模式（省电模式）开关。
///
/// macOS 没有开放非特权入口：`IOPMSetSystemPowerSetting("LowPowerMode", …)` 返回
/// `kIOReturnNotPermitted`，`pmset -a lowpowermode` 也拒绝非 root 调用。所以这里做成
/// **一次授权、长期免密**：
///
/// 1. 首选写入 `/etc/sudoers.d/batterypower`，内容是「仅允许当前用户免密执行
///    `pmset -a lowpowermode 0` / `pmset -a lowpowermode 1` 这两条命令」的白名单。
///    之后 App 用 `sudo -n` 直接调用，重启 App、重启系统都不再需要密码。
/// 2. 若本机 `/etc/sudoers` 没有启用 drop-in 目录（脚本会用 `sudo -l -U` 实测校验），
///    自动退回到 `/Library/LaunchDaemons` 的一个 launchd 任务：App 只改写一个 0/1
///    控制文件，由 launchd 以 root 执行 pmset。同样免密、同样持久。
///
/// 两种方式都只在首次使用时弹一次系统密码框，App 全程不接触、不保存任何凭据。
@MainActor
public final class LowPowerModeController: ObservableObject {
    public static let shared = LowPowerModeController()

    /// 免密通道的实现方式。
    public enum InstallMode: String {
        case none
        case sudoers
        case daemon
    }

    @Published public private(set) var isEnabled: Bool
    @Published public private(set) var isWorking = false
    /// 低电量模式只在带电池的机型上存在。
    @Published public private(set) var isSupported: Bool
    /// 最近一次操作的结果提示（取消授权 / 失败），成功后自动清空。
    @Published public private(set) var hint: String?
    @Published public private(set) var installMode: InstallMode = .none

    private var stateObserver: NSObjectProtocol?

    // MARK: - 固定路径

    private static let sudoersPath = "/etc/sudoers.d/batterypower"
    private static let controlFile = "/usr/local/etc/batterypower-lpm"
    private static let daemonLabel = "local.workbuddy.BatteryPower.lpm"
    private static let daemonPlist = "/Library/LaunchDaemons/local.workbuddy.BatteryPower.lpm.plist"

    private init() {
        isEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        isSupported = BatteryReader.read() != nil
        refreshInstallMode()

        // 面板外（控制中心 / 系统设置）改动时同步状态。
        stateObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshState() }
        }
    }

    /// 免密通道是否已就绪（决定副标题文案）。
    public var isPasswordlessReady: Bool { installMode != .none }

    public func refreshInstallMode() {
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.controlFile), fm.fileExists(atPath: Self.daemonPlist) {
            installMode = .daemon
        } else if fm.fileExists(atPath: Self.sudoersPath) {
            installMode = .sudoers
        } else {
            installMode = .none
        }
    }

    public func refreshState() {
        guard !isWorking else { return }
        let value = ProcessInfo.processInfo.isLowPowerModeEnabled
        if value != isEnabled { isEnabled = value }
    }

    /// 仅供预览工具：直接渲染指定开关状态，不触碰系统设置。
    public func applyPreviewState(enabled: Bool) {
        isEnabled = enabled
    }

    public func toggle() {
        setEnabled(!isEnabled)
    }

    // MARK: - 切换

    /// 请求把低电量模式设为 `target`。已安装免密通道时全程静默；否则弹一次授权完成安装。
    public func setEnabled(_ target: Bool) {
        guard isSupported, !isWorking else { return }
        guard target != ProcessInfo.processInfo.isLowPowerModeEnabled else {
            isEnabled = target
            return
        }

        isWorking = true
        hint = nil

        Task { @MainActor in
            defer { self.isWorking = false }

            // 1) 已安装的免密通道：静默执行，不打扰用户。
            if installMode != .none, await applySilently(target) {
                isEnabled = target
                return
            }

            // 2) 首次使用（或通道失效）：一次授权完成「安装通道 + 立即生效」。
            NotificationCenter.default.post(name: .batteryPowerAuthorizationWillShow, object: nil)
            let outcome = await Self.installPasswordless(target: target)
            NotificationCenter.default.post(name: .batteryPowerAuthorizationDidHide, object: nil)
            refreshInstallMode()

            switch outcome {
            case .succeeded:
                if await waitForState(target) {
                    isEnabled = target
                } else {
                    hint = "系统未应用该设置，请再试一次"
                }
            case .cancelled:
                hint = "已取消授权，未做修改"
            case .failed(let message):
                hint = message.isEmpty ? "安装免密授权失败" : message
            }
        }
    }

    /// 走已安装的通道，成功返回 true。
    private func applySilently(_ target: Bool) async -> Bool {
        let value = target ? "1" : "0"
        switch installMode {
        case .sudoers:
            let result = await Self.runProcess(
                "/usr/bin/sudo",
                ["-n", "/usr/bin/pmset", "-a", "lowpowermode", value]
            )
            guard result.code == 0 else { return false }
            return await waitForState(target)
        case .daemon:
            // 原地写文件（不走原子替换），保持 inode 与权限不变，launchd 才能监听到变化。
            do {
                try value.write(toFile: Self.controlFile, atomically: false, encoding: .utf8)
            } catch {
                return false
            }
            return await waitForState(target)
        case .none:
            return false
        }
    }

    /// 系统应用设置有延迟，短暂轮询直到状态真正切换。
    private func waitForState(_ target: Bool) async -> Bool {
        for _ in 0..<15 {
            if ProcessInfo.processInfo.isLowPowerModeEnabled == target { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return ProcessInfo.processInfo.isLowPowerModeEnabled == target
    }

    // MARK: - 安装 / 移除免密通道

    private enum Outcome {
        case succeeded
        case cancelled
        case failed(String)
    }

    private static func installPasswordless(target: Bool) async -> Outcome {
        let result = await runAdministratorScript(installScript(target: target), arguments: [])
        if result.code == 0 { return .succeeded }
        return mapFailure(result)
    }

    // MARK: - 授权脚本

    /// 把任意字符串安全地嵌入 shell 单引号：内部的 `'` 拆成 `'\''`。
    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func installScript(target: Bool) -> String {
        // 路径与用户名统一做单引号转义，避免特殊字符在管理员脚本里被当成 shell 语法。
        let user = shellQuote(NSUserName())
        let value = target ? "1" : "0"
        let sudoers = shellQuote(sudoersPath)
        let control = shellQuote(controlFile)
        let plistPath = shellQuote(daemonPlist)
        let label = shellQuote(daemonLabel)

        return """
        #!/bin/sh
        # 由 BatteryPower 生成：安装「低电量模式」免密通道，并立即应用一次。
        USER_NAME=\(user)
        TARGET='\(value)'
        SUDOERS_PATH=\(sudoers)
        CTL=\(control)
        PLIST=\(plistPath)
        LABEL=\(label)
        RULE="$USER_NAME ALL=(root) NOPASSWD: /usr/bin/pmset -a lowpowermode 0, /usr/bin/pmset -a lowpowermode 1"

        # ---- 方案 A：sudoers 白名单（只放开这两条命令） ----
        if /bin/mkdir -p /etc/sudoers.d 2>/dev/null \\
           && /usr/bin/printf '%s\\n' "$RULE" > "$SUDOERS_PATH" 2>/dev/null \\
           && /usr/sbin/chown root:wheel "$SUDOERS_PATH" \\
           && /bin/chmod 440 "$SUDOERS_PATH" \\
           && /usr/sbin/visudo -cf "$SUDOERS_PATH" >/dev/null 2>&1 \\
           && /usr/bin/sudo -n -l -U "$USER_NAME" 2>/dev/null | /usr/bin/grep -q lowpowermode; then
            /usr/bin/pmset -a lowpowermode "$TARGET"
            echo 'MODE=sudoers'
            exit 0
        fi

        # 校验没通过：本机 sudoers 未启用 drop-in 目录，清掉残留后再走方案 B。
        /bin/rm -f "$SUDOERS_PATH"

        # ---- 方案 B：launchd 守护，App 只改控制文件 ----
        /bin/mkdir -p /usr/local/etc || exit 11
        /usr/bin/printf '%s\\n' "$TARGET" > "$CTL" || exit 12
        /usr/sbin/chown "$USER_NAME" "$CTL" || exit 13
        /bin/chmod 600 "$CTL" || exit 14

        /bin/cat > "$PLIST" <<'PLIST_EOF'
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key>
        \t<string>local.workbuddy.BatteryPower.lpm</string>
        \t<key>ProgramArguments</key>
        \t<array>
        \t\t<string>/bin/sh</string>
        \t\t<string>-c</string>
        \t\t<string>/usr/bin/pmset -a lowpowermode "$(/bin/cat /usr/local/etc/batterypower-lpm)"</string>
        \t</array>
        \t<key>WatchPaths</key>
        \t<array>
        \t\t<string>/usr/local/etc/batterypower-lpm</string>
        \t</array>
        \t<key>RunAtLoad</key>
        \t<false/>
        \t<key>ThrottleInterval</key>
        \t<integer>1</integer>
        </dict>
        </plist>
        PLIST_EOF
        [ -s "$PLIST" ] || exit 15

        /usr/sbin/chown root:wheel "$PLIST" || exit 16
        /bin/chmod 644 "$PLIST" || exit 17

        /bin/launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
        /bin/launchctl bootstrap system "$PLIST" || exit 18
        /bin/sleep 1
        echo 'MODE=daemon'
        exit 0
        """
    }

    /// 把脚本写到临时文件，用系统标准管理员授权执行，结束即删除。
    private static func runAdministratorScript(
        _ content: String,
        arguments: [String]
    ) async -> ProcessResult {
        let path = NSTemporaryDirectory() + "batterypower-\(UUID().uuidString).sh"
        do {
            try content.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        } catch {
            return ProcessResult(code: -1, stdout: "", stderr: error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(atPath: path) }

        let command = ([path] + arguments).map { "'\($0)'" }.joined(separator: " ")
        let script = "do shell script \"/bin/sh \(command)\" with administrator privileges"
        return await runProcess("/usr/bin/osascript", ["-e", script])
    }

    private static func mapFailure(_ result: ProcessResult) -> Outcome {
        if result.code == 0 { return .succeeded }
        let text = result.stderr
        // SecurityAgent 取消时返回 -128「用户已取消」。
        if text.contains("-128") || text.contains("取消") || text.lowercased().contains("cancel") {
            return .cancelled
        }
        let readable = text
            .split(separator: ":", maxSplits: 2)
            .last
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? text
        return .failed(readable)
    }

    // MARK: - 进程

    /// 两个读取队列的汇合点（仅在 group 等待结束后访问，加锁只为编译期并发检查）。
    private final class PipeOutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = [Data(), Data()]

        var out: Data {
            get { lock.lock(); defer { lock.unlock() }; return storage[0] }
            set { lock.lock(); storage[0] = newValue; lock.unlock() }
        }

        var err: Data {
            get { lock.lock(); defer { lock.unlock() }; return storage[1] }
            set { lock.lock(); storage[1] = newValue; lock.unlock() }
        }
    }

    private struct ProcessResult {
        let code: Int32
        let stdout: String
        let stderr: String
    }

    private static func runProcess(_ executable: String, _ arguments: [String]) async -> ProcessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(
                        returning: ProcessResult(code: -1, stdout: "", stderr: error.localizedDescription)
                    )
                    return
                }

                // 必须并发读完两个管道再等退出：子进程输出超过管道缓冲（约 64KB）时会阻塞在
                // write 上，若先 waitUntilExit，父子互等会永久卡死。
                let box = PipeOutputBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    box.out = outPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    box.err = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                process.waitUntilExit()
                group.wait()

                let outData = box.out
                let errData = box.err

                continuation.resume(
                    returning: ProcessResult(
                        code: process.terminationStatus,
                        stdout: (String(data: outData, encoding: .utf8) ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                        stderr: (String(data: errData, encoding: .utf8) ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                )
            }
        }
    }
}

public extension Notification.Name {
    /// 即将弹出管理员授权框：App 层临时把 popover 行为改为常驻，避免授权框把面板顶掉。
    static let batteryPowerAuthorizationWillShow = Notification.Name("BatteryPower.authorizationWillShow")
    /// 授权框已消失：恢复 popover 原行为。
    static let batteryPowerAuthorizationDidHide = Notification.Name("BatteryPower.authorizationDidHide")
}
