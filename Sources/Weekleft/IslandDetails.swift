import SwiftUI
#if SWIFT_PACKAGE
import WeekleftCore
#endif

enum IslandPalette {
    static let blue = Color(red: 0.54, green: 0.81, blue: 1)
    static let muted = Color.white.opacity(0.7)
}

enum IslandPage: String { case summary, jobs, credits, options }

struct IslandSignal: Equatable {
    let title: String
    let color: NSColor
    var symbol: String = "arrow.clockwise"

    @MainActor static func make(manual: ManualResetMonitor, resets: CodexResets, now: Date) -> Self? {
        if manual.autoApply, manual.healthIssue != nil {
            return Self(title: "Проверьте автосброс Codex", color: .systemOrange, symbol: "exclamationmark.triangle")
        }
        let expiry = manual.first?.expiry
        let left = expiry?.timeIntervalSince(now) ?? .infinity
        if let expiry, left <= 86400 {
            return Self(title: "Ручной сброс сгорит через " + interval(expiry, now: now),
                        color: left <= 21600 ? .systemRed : .systemOrange, symbol: "hourglass")
        }
        if manual.low && manual.options.low && !manual.imminent {
            return Self(title: "Осталось меньше 15% · есть ручной сброс", color: .systemOrange, symbol: "gift")
        }
        if let event = resets.summaryNotice, !resets.stale {
            if event.kind == .scheduled, let date = resets.cache.feed?.scheduledReset?.scheduledFor {
                if date <= now { return Self(title: "Ждём подтверждения сброса", color: event.color, symbol: "clock") }
                let name = resets.cache.feed?.scheduledReset?.banked == true ? "Запасной сброс" : "Общий сброс"
                return Self(title: name + " до " + ResetFeed.date(date) + " МСК", color: event.color)
            }
            return Self(title: event.title, color: event.color, symbol: event.kind == .confirmed ? "checkmark.circle" : event.kind == .watch ? "sparkles" : "arrow.clockwise")
        }
        if let expiry, left <= 3 * 86400 {
            return Self(title: "Ручной сброс до " + ResetFeed.date(expiry) + " МСК", color: .systemYellow, symbol: "hourglass")
        }
        return nil
    }

    static func interval(_ date: Date, now: Date) -> String {
        let mins = max(1, Int(ceil(date.timeIntervalSince(now) / 60)))
        if mins >= 1440 { return "\(mins / 1440) д \(mins % 1440 / 60) ч" }
        if mins >= 60 { return "\(mins / 60) ч \(mins % 60) мин" }
        return "\(mins) мин"
    }
}

struct IslandCredits: View {
    @ObservedObject var manual: ManualResetMonitor
    @ObservedObject var resets: CodexResets
    let limits: [IslandLimit]
    let now: Date
    let forecast: IslandForecast?
    let forecastProvider: ProviderID?
    let options: () -> Void
    let close: () -> Void
    @State private var choosing = false
    @State private var history = false
    @State private var allCredits = false

