import AppKit
import SwiftUI
import UserNotifications
#if SWIFT_PACKAGE
import WeekleftCore
#endif

struct ResetPost: Codable, Identifiable {
    struct Source: Codable { let url: String? }
    let id: String
    let resetType: String
    let announcedAt: Date
    let scheduledFor: Date?
    let text: String
    let source: Source?
    var banked: Bool { resetType == "banked" }
    var link: URL? { ResetFeed.link(source?.url) }
}

struct ResetFeed: Codable {
    struct Watch: Codable {
        let level: String
        let resetChancePercent: Int?
        let forecastWindow: String
        let observedAt: Date
        let expiresAt: Date
        let text: String
        let source: ResetPost.Source?
    }
    struct Stats: Codable { let total: Int; let avgIntervalDays: Double? }
    let latestReset: ResetPost?
    let scheduledReset: ResetPost?
    let activeWatch: Watch?
    let stats: Stats

    static func link(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), url.scheme == "https",
              let host = url.host, ["x.com", "twitter.com", "codex-resets.com"].contains(host),
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        return url
    }
    private static let displayFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "ru_RU")
        format.timeZone = TimeZone(identifier: "Europe/Moscow")
        format.dateFormat = "d MMM, HH:mm"
        return format
    }()
    static func date(_ date: Date) -> String { displayFormat.string(from: date) }
}

struct ResetNotice: Equatable {
    enum Kind { case watch, scheduled, announced, confirmed, banked }
    let kind: Kind
    let key: String
    let title: String
    let detail: String
    let hint: String
    let post: String
    let url: URL?
    var summaryUntil: Date? = nil

    func forSummary(at now: Date) -> Self? {
        if let summaryUntil, now >= summaryUntil { return nil }
        return self
    }

    var color: NSColor {
        switch kind {
        case .watch: return .systemYellow
        case .confirmed: return .systemGreen
        default: return .systemOrange
        }
    }

    static func make(feed: ResetFeed, confirmedID: String?, now: Date) -> Self? {
        if let plan = feed.scheduledReset,
           feed.latestReset.map({ $0.announcedAt < plan.announcedAt }) ?? true {
            var detail = "Точное время пока неизвестно"
            var hint = plan.banked ? "Проверьте доступность в Codex" : "Проверим ваш лимит после сброса"
            if let date = plan.scheduledFor {
                let seconds = date.timeIntervalSince(now)
                if seconds > 0 {
                    detail = "До \(ResetFeed.date(date)) МСК"
                    let minutes = Int(ceil(seconds / 60))
                    let days = minutes >= 1440 ? "\(minutes / 1440) д " : ""
                    hint = "До срока \(days)\(minutes / 60 % 24) ч \(minutes % 60) мин"
                } else {
                    detail = "Ждём подтверждения сброса"
                    hint = "Заявленный срок — \(ResetFeed.date(date)) МСК"
                }
            }
            return Self(kind: .scheduled, key: "plan-" + plan.id,
                        title: plan.banked ? "Анонсирован запасной сброс" : "Объявлен общий сброс",
                        detail: detail, hint: hint, post: plan.text, url: plan.link)
        }
        if let watch = feed.activeWatch, watch.expiresAt > now,
           feed.latestReset.map({ $0.announcedAt < watch.observedAt }) ?? true {
            let chance = watch.resetChancePercent.map { " · \($0)%" } ?? ""
            return Self(kind: .watch, key: "watch-\(watch.observedAt.timeIntervalSince1970)",
                        title: "Прогноз Codex Resets" + chance,
                        detail: "Возможен внеплановый сброс",
                        hint: "Прогноз до \(ResetFeed.date(watch.expiresAt)) МСК",
                        post: watch.forecastWindow + " — " + watch.text, url: ResetFeed.link(watch.source?.url))
        }
        guard let last = feed.latestReset, (0..<86400).contains(now.timeIntervalSince(last.announcedAt)) else { return nil }
        let verified = !last.banked && confirmedID == last.id
        return Self(kind: last.banked ? .banked : verified ? .confirmed : .announced,
                    key: (verified ? "verified-" : "post-") + last.id,
                    title: last.banked ? "Объявлен запасной сброс" : verified ? "Недельный лимит пополнен" : "Общий сброс состоялся",
                    detail: ResetFeed.date(last.announcedAt) + " МСК",
                    hint: last.banked ? "Проверьте бонус в разделе «Использование» Codex" :
                        verified ? "Подтверждено данными вашего Codex" : "Пополнение вашего лимита пока не подтверждено",
                    post: last.text, url: last.link,
                    summaryUntil: verified ? last.announcedAt.addingTimeInterval(30 * 60) : nil)
    }
}

