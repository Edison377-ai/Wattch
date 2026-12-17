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
    private static let autoKey = "BatteryPower.autoCheckUpdates"
    private static let lastCheckKey = "BatteryPower.lastUpdateCheck"
    /// 后台检查间隔。
    private static let interval: TimeInterval = 24 * 60 * 60

    private var timer: Timer?
    private var isBusy = false
    private var isInstalling = false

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
    }

    /// 更新用的会话：不缓存响应，单次请求 20 秒超时。
    ///
    /// 走系统直连即可——TUN 模式的代理在系统层面就接管了流量，
    /// 不需要（也不该）在这里塞代理配置。
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 300
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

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
            // 只有真正问到 GitHub 才推进计时；失败不推进，下次启动还会再试。
            lastCheckAt = Date()
            UserDefaults.standard.set(lastCheckAt, forKey: Self.lastCheckKey)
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
        // 镜像已在内存里挂住，源文件可以删；否则每更新一次就留一份 450KB 的 dmg。
        try? FileManager.default.removeItem(at: dmg)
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
        // 即便摘要校验通过，也再确认装进来的是本 App，不是同名的其他包。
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
        i=0
        while /bin/kill -0 "$1" 2>/dev/null; do
            i=$((i + 1))
            [ "$i" -gt 100 ] && break
            /bin/sleep 0.2
        done
        SRC="$2"; DST="$3"; MOUNT="$4"

        if [ ! -d "$SRC" ]; then
            /usr/bin/open "$DST"
            /bin/rm -f "$0"
            exit 1
        fi

        # 先把旧包挪开而不是直接删：复制失败时还能还原，不至于连 App 都没了。
        /bin/rm -rf "$DST.bak"
        /bin/mv "$DST" "$DST.bak" || exit 1
        if ! /bin/cp -R "$SRC" "$DST"; then
            /bin/rm -rf "$DST"
            /bin/mv "$DST.bak" "$DST"
            /usr/bin/open "$DST"
            /bin/rm -f "$0"
            exit 1
        fi
        /bin/rm -rf "$DST.bak"

        /usr/bin/xattr -dr com.apple.quarantine "$DST" 2>/dev/null
        /usr/bin/hdiutil detach "$MOUNT" -quiet 2>/dev/null
        /usr/bin/open "$DST"
        # 脚本自己收尾，避免每次更新都在临时目录留一个文件。
        /bin/rm -f "$0"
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

    /// 读取最新 Release。
    ///
    /// 首选官方 API：一次请求就同时拿到版本号与附件摘要。但它有硬限制——未认证
    /// 调用按 **出口 IP** 计每小时 60 次，共享代理（公司网络、机场出口）里别人用光
    /// 配额就会对我们返回 403，与我们的代码无关。所以配额耗尽或网络异常时退到
    /// GitHub 网页端：`releases/latest` 的跳转给出 tag，`expanded_assets` 页把
    /// 附件名、下载地址和 sha256 摘要都写在 HTML 里，同样能校验完整性，
    /// 而且网页端不占 API 配额。
    private func fetchLatestRelease() async throws -> Release {
        var apiFailure: Error?
        do {
            return try await fetchFromAPI()
        } catch {
            apiFailure = error
            Self.log("API 不可用（\(error.localizedDescription)），改用网页端")
        }
        do {
            return try await fetchFromWeb()
        } catch {
            // 两条路都断了：优先报网页端的原因（通常是真实的网络问题），
            // 但把 API 的消息一并带上，便于判断到底是配额还是网络。
            Self.log("网页端也失败：\(error.localizedDescription)")
            throw UpdateError.network(
                "\(error.localizedDescription)（接口：\(apiFailure?.localizedDescription ?? "未知")）"
            )
        }
    }

    private func fetchFromAPI() async throws -> Release {
        guard let url = URL(string: "\(Self.apiBase)/repos/\(Self.repo)/releases/latest") else {
            throw UpdateError.network("更新地址无效")
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Wattch", forHTTPHeaderField: "User-Agent")

        Self.log("请求 \(url.absoluteString)")
        let (data, response) = try await send(request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            // 403 基本都是配额耗尽，把「原因」说清楚，用户才知道这不是坏了。
            if http.statusCode == 403 {
                throw UpdateError.network(
                    "GitHub 接口拒绝了请求（403）。多半是这个网络出口的公共配额用完了，"
                    + "通常一小时内自动恢复，也可以点「查看发布页」手动下载。"
                )
            }
            if http.statusCode == 404 {
                throw UpdateError.network("找不到发布信息（404），仓库或版本可能已变更")
            }
            throw UpdateError.network("GitHub 返回 \(http.statusCode)")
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

        if (asset["digest"] as? String) == nil {
            Self.log("警告：该 Release 附件没有摘要，下载后只能校验版本与 Bundle ID")
        }
        return Release(
            version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
            notes: json["body"] as? String ?? "",
            dmgURL: downloadURL,
            dmgName: name,
            digest: (asset["digest"] as? String)
        )
    }

    /// 网页端回退：不占 API 配额，照样拿到版本号、下载地址与 sha256。
    private func fetchFromWeb() async throws -> Release {
        let latest = URL(string: "https://github.com/\(Self.repo)/releases/latest")!
        var request = URLRequest(url: latest)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        Self.log("请求（网页端）\(latest.absoluteString)")
        let (_, latestResponse) = try await send(request)
        // `releases/latest` 会 302 到 `/releases/tag/v1.9`，tag 就在最终地址里。
        guard let finalURL = latestResponse.url,
              let tag = Self.tagFromReleaseURL(finalURL)
        else { throw UpdateError.badResponse }

        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        // 附件页是独立片段，`/releases/tag/v1.9` 里也用同样的 URL 懒加载，
        // 直接请求拿到的就是完整 HTML。
        let assetsURL = URL(string: "https://github.com/\(Self.repo)/releases/expanded_assets/\(tag)")!
        var assetsRequest = URLRequest(url: assetsURL)
        assetsRequest.setValue("text/html", forHTTPHeaderField: "Accept")
        let (data, assetsResponse) = try await send(assetsRequest)
        let status = (assetsResponse as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200, let html = String(data: data, encoding: .utf8) else {
            throw UpdateError.network("附件列表读取失败（\(status)）")
        }
        guard let asset = Self.parseAsset(fromHTML: html) else {
            throw UpdateError.noAsset
        }
        if asset.digest == nil {
            Self.log("警告：网页端没读到摘要，下载后只能校验版本与 Bundle ID")
        }
        return Release(
            version: version,
            notes: "",
            dmgURL: asset.url,
            dmgName: asset.name,
            digest: asset.digest
        )
    }

    /// 从 `https://github.com/…/releases/tag/v1.9` 里取出 `v1.9`。
    public nonisolated static func tagFromReleaseURL(_ url: URL) -> String? {
        let components = url.pathComponents
        guard let index = components.firstIndex(of: "tag"),
              index + 1 < components.count
        else { return nil }
        let tag = components[index + 1]
        return tag.isEmpty ? nil : tag
    }

    /// 附件页 HTML 里每个附件一个 `<li>`，dmg 那条含下载链接、文件名和 sha256。
    /// GitHub 改版会让正则失配，此时返回 nil 走「无附件」错误，不会静默装错东西。
    public nonisolated static func parseAsset(fromHTML html: String) -> (name: String, url: URL, digest: String?)? {
        // 先按 <li> 切块，避免把源码包或其它附件混进来。
        let blocks = html.components(separatedBy: "<li")
        for block in blocks {
            guard let nameRange = block.range(of: "class=\"text-bold\">") else { continue }
            let rest = block[nameRange.upperBound...]
            guard let close = rest.range(of: "</span>") else { continue }
            let name = String(rest[..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.hasSuffix(".dmg") else { continue }

            // 下载地址：形如 /owner/repo/releases/download/v1.9/Wattch-1.9.dmg
            guard let hrefRange = block.range(of: "href=\"/"),
                  let quote = block[hrefRange.upperBound...].range(of: "\"")
            else { continue }
            let path = "/" + String(block[hrefRange.upperBound..<quote.lowerBound])
            guard let url = URL(string: "https://github.com" + path) else { continue }

            // 摘要：`clipboard-copy ... value="sha256:…"`，也可能只以纯文本出现。
            var digest: String?
            if let valueRange = block.range(of: "value=\"sha256:") {
                let tail = block[valueRange.upperBound...]
                if let end = tail.range(of: "\"") {
                    digest = "sha256:" + String(tail[..<end.lowerBound])
                }
            }
            if digest == nil, let plain = block.range(of: "sha256:") {
                let tail = block[plain.upperBound...]
                let hex = tail.prefix(while: { $0.isHexDigit })
                if hex.count == 64 { digest = "sha256:" + hex }
            }
            return (name, url, digest)
        }
        return nil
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
        throw Self.translate(lastError ?? UpdateError.network("无法连接 GitHub"))
    }

    private static func translate(_ error: Error) -> Error {
        guard let urlError = error as? URLError else { return error }
        switch urlError.code {
        case .timedOut, .cannotConnectToHost, .networkConnectionLost,
             .cannotFindHost, .secureConnectionFailed, .notConnectedToInternet:
            return UpdateError.network("无法连接 GitHub，请检查网络。")
        default:
            return UpdateError.network(urlError.localizedDescription)
        }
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
        throw Self.translate(lastError ?? UpdateError.network("下载失败"))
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
            break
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
    /// 网页端回退拿不到正文（为空），这时给一句可操作的话，别让弹窗空着。
    private func summary(of notes: String) -> String {
        let lines = notes
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("一个常驻") }
        guard !lines.isEmpty else {
            return "可以现在下载安装，也可以先查看发布页。"
        }
        return lines.prefix(5).joined(separator: "\n")
    }

    public func openReleasePage() {
        if let url = URL(string: "https://github.com/\(Self.repo)/releases/latest") {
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