    private var accent: Color {
        guard let expiry = manual.first?.expiry else { return .secondary }
        let left = expiry.timeIntervalSince(now)
        if left <= 21600 { return .red }
        if left <= 86400 { return .orange }
        if left <= 259200 { return .yellow }
        return IslandPalette.blue
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(limits) { item in
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Text(item.provider.title).fontWeight(.semibold)
                        Text("Неделя " + item.week).foregroundStyle(IslandPalette.blue)
                        if item.fiveHour != "—" { Text("5 ч " + item.fiveHour) }
                        Spacer(minLength: 0)
                        if let reset = item.date { Text("Сброс " + reset).foregroundStyle(IslandPalette.muted) }
                    }.lineLimit(1).minimumScaleFactor(0.82).monospacedDigit()
                    if let remaining = item.remaining {
                        GeometryReader { proxy in
                            Capsule().fill(.white.opacity(0.15)).overlay(alignment: .leading) {
                                Capsule().fill(remaining < 15 ? Color.orange : IslandPalette.blue)
                                    .frame(width: proxy.size.width * min(1, max(0, remaining / 100)))
                            }
                        }.frame(height: 5)
                        if item.provider == forecastProvider, let forecast {
                            Text(forecast.detail).foregroundStyle(IslandPalette.muted)
                                .lineLimit(1).minimumScaleFactor(0.85)
                                .help("Оценка по расходу активных чатов за последние 15 минут.")
                        }
                    }
                }.padding(.horizontal, 4)
            }
            if limits.contains(where: { $0.provider == .codex }) {
                manualCard
                if resets.feedEnabled {
                    Button {
                        history.toggle()
                        if history { resets.loadHistory() }
                    } label: {
                        HStack(spacing: 9) {
                            let notice = resets.stale ? nil : resets.notice
                            let tint = notice.map { Color(nsColor: $0.color) } ?? IslandPalette.muted
                            Image(systemName: "clock.arrow.circlepath").foregroundStyle(tint)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(notice?.title ?? "История сбросов").fontWeight(.medium).foregroundStyle(tint)
                                Text(resets.stale ? "Данные Codex Resets устарели" : notice?.detail ?? "Codex Resets")
                                    .foregroundStyle(IslandPalette.muted)
                            }
                            Spacer()
                            Image(systemName: history ? "chevron.up" : "chevron.down").font(.caption)
                        }.padding(.horizontal, 5).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Анонс и история сбросов")
                    if history { historyContent }
                }
                Divider()
                Button(action: options) {
                    HStack {
                        Image(systemName: "bell")
                        Text(manual.nextReminder.map { "Напоминание · " + ResetFeed.date($0) + " МСК" } ?? "Настроить напоминания")
                        Spacer()
                        Image(systemName: "chevron.right")
                    }.padding(.horizontal, 5).foregroundStyle(IslandPalette.muted).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.font(.system(size: CGFloat(manual.options.size - 1)))
            .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 6)
    }

    private var manualCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("Ручные сбросы", systemImage: "gift").fontWeight(.semibold)
                Spacer()
                Text(manual.count.map { "Доступно \($0)" } ?? "Нет данных")
                    .font(.system(size: 11, weight: .medium)).padding(.horizontal, 8).padding(.vertical, 3)
                    .background(accent.opacity(0.12), in: Capsule())
            }.foregroundStyle(accent)
            if let expiry = manual.first?.expiry {
                HStack {
                    Text("Сгорит " + ResetFeed.date(expiry) + " МСК").lineLimit(1).minimumScaleFactor(0.85).font(.system(size: CGFloat(manual.options.size + 2), weight: .semibold))
                    Spacer()
                    Text(IslandSignal.interval(expiry, now: now)).foregroundStyle(accent)
                }
            }
            if manual.available.count > 1 {
                DisclosureGroup("Другие сбросы", isExpanded: $allCredits) {
                    ForEach(Array(manual.available.dropFirst())) { item in
                        Text(item.expiry.map { ResetFeed.date($0) + " МСК" } ?? "Срок неизвестен")
                    }
                }
            }
            if (manual.count ?? 0) > manual.available.count {
                Text("Codex передал только часть сроков.").foregroundStyle(IslandPalette.muted)
            }
            if let issue = manual.healthIssue {
                Button(action: options) {
                    Label(issue.description, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }.buttonStyle(.plain)
            } else if let caption = manual.automaticCaption {
                Button(action: options) {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.clock")
                        Text(caption).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption)
                    }.foregroundStyle(IslandPalette.blue).contentShape(Rectangle())
                }.buttonStyle(.plain)
            } else {
                Text(manual.advice).fixedSize(horizontal: false, vertical: true).foregroundStyle(IslandPalette.muted)
            }
            if (manual.count ?? 0) > 0 {
                HStack {
                    Button { close(); manual.openCodex() } label: {
                        Text("Открыть Codex ↗").fontWeight(.medium).foregroundStyle(.black)
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(accent, in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain)
                    if manual.first?.expiry != nil {
                        Button { choosing.toggle() } label: {
                            Text("Напомнить позже").foregroundStyle(.white)
                                .frame(maxWidth: .infinity).padding(.vertical, 8)
                                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain)
                    }
                }.controlSize(.regular)
                if choosing, let end = manual.first?.expiry {
                    let choices = [10, 30, 60, 240, 1440].filter { Double($0 * 60) < end.timeIntervalSince(now) }
                    if choices.isEmpty { Text("До сгорания меньше 10 минут.") }
                    HStack {
                        ForEach(choices, id: \.self) { minutes in
                            Button(minutes < 60 ? "\(minutes) мин" : "\(minutes / 60) ч") {
                                manual.snooze(minutes: minutes)
                                choosing = false
                            }.buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                }
            }
            if let message = manual.message { Text(message).foregroundStyle(accent) }
        }.padding(11).background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 13))
    }

    private var historyContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice = resets.notice {
                Text(notice.hint).foregroundStyle(IslandPalette.muted)
                post(notice.post, url: notice.url)
            }
            if let stats = resets.cache.feed?.stats {
                Text("Всего \(stats.total)" + (stats.avgIntervalDays.map { " · Средний интервал " + String(format: "%.1f", $0) + " дн." } ?? ""))
                    .foregroundStyle(IslandPalette.muted)
            }
            ForEach(resets.cache.history.filter { $0.text != resets.notice?.post }) { event in
                Divider()
                Text((event.banked ? "Запасной" : "Автоматический") + " · " + ResetFeed.date(event.announcedAt) + " МСК").fontWeight(.medium)
                post(event.text, url: event.link)
            }
            Link("Codex Resets ↗", destination: URL(string: "https://codex-resets.com/")!)
        }
    }

    @ViewBuilder private func post(_ text: String, url: URL?) -> some View {
        Text(verbatim: resets.cache.translations[text] ?? text).fixedSize(horizontal: false, vertical: true)
        if let url { Link("Первоисточник ↗", destination: url) }
    }
}

