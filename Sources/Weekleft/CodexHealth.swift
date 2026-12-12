import AppKit
import Security
import UserNotifications
#if SWIFT_PACKAGE
import WeekleftCore
#endif

enum CodexHealthFailure: String, Error, Sendable {
    case missing, incompatible, account, details
    var description: String {
        switch self {
        case .missing: return "Не найден подписанный клиент Codex. Проверьте установку ChatGPT."
        case .incompatible: return "Не удалось подтвердить поддержку автосброса в этой версии Codex."
        case .account: return "Лимиты недоступны. Проверьте подключение и вход в ChatGPT."
        case .details: return "Codex не передал данные сбросов. Проверьте сроки вручную."
        }
    }
}

struct CodexInstallation {
    static func appRoot(_ path: String) -> String? {
        for name in ["ChatGPT.app", "Codex.app"] {
            if let range = path.range(of: "/" + name + "/Contents/") {
                return String(path[..<range.lowerBound]) + "/" + name
            }
        }
        return nil
    }

    // Only stat the active executable and bundle metadata on ordinary ticks.
    static func stamp(_ path: String) -> String {
        var files = [path]
        if let app = appRoot(path) {
            files += [app + "/Contents/Info.plist", app + "/Contents/Resources/codex-cli/codex-package.json"]
        }
        return files.map { file in
            var info = stat()
            guard stat(file, &info) == 0 else { return file + ":missing" }
            return "\(file):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_mode)"
        }.joined(separator: "|")
    }

    static func signedCLI(_ url: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = "anchor apple generic and identifier \"codex\" and certificate leaf[subject.OU] = \"2DC432GLL2\""
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    // Limit discovery to the installed application's bundle. Never run a PATH search
    // or an arbitrary script named codex when recovering a broken connection.
    static func locate(configured: String, roots: [String], verify: (URL) -> Bool = signedCLI) -> String? {
        let fm = FileManager.default
        if !configured.isEmpty, appRoot(configured) == nil {
            return fm.isExecutableFile(atPath: configured) ? configured : nil
        }
        var seen = Set<String>()
        for path in roots where seen.insert(path).inserted {
            let root = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let contents = root.appendingPathComponent("Contents")
            let info = contents.appendingPathComponent("Info.plist")
            guard let data = try? Data(contentsOf: info),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any],
                  dict["CFBundleIdentifier"] as? String == "com.openai.codex" else { continue }
            var tried = Set<String>()
            func valid(_ candidate: URL) -> String? {
                let url = candidate.resolvingSymlinksInPath()
                guard url.path.hasPrefix(contents.path + "/"), tried.insert(url.path).inserted,
                      fm.isExecutableFile(atPath: url.path), verify(url) else { return nil }
                return url.path
            }
            if configured.hasPrefix(contents.path + "/"), let found = valid(URL(fileURLWithPath: configured)) { return found }
            for name in ["Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex", "Resources/codex", "MacOS/codex"] {
                if let found = valid(contents.appendingPathComponent(name)) { return found }
            }
            guard let iterator = fm.enumerator(at: contents, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for case let file as URL in iterator {
                if Task.isCancelled { return nil }
                if iterator.level > 10 { iterator.skipDescendants(); continue }
                if ["codex","codex-cli"].contains(file.lastPathComponent), let found = valid(file) { return found }
            }
        }
        return nil
    }

    static func check(_ configured: String, roots: [String]) -> (String?, String?) {
        guard let path = locate(configured: configured, roots: roots) else { return (nil, nil) }
        return (path, try? CodexProvider.resetSupportVersion(cliPath: path))
    }

    static func problem(_ reading: UsageSnapshot?) -> CodexHealthFailure? {
        guard let reading, reading.issue == nil, reading.weekly != nil || reading.fiveHour != nil || reading.unlimited == true else { return .account }
        guard let balance = reading.manualResets, balance.credits.count == balance.count,
              balance.credits.allSatisfy({ $0.expiry != nil }) else { return .details }
        return nil
    }
}

@MainActor final class CodexHealth {
    private let defaults: UserDefaults
    private var lastStamp: String?
    private var lastStat = Date.distantPast
    private var retry = Date.distantPast
    private var task: Task<Void,Never>?
    private var failedReads = 0
    private var version: String?
    private var validatedPath: String?
    private(set) var issue: CodexHealthFailure?
    var onChange: ((CodexHealthFailure?, String?, Bool) -> Void)?
    init(defaults: UserDefaults) { self.defaults = defaults }