struct ResetReading: Codable {
    let time: Date
    let remaining: Double
    let due: Date?
    init?(_ snapshot: UsageSnapshot?, now: Date) {
        guard let snapshot, snapshot.provider == .codex, let weekly = snapshot.weekly,
              let fetched = snapshot.fetchedAt, !snapshot.isStale(window: weekly, now: now) else { return nil }
        time = fetched
        remaining = weekly.remaining
        due = weekly.resetsAt
    }
    func confirms(_ post: ResetPost, previous: Self?) -> Bool {
        guard !post.banked, let previous, time >= post.announcedAt, previous.time < time,
              previous.time <= post.announcedAt, time.timeIntervalSince(previous.time) < 86400,
              previous.due.map({ $0 > time }) ?? true else { return false }
        return remaining > previous.remaining
    }
}

enum ResetAPI {
    struct Envelope<Value: Decodable>: Decodable {
        struct Meta: Decodable { let generatedAt: Date }
        let data: Value
        let meta: Meta
    }
    struct RateLimit: Error { let seconds: Double }
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { input in
            let raw = try input.singleValueContainer().decode(String.self)
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
            if let date = format.date(from: raw) ?? ISO8601DateFormatter().date(from: raw) { return date }
            throw URLError(.cannotParseResponse)
        }
        return try decoder.decode(type, from: data)
    }
    static func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> Envelope<T> {
        let url = URL(string: "https://codex-resets.com/api/v1/" + path)!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (bytes, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 429 {
            throw RateLimit(seconds: Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 300)
        }
        guard http.statusCode == 200, bytes.count < 512_000 else { throw URLError(.badServerResponse) }
        return try decode(Envelope<T>.self, bytes)
    }

    // Only the public post goes to the translator. No account data or personal quotas.
    static func translate(_ text: String) async throws -> String {
        do { return try await googleTranslation(text) }
        catch {
            try Task.checkCancellation()
            return try await fallbackTranslation(text)
        }
    }

    private static func fallbackTranslation(_ text: String) async throws -> String {
        struct Reply: Decodable {
            struct Body: Decodable { let translatedText: String }
            let responseData: Body
            let responseStatus: Int
        }
        // MyMemory accepts up to 500 UTF-8 bytes per segment.
        var parts = [String]()
        var segment = ""
        for word in text.prefix(4000).split(whereSeparator: { $0.isWhitespace }) {
            if segment.utf8.count + word.utf8.count + 1 > 490 {
                guard !segment.isEmpty else { throw URLError(.dataLengthExceedsMaximum) }
                parts.append(segment)
                segment = ""
            }
            if !segment.isEmpty { segment += " " }
            segment += word
        }
        if !segment.isEmpty { parts.append(segment) }
        var result = [String]()
        for part in parts {
            try Task.checkCancellation()
            var url = URLComponents(string: "https://api.mymemory.translated.net/get")!
            url.queryItems = [URLQueryItem(name: "q", value: part), URLQueryItem(name: "langpair", value: "en|ru")]
            let (bytes, response) = try await session.data(from: url.url!)
            guard (response as? HTTPURLResponse)?.statusCode == 200, bytes.count < 512_000 else { throw URLError(.badServerResponse) }
            let reply = try JSONDecoder().decode(Reply.self, from: bytes)
            guard reply.responseStatus == 200, !reply.responseData.translatedText.isEmpty else { throw URLError(.cannotParseResponse) }
            result.append(reply.responseData.translatedText)
        }
        return result.joined(separator: " ")
    }

    private static func googleTranslation(_ text: String) async throws -> String {
        var url = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        url.queryItems = [URLQueryItem(name: "client", value: "gtx"), URLQueryItem(name: "sl", value: "en"),
                          URLQueryItem(name: "tl", value: "ru"), URLQueryItem(name: "dt", value: "t"),
                          URLQueryItem(name: "q", value: String(text.prefix(3000)))]
        let (bytes, response) = try await session.data(from: url.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200, bytes.count < 512_000,
              let parts = try JSONSerialization.jsonObject(with: bytes) as? [Any],
              let lines = parts.first as? [[Any]] else { throw URLError(.cannotParseResponse) }
        let result = lines.compactMap { $0.first as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw URLError(.cannotParseResponse) }
        return result
    }
}

@MainActor final class CodexResets: ObservableObject {
    struct Cache: Codable {
        var feed: ResetFeed?
        var date: Date?
        var history: [ResetPost] = []
        var translations: [String:String] = [:]
        var announced: [String] = []
        var previous: ResetReading?
        var baseline: ResetReading?
        var lastID: String?
        var verifiedID: String?
    }
    static let feedKey = "codexResets.feedEnabled"
    static let notificationKey = "codexResets.notifications"
    private var providerEnabled = false
    @Published var feedEnabled: Bool {
        didSet {
            guard oldValue != feedEnabled else { return }
            defaults.set(feedEnabled, forKey: Self.feedKey)
            update(snapshot: snapshot, enabled: providerEnabled, offline: offline, now: Date())
            resize?()
        }
    }
    static let cacheKey = "codexResets.cache.v1"
    // Retain full details for the Resets tab after the brief confirmation ends.
    @Published private(set) var notice: ResetNotice?
    @Published private(set) var summaryNotice: ResetNotice?
    private var summaryTimer: Timer?
    @Published private(set) var cache: Cache
    @Published private(set) var stale = false
    @Published private(set) var loading = false
    @Published private(set) var denied = false
    @Published var expanded = false { didSet { resize?() } }
    var resize: (() -> Void)?
    var refreshAccount: (() -> Void)?
    private let defaults: UserDefaults
    private var nextPoll = Date.distantPast
    private var retryAfter = Date.distantPast
    private var lastProbe = Date.distantPast
    private var task: Task<Void,Never>?
    private var enabled = false
    private var offline = false
    private var snapshot: UsageSnapshot?
    private var sending = Set<String>()
    private var translationTask: Task<Void,Never>?
    private var historyTask: Task<Void,Never>?
    private var historyDate = Date.distantPast
    private var translateAfter = Date.distantPast
    private var alerts: Bool { defaults.object(forKey: Self.notificationKey) as? Bool ?? true }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        feedEnabled = defaults.bool(forKey: Self.feedKey)
        cache = defaults.data(forKey: Self.cacheKey).flatMap { try? JSONDecoder().decode(Cache.self, from: $0) } ?? Cache()
    }
    private func persist() { defaults.set(try? JSONEncoder().encode(cache), forKey: Self.cacheKey) }

    func update(snapshot: UsageSnapshot?, enabled: Bool, offline: Bool, now: Date) {
        self.snapshot = snapshot
        self.offline = offline
        providerEnabled = enabled
        guard enabled, feedEnabled else { if self.enabled { stop() }; return }
        if !self.enabled {
            self.enabled = true
            Task { await checkNotifications() }
        }
        evaluate(now)
        poll(now: now)
    }

    func stop() {
        enabled = false
        expanded = false
        task?.cancel()
        task = nil
        historyTask?.cancel()
        historyTask = nil
        translationTask?.cancel()
        translationTask = nil
        notice = nil
        updateSummary(at: Date())
        nextPoll = .distantPast
        loading = false
    }

    func poll(now: Date = Date(), manual: Bool = false) {
        guard enabled, !offline, task == nil, now >= retryAfter, manual || now >= nextPoll else { return }
        nextPoll = now.addingTimeInterval(300)
        loading = true
        task = Task {
            defer { if !Task.isCancelled { task = nil; loading = false } }
            do {
                let result = try await ResetAPI.get("status", as: ResetFeed.self)
                try Task.checkCancellation()
                guard result.meta.generatedAt >= (cache.date ?? .distantPast) else { throw URLError(.badServerResponse) }
                let changed = cache.feed?.latestReset?.id != result.data.latestReset?.id
                cache.feed = result.data
                cache.date = result.meta.generatedAt
                stale = abs(result.meta.generatedAt.timeIntervalSinceNow) > 900
                persist()
                evaluate(Date())
                if changed || cache.history.isEmpty || expanded || cache.history.first?.id != cache.lastID { loadHistory() }
                if denied { await checkNotifications() }
                resize?()
            } catch {
                guard !Task.isCancelled else { return }
                if let limit = error as? ResetAPI.RateLimit {
                    retryAfter = Date().addingTimeInterval(max(300, limit.seconds))
                }
                stale = true
                resize?()
            }
        }
    }

    private func updateSummary(at now: Date) {
        let next = notice?.forSummary(at: now)
        guard summaryNotice != next else { return }
        summaryTimer?.invalidate()
        summaryTimer = nil
        summaryNotice = next
        if let deadline = next?.summaryUntil {
            let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateSummary(at: Date()) }
            }
            RunLoop.main.add(timer, forMode: .common)
            summaryTimer = timer
        }
        resize?()
    }

    private func evaluate(_ now: Date) {
        guard let feed = cache.feed, let date = cache.date else { return }
        let reading = ResetReading(snapshot, now: now)
        if let post = feed.latestReset, post.id != cache.lastID {
            cache.lastID = post.id
            if let prior = cache.previous, prior.time <= post.announcedAt {
                // The account can replenish before the public confirmation arrives.
                let alreadyRose = cache.baseline.map {
                    $0.remaining < prior.remaining && post.announcedAt.timeIntervalSince(prior.time) < 3600
                        && post.announcedAt.timeIntervalSince($0.time) < 7200
                } ?? false
                if !alreadyRose { cache.baseline = prior }
            }
            cache.verifiedID = nil
            lastProbe = .distantPast
            persist()
        }
        if let reading, reading.time != cache.previous?.time {
            if let prior = cache.previous, reading.remaining > prior.remaining,
               now.timeIntervalSince(feed.latestReset?.announcedAt ?? .distantPast) >= 86400 {
                cache.baseline = prior
            }
            cache.previous = reading
            persist()
        }
        if let post = feed.latestReset, let reading, cache.verifiedID != post.id,
           reading.confirms(post, previous: cache.baseline) {
            cache.verifiedID = post.id
            persist()
        }
        let expired = abs(now.timeIntervalSince(date)) > 900
        if expired && !stale { stale = true }
        let state = expired ? nil : ResetNotice.make(feed: feed, confirmedID: cache.verifiedID, now: now)
        if notice != state { notice = state }
        updateSummary(at: now)
        guard !offline, !stale else { return }
        translatePosts()
        guard let state else { return }
        let overdue = feed.scheduledReset?.scheduledFor.map { (0..<3600).contains(now.timeIntervalSince($0)) } ?? false
        let recent = feed.latestReset.map { now.timeIntervalSince($0.announcedAt) < 3600 } ?? false
        if ((state.kind == .announced && recent) || (state.kind == .scheduled && overdue && feed.scheduledReset?.banked == false)),
           now.timeIntervalSince(lastProbe) >= 300 {
            lastProbe = now
            refreshAccount?()
        }
        if let summaryNotice, summaryNotice.kind != .watch { notify(summaryNotice) }
    }

    func loadHistory() {
        guard enabled, !offline, historyTask == nil, Date() >= retryAfter, Date().timeIntervalSince(historyDate) >= 300 else { return }
        historyTask = Task {
            defer { if !Task.isCancelled { historyTask = nil } }
            do {
                let result = try await ResetAPI.get("resets?limit=5", as: [ResetPost].self)
                try Task.checkCancellation()
                cache.history = Array(result.data.prefix(5))
                historyDate = Date()
                persist()
                translatePosts()
                resize?()
            } catch {
                if let limit = error as? ResetAPI.RateLimit { historyDate = Date().addingTimeInterval(max(0, limit.seconds - 300)) }
            }
        }
    }

    private func translatePosts() {
        guard translationTask == nil, enabled, !offline, Date() >= translateAfter else { return }
        var posts = cache.history.map(\.text)
        if let post = notice?.post { posts.insert(post, at: 0) }
        let missing = posts.filter { !$0.isEmpty && cache.translations[$0] == nil }
        guard !missing.isEmpty else { return }
        translationTask = Task {
            defer {
                if !Task.isCancelled {
                    translationTask = nil
                    translatePosts()
                }
            }
            for post in missing where cache.translations[post] == nil {
                guard !Task.isCancelled else { return }
                guard let text = try? await ResetAPI.translate(post) else {
                    translateAfter = Date().addingTimeInterval(300)
                    continue
                }
                guard !Task.isCancelled else { return }
                cache.translations[post] = text
                let active = cache.history.map(\.text) + [notice?.post ?? ""]
                cache.translations = cache.translations.filter { active.contains($0.key) }
                persist()
                resize?()
            }
        }
    }

    func checkNotifications() async {
        guard enabled, alerts else { return }
        let center = UNUserNotificationCenter.current()
        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            status = await center.notificationSettings().authorizationStatus
        }
        denied = status == .denied
        resize?()
        if let summaryNotice, summaryNotice.kind != .watch, !stale { notify(summaryNotice) }
    }
    private func notify(_ state: ResetNotice) {
        guard enabled, alerts, !denied, !cache.announced.contains(state.key), sending.insert(state.key).inserted else { return }
        Task {
            defer { sending.remove(state.key) }
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional, enabled, alerts, summaryNotice?.key == state.key else { return }
            let content = UNMutableNotificationContent()
            content.title = "Codex · " + state.title
            content.body = state.detail + ". " + state.hint
            content.threadIdentifier = "codex-resets"
            let request = UNNotificationRequest(identifier: "codex-resets-" + state.key, content: content, trigger: nil)
            do {
                try await center.add(request)
                cache.announced = Array((cache.announced + [state.key]).suffix(40))
                persist()
            } catch { denied = true }
        }
    }
}

