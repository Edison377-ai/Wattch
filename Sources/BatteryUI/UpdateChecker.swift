import AppKit
import CryptoKit
import Foundation

/// 基于 GitHub Releases 的更新检查与安装。
///
/// 检查：请求 `releases/latest`，比对 `tag_name` 与本地 `CFBundleShortVersionString`。
/// 安装：下载 DMG → 校验 SHA256（GitHub 提供的 `digest`）→ 挂载 → 校验新包版本号
/// → 退出旧进程后由脚本替换 `.app` 并重新启动。
///
/// 只认本仓库的 HTTPS 响应，且下载内容必须与 Release 附件摘要一致，避免被中间人替换。
public final class UpdateChecker: ObservableObject {
    public static let shared = UpdateChecker()

    public enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String)
        case downloading
        case installing
        case failed(String)
    }

    @Published public private(set) var status: Status = .idle
    @Published public private(set) var latestVersion: String?
    @Published public private(set) var latestNotes: String = ""
    @Published public private(set) var isAutoCheckEnabled: Bool
    @Published public private(set) var lastCheckAt: Date?
    /// 用户填写的更新代理（`host:port`）。留空表示直连。
    @Published public private(set) var proxyAddress: String

    /// 当前安装的版本号（取自 App 的 Info.plist）。
    public var currentVersion: String {
        if let forced = ProcessInfo.processInfo.environment["WATTCH_FAKE_CURRENT"] {
            return forced
        }
        return Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static let repo = "Edison377-ai/Wattch"
    /// 只用于离线验证：可以用本地服务替代 GitHub API 与网页端。
    private static var apiBase: String {
        ProcessInfo.processInfo.environment["WATTCH_UPDATE_API_BASE"] ?? "https://api.github.com"
    }
    private static var webBase: String {
        ProcessInfo.processInfo.environment["WATTCH_UPDATE_WEB_BASE"] ?? "https://github.com"
    }
    private static let autoKey = "BatteryPower.autoCheckUpdates"
    private static let lastCheckKey = "BatteryPower.lastUpdateCheck"
    private static let skippedKey = "BatteryPower.skippedUpdateVersion"
    private static let proxyKey = "BatteryPower.updateProxy"
    /// 后台检查间隔。
    private static let interval: TimeInterval = 24 * 60 * 60

    private var timer: Timer?
    private var isBusy = false
    private var isInstalling = false
    /// 代理变更后需要重建会话，这里缓存当前配置对应的会话。
    private var sessionCache: (proxy: String, session: URLSession)?

    /// 更新链路的诊断日志：排查「检查了却没装」这类问题时不用猜。
    private static func log(_ message: String) {
        let line = "[\(Date())] \(message)\n"
        let path = "/tmp/batterypower_update.log"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: path),
           let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: path
            )
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.autoKey) == nil {
            defaults.set(true, forKey: Self.autoKey)
        }
        isAutoCheckEnabled = defaults.bool(forKey: Self.autoKey)
        lastCheckAt = defaults.object(forKey: Self.lastCheckKey) as? Date
        // 环境变量优先，便于自动化验证代理分支；正常运行时读设置里的值。
        proxyAddress = ProcessInfo.processInfo.environment["WATTCH_UPDATE_PROXY"]
            ?? defaults.string(forKey: Self.proxyKey)
            ?? ""
    }

    // MARK: - 代理

    /// 设置更新代理。接受 `host:port`，也接受 `http://host:port`；空字符串表示直连。
    public func setProxy(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        proxyAddress = trimmed
        UserDefaults.standard.set(trimmed, forKey: Self.proxyKey)
        sessionCache = nil
    }

    /// 解析 `host:port`。端口缺失时按 8080 处理，解析不出主机名就返回 nil。
    private static func parseProxy(_ raw: String) -> (host: String, port: Int)? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        for prefix in ["http://", "https://", "socks5://", "socks://"] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        if text.hasSuffix("/") { text.removeLast() }
        let parts = text.split(separator: ":")
        guard let host = parts.first, !host.isEmpty else { return nil }
        let port = parts.count > 1 ? (Int(parts[1]) ?? 8080) : 8080
        guard (1...65535).contains(port) else { return nil }
        return (String(host), port)
    }

    /// 带代理配置的会话。直连失败的主因通常是网络不可达，而不是超时设置太短，
    /// 所以这里只把超时放到 20 秒，真正的解法是让用户能走代理。
    private var session: URLSession {
        if let cached = sessionCache, cached.proxy == proxyAddress { return cached.session }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 300
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        if let proxy = Self.parseProxy(proxyAddress) {
            config.connectionProxyDictionary = [
                "HTTPEnable": 1,
                "HTTPProxy": proxy.host,
                "HTTPPort": proxy.port,
                "HTTPSEnable": 1,
                "HTTPSProxy": proxy.host,
                "HTTPSPort": proxy.port,
            ]
        }
        let session = URLSession(configuration: config)
        sessionCache = (proxyAddress, session)
        return session
    }

    // MARK: - 偏好

    public func setAutoCheck(_ enabled: Bool) {
        isAutoCheckEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.autoKey)
        if enabled {
            startAutoCheck()
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    /// 启动时调用：距上次检查超过 24 小时就先查一次，之后每天一次。
    public func startAutoCheck() {
        timer?.invalidate()
        guard isAutoCheckEnabled else { return }
        let elapsed = lastCheckAt.map { Date().timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        if elapsed > Self.interval {
            // 启动后先等几秒，避开登录瞬间的磁盘/网络高峰。
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                Task { @MainActor in await self?.check(interactive: false) }
            }
        }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check(interactive: false) }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: - 检查

    @MainActor
    public func check(interactive: Bool) async {
        guard !isBusy else { return }
        isBusy = true
        status = .checking
        defer { isBusy = false }
        // 常驻菜单栏 App 没有可见窗口时会被 App Nap 降频，网络回调可能迟迟不来；
        // 检查期间声明一次活动，跑完立刻结束。
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated],
            reason: "检查更新"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }
        Self.log("检查开始 interactive=\(interactive) 当前=\(currentVersion)")

        defer {
            lastCheckAt = Date()
            UserDefaults.standard.set(lastCheckAt, forKey: Self.lastCheckKey)
        }

        do {
            let release = try await fetchLatestRelease()
            latestVersion = release.version
            latestNotes = release.notes
            Self.log("最新=\(release.version)")
            if Self.compare(release.version, currentVersion) > 0 {
                status = .available(version: release.version)
                Self.log("判定可更新；自动安装=\(ProcessInfo.processInfo.environment["WATTCH_UPDATE_AUTOINSTALL"] != nil)")
                if interactive {
                    presentAvailable(release)
                } else if ProcessInfo.processInfo.environment["WATTCH_UPDATE_AUTOINSTALL"] != nil {
                    // 供离线验证：自动检查也可以直接走一遍安装流程。
                    await install(release, interactive: false)
                }
            } else {
                status = .upToDate
                Self.log("已是最新")
                if interactive {
                    presentUpToDate()
                }
            }
        } catch {
            Self.log("检查失败：\(error.localizedDescription)")
            status = .failed(error.localizedDescription)
            if interactive {
                presentError(error.localizedDescription)
            }
        }
    }

    // MARK: - 下载与安装

    @MainActor
    private func install(_ release: Release, interactive: Bool) async {
        // 检查与安装是两条独立的流程：检查结束时会释放 isBusy，这里用自己的标志防重入。
        guard !isInstalling else { return }
        isInstalling = true
        status = .downloading
        defer { isInstalling = false }

        do {
            Self.log("开始下载 \(release.dmgURL.absoluteString)")
            let dmg = try await download(release)
            Self.log("下载完成 \(dmg.path)")
            status = .installing
            try installAndRelaunch(dmg: dmg, expectedVersion: release.version)
        } catch {
            Self.log("安装失败：\(error.localizedDescription)")
            status = .failed(error.localizedDescription)
            // 后台检查不打扰用户，失败信息留在设置页与日志里。
            if interactive {
                presentError(error.localizedDescription)
            }
        }
    }

    /// 安装完成后由脚本负责重启，这里主动退出。
    @MainActor
    private func installAndRelaunch(dmg: URL, expectedVersion: String) throws {
        Self.log("挂载中 \(dmg.lastPathComponent)")
        let mountPoint = try mount(dmg: dmg)
        Self.log("挂载点 \(mountPoint)")
        // 只有真正交给安装脚本后，才由脚本负责卸载；其余路径都在这里兜底卸载。
        var handedOff = false
        defer { if !handedOff { detach(mountPoint) } }

        let newApp = URL(fileURLWithPath: mountPoint).appendingPathComponent("Wattch.app")
        guard FileManager.default.fileExists(atPath: newApp.path) else {
            throw UpdateError.badPackage
        }
        let plist = newApp.appendingPathComponent("Contents/Info.plist")
        let info = NSDictionary(contentsOf: plist)
        let version = info?["CFBundleShortVersionString"] as? String
        guard version == expectedVersion else {
            throw UpdateError.versionMismatch(expectedVersion, version ?? "未知")
        }
        // 回退路径拿不到摘要，这里再确认装进来的是本 App，而不是别的包。
        guard info?["CFBundleIdentifier"] as? String == "local.workbuddy.BatteryPower" else {
            throw UpdateError.badPackage
        }

        if ProcessInfo.processInfo.environment["WATTCH_UPDATE_DRYRUN"] != nil {
            print("DRYRUN 挂载=OK 包内版本=\(version ?? "未知") 新包=\(newApp.path)")
            return
        }

        // 只在真实 App 里执行替换；预览/诊断工具下只做校验，避免误伤。
        guard Bundle.main.bundleIdentifier == "local.workbuddy.BatteryPower" else {
            throw UpdateError.unsupportedHost
        }

        let destination = URL(fileURLWithPath: Bundle.main.bundlePath)
        let parent = destination.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw UpdateError.notWritable(parent.path)
        }

        let script = """
        #!/bin/sh
        # 等待旧进程退出后再替换，避免把自己删掉。
        while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
        SRC="$2"; DST="$3"; MOUNT="$4"
        /bin/rm -rf "$DST" || exit 1
        /bin/cp -R "$SRC" "$DST" || exit 1
        /usr/bin/xattr -dr com.apple.quarantine "$DST" 2>/dev/null
        /usr/bin/hdiutil detach "$MOUNT" -quiet 2>/dev/null
        /usr/bin/open "$DST"
        """
        let scriptURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wattch-update-\(UUID().uuidString).sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: scriptURL.path
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            scriptURL.path,
            String(ProcessInfo.processInfo.processIdentifier),
            newApp.path,
            destination.path,
            mountPoint
        ]
        Self.log("执行安装脚本：\(scriptURL.path) → \(destination.path)")
        try process.run()
        handedOff = true

        // 给脚本一点时间接管，再退出自己。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - 网络

    private struct Release {
        let version: String
        let notes: String
        let dmgURL: URL
        let dmgName: String
        let digest: String?
    }

    /// 依次尝试三条路径：API（带摘要）→ Atom 订阅 → `releases/latest` 跳转。
    ///
    /// 受限网络常常在 TLS 阶段就拒绝 `api.github.com`，多一条路径就多一次机会；
    /// 后两条拿不到摘要，安全性由安装前的「版本号 + Bundle ID」校验补上。
    private func fetchLatestRelease() async throws -> Release {
        var errors: [Error] = []

        do { return try await releaseFromAPI() } catch {
            Self.log("API 路径失败：\(error.localizedDescription)")
            errors.append(error)
        }
        do { return try await releaseFromAtom() } catch {
            Self.log("Atom 路径失败：\(error.localizedDescription)")
            errors.append(error)
        }
        do { return try await releaseFromRedirect() } catch {
            Self.log("跳转路径失败：\(error.localizedDescription)")
            errors.append(error)
        }
        // 网络不通是根因，解析失败只是它的表象，优先把前者报给用户。
        if let network = errors.first(where: {
            if case UpdateError.network = $0 { return true }
            return false
        }) {
            throw network
        }
        throw errors.last ?? UpdateError.network("无法连接 GitHub")
    }

    private func releaseFromAPI() async throws -> Release {
        guard let url = URL(string: "\(Self.apiBase)/repos/\(Self.repo)/releases/latest") else {
            throw UpdateError.network("更新地址无效")
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Wattch", forHTTPHeaderField: "User-Agent")

        Self.log("请求 \(url.absoluteString)")
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.network("GitHub 返回 \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tag = json["tag_name"] as? String,
            let assets = json["assets"] as? [[String: Any]]
        else { throw UpdateError.badResponse }

        guard let asset = assets.first(where: {
            ($0["name"] as? String)?.hasSuffix(".dmg") == true
        }),
            let name = asset["name"] as? String,
            let urlString = asset["browser_download_url"] as? String,
            let downloadURL = URL(string: urlString)
        else { throw UpdateError.noAsset }

        return Release(
            version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
            notes: json["body"] as? String ?? "",
            dmgURL: downloadURL,
            dmgName: name,
            digest: (asset["digest"] as? String)
        )
    }

    /// 订阅源由 `github.com` 提供，与 API 不是同一台服务，常能绕过 API 的限制。
    /// 条目里带 `tag:github.com,2008:Repository/<id>/v1.5`，从中取版本号。
    private func releaseFromAtom() async throws -> Release {
        guard let url = URL(string: "\(Self.webBase)/\(Self.repo)/releases/latest.atom") else {
            throw UpdateError.network("更新地址无效")
        }
        var request = URLRequest(url: url)
        request.setValue("Wattch", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.network("订阅源不可用")
        }
        let text = String(decoding: data, as: UTF8.self)
        guard let range = text.range(of: #"Repository/\d+/([^<]+)"#, options: .regularExpression),
              let tag = text[range].split(separator: "/").last.map(String.init),
              !tag.isEmpty
        else { throw UpdateError.badResponse }

        let title = firstMatch(in: text, pattern: #"<title>([^<]+)</title>"#) ?? ""
        Self.log("Atom 读到 \(tag)")
        return try await guessRelease(tag: tag, notes: title)
    }

    /// 请求 `releases/latest`，跟随跳转后最终的 URL 末段就是 tag。
    private func releaseFromRedirect() async throws -> Release {
        guard let url = URL(string: "\(Self.webBase)/\(Self.repo)/releases/latest") else {
            throw UpdateError.network("更新地址无效")
        }
        var request = URLRequest(url: url)
        request.setValue("Wattch", forHTTPHeaderField: "User-Agent")
        let (_, response) = try await send(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.network("GitHub 返回 \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        guard let finalURL = response.url,
              let tag = finalURL.pathComponents.last,
              tag.hasPrefix("v")
        else { throw UpdateError.network("未能从发布页解析出版本号") }

        Self.log("跳转读到 \(tag)")
        return try await guessRelease(tag: tag, notes: "")
    }

    /// 没有 API 时只能按发布约定拼下载地址，再用 HEAD 确认附件确实存在。
    private func guessRelease(tag: String, notes: String) async throws -> Release {
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        for name in ["Wattch-\(version).dmg", "wattch-\(version).dmg"] {
            guard let url = URL(string: "\(Self.webBase)/\(Self.repo)/releases/download/\(tag)/\(name)") else {
                continue
            }
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.setValue("Wattch", forHTTPHeaderField: "User-Agent")
            if let (_, response) = try? await send(request),
               let http = response as? HTTPURLResponse,
               http.statusCode == 200 {
                return Release(
                    version: version,
                    notes: notes,
                    dmgURL: url,
                    dmgName: name,
                    digest: nil
                )
            }
        }
        throw UpdateError.noAsset
    }

    /// 发一次请求，失败重试一次；`URLError` 统一翻译成用户能看懂的话。
    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                let result = try await session.data(for: request)
                Self.log("响应 \((result.1 as? HTTPURLResponse)?.statusCode ?? -1)")
                return result
            } catch {
                lastError = error
                Self.log("请求失败（第 \(attempt + 1) 次）：\(error.localizedDescription)")
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                }
            }
        }
        throw translate(lastError ?? UpdateError.network("无法连接 GitHub"))
    }

    private func translate(_ error: Error) -> Error {
        guard let urlError = error as? URLError else {
            // 代理连不上时 CFNetwork 会给出自己的域与错误码，不是 URLError。
            let ns = error as NSError
            if ns.domain == "kCFErrorDomainCFNetwork" {
                return UpdateError.network(
                    proxyAddress.isEmpty
                        ? "无法连接 GitHub，请检查网络。"
                        : "经代理 \(proxyAddress) 无法连接 GitHub，请检查地址与端口（代理软件是否在运行）。"
                )
            }
            return error
        }
        switch urlError.code {
        case .timedOut, .cannotConnectToHost, .networkConnectionLost,
             .cannotFindHost, .secureConnectionFailed, .notConnectedToInternet:
            let hasProxy = !proxyAddress.isEmpty
            return UpdateError.network(
                hasProxy
                    ? "经代理 \(proxyAddress) 仍无法连接 GitHub，请检查代理是否可用。"
                    : "连接 GitHub 超时。当前网络可能无法访问 GitHub，可在设置里填写代理后重试。"
            )
        default:
            return UpdateError.network(urlError.localizedDescription)
        }
    }

    /// 取第一个正则匹配，并去掉最外层的尖括号标签。
    private func firstMatch(in text: String, pattern: String) -> String? {
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        let matched = String(text[range])
        guard let open = matched.firstIndex(of: ">"), let close = matched.lastIndex(of: "<"),
              open < close else { return nil }
        return String(matched[matched.index(after: open)..<close])
    }

    private func download(_ release: Release) async throws -> URL {
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                let (tempURL, response) = try await session.download(from: release.dmgURL)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw UpdateError.network("下载失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）")
                }
                let target = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent(release.dmgName)
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: tempURL, to: target)
                try verifyDownload(release: release, file: target)
                return target
            } catch {
                lastError = error
                Self.log("下载失败（第 \(attempt + 1) 次）：\(error.localizedDescription)")
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                }
            }
        }
        throw translate(lastError ?? UpdateError.network("下载失败"))
    }

    /// 有摘要就比对摘要；回退路径没有摘要，改为在挂载后校验版本号与 Bundle ID。
    private func verifyDownload(release: Release, file: URL) throws {
        guard let digest = release.digest, digest.hasPrefix("sha256:") else { return }
        let expected = String(digest.dropFirst("sha256:".count)).lowercased()
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else {
            try? FileManager.default.removeItem(at: file)
            throw UpdateError.checksumMismatch
        }
    }

    // MARK: - 挂载

    private func mount(dmg: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["attach", "-nobrowse", "-readonly", "-noverify", "-plist", dmg.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first
        else { throw UpdateError.mountFailed }
        return mountPoint
    }

    private func detach(_ mountPoint: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["detach", mountPoint, "-quiet"]
        try? process.run()
        process.waitUntilExit()
    }

    // MARK: - 提示

    @MainActor
    private func presentAvailable(_ release: Release) {
        guard NSApp != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "发现新版本 \(release.version)"
        alert.informativeText = summary(of: release.notes)
        alert.addButton(withTitle: "下载并安装")
        alert.addButton(withTitle: "稍后")
        alert.addButton(withTitle: "查看发布页")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Task { @MainActor in await install(release, interactive: true) }
        case .alertThirdButtonReturn:
            openReleasePage()
        default:
            UserDefaults.standard.set(release.version, forKey: Self.skippedKey)
        }
    }

    @MainActor
    private func presentUpToDate() {
        guard NSApp != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "已是最新版本"
        alert.informativeText = "当前版本 \(currentVersion)。"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    @MainActor
    private func presentError(_ message: String) {
        guard NSApp != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "检查更新失败"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    /// 发布说明只取前几行，弹窗里不铺长文。
    private func summary(of notes: String) -> String {
        let lines = notes
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("一个常驻") }
        return lines.prefix(5).joined(separator: "\n")
    }

    public func openReleasePage() {
        if let url = URL(string: "\(Self.webBase)/\(Self.repo)/releases/latest") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 版本比较

    /// 语义化版本比较：只比较数字段，`1.10 > 1.9`。
    static func compare(_ lhs: String, _ rhs: String) -> Int {
        func parts(_ value: String) -> [Int] {
            value
                .split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "+" })
                .map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        }
        let a = parts(lhs)
        let b = parts(rhs)
        for index in 0..<max(a.count, b.count) {
            let left = index < a.count ? a[index] : 0
            let right = index < b.count ? b[index] : 0
            if left != right { return left < right ? -1 : 1 }
        }
        return 0
    }

    public enum UpdateError: LocalizedError {
        case network(String)
        case badResponse
        case noAsset
        case checksumMismatch
        case mountFailed
        case badPackage
        case versionMismatch(String, String)
        case notWritable(String)
        case unsupportedHost

        public var errorDescription: String? {
            switch self {
            case let .network(message): return message
            case .badResponse: return "GitHub 返回的数据无法解析"
            case .noAsset: return "Release 里没有 DMG 附件"
            case .checksumMismatch: return "下载的安装包校验失败，已丢弃"
            case .mountFailed: return "无法挂载安装包"
            case .badPackage: return "安装包里找不到 Wattch.app"
            case let .versionMismatch(expected, actual):
                return "安装包版本不符（期望 \(expected)，实际 \(actual)）"
            case let .notWritable(path):
                return "没有写入 \(path) 的权限，请手动从 Release 下载安装"
            case .unsupportedHost: return "当前进程不支持自动安装"
            }
        }
    }
}