    func stop() {
        task?.cancel()
        task = nil
        lastStamp = nil
        validatedPath = nil
        lastStat = .distantPast
        issue = nil
        version = nil
        failedReads = 0
        onChange?(nil, nil, false)
    }

    func mayRedeem(_ path: String) -> Bool {
        validatedPath == path && lastStamp == CodexInstallation.stamp(path)
    }

    func inspect(_ store: AppStore, force: Bool = false, event: Bool = false) {
        guard !store.isolated, store.providers.contains(.codex), task == nil else { return }
        let now = Date()
        guard force || event || now.timeIntervalSince(lastStat) >= 24 else { return }
        lastStat = now
        let configured = store.codexPath
        let stamp = CodexInstallation.stamp(configured)
        // Routine quota observations already detect recovery from account/data errors.
        let retryInstallation = (issue == .missing || issue == .incompatible) && now >= retry
        guard force || stamp != lastStamp || retryInstallation else { return }
        let pathChanged = stamp != lastStamp
        if pathChanged { validatedPath = nil }
        let known = CodexInstallation.appRoot(configured)
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")?.path
        let roots = [known, installed, "/Applications/ChatGPT.app", "/Applications/Codex.app",
                     NSHomeDirectory() + "/Applications/ChatGPT.app", NSHomeDirectory() + "/Applications/Codex.app"].compactMap { $0 }
        onChange?(issue, version, true)
        task = Task { [weak self, weak store] in
            guard let self, let store else { return }
            defer { if !Task.isCancelled { self.task = nil } }
            let check = Task.detached(priority: .utility) { CodexInstallation.check(configured, roots: roots) }
            let (path, version) = await withTaskCancellationHandler(operation: { await check.value }, onCancel: { check.cancel() })
            guard !Task.isCancelled else { return }
            guard store.codexPath == configured, stamp == CodexInstallation.stamp(configured) else {
                self.lastStat = .distantPast
                self.onChange?(self.issue, self.version, false)
                return
            }
            self.lastStamp = stamp
            self.version = version
            guard let path else { self.finish(.missing); return }
            if path != configured, CodexInstallation.appRoot(configured) != nil || configured.isEmpty {
                store.codexPath = path
            }
            self.lastStamp = CodexInstallation.stamp(path)
            guard version != nil else { self.finish(.incompatible); return }
            self.validatedPath = path
            let reading = store.network.isOffline ? nil : try? await CodexProvider.fetch(cliPath: path)
            guard !Task.isCancelled else { return }
            self.finish(CodexInstallation.problem(reading))
            if path != configured { await store.refresh(provider: .codex) }
        }
    }

    // Reuse normal quota results to catch sign-outs or incomplete data between updates.
    func observe(_ snapshot: UsageSnapshot?) {
        guard task == nil, validatedPath != nil, let snapshot else { return }
        if let problem = CodexInstallation.problem(snapshot) {
            failedReads += 1
            if failedReads >= 2 && issue != problem { finish(problem) }
        } else {
            failedReads = 0
            if issue == .account || issue == .details { finish(nil) }
        }
    }

    private func finish(_ failure: CodexHealthFailure?) {
        if failure == .incompatible || failure == .missing { validatedPath = nil }
        if failure == nil { failedReads = 0 }
        issue = failure
        retry = Date().addingTimeInterval(failure == .missing ? 120 : 900)
        defaults.set(Date(), forKey: "island.health.checked")
        defaults.set(version, forKey: "island.health.version")
        onChange?(issue, version, false)
        let key = "island.health.problem"
        let previous = defaults.string(forKey: key)
        defaults.set(failure?.rawValue, forKey: key)
        let center = UNUserNotificationCenter.current()
        guard let failure else {
            if previous != nil { center.removeDeliveredNotifications(withIdentifiers: [key]) }
            return
        }
        guard previous != failure.rawValue else { return }
        let content = UNMutableNotificationContent()
        content.threadIdentifier = "codex-manual"
        content.title = defaults.bool(forKey: AutoResetLedger.enabledKey) ? "Codex · Автосброс под вопросом" : "Codex · Проверьте подключение"
        content.body = failure.description
        center.add(UNNotificationRequest(identifier: key, content: content, trigger: nil), withCompletionHandler: nil)
    }
}
