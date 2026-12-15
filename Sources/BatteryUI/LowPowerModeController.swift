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

    /// `pmset` 的电源档位。
    ///
    /// 绝不用 `.all`：`-a` 会把「使用电池」和「接电源」两个档位一起写成同一个值，
    /// 系统里那份「仅使用电池时开启」的分档设定因此被抹平（表现就是每次看都变回「永不」）。
    /// 手动切换也只在当前电源对应的档位写，另一档保持用户原来的选择。
    public enum Scope: String {
        case battery   // -b
        case ac        // -c

        public var flag: String { self == .battery ? "-b" : "-c" }
    }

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
    /// 已装的免密通道是否还是旧规则（只放行 `-a`）。
    ///
    /// 旧版本装的白名单只写了 `pmset -a lowpowermode 0/1`，改用 `-b` / `-c` 写档位会被
    /// sudo 直接拒绝。表现为「点了没反应」，所以这里显式标记，让 UI 提示需要重新授权一次。
    @Published public private(set) var channelOutdated = false

    private var stateObserver: NSObjectProtocol?

    // MARK: - 固定路径

    nonisolated private static let sudoersPath = "/etc/sudoers.d/batterypower"
    nonisolated private static let controlFile = "/usr/local/etc/batterypower-lpm"
    nonisolated private static let daemonLabel = "local.workbuddy.BatteryPower.lpm"
    nonisolated private static let daemonPlist = "/Library/LaunchDaemons/local.workbuddy.BatteryPower.lpm.plist"

    private init() {
        isEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        isSupported = BatteryReader.read() != nil
        // 默认不跟随，保持用户手动控制的行为；开启后才由插拔驱动。
        _followsPowerSource = UserDefaults.standard.object(forKey: Self.followKey) as? Bool ?? false
        followTargetOnBattery = UserDefaults.standard.object(forKey: Self.batteryTargetKey) as? Bool ?? true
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

    /// 预览工具的一次性覆盖：为 true 时直接视为已就绪（不受后台探测影响）。
    fileprivate var previewReadyOverride: Bool?

    /// 免密通道是否正在实测中。
    ///
    /// 刚启动时只知道文件在不在，不知道里面的规则是不是旧的。探测完成前一律视为
    /// 未就绪，否则启动那一刻的「自动跟随」会误判通道可用，进而撞上授权框。
    private var channelProbing = false

    /// 免密通道是否已就绪（决定提示文案）。旧规则视为未就绪。
    public var isPasswordlessReady: Bool {
        if let previewReadyOverride { return previewReadyOverride }
        if channelProbing { return false }
        return installMode != .none && !channelOutdated
    }

    public func refreshInstallMode() {
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.controlFile), fm.fileExists(atPath: Self.daemonPlist) {
            installMode = .daemon
            // 守护模式要能读懂「档位 + 值」；控制文件是纯文本，直接看格式即可。
            let content = (try? String(contentsOfFile: Self.controlFile, encoding: .utf8)) ?? ""
            channelOutdated = !content.contains("-")
            channelProbing = false
            scheduleFollowAfterProbe()
            return
        } else if fm.fileExists(atPath: Self.sudoersPath) {
            installMode = .sudoers
        } else {
            installMode = .none
            channelOutdated = false
            channelProbing = false
            scheduleFollowAfterProbe()
            return
        }
        // sudoers 模式：必须实测能否免密执行 `-b` 这一条。旧规则只放行 `-a`，
        // 只看文件存在会误判为就绪，用户点下去却毫无反应。
        let mode = installMode
        channelProbing = true
        Task { @MainActor [weak self] in
            let probe = await Self.runProcess(
                "/usr/bin/sudo",
                ["-n", "-l", "/usr/bin/pmset", "-b", "lowpowermode", "1"]
            )
            guard let self, self.installMode == mode else { return }
            // 预览覆盖生效时不要被后台探测改写结论。
            if self.previewReadyOverride == nil { self.channelOutdated = probe.code != 0 }
            // 无论结论如何都要收尾：卡在「探测中」会让启动时的自动跟随永远不生效。
            self.channelProbing = false
            self.scheduleFollowAfterProbe()
        }
    }

    /// 探测结束后补一次「自动跟随」。
    ///
    /// 启动时那次调用很可能因为通道还没验完而直接返回，若就此作罢，
    /// 插拔之前的状态就一直是旧的。这里在确认通道可用之后重放一次。
    private func scheduleFollowAfterProbe() {
        guard followsPowerSource else { return }
        if isPasswordlessReady {
            applyFollowedState(force: true)
        } else if pendingFollowAuthorization {
            // 用户刚拨开开关、通道恰好在探测中：探测一结束就接着走授权，
            // 免得多弹一次框、也免得多按一次开关。
            pendingFollowAuthorization = false
            requestAuthorization()
        }
    }

    /// 拨开开关时通道正好在探测中，把授权延后到探测结束。
    private var pendingFollowAuthorization = false

    public func refreshState() {
        guard !isWorking else { return }
        let value = ProcessInfo.processInfo.isLowPowerModeEnabled
        if value != isEnabled { isEnabled = value }
    }

    // MARK: - 自动跟随电源（仅电池时开启）

    /// 自动跟随策略：接着电源时关闭低电量模式，改用电池时开启。
    ///
    /// 系统自己也有一份「仅使用电池时开启」的设置（存在 `com.apple.PowerManagement.plist`
    /// 的 Battery Power 档），但它只有在没人改动 `pmset -a lowpowermode` 时才按档位生效。
    /// 而 `-a` 是「全部档位一起写」，会把这个分档设定覆盖成两边同一个值——
    /// 这就是本机「每次看都变回永不」的原因：开关一动，分档设定就被抹平了。
    ///
    /// 因此这里自己做跟随：写档位时用 `-b` / `-c`（分别对应电池档与电源档），
    /// 并在插拔时按当前电源立即应用一次。这样既不依赖系统那份可能被抹掉的设置，
    /// 也不会再破坏它。
    public var followsPowerSource: Bool {
        get { _followsPowerSource }
        set {
            let old = _followsPowerSource
            _followsPowerSource = newValue
            guard newValue != old else { return }
            UserDefaults.standard.set(newValue, forKey: Self.followKey)
            guard newValue else { return }
            // 刚打开时通道可能还没装（或者还是只放行 `-a` 的旧规则）。
            // 此时直接发起一次授权，装好之后插拔才会自动生效。
            if isPasswordlessReady {
                applyFollowedState(force: true)
            } else if channelProbing {
                // 通道正在实测：等结论出来再授权，避免这次点开关被无声吞掉。
                pendingFollowAuthorization = true
            } else {
                requestAuthorization()
            }
        }
    }

    /// 真实存储值。写成独立变量是为了让预览工具能只改显示、不写 UserDefaults。
    fileprivate var _followsPowerSource: Bool

    private static let followKey = "BatteryPower.lowPowerFollowPowerSource"
    /// 跟随模式下电池档要写入的值。
    private static let batteryTargetKey = "BatteryPower.lowPowerOnBattery"

    /// 上一次应用到的电源状态，用来避免重复写 pmset。
    private var lastAppliedOnAC: Bool?

    /// 供 UI 展示：跟随模式在电池档写入的目标值（默认开）。
    public private(set) var followTargetOnBattery: Bool

    /// 跟随策略的目标值：接着电源时关，用电池时按用户选择（默认开）。
    ///
    /// 抽成纯函数是为了能用命令行用例覆盖，不必真的插拔电源或写 pmset。
    public nonisolated static func followTarget(onAC: Bool, onBattery: Bool) -> Bool {
        onAC ? false : onBattery
    }

    /// 只负责安装（或升级）免密通道，并按当前电源状态应用一次。
    ///
    /// 与 `setEnabled` 的区别：即使目标值已经等于当前状态也要装通道——
    /// 授权本身是这里的目的，不是「改状态」的副产物。
    public func requestAuthorization() {
        guard isSupported, !isWorking else { return }
        guard !isPasswordlessReady || installMode == .none else {
            // 通道就绪就不用打扰用户了。
            applyFollowedState(force: true)
            return
        }

        let scope = currentScope
        let target = scope == .ac ? false : followTargetOnBattery
        isWorking = true
        hint = nil

        Task { @MainActor in
            defer { self.isWorking = false }
            NotificationCenter.default.post(name: .batteryPowerAuthorizationWillShow, object: nil)
            let outcome = await Self.installPasswordless(
                target: target,
                scope: scope,
                follow: followTargetOnBattery
            )
            NotificationCenter.default.post(name: .batteryPowerAuthorizationDidHide, object: nil)
            refreshInstallMode()

            switch outcome {
            case .succeeded:
                channelOutdated = false
                isEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
                lastAppliedOnAC = scope == .ac
            case .cancelled:
                hint = "已取消授权，未做修改"
                followsPowerSource = false
            case .failed(let message):
                hint = message.isEmpty ? "安装免密授权失败" : message
                followsPowerSource = false
            }
        }
    }

    /// 按当前电源状态应用一次跟随策略（插拔回调与启动时调用）。
    ///
    /// 只在免密通道就绪时自动应用：这条路径由插拔和启动触发，用户并不在场，
    /// 万一没有通道就会弹管理员密码框——那是不可接受的。没有通道时什么都不做，
    /// 等用户手动开一次开关完成授权后，后续插拔才会自动生效。
    public func applyFollowedState(force: Bool = false) {
        guard followsPowerSource, !isWorking, isPasswordlessReady else { return }
        guard let onAC = PowerSourceProbe.isOnAC() else { return }
        guard force || lastAppliedOnAC != onAC else { return }
        let target = Self.followTarget(onAC: onAC, onBattery: followTargetOnBattery)
        guard target != ProcessInfo.processInfo.isLowPowerModeEnabled else {
            lastAppliedOnAC = onAC
            return
        }
        applySilentlyOnly(target, scope: onAC ? .ac : .battery)
        lastAppliedOnAC = onAC
    }

    /// 只走已安装的通道，失败就记下「通道失效」，**绝不**弹授权框。
    ///
    /// 插拔与启动都是无人值守的场景，弹密码框会直接打断用户。真失败了就标记出来，
    /// 用户下次打开设置页会看到提示、点开关时才重新授权。
    private func applySilentlyOnly(_ target: Bool, scope: Scope) {
        guard !isWorking else { return }
        isWorking = true
        Task { @MainActor in
            defer { self.isWorking = false }
            if await applySilently(target, scope: scope) {
                isEnabled = target
                channelOutdated = false
            } else {
                channelOutdated = true
                hint = "自动切换未生效，请重新授权一次"
                lastAppliedOnAC = nil
            }
        }
    }

    /// 仅供预览工具：渲染「仅电池时省电」已开启的样子，不写 UserDefaults、不碰系统。
    public func applyPreviewFollow(enabled: Bool, ready: Bool) {
        _followsPowerSource = enabled
        previewReadyOverride = ready
        installMode = ready ? .sudoers : .none
    }

    /// 仅供预览工具：直接渲染指定开关状态，不触碰系统设置。
    public func applyPreviewState(enabled: Bool) {
        isEnabled = enabled
    }

    public func toggle() {
        setEnabled(!isEnabled)
    }

    /// 当前电源对应的档位。读不到时退回电池档（保守选择，避免误写电源档）。
    private var currentScope: Scope {
        PowerSourceProbe.isOnAC() == true ? .ac : .battery
    }

    // MARK: - 切换

    /// 请求把低电量模式设为 `target`。已安装免密通道时全程静默；否则弹一次授权完成安装。
    public func setEnabled(_ target: Bool, scope: Scope? = nil) {
        guard isSupported, !isWorking else { return }
        guard target != ProcessInfo.processInfo.isLowPowerModeEnabled else {
            isEnabled = target
            return
        }

        // 手动切换只写当前电源档位；跟随模式则由调用方显式指定。
        let scope = scope ?? currentScope

        isWorking = true
        hint = nil

        Task { @MainActor in
            defer { self.isWorking = false }

            // 1) 已安装的免密通道：静默执行，不打扰用户。
            //    旧版本装的通道只白名单了 `-a`，遇到 `-b` / `-c` 会被拒绝，
            //    这里记下「通道过期」，随后自动降级去重装（需要一次授权）。
            if installMode != .none {
                if await applySilently(target, scope: scope) {
                    isEnabled = target
                    channelOutdated = false
                    return
                }
                channelOutdated = true
            }

            // 2) 首次使用（或通道失效）：一次授权完成「安装通道 + 立即生效」。
            //    手动切换一律 `follow: nil`：只在当前电源档写值，绝不动电池档，
            //    以免把用户在系统里自己设的分档设定覆盖掉。跟随模式下电池档的写入
            //    由插拔回调完成，那里通道已经就绪、可以静默写。
            NotificationCenter.default.post(name: .batteryPowerAuthorizationWillShow, object: nil)
            let outcome = await Self.installPasswordless(
                target: target,
                scope: scope,
                follow: nil
            )
            NotificationCenter.default.post(name: .batteryPowerAuthorizationDidHide, object: nil)
            refreshInstallMode()

            switch outcome {
            case .succeeded:
                channelOutdated = false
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
    private func applySilently(_ target: Bool, scope: Scope) async -> Bool {
        // 旧规则先别动：老守护任务只会 `pmset -a lowpowermode "$(cat file)"`，
        // 把「档位 + 值」写进去它读不懂，会先把状态写坏。直接返回失败，走重装。
        guard !channelOutdated else { return false }
        let value = target ? "1" : "0"
        switch installMode {
        case .sudoers:
            let result = await Self.runProcess(
                "/usr/bin/sudo",
                ["-n", "/usr/bin/pmset", scope.flag, "lowpowermode", value]
            )
            guard result.code == 0 else { return false }
            // 写的是非当前电源档位时，系统不会立刻变；只有当前档位才需要等状态。
            guard scope == currentScope else { return true }
            return await waitForState(target)
        case .daemon:
            // 控制文件里写「档位 + 值」（如 `-b 1`），守护进程按内容调用 pmset；
            // 只有当前电源档位才会真正改变生效值。原地写保持 inode，launchd 才能监听到。
            do {
                try "\(scope.flag) \(value)".write(
                    toFile: Self.controlFile,
                    atomically: false,
                    encoding: .utf8
                )
            } catch {
                return false
            }
            guard scope == currentScope else { return true }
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

    private static func installPasswordless(
        target: Bool,
        scope: Scope,
        follow: Bool?
    ) async -> Outcome {
        let result = await runAdministratorScript(
            installScript(target: target, scope: scope, follow: follow),
            arguments: []
        )
        if result.code == 0 { return .succeeded }
        return mapFailure(result)
    }

    // MARK: - 授权脚本

    /// 仅供本地验证：把将要执行的授权脚本原样打印出来，便于用 `sh -n` 与 `plutil` 校验。
    /// 生产路径不会走到这里（只在设置了环境变量时触发）。
    public nonisolated static func debugInstallScript(
        scope: Scope,
        target: Bool,
        follow: Bool?
    ) -> String {
        installScript(target: target, scope: scope, follow: follow)
    }

    /// 把任意字符串安全地嵌入 shell 单引号：内部的 `'` 拆成 `'\''`。
    nonisolated private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated private static func installScript(
        target: Bool,
        scope: Scope,
        follow: Bool?
    ) -> String {
        // 路径与用户名统一做单引号转义，避免特殊字符在管理员脚本里被当成 shell 语法。
        let user = shellQuote(NSUserName())
        let value = target ? "1" : "0"
        let sudoers = shellQuote(sudoersPath)
        let control = shellQuote(controlFile)
        let plistPath = shellQuote(daemonPlist)
        let label = shellQuote(daemonLabel)

        // 只有「跟随」模式才允许碰电池档。
        //
        // 手动切换（follow == nil）时绝不能顺手写 `-b`：那会覆盖系统里用户自己设的
        // 「仅使用电池时开启低电量模式」，也就是本机那个「每次看都变回永不」的老毛病。
        // 没开跟随时，只写当前电源对应的那一档。
        let writesBattery = follow != nil
        let batteryValue = (follow ?? false) ? "1" : "0"

        return """
        #!/bin/sh
        # 由 BatteryPower 生成：安装「低电量模式」免密通道，并立即应用一次。
        USER_NAME=\(user)
        TARGET='\(value)'
        FLAG='\(scope.flag)'
        BATTERY_VALUE='\(batteryValue)'
        WRITES_BATTERY=\(writesBattery ? "1" : "0")
        SUDOERS_PATH=\(sudoers)
        CTL=\(control)
        PLIST=\(plistPath)
        LABEL=\(label)
        # -a / -b / -c 三种写法都放行：老版本只白名单了 -a，升级后写档位会被直接拒绝。
        RULE="$USER_NAME ALL=(root) NOPASSWD: /usr/bin/pmset -a lowpowermode 0, /usr/bin/pmset -a lowpowermode 1, /usr/bin/pmset -b lowpowermode 0, /usr/bin/pmset -b lowpowermode 1, /usr/bin/pmset -c lowpowermode 0, /usr/bin/pmset -c lowpowermode 1"

        # ---- 方案 A：sudoers 白名单（只放开这两条命令） ----
        if /bin/mkdir -p /etc/sudoers.d 2>/dev/null \\
           && /usr/bin/printf '%s\\n' "$RULE" > "$SUDOERS_PATH" 2>/dev/null \\
           && /usr/sbin/chown root:wheel "$SUDOERS_PATH" \\
           && /bin/chmod 440 "$SUDOERS_PATH" \\
           && /usr/sbin/visudo -cf "$SUDOERS_PATH" >/dev/null 2>&1 \\
           && /usr/bin/sudo -n -l -U "$USER_NAME" 2>/dev/null | /usr/bin/grep -q lowpowermode; then
            # 电池档只在跟随模式下写：手动切换不能动用户自己的系统设定。
            if [ "$WRITES_BATTERY" = "1" ]; then
                /usr/bin/pmset -b lowpowermode "$BATTERY_VALUE" 2>/dev/null
            fi
            /usr/bin/pmset "$FLAG" lowpowermode "$TARGET"
            echo 'MODE=sudoers'
            exit 0
        fi

        # 校验没通过：本机 sudoers 未启用 drop-in 目录，清掉残留后再走方案 B。
        /bin/rm -f "$SUDOERS_PATH"

        # ---- 方案 B：launchd 守护，App 只改控制文件 ----
        /bin/mkdir -p /usr/local/etc || exit 11
        /usr/bin/printf '%s %s\\n' "$FLAG" "$TARGET" > "$CTL" || exit 12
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
        \t\t<string>set -- $(/bin/cat /usr/local/etc/batterypower-lpm); if [ -z "$2" ]; then set -- -a "$1"; fi; /usr/bin/pmset "$1" lowpowermode "$2"</string>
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
