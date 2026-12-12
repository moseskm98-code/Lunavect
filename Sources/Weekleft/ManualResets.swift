import AppKit
import Combine
import CryptoKit
import UserNotifications
#if SWIFT_PACKAGE
import WeekleftCore
#endif

struct IslandOptions: Codable, Equatable {
    var hours = [72, 24, 6, 1]
    var evening = true
    var low = true
    var peek = true
    var privacy = false
    var swapped = false
    var showCompleted = true
    var size = 13
    var transparency = 0.0
    var delay = 0.12
}

struct ResetAlarm: Equatable {
    static let prefix = "lunavect.manual."
    static let zone = TimeZone(identifier: "Europe/Moscow")!
    let key: String
    let when: Date
    let expiry: Date
    let label: String

    static func token(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func plan(_ credits: [ManualResetBalance.Credit], options: IslandOptions,
                     snoozes: [String: Date], now: Date) -> [ResetAlarm] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var result = [ResetAlarm]()
        for credit in credits {
            guard let end = credit.expiry, end > now else { continue }
            let id = token(credit.id)
            func add(_ date: Date, _ suffix: String, _ label: String) {
                guard date > now, date < end else { return }
                result.append(ResetAlarm(key: prefix + id + "." + suffix, when: date, expiry: end, label: label))
            }
            for hours in options.hours {
                let text = hours == 72 ? "3 дня" : hours == 1 ? "1 час" : "\(hours) ч"
                add(end.addingTimeInterval(-Double(hours) * 3600), "\(hours)", "До сгорания — \(text)")
            }
            if options.evening, calendar.component(.hour, from: end) < 12 {
                add(calendar.startOfDay(for: end).addingTimeInterval(-6 * 3600), "evening", "Ручной сброс сгорит завтра утром")
            }
            if let date = snoozes[id] { add(date, "later", "Напоминание о ручном сбросе") }
        }
        return result.sorted { $0.when < $1.when }
    }

    // A partial response may omit credits or expiries. Preserve their scheduled
    // notifications until the service confirms consumption or disconnection.
    static func obsolete(_ pending: [String], planned: [ResetAlarm], balance: ManualResetBalance?, connected: Bool) -> [String] {
        let wanted = Set(planned.map(\.key))
        let known = (balance?.credits ?? []).compactMap { credit in
            credit.expiry == nil ? nil : prefix + token(credit.id) + "."
        }
        let complete = !connected || balance?.hasCompleteDetails == true
        return pending.filter { key in
            key.hasPrefix(prefix) && !wanted.contains(key) && (complete || known.contains { key.hasPrefix($0) })
        }
    }

    var request: UNNotificationRequest {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.zone
        let date = calendar.dateComponents([.timeZone,.year,.month,.day,.hour,.minute,.second], from: when)
        let content = UNMutableNotificationContent()
        content.threadIdentifier = "codex-manual"
        content.title = "Codex · " + label
        content.body = "Используйте ручной сброс до \(ResetFeed.date(expiry)) МСК. Открыть «Сбросы»."
        return UNNotificationRequest(identifier: key, content: content, trigger: UNCalendarNotificationTrigger(dateMatching: date, repeats: false))
    }
}

// Keep the logical redemption key across restarts and ambiguous network failures.
// Preferences store only hashed credit identifiers, never the redeemable IDs.
struct AutoResetLedger {
    static let enabledKey = "island.autoReset.enabled"
    let defaults: UserDefaults
    private let keys = "island.autoReset.keys"
    private let completed = "island.autoReset.completed"

    func attempt(for credit: ManualResetBalance.Credit) -> UUID {
        let token = ResetAlarm.token(credit.id)
        var pending = defaults.dictionary(forKey: keys) as? [String:String] ?? [:]
        if let value = pending[token], let existing = UUID(uuidString: value) { return existing }
        let key = UUID()
        pending[token] = key.uuidString
        defaults.set(pending, forKey: keys)
        return key
    }