struct CodexResetCard: View {
    @ObservedObject var resets: CodexResets
    @Environment(\.colorScheme) var scheme
    @AppStorage(CodexResets.notificationKey) var alerts = true
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle("Анонсы codex-resets.com и перевод", isOn: $resets.feedEnabled)
                .help("Текст публичных анонсов переводится через Google или MyMemory.")
            if resets.feedEnabled { feedContent }
        }
    }

    private var feedContent: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let notice = resets.summaryNotice {
                Button(action: toggle) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Circle().fill(Color(nsColor: notice.color)).frame(width: 7, height: 7)
                            Text(notice.title).font(.system(size: 12, weight: .semibold))
                            Spacer()
                            Image(systemName: resets.expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .medium))
                        }
                        Text(notice.detail).font(.system(size: 16, weight: .semibold))
                        Text(notice.hint).font(.system(size: 12)).foregroundStyle(.secondary)
                    }.padding(11).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: notice.color).opacity(scheme == .dark ? 0.13 : 0.11),
                                    in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            HStack {
                Link("Codex Resets", destination: URL(string: "https://codex-resets.com/")!)
                Spacer()
                if resets.loading { ProgressView().controlSize(.mini) }
                Button(resets.expanded ? "Свернуть" : "Анонс и история", action: toggle).buttonStyle(.link)
            }.font(.system(size: 12))
            if resets.stale {
                Text(resets.cache.date.map { "Нет свежих данных · \(ResetFeed.date($0)) МСК" } ?? "Codex Resets временно недоступен")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if resets.expanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let notice = resets.summaryNotice {
                            postText(notice.post, url: notice.url)
                            Divider()
                        }
                        Text("Последние сбросы · МСК").font(.system(size: 13, weight: .semibold))
                        if let stats = resets.cache.feed?.stats {
                            Text("Всего \(stats.total)" + (stats.avgIntervalDays.map {
                                "  ·  Средний интервал " + $0.formatted(.number.locale(Locale(identifier: "ru_RU")).precision(.fractionLength(1))) + " дн."
                            } ?? "")).foregroundStyle(.secondary)
                        }
                        if resets.cache.history.isEmpty {
                            Text("История пока недоступна").foregroundStyle(.secondary)
                        }
                        ForEach(resets.cache.history) { event in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(event.banked ? "Запасной" : "Автоматический").fontWeight(.medium)
                                    Spacer()
                                    Text(ResetFeed.date(event.announcedAt)).foregroundStyle(.secondary)
                                }
                                postText(event.text, url: event.link)
                            }
                            Divider()
                        }
                        if let date = resets.cache.date {
                            Text("Данные на \(ResetFeed.date(date)) МСК").foregroundStyle(.secondary)
                        }
                    }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 7)
                }.frame(height: 182)
                Toggle("Уведомления о сбросах", isOn: $alerts)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 12))
                    .onChange(of: alerts) { _, value in
                        if value { Task { await resets.checkNotifications() } }
                        resets.resize?()
                    }
                if alerts && resets.denied {
                    Button("Разрешить баннеры в настройках macOS") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.weekleft.app") {
                            NSWorkspace.shared.open(url)
                        }
                    }.buttonStyle(.link).font(.system(size: 11))
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func toggle() {
        resets.expanded.toggle()
        if resets.expanded {
            resets.loadHistory()
            Task { await resets.checkNotifications() }
        }
    }

    @ViewBuilder private func postText(_ text: String, url: URL?) -> some View {
        if !text.isEmpty {
            Text(verbatim: resets.cache.translations[text] ?? text)
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        if let url { Link("Первоисточник ↗", destination: url).font(.system(size: 11)) }
    }
}