struct IslandOptionsView: View {
    @ObservedObject var resets: CodexResets
    @ObservedObject var manual: ManualResetMonitor
    @AppStorage(CodexResets.notificationKey) var announcements = true

    private func setting(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
        }.tint(IslandPalette.blue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 5) {
                setting("Автосброс за 10 минут до сгорания", isOn: $manual.autoApply)
                    .fontWeight(.semibold)
                Text(manual.automaticCaption ?? (manual.autoApply ? "Ожидаю сброс с известным сроком" :
                    "При включении сервис применит сброс без запроса."))
                    .foregroundStyle(manual.autoApply ? IslandPalette.blue : IslandPalette.muted)
                HStack(spacing: 5) {
                    Image(systemName: manual.healthIssue == nil ? "checkmark.shield" : "exclamationmark.triangle")
                    Text(manual.checkingHealth ? "Проверяю Codex…" : manual.healthIssue?.description ??
                         manual.healthVersion.map { "Codex " + $0 + " · проверка пройдена" } ?? "Ожидаю данные Codex")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Проверить") { manual.recheck() }.buttonStyle(.plain)
                        .foregroundStyle(IslandPalette.blue).disabled(manual.checkingHealth).fixedSize()
                }.font(.system(size: 11)).foregroundStyle(manual.healthIssue == nil ? IslandPalette.muted : Color.orange)
                Text("Нужны интернет и работающий Mac с Lunavect.")
                    .font(.system(size: 11)).foregroundStyle(IslandPalette.muted)
            }.padding(10).background(IslandPalette.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
            Label("Напомнить до сгорания", systemImage: "bell").fontWeight(.semibold)
            HStack(spacing: 6) {
                ForEach([72, 24, 6, 1], id: \.self) { hours in
                    let selected = manual.options.hours.contains(hours)
                    Button {
                        var values = Set(manual.options.hours)
                        if selected { values.remove(hours) } else { values.insert(hours) }
                        manual.options.hours = values.sorted(by: >)
                    } label: {
                        HStack(spacing: 4) {
                            if selected { Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)) }
                            Text(hours == 72 ? "3 дня" : "\(hours) ч")
                        }.frame(maxWidth: .infinity).frame(height: 26)
                            .foregroundStyle(selected ? IslandPalette.blue : IslandPalette.muted)
                            .background(selected ? IslandPalette.blue.opacity(0.16) : .white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            setting("Накануне в 18:00 МСК, если срок до полудня", isOn: $manual.options.evening)
            setting("При остатке меньше 15%, если есть сброс", isOn: $manual.options.low)
            setting("Анонсы codex-resets.com и перевод", isOn: $resets.feedEnabled)
                .help("Текст публичных анонсов переводится через Google или MyMemory.")
            if resets.feedEnabled {
                setting("Сообщать об общих сбросах", isOn: $announcements)
                    .onChange(of: announcements) { _, value in
                        if value { Task { await resets.checkNotifications() } }
                    }
            }
            setting("Раскрывать чёлку при срочных событиях", isOn: $manual.options.peek)
            if let next = manual.nextReminder {
                Text("Следующее напоминание · " + ResetFeed.date(next) + " МСК").foregroundStyle(IslandPalette.blue)
            }
            if let message = manual.message { Text(message).foregroundStyle(IslandPalette.muted) }
            Divider()
            Label("Вид и поведение", systemImage: "rectangle.topthird.inset.filled").fontWeight(.semibold)
            setting("Скрывать названия и действия сессий", isOn: $manual.options.privacy)
            setting("Показывать завершённые сессии 30 секунд", isOn: $manual.options.showCompleted)
            setting("Процент слева, сессии справа", isOn: $manual.options.swapped)
            HStack {
                Text("Текст").frame(width: 92, alignment: .leading)
                Picker("Текст", selection: $manual.options.size) {
                    Text("Малый").tag(12)
                    Text("Обычный").tag(13)
                    Text("Крупный").tag(15)
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: .infinity)
            }
            HStack {
                Text("Задержка").frame(width: 92, alignment: .leading)
                Picker("Задержка", selection: $manual.options.delay) {
                    Text("Сразу").tag(0.05)
                    Text("0,12 с").tag(0.12)
                    Text("0,3 с").tag(0.30)
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: .infinity)
            }
            HStack {
                Text("Прозрачность").frame(width: 92, alignment: .leading)
                Slider(value: $manual.options.transparency, in: 0...0.22, step: 0.01) { Text("Прозрачность") }.labelsHidden()
            }
        }.font(.system(size: 12)).toggleStyle(.switch).controlSize(.small).padding(.bottom, 8)
    }
}