    func finish(_ credit: ManualResetBalance.Credit) {
        let token = ResetAlarm.token(credit.id)
        var done = defaults.stringArray(forKey: completed) ?? []
        if !done.contains(token) { done.append(token) }
        defaults.set(Array(done.suffix(64)), forKey: completed)
        var pending = defaults.dictionary(forKey: keys) as? [String:String] ?? [:]
        pending.removeValue(forKey: token)
        defaults.set(pending, forKey: keys)
    }

    func next(in credits: [ManualResetBalance.Credit], now: Date, retries: [String:Date]) -> (credit: ManualResetBalance.Credit, when: Date)? {
        let done = Set(defaults.stringArray(forKey: completed) ?? [])
        return credits.compactMap { credit -> (credit: ManualResetBalance.Credit, when: Date)? in
            guard let end = credit.expiry, end > now,
                  !credit.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !done.contains(ResetAlarm.token(credit.id)) else { return nil }
            let start = end.addingTimeInterval(-CodexProvider.autoResetLead)
            let when = max(start, retries[credit.id] ?? .distantPast)
            return when < end ? (credit, when) : nil
        }.min { $0.when < $1.when }
    }
}

@MainActor final class ManualResetMonitor: ObservableObject {
    @Published var options: IslandOptions {
        didSet {
            defaults.set(try? JSONEncoder().encode(options), forKey: "island.options.v1")
            if oldValue.hours != options.hours || oldValue.evening != options.evening || oldValue.low != options.low {
                reconcile()
            }
        }
    }
    @Published private(set) var balance: ManualResetBalance?
    @Published private(set) var message: String?
    @Published private(set) var nextReminder: Date?
    @Published private(set) var uncertain = true
    private let health: CodexHealth
    @Published private(set) var healthIssue: CodexHealthFailure?
    @Published private(set) var healthVersion: String?
    @Published private(set) var checkingHealth = false
    func recheck() {
        if let store { health.inspect(store, force: true) }
    }
    private let defaults: UserDefaults
    private var subscribers = Set<AnyCancellable>()
    private var snoozes: [String: Date]
    private var isSyncing = false
    private var needsSync = false
    private var connected = false
    private var lastProbe = Date.distantPast
    private var lastRefresh = Date.distantPast
    private var snapshot: UsageSnapshot?
    private weak var store: AppStore?
    private weak var resets: CodexResets?
    var onUrgent: (() -> Void)?
    private var lastUrgency: String?
    private var activeIDs = Set<String>()

    private var ledger: AutoResetLedger { AutoResetLedger(defaults: defaults) }
    private var automaticTimer: Timer?
    private var automaticTask: Task<Void, Never>?
    private var retries: [String:Date] = [:]
    private var warned = Set<String>()
    @Published private(set) var automaticStatus: String?
    @Published private(set) var nextAutomaticReset: Date? {
        didSet {
            if let date = nextAutomaticReset { defaults.set(date, forKey: "island.autoReset.next") }
            else { defaults.removeObject(forKey: "island.autoReset.next") }
        }
    }
    @Published var autoApply: Bool {
        didSet {
            guard autoApply != oldValue else { return }
            defaults.set(autoApply, forKey: AutoResetLedger.enabledKey)
            automaticStatus = nil
            scheduleAutomatic()
        }
    }

    var automaticCaption: String? {
        guard autoApply else { return nil }
        if let automaticStatus { return automaticStatus }
        return nextAutomaticReset.map { "Автосброс · " + ResetFeed.date($0) + " МСК" }
    }

    private func scheduleAutomatic() {
        guard autoApply, connected, let store, !store.isolated, store.providers.contains(.codex) else {
            automaticTimer?.invalidate()
            automaticTimer = nil
            automaticTask?.cancel()
            if nextAutomaticReset != nil { nextAutomaticReset = nil }
            return
        }
        guard automaticTask == nil else { return }
        let now = Date()
        let next = ledger.next(in: balance?.credits ?? [], now: now, retries: retries)
        if nextAutomaticReset != next?.when { nextAutomaticReset = next?.when }
        if let next, next.when > now, let timer = automaticTimer,
           timer.isValid, abs(timer.fireDate.timeIntervalSince(next.when)) < 0.01 { return }
        automaticTimer?.invalidate()
        automaticTimer = nil
        guard let next else { return }
        if next.when > now {
            let timer = Timer(fire: next.when, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleAutomatic() }
            }
            RunLoop.main.add(timer, forMode: .common)
            automaticTimer = timer
            return
        }

        let credit = next.credit
        guard CodexProvider.isDue(credit, at: now) else { return }
        automaticTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.automaticTask = nil
                self.scheduleAutomatic()
            }
            guard !Task.isCancelled, self.autoApply, self.connected, store.providers.contains(.codex),
                  self.balance?.credits.contains(credit) == true else { return }
            self.automaticStatus = "Проверяю доступность сброса…"
            do {
                guard !store.network.isOffline else { throw URLError(.notConnectedToInternet) }
                self.health.inspect(store, event: true)
                while self.checkingHealth {
                    try await Task.sleep(for: .milliseconds(250))
                }
                try Task.checkCancellation()
                guard self.autoApply, self.connected, store.providers.contains(.codex),
                      self.balance?.credits.contains(credit) == true else {
                    self.automaticStatus = nil
                    return
                }
                let path = try store.clientResolver.resolve(.codex)
                guard self.health.mayRedeem(path) else { throw UsageError.invalidResponse }
                let outcome = try await CodexProvider.applyExpiringReset(cliPath: path, credit: credit,
                                                                       key: self.ledger.attempt(for: credit))
                self.ledger.finish(credit)
                self.retries[credit.id] = nil
                self.warned.remove(credit.id)
                let text: String
                switch outcome {
                case .reset: text = "Ручной сброс применён автоматически"
                case .alreadyRedeemed: text = "Сброс уже применён"
                case .nothingToReset: text = "Codex не нашёл лимитов для сброса"
                case .noCredit: text = "Сброс больше недоступен"
                }
                self.automaticStatus = text
                self.postAutomatic(text, credit: credit)
            } catch {
                if Task.isCancelled {
                    self.automaticStatus = nil
                } else {
                    let when = Date().addingTimeInterval(30)
                    let canRetry = when < (credit.expiry ?? .distantPast)
                    self.retries[credit.id] = when
                    self.automaticStatus = canRetry ? "Автосброс не подтверждён · повтор через 30 с" : "Проверьте сброс в Codex"
                    if self.warned.insert(credit.id).inserted || !canRetry {
                        self.postAutomatic(canRetry ? "Не удалось подтвердить сброс. Повторю через 30 секунд." :
                                                "Автосброс не подтверждён. Проверьте лимиты в Codex.", credit: credit)
                    }
                }
            }
            // Refresh independently of the response. A timeout can follow a successful redemption.
            if self.connected { await store.refresh(provider: .codex) }
        }
    }

    private func postAutomatic(_ text: String, credit: ManualResetBalance.Credit) {
        let content = UNMutableNotificationContent()
        content.threadIdentifier = "codex-manual"
        content.title = "Codex · Автосброс"
        content.body = text
        let identifier = "lunavect.autoReset." + ResetAlarm.token(credit.id)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        Task { try? await UNUserNotificationCenter.current().add(request) }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        health = CodexHealth(defaults: defaults)
        autoApply = defaults.bool(forKey: AutoResetLedger.enabledKey)
        options = defaults.data(forKey: "island.options.v1").flatMap { try? JSONDecoder().decode(IslandOptions.self, from: $0) } ?? IslandOptions()
        snoozes = defaults.dictionary(forKey: "island.snoozes") as? [String: Date] ?? [:]
    }

    func start(_ store: AppStore, resets: CodexResets) {
        self.store = store
        self.resets = resets
        health.onChange = { [weak self] failure, version, checking in
            guard let self else { return }
            if self.healthIssue != failure { self.healthIssue = failure }
            if self.healthVersion != version { self.healthVersion = version }
            if self.checkingHealth != checking { self.checkingHealth = checking }
        }
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .receive(on: RunLoop.main).sink { [weak self] event in
                guard let self, let store = self.store,
                      let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.openai.codex" else { return }
                self.health.inspect(store, force: self.healthIssue == .missing, event: true)
            }.store(in: &subscribers)
        store.$snapshots.map { $0.first { $0.provider == .codex } }.removeDuplicates()
            .combineLatest(store.$preferences.map { $0.providers.contains(.codex) }.removeDuplicates())
            .receive(on: RunLoop.main).sink { [weak self] value, connected in
                self?.receive(value, connected: connected)
            }.store(in: &subscribers)
        Timer.publish(every: 30, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.tick() }.store(in: &subscribers)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.tick() }.store(in: &subscribers)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: RunLoop.main).sink { [weak self] event in
                guard let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.openai.codex" else { return }
                self?.checkAfterOpening()
            }.store(in: &subscribers)
    }

    private func receive(_ value: UsageSnapshot?, connected: Bool) {
        self.connected = connected
        snapshot = connected ? value : nil
        guard connected else {
            health.stop()
            delayedCheck?.cancel()
            delayedCheck = nil
            balance = nil
            scheduleAutomatic()
            uncertain = true
            reconcile()
            return
        }
        health.observe(value)
        if let value, value.issue == nil, let fresh = value.manualResets {
            if balance != fresh { balance = fresh }
            let complete = fresh.hasCompleteDetails
            if uncertain != !complete { uncertain = !complete }
            let keys = Set(fresh.credits.map { ResetAlarm.token($0.id) })
            let now = Date()
            let kept = snoozes.filter { (!complete || keys.contains($0.key)) && $0.value > now }
            if kept != snoozes {
                snoozes = kept
                defaults.set(snoozes, forKey: "island.snoozes")
            }
            if complete && keys != activeIDs {
                message = nil
                if !keys.subtracting(activeIDs).isEmpty { automaticStatus = nil }
                activeIDs = keys
            }
            reconcile()
        } else if !uncertain { uncertain = true }
        tick()
    }

    func tick() {
        guard connected, let store else { return }
        let now = Date()
        health.inspect(store)
        scheduleAutomatic()
        if now.timeIntervalSince(lastProbe) >= 300, !store.network.isOffline {
            lastProbe = now
            Task { await store.refresh(provider: .codex) }
        }
        if now.timeIntervalSince(lastRefresh) >= 300 {
            lastRefresh = now
            reconcile()
        }
        guard !uncertain, let expiry = first?.expiry else { return }
        let left = expiry.timeIntervalSince(now)
        let stage = [1,6,24,72].first { options.hours.contains($0) && left <= Double($0) * 3600 }
        if let stage, let first {
            let key = ResetAlarm.token(first.id) + "-\(stage)"
            if key != lastUrgency {
                lastUrgency = key
                if options.peek && stage <= 6 { onUrgent?() }
            }
        }
    }

    var available: [ManualResetBalance.Credit] {
        (balance?.credits ?? []).filter { ($0.expiry ?? .distantFuture) > Date() }
    }
    var count: Int? {
        guard let balance else { return nil }
        return max(0, balance.count - (balance.credits.count - available.count))
    }
    var first: ManualResetBalance.Credit? { available.first }
    var low: Bool {
        guard let snapshot, !uncertain, !snapshot.isStale(window: snapshot.weekly),
              let remaining = snapshot.weekly?.remaining else { return false }
        return remaining < 15 && (count ?? 0) > 0
    }
    var imminent: Bool {
        guard let resets, resets.feedEnabled, !resets.stale, let event = resets.cache.feed?.scheduledReset,
              !event.banked, let due = event.scheduledFor, due > Date(),
              due.timeIntervalSinceNow < 24 * 3600, let expiry = first?.expiry else { return false }
        return due.addingTimeInterval(3600) < expiry
    }
    var advice: String {
        if uncertain { return "Проверьте доступность сброса в Codex. Данные не обновились." }
        if count == 0 { return "Доступных ручных сбросов нет." }
        if first?.expiry == nil { return "Codex пока не сообщил срок сгорания." }
        if let end = first?.expiry, end.timeIntervalSinceNow <= 21600 {
            return "Срок истекает скоро. Проверьте, стоит ли применить сброс сейчас."
        }
        if imminent { return "Можно подождать общего сброса. Запасной сгорит позже." }
        if low { return "Осталось меньше 15%. Если лимита не хватит, используйте ручной сброс." }
        return "Сохраните сброс до большой задачи или нехватки лимита."
    }

    func snooze(minutes: Int) {
        guard let credit = first, let expiry = credit.expiry else { return }
        let when = Date().addingTimeInterval(Double(minutes) * 60)
        guard when < expiry else { message = "Напоминание должно быть раньше сгорания."; return }
        snoozes[ResetAlarm.token(credit.id)] = when
        defaults.set(snoozes, forKey: "island.snoozes")
        message = "Напомнить \(ResetFeed.date(when)) МСК"
        reconcile()
    }

    private var delayedCheck: Task<Void, Never>?
    private func checkAfterOpening() {
        guard connected, (count ?? 0) > 0 else { return }
        delayedCheck?.cancel()
        delayedCheck = Task { [weak self] in
            for _ in 0..<3 {
                do { try await Task.sleep(for: .seconds(35)) } catch { return }
                guard let self, self.connected, (self.count ?? 0) > 0 else { return }
                await self.store?.refresh(provider: .codex)
            }
        }
    }

    func openCodex() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init(), completionHandler: nil)
            checkAfterOpening()
        } else { NSWorkspace.shared.open(URL(string: "https://chatgpt.com/codex/settings/usage")!) }
    }

    // Only one reconciliation can touch Notification Center at a time.
    private func reconcile() {
        needsSync = true
        guard !isSyncing else { return }
        isSyncing = true
        Task {
            defer { isSyncing = false }
            while needsSync {
                needsSync = false
                await syncNotifications()
            }
        }
    }

    private func syncNotifications() async {
        guard !connected || balance != nil else { return }
        let center = UNUserNotificationCenter.current()
        let now = Date()
        let planned = Array(ResetAlarm.plan(available, options: options, snoozes: snoozes, now: now).prefix(55))
        let existing = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(ResetAlarm.prefix) }
        guard !needsSync else { return }
        let obsolete = ResetAlarm.obsolete(existing.map(\.identifier), planned: planned, balance: balance, connected: connected)
        if !obsolete.isEmpty { center.removePendingNotificationRequests(withIdentifiers: obsolete) }
        let delivered = await center.deliveredNotifications().map(\.request.identifier)
        let active = available.map { ResetAlarm.prefix + ResetAlarm.token($0.id) + "." }
        let gone = delivered.filter { key in key.hasPrefix(ResetAlarm.prefix) && !active.contains(where: { key.hasPrefix($0) }) }
        if !gone.isEmpty && (!connected || balance?.hasCompleteDetails == true) {
            center.removeDeliveredNotifications(withIdentifiers: gone)
        }
        guard !needsSync else { return }
        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined && connected && !planned.isEmpty {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            status = await center.notificationSettings().authorizationStatus
        }
        guard status == .authorized || status == .provisional else {
            message = "Разрешите уведомления Lunavect в настройках macOS."
            return
        }
        for alarm in planned {
            guard !needsSync else { return }
            if let old = existing.first(where: { $0.identifier == alarm.key }),
               let date = (old.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate(), abs(date.timeIntervalSince(alarm.when)) < 1 { continue }
            do { try await center.add(alarm.request) }
            catch { message = "Не удалось назначить напоминание." }
        }
        if low && options.low, let credit = first {
            let key = ResetAlarm.prefix + ResetAlarm.token(credit.id) + ".low." + String(Int(snapshot?.weekly?.resetsAt?.timeIntervalSince1970 ?? 0))
            if defaults.string(forKey: "island.low.sent") != key {
                let content = UNMutableNotificationContent()
                content.title = "Codex · Осталось меньше 15% недели"
                content.body = advice
                content.threadIdentifier = "codex-manual"
                do {
                    try await center.add(UNNotificationRequest(identifier: key, content: content, trigger: nil))
                    defaults.set(key, forKey: "island.low.sent")
                } catch { message = "Не удалось отправить уведомление." }
            }
        }
        let pending = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(ResetAlarm.prefix) }
        let dates = pending.compactMap { ($0.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() }.sorted()
        guard !needsSync else { return }
        if nextReminder != dates.first { nextReminder = dates.first }
        if defaults.array(forKey: "island.scheduledDates") as? [Date] != dates {
            defaults.set(dates, forKey: "island.scheduledDates")
        }
    }
}
