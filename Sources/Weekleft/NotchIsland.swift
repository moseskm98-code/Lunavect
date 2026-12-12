import AppKit
import Combine
import SwiftUI
#if SWIFT_PACKAGE
import WeekleftCore
#endif

/// The camera housing of a screen, read from the screen's own safe area: the
/// menu-bar strips left and right of the housing end where the housing begins.
struct NotchGeometry: Equatable {
    /// The housing in screen coordinates. A screen without one gets a narrow
    /// gap of the menu bar's height at the top centre, between the island's ears.
    let notch: CGRect
    let hasNotch: Bool

    static func make(frame: CGRect, safeTop: CGFloat, leftArea: CGRect?, rightArea: CGRect?,
                     menuBarHeight: CGFloat) -> NotchGeometry {
        if safeTop > 0, let leftArea, let rightArea, rightArea.minX - leftArea.maxX > 40 {
            return NotchGeometry(notch: CGRect(x: leftArea.maxX, y: frame.maxY - safeTop,
                                               width: rightArea.minX - leftArea.maxX, height: safeTop), hasNotch: true)
        }
        let height = max(22, menuBarHeight), width: CGFloat = 8
        return NotchGeometry(notch: CGRect(x: frame.midX - width / 2, y: frame.maxY - height, width: width, height: height),
                             hasNotch: false)
    }

    @MainActor static func make(_ screen: NSScreen) -> NotchGeometry {
        make(frame: screen.frame, safeTop: screen.safeAreaInsets.top, leftArea: screen.auxiliaryTopLeftArea,
             rightArea: screen.auxiliaryTopRightArea, menuBarHeight: NSStatusBar.system.thickness)
    }

    /// The app whose window is drawn over the housing above the menu bar, such
    /// as another notch app: both would open under the pointer at once. Window
    /// bounds and owners need no screen-recording permission.
    @MainActor static func otherOwner() -> String? {
        guard let screen = preferredScreen else { return nil }
        let notch = make(screen).notch
        // Window bounds count from the top-left corner of the primary screen.
        let top = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        let target = CGRect(x: notch.minX, y: top - notch.maxY, width: notch.width, height: notch.height)
        let own = ProcessInfo.processInfo.processIdentifier
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer > Int(CGWindowLevelForKey(.statusWindow)), layer < Int(CGWindowLevelForKey(.screenSaverWindow)),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.width < screen.frame.width, rect.intersects(target)
            else { continue }
            return NSRunningApplication(processIdentifier: pid)?.localizedName ?? window[kCGWindowOwnerName as String] as? String
        }
        return nil
    }

    /// The screen with a housing, otherwise the screen with the menu bar.
    @MainActor static var preferredScreen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 && $0.auxiliaryTopLeftArea != nil } ?? NSScreen.screens.first
    }
}

struct IslandRow: Identifiable, Equatable {
    let id: String
    let title: String
    let activity: String
    let phase: SessionPhase
    let provider: ProviderID
    /// Where the row's clock starts: the turn while working, the request while waiting.
    let since: Date?
    /// A permission request the owner can answer from the island.
    var prompt: PermissionPrompt? = nil
    /// The question of the request its card shows: the agent may ask several in turn.
    var step = 0
    var waiting: Bool { phase == .permission || phase == .input }
    var shortActivity: String {
        if activity.contains("mcp__cua_repl") { return "Работает с интерфейсом" }
        if activity.contains("mcp__") { return "Использует инструмент" }
        return activity
    }
}

/// What the island shows: sessions waiting for the owner first, then working
/// ones, then finished answers. Idle and stale sessions stay in the panel only.
/// Within a group rows keep the order they first appeared in, so a row does not
/// move under the pointer each time its session reports an event.
struct IslandSummary: Equatable {
    var rows: [IslandRow] = []
    var working = 0, waiting = 0, ready = 0
    /// Something for the closed island's ears to show.
    var failed: Int { rows.filter { $0.phase == .failed }.count }
    var hasSignal: Bool { working + waiting + ready + failed > 0 }
    static let shownPhases: Set<SessionPhase> = [.permission, .input, .running, .failed, .ready]

    static func make(_ sessions: [AgentSession], order: [String] = [], prompts: [PermissionPrompt] = [],
                     steps: [UUID: Int] = [:], now: Date = Date()) -> IslandSummary {
        let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        let current = sessions.filter { $0.isCurrent(now: now) }
            .map { ($0, $0.effectivePhase(now: now)) }
            .filter { shownPhases.contains($0.1) }
            .enumerated()
            .sorted { a, b in
                (a.element.1.priority, rank[a.element.0.id] ?? Int.max, a.offset)
                    < (b.element.1.priority, rank[b.element.0.id] ?? Int.max, b.offset)
            }.map(\.element)
        var summary = IslandSummary()
        summary.rows = current.map { session, phase in
            let waiting = phase == .permission || phase == .input
            return IslandRow(id: session.id, title: session.displayTitle,
                             activity: phase == session.phase ? session.activityTitle : phase.title,
                             phase: phase, provider: session.provider,
                             since: phase == .running ? session.turnStartedAt : waiting ? session.updatedAt : nil)
        }
        // A request waiting in the island leads, on its session's row or on its own
        // row when the panel does not know the session yet.
        for prompt in prompts.sorted(by: { $0.receivedAt < $1.receivedAt }) {
            let existing = summary.rows.firstIndex { $0.id == prompt.rowID }
            let title = existing.map { summary.rows[$0].title }
                ?? (prompt.cwd.isEmpty ? L("Сессия Claude") : URL(fileURLWithPath: prompt.cwd).lastPathComponent)
            let phase: SessionPhase = prompt.questions == nil ? .permission : .input
            var row = IslandRow(id: prompt.rowID, title: title, activity: phase.title, phase: phase,
                                provider: .claude, since: prompt.receivedAt, prompt: prompt)
            row.step = min(max(0, steps[prompt.id] ?? 0), max(0, (prompt.questions?.count ?? 1) - 1))
            if let existing { summary.rows[existing] = row } else { summary.rows.append(row) }
        }
        summary.rows = summary.rows.filter { $0.prompt != nil } + summary.rows.filter { $0.prompt == nil }
        summary.working = summary.rows.filter { $0.phase == .running }.count
        summary.waiting = summary.rows.filter(\.waiting).count
        summary.ready = summary.rows.filter { $0.phase == .ready }.count
        return summary
    }
}

/// The week and five-hour remainders, the same values as the menu-bar limits.
struct IslandLimit: Equatable, Identifiable {
    var id: ProviderID { provider }
    let provider: ProviderID
    let week: String
    let fiveHour: String
    var date: String? = nil
    var remaining: Double? = nil
    var resetsAt: Date? = nil

    static func make(snapshots: [UsageSnapshot], providers: [ProviderID], now: Date = Date()) -> [IslandLimit] {
        var weekly = MenuBarLimitsPreferences(enabled: true); weekly.period = .weekly
        var short = weekly; short.period = .fiveHour
        let five = MenuBarLimitEntry.make(snapshots: snapshots, providers: providers, preferences: short, now: now)
        return MenuBarLimitEntry.make(snapshots: snapshots, providers: providers, preferences: weekly, now: now).map { entry in
            IslandLimit(provider: entry.provider, week: entry.value,
                        fiveHour: five.first { $0.provider == entry.provider }?.value ?? "—", date: entry.resetDate,
                        remaining: entry.stale ? nil : entry.remaining,
                        resetsAt: snapshots.first { $0.provider == entry.provider }?.weekly?.resetsAt)
        }
    }
}

/// A projection of the weekly balance at the current aggregate pace.
struct IslandForecast: Equatable {
    let compact: String
    let detail: String

    static func make(remaining: Double?, pace: Double?, reset: Date?, now: Date) -> Self? {
        guard let remaining, remaining.isFinite, remaining > 0,
              let pace, pace.isFinite, pace > 0 else { return nil }
        let minutes = remaining / pace * 60
        guard minutes.isFinite else { return nil }
        if let reset {
            let left = reset.timeIntervalSince(now)
            guard left > 0 else { return nil }
            if minutes * 60 >= left {
                return Self(compact: "до сброса", detail: "При текущем темпе хватит до планового сброса.")
            }
        }
        guard minutes <= 7 * 24 * 60 else { return nil }
        let hours = Int(minutes / 60)
        let rest = Int(minutes) % 60
        let text = hours == 0 ? (rest == 0 ? "<1 мин" : "≈\(rest) мин") :
            "≈\(hours) ч" + (rest == 0 ? "" : " \(rest) мин")
        let small = hours > 0 && rest > 0 ? "≈\(hours) ч \(rest) м" : text
        return Self(compact: small, detail: "При текущем темпе хватит на " + text + ".")
    }
}

enum IslandLayout {
    static let ear: CGFloat = 54
    static let width: CGFloat = 420
    static let rowHeight: CGFloat = 50
    static let usageHeight: CGFloat = 19
    static let limitsHeight: CGFloat = 24
    static let moreHeight: CGFloat = 26
    /// The request line and its buttons under a waiting row.
    static let promptHeight: CGFloat = 58
    static let maxRows = 6
    static let compactFlare: CGFloat = 6
    static let expandedFlare: CGFloat = 12
    /// Room for the open island's shadow.
    static let margin: CGFloat = 18

    static func compact(notch: CGSize, summary: IslandSummary) -> CGSize {
        CGSize(width: notch.width + (summary.hasSignal ? 2 * ear : 0), height: notch.height)
    }
    static func expanded(notch: CGSize, summary: IslandSummary, limits: Int) -> CGSize {
        let rows = CGFloat(max(1, min(maxRows, summary.rows.count)))
        let more: CGFloat = summary.rows.count > maxRows ? moreHeight : 0
        let prompts = summary.rows.prefix(maxRows).compactMap { row in row.prompt.map { promptHeight($0, step: row.step) } }.reduce(0, +)
        return CGSize(width: max(width, notch.width + 2 * ear),
                      height: notch.height + 6 + (limits > 0 ? limitsHeight : 0) + rows * rowHeight + prompts + more + 10)
    }
    /// A permission card has one line and its buttons. A question card fits the
    /// question it shows, so the island follows the agent's questions one by one.
    static func promptHeight(_ prompt: PermissionPrompt, step: Int = 0) -> CGFloat {
        guard let questions = prompt.questions, !questions.isEmpty else { return promptHeight }
        let question = questions[min(max(0, step), questions.count - 1)]
        let options = question.options.map { $0.detail.isEmpty ? optionHeight : optionHeight + 13 }.reduce(0, +)
        return 16 + questionLines(question.text) * 16 + 8 + options + CGFloat(question.options.count - 1) * 5 + 8 + 24 + 12
    }
    static let optionHeight: CGFloat = 28
    /// Lines of the question (at most 3) at the card's narrowest width, measured
    /// with its font, so a long or Chinese question never pushes the buttons out.
    static func questionLines(_ text: String) -> CGFloat {
        let measure = { (text: String) in
            (text as NSString).boundingRect(with: NSSize(width: width - 16 - 38, height: .greatestFiniteMagnitude),
                                            options: [.usesLineFragmentOrigin, .usesFontLeading],
                                            attributes: [.font: NSFont.systemFont(ofSize: 12)]).height
        }
        return min(3, max(1, (measure(text) / measure("Ag")).rounded()))
    }
}

/// What an answer from the island did, shown on the card for a moment.
struct IslandOutcome: Equatable {
    let text: String
    let delivered: Bool
}

@MainActor final class IslandState: ObservableObject {
    @Published var outcomes: [UUID: IslandOutcome] = [:]
    @Published var summary = IslandSummary()
    @Published var limits: [IslandLimit] = []
    @Published var expanded = false
    @Published var notch = CGSize(width: 185, height: 32)
    @Published var hasNotch = true
    @Published var page = IslandPage.summary
    private(set) var previousTab = IslandPage.jobs

    func select(_ destination: IslandPage) {
        guard destination != page else { return }
        if destination == .options { previousTab = page == .jobs ? .jobs : .credits }
        page = destination
    }

    // The host window is stationary. Only the visible black surface changes height.
    var hostSize: CGSize {
        CGSize(width: max(panelWidth, notch.width + 2 * IslandLayout.ear) + 2 * (IslandLayout.expandedFlare + IslandLayout.margin),
               height: maxHeight + IslandLayout.margin)
    }
    @Published var signal: IslandSignal?
    @Published var now = Date()
    @Published var shares: [String: SessionTokenUsage] = [:]
    @Published var maxHeight: CGFloat = 570
    @Published var panelWidth: CGFloat = 420
    var hasSignal: Bool { summary.hasSignal || !limits.isEmpty || signal != nil }
    var briefRows: [IslandRow] { Array(summary.rows.prefix(2)) }
    var displayedLimit: IslandLimit? { limits.first { $0.provider == .codex } ?? limits.first }

    // Include active sessions beyond the two-row preview. A percentage of
    // Claude's quota cannot be added to a percentage of the Codex quota.
    var activePace: Double? {
        guard expanded, let limit = displayedLimit, limit.remaining != nil else { return nil }
        let ids = Set(summary.rows.lazy.filter { $0.provider == limit.provider && $0.phase.isActive }.map(\.id))
        return SessionTokenUsage.combinedRate(ids: ids) { shares[$0]?.perHour }
    }

    var forecast: IslandForecast? {
        IslandForecast.make(remaining: displayedLimit?.remaining, pace: activePace,
                            reset: displayedLimit?.resetsAt, now: now)
    }

    var closedSize: CGSize {
        CGSize(width: notch.width + (hasSignal ? IslandLayout.ear * 2 : 0), height: notch.height)
    }
    @Published var hidePrompts = false
    var openSize: CGSize {
        let body: CGFloat
        switch page {
        case .summary:
            body = CGFloat(max(1, briefRows.count)) * IslandLayout.rowHeight + (signal == nil ? 0 : 32)
        case .jobs:
            let prompts: CGFloat = hidePrompts ? 0 : summary.rows.compactMap { row in row.prompt.map { IslandLayout.promptHeight($0, step: row.step) } }.reduce(0, +)
            let usageHeight = summary.rows.reduce(CGFloat.zero) { $0 + (shares[$1.id] == nil ? 0 : IslandLayout.usageHeight) }
            body = 42 + CGFloat(max(1, summary.rows.count)) * IslandLayout.rowHeight + usageHeight + prompts + (summary.rows.isEmpty ? 0 : 27)
        case .credits: body = panelWidth >= 464 ? 348 : 320
        case .options: body = 582
        }
        return CGSize(width: max(panelWidth, notch.width + 2 * IslandLayout.ear), height: min(maxHeight, notch.height + body + 10))
    }
}

/// The housing's outline: concave top corners that meet the screen edge and
/// rounded bottom corners, so the island reads as part of the notch.
struct IslandShape: Shape {
    var flare: CGFloat
    var radius: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(flare, radius) }
        set { flare = newValue.first; radius = newValue.second }
    }
    func path(in rect: CGRect) -> Path {
        let f = min(flare, rect.width / 4, rect.height / 2)
        let r = max(0, min(radius, rect.height - f, (rect.width - 2 * f) / 2))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.minX + f, y: rect.minY + f), control: CGPoint(x: rect.minX + f, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + f, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + f + r, y: rect.maxY), control: CGPoint(x: rect.minX + f, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - f - r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - f, y: rect.maxY - r), control: CGPoint(x: rect.maxX - f, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - f, y: rect.minY + f))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: rect.maxX - f, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

// Keep the ears and the navigation bar still while the new content settles.
private struct IslandEntrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    func body(content: Content) -> some View {
        content.opacity(visible || reduceMotion ? 1 : 0.68)
            .onAppear {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.13)) { visible = true }
            }
    }
}

private struct IslandEarStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(selected ? IslandPalette.blue : .white)
            .background(Capsule().fill(.white.opacity(configuration.isPressed ? 0.2 : selected ? 0.09 : 0))
                .padding(.vertical, 3))
    }
}

struct IslandView: View {
    @ObservedObject var state: IslandState
    @ObservedObject var manual: ManualResetMonitor
    @ObservedObject var resets: CodexResets
    var onOpen: (String) -> Void
    var onOpenPanel: () -> Void
    var onAnswer: (UUID, PermissionBridge.Reply) -> Void = { _, _ in }
    var onStep: (UUID, Int) -> Void = { _, _ in }
    var navigate: (IslandPage) -> Void
    var close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Namespace private var selection

    var body: some View {
        let expanded = state.expanded
        let size = expanded ? state.openSize : state.closedSize
        let flare = expanded ? IslandLayout.expandedFlare : IslandLayout.compactFlare
        let shape = IslandShape(flare: flare, radius: expanded ? 22 : state.hasNotch ? 10 : size.height / 2)
        ZStack(alignment: .top) {
            shape.fill(Color.black.opacity(expanded ? 1 - manual.options.transparency : 1))
                .shadow(color: .black.opacity(expanded ? 0.36 : 0), radius: 12, y: 5)
            if expanded {
                content.padding(.horizontal, flare + 12).padding(.top, state.notch.height)
                    .padding(.bottom, 10)
                    .frame(width: size.width + 2 * flare, height: size.height, alignment: .top)
                    .clipShape(shape)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width + 2 * flare, height: size.height, alignment: .top)
        .animation(reduceMotion ? nil : .easeOut(duration: expanded ? 0.16 : 0.12), value: expanded)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .top) { ears.frame(height: state.notch.height) }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    private var sideWidth: CGFloat {
        state.expanded ? max(IslandLayout.ear, (state.openSize.width - state.notch.width) / 2 - 6) : IslandLayout.ear
    }

    private var ears: some View {
        HStack(spacing: 0) {
            if manual.options.swapped { quotaEar }
            else { sessionSide }
            Color.clear.frame(width: state.notch.width)
            if manual.options.swapped { sessionSide }
            else { quotaEar }
        }.opacity(state.hasSignal ? 1 : 0).font(.system(size: 12, weight: .semibold)).monospacedDigit()
    }

    private var sessionSide: some View {
        let swapped = manual.options.swapped
        return sessionEar
            .frame(width: sideWidth, alignment: swapped ? .leading : .trailing)
            .overlay(alignment: swapped ? .trailing : .leading) {
                if let forecast = state.forecast {
                    Button { navigate(.credits) } label: {
                        Text(forecast.compact)
                            .font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.75)
                            .foregroundStyle(IslandPalette.muted)
                            .frame(width: max(0, sideWidth - IslandLayout.ear), height: state.notch.height)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(forecast.detail)
                        .help(forecast.detail + " Темп за последние 15 минут.")
                }
            }
    }

    private var sessionEar: some View {
        Button { navigate(.jobs) } label: {
            HStack(spacing: 4) {
                if state.summary.waiting > 0 {
                    IslandActivityIcon(waiting: true, animated: !reduceMotion).frame(width: 18, height: 18)
                    Text(String(state.summary.waiting))
                } else if state.summary.failed > 0 {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                    Text(String(state.summary.failed))
                } else if state.summary.working > 0 {
                    IslandActivityIcon(waiting: false, animated: !reduceMotion).frame(width: 13, height: 12)
                    Text(String(state.summary.working))
                } else if state.summary.ready > 0 {
                    Image(systemName: "checkmark").foregroundStyle(.green)
                    Text(String(state.summary.ready))
                } else {
                    Image(systemName: "terminal").foregroundStyle(.secondary)
                }
            }.frame(width: IslandLayout.ear, height: state.notch.height).contentShape(Rectangle())
        }.buttonStyle(IslandEarStyle(selected: state.page == .jobs)).accessibilityLabel("Сессии")
    }

    private var quotaEar: some View {
        let pace = state.activePace
        return Button { navigate(.credits) } label: {
            HStack(spacing: 5) {
                if let limit = state.displayedLimit {
                    Text(limit.week)
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                        .layoutPriority(1)
                }
                if let pace {
                    let rate = pace > 0 && pace < 0.05 ? "<" + TokenMonitorView.percent(0.1) : TokenMonitorView.percent(pace)
                    Text(rate + "/ч").font(.system(size: 11, weight: .semibold))
                        .monospacedDigit().foregroundStyle(IslandPalette.blue)
                        .lineLimit(1).minimumScaleFactor(0.72)
                }
                if let signal = state.signal {
                    Circle().fill(Color(nsColor: signal.color)).frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, pace == nil ? 0 : 7)
            .frame(width: pace == nil ? IslandLayout.ear : sideWidth, height: state.notch.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(IslandEarStyle(selected: state.page == .credits))
        .frame(width: sideWidth, alignment: manual.options.swapped ? .trailing : .leading)
        .accessibilityLabel("Остаток недели и сбросы")
        .accessibilityValue([state.displayedLimit?.week, pace.map { TokenMonitorView.percent($0) + " в час" }].compactMap { $0 }.joined(separator: ", "))
    }

    private var content: some View {
        VStack(spacing: 0) {
            if state.page != .summary { tabs.frame(height: 42) }
            VStack(spacing: 0) { pageBody }
                .modifier(IslandEntrance())
                .id(state.page)
        }
    }

    @ViewBuilder private var pageBody: some View {
        switch state.page {
        case .summary:
            jobs(brief: true)
            if let signal = state.signal { noticeLine(signal) }
        case .jobs:
            ScrollView { jobs(brief: false) }
        case .credits:
            ScrollView {
                IslandCredits(manual: manual, resets: resets, limits: state.limits, now: state.now,
                              forecast: state.forecast, forecastProvider: state.displayedLimit?.provider,
                              options: { navigate(.options) }, close: close).padding(.horizontal, 4)
            }
        case .options:
            ScrollView {
                IslandOptionsView(resets: resets, manual: manual).padding(.horizontal, 4)
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 8) {
            Button { navigate(state.page == .options ? state.previousTab : .summary) } label: {
                Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(state.page == .options ? "Назад" : "Краткая сводка")
            if state.page == .options {
                Text("Настройки чёлки").font(.system(size: 14, weight: .semibold))
                Spacer()
            } else {
                HStack(spacing: 2) {
                    tab("Сессии", .jobs, count: state.summary.rows.count)
                    tab("Сбросы", .credits, count: manual.count)
                }.padding(2).background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: state.page)
            }
            Button { navigate(state.page == .options ? state.previousTab : .options) } label: {
                Image(systemName: state.page == .options ? "checkmark" : "slider.horizontal.3")
                    .font(.system(size: 14, weight: .medium)).frame(width: 28, height: 28).contentShape(Rectangle())
                    .foregroundStyle(state.page == .options ? IslandPalette.blue : IslandPalette.muted)
            }.buttonStyle(.plain).accessibilityLabel(state.page == .options ? "Готово" : "Настройки чёлки")
        }.padding(.horizontal, 2)
    }

    private func tab(_ title: String, _ page: IslandPage, count: Int?) -> some View {
        let selected = state.page == page
        return Button { navigate(page) } label: {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 12, weight: .semibold))
                if let count, count > 0 {
                    Text(String(count)).font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .foregroundStyle(selected ? IslandPalette.blue : IslandPalette.muted)
                }
            }.frame(maxWidth: .infinity).frame(height: 26)
                .foregroundStyle(selected ? Color.white : IslandPalette.muted)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.16))
                            .matchedGeometryEffect(id: "selection", in: selection)
                    }
                }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func noticeLine(_ signal: IslandSignal) -> some View {
        Button { navigate(.credits) } label: {
            HStack(spacing: 9) {
                Image(systemName: signal.symbol).frame(width: 16)
                Text(signal.title).font(.system(size: CGFloat(manual.options.size - 1), weight: .medium))
                    .lineLimit(1).minimumScaleFactor(0.84)
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
            }.padding(.horizontal, 10).frame(height: 31)
                .foregroundStyle(Color(nsColor: signal.color))
                .background(Color(nsColor: signal.color).opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func jobs(brief: Bool) -> some View {
        let rows = brief ? state.briefRows : state.summary.rows
        return VStack(spacing: 0) {
            if rows.isEmpty {
                Button { if brief { navigate(.jobs) } else { onOpenPanel() } } label: {
                    HStack {
                        Label(brief ? "Нет активных сессий" : "Открыть все сессии", systemImage: "tray").font(.system(size: 12, weight: .medium))
                        Spacer()
                        Image(systemName: "chevron.right")
                    }.foregroundStyle(.secondary).padding(.horizontal, 8).frame(height: IslandLayout.rowHeight).contentShape(Rectangle())
                }.buttonStyle(.plain)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            IslandRowView(row: row, now: context.date,
                                          open: { if brief { navigate(.jobs) } else { onOpen(row.id) } },
                                          answer: onAnswer, outcome: row.prompt.flatMap { state.outcomes[$0.id] },
                                          next: onStep, privacy: manual.options.privacy, fontSize: CGFloat(manual.options.size),
                                          usage: state.shares[row.id], brief: brief)
                        }
                    }
                }
            }
            if !brief && !rows.isEmpty {
                Button(action: onOpenPanel) {
                    HStack {
                        Text("Все сессии")
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.system(size: 10))
                    }.font(.system(size: 12, weight: .medium)).foregroundStyle(IslandPalette.blue)
                        .padding(.horizontal, 10).frame(height: 27).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.frame(maxWidth: .infinity)
    }
}

struct IslandRowView: View {
    let row: IslandRow
    let now: Date
    let open: () -> Void
    var answer: (UUID, PermissionBridge.Reply) -> Void = { _, _ in }
    var outcome: IslandOutcome? = nil
    var next: (UUID, Int) -> Void = { _, _ in }
    var privacy = false
    var fontSize: CGFloat = 13
    var usage: SessionTokenUsage?
    var brief = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let prompt = row.prompt, !brief && !privacy {
                if let questions = prompt.questions {
                    IslandQuestionCard(prompt: prompt, questions: questions, step: row.step, outcome: outcome, open: open,
                                       answer: answer, next: { next(prompt.id, $0) })
                        .frame(height: IslandLayout.promptHeight(prompt, step: row.step), alignment: .top)
                } else { request(prompt) }
            }
        }
    }
    /// The tool and what it touches, then the three answers. The row above opens
    /// the session and hands the request back to its own dialog.
    private func request(_ prompt: PermissionPrompt) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(prompt.detail.isEmpty ? prompt.tool : prompt.tool + ": " + prompt.detail)
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.85))
                .lineLimit(1).truncationMode(.middle)
            if let outcome {
                Label(outcome.text, systemImage: outcome.delivered ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(outcome.delivered ? Color.green : Color.orange)
                    .lineLimit(1).frame(height: 24)
            } else {
                HStack(spacing: 6) {
                    IslandActionButton(title: L("Разрешить"), style: .primary) { answer(prompt.id, .allow) }
                    if prompt.canAlways { IslandActionButton(title: L("Всегда"), style: .secondary) { answer(prompt.id, .always) } }
                    IslandActionButton(title: L("Запретить"), style: .destructive) { answer(prompt.id, .deny) }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.leading, 28).padding(.trailing, 10)
        .frame(height: IslandLayout.promptHeight, alignment: .top)
    }
    private var header: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                        .frame(width: 23, height: 23).foregroundStyle(color)
                        .background(color.opacity(0.15), in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text(privacy ? "Сессия " + row.provider.title : row.title).font(.system(size: fontSize, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                        HStack(spacing: 5) {
                            Text(privacy ? row.phase.title : row.shortActivity + " · " + row.provider.title)
                                .foregroundStyle(row.waiting ? Color.orange : IslandPalette.muted).lineLimit(1)
                            if brief, let week = usage?.percentLabel, let pace = usage?.paceLabel {
                                HStack(spacing: 5) {
                                    Text("·").foregroundStyle(IslandPalette.muted)
                                    Text(week).foregroundStyle(.white.opacity(0.84))
                                    Text("·").foregroundStyle(IslandPalette.muted)
                                    Text(pace).fontWeight(.semibold).foregroundStyle(IslandPalette.blue)
                                }.monospacedDigit().fixedSize()
                            }
                        }.font(.system(size: max(11, fontSize - 2)))
                    }
                    Spacer(minLength: 8)
                    if let clock {
                        Text(clock).font(.system(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(IslandPalette.muted).fixedSize()
                    }
                    Image(systemName: brief ? "chevron.right" : "arrow.up.right")
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(hovering ? 0.95 : 0.44))
                }
                if let usage, !brief {
                    HStack(spacing: 7) {
                        Text(usage.tokenLabel)
                        if let week = usage.weekLabel, let pace = usage.paceLabel {
                            Text("·").foregroundStyle(.secondary)
                            Text(week)
                            Text("·").foregroundStyle(.secondary)
                            Text(pace).fontWeight(.semibold).foregroundStyle(IslandPalette.blue)
                        }
                    }
                    .font(.system(size: max(11, fontSize - 1.5), weight: .medium))
                    .monospacedDigit().foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1).minimumScaleFactor(0.82)
                    .padding(.leading, 33)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: IslandLayout.rowHeight + (usage == nil || brief ? 0 : IslandLayout.usageHeight))
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(hovering ? 0.09 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: hovering)
        .onHover { hovering = $0 }
        .accessibilityLabel(privacy ? row.provider.title + ", " + row.phase.title : row.title + ", " + row.activity)
        .accessibilityValue(brief ? [usage?.percentLabel, usage?.paceLabel].compactMap { $0 }.joined(separator: ", ") : usage?.detail ?? "")
    }
    private var symbol: String {
        switch row.phase {
        case .running: return "waveform"
        case .permission: return "lock"
        case .input: return "questionmark"
        case .failed: return "exclamationmark"
        case .ready: return "checkmark"
        default: return "terminal"
        }
    }

    private var color: Color {
        switch row.phase {
        case .permission, .input: return .orange
        case .running: return IslandPalette.blue
        case .ready: return .green
        case .failed: return .red
        default: return .gray
        }
    }
    private var clock: String? {
        guard let since = row.since else { return nil }
        let s = max(0, Int(now.timeIntervalSince(since)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct IslandActionButton: View {
    enum Style { case primary, secondary, destructive }
    let title: String
    let style: Style
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(style == .primary ? Color.black : style == .destructive ? Color(red: 1, green: 0.47, blue: 0.44) : Color.white)
                .padding(.horizontal, 12).frame(height: 24)
                .background(Capsule().fill(style == .primary ? Color.white : Color.white.opacity(0.13)))
                .contentShape(Capsule())
        }.buttonStyle(.plain)
    }
}

/// The agent's questions (AskUserQuestion), one at a time: options as buttons, several
/// to tick when the question allows it (owner's yes 18.11.2026, R1539). «В сессии»
/// opens the session, where Claude Code asks in its own dialog (for typed text, say).
struct IslandQuestionCard: View {
    let prompt: PermissionPrompt
    let questions: [PermissionQuestion]
    let step: Int
    let outcome: IslandOutcome?
    let open: () -> Void
    let answer: (UUID, PermissionBridge.Reply) -> Void
    /// Shows the next question; the controller resizes the island for it.
    let next: (Int) -> Void
    @State private var chosen: [String: String] = [:]
    @State private var ticked: Set<String> = []

    var body: some View {
        let question = questions[min(step, questions.count - 1)]
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(question.header.isEmpty ? L("Вопрос") : question.header)
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.orange).lineLimit(1)
                if questions.count > 1 {
                    Text(L("{0} из {1}", String(step + 1), String(questions.count)))
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.5))
                }
            }
            .frame(height: 16)
            Text(question.text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.9))
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
            // After the answer the chosen options stay in view, with the outcome under them.
            VStack(alignment: .leading, spacing: 5) {
                ForEach(question.options, id: \.label) { option in
                    optionButton(option, in: question)
                }
            }
            .disabled(outcome != nil)
            Group {
                if let outcome {
                    Label(outcome.text, systemImage: outcome.delivered ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(outcome.delivered ? Color.green : Color.orange)
                        .lineLimit(1).frame(height: 24)
                } else {
                    HStack(spacing: 6) {
                        if question.multiSelect {
                            IslandActionButton(title: L("Готово"), style: .primary) { finish(question) }
                                .disabled(ticked.isEmpty).opacity(ticked.isEmpty ? 0.45 : 1)
                        }
                        IslandActionButton(title: L("В сессии"), style: .secondary, action: open)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.top, 8)
        }
        .padding(.leading, 28).padding(.trailing, 10)
        .id(prompt.id)
    }
    private func optionButton(_ option: PermissionQuestion.Option, in question: PermissionQuestion) -> some View {
        let on = question.multiSelect ? ticked.contains(option.label) : chosen[question.text] == option.label
        return Button {
            if question.multiSelect {
                if on { ticked.remove(option.label) } else { ticked.insert(option.label) }
            } else {
                chosen[question.text] = option.label
                advance()
            }
        } label: {
            HStack(spacing: 8) {
                if question.multiSelect {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12)).foregroundStyle(on ? Color.orange : Color.white.opacity(0.5))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                    if !option.detail.isEmpty {
                        Text(option.detail).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: option.detail.isEmpty ? IslandLayout.optionHeight : IslandLayout.optionHeight + 13)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(on ? 0.2 : 0.1)))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.detail.isEmpty ? option.label : option.label + ", " + option.detail)
    }
    private func finish(_ question: PermissionQuestion) {
        guard !ticked.isEmpty else { return }
        chosen[question.text] = PermissionQuestion.answer(question.options.map(\.label).filter(ticked.contains))
        advance()
    }
    private func advance() {
        if step + 1 < questions.count { ticked = []; next(step + 1) } else { answer(prompt.id, PermissionBridge.Reply(.allow, answers: chosen)) }
    }
}

struct IslandLimitsLine: View {
    let limits: [IslandLimit]
    var body: some View {
        HStack(spacing: 14) {
            Text(L("Осталось:")).foregroundStyle(.white.opacity(0.45))
            ForEach(limits) { limit in
                HStack(spacing: 6) {
                    Text(limit.provider.title).fontWeight(.semibold).foregroundStyle(.white.opacity(0.85))
                    Text(L("Неделя") + " " + limit.week).foregroundStyle(.white.opacity(0.6))
                    Text(L("5 ч") + " " + limit.fiveHour).foregroundStyle(.white.opacity(0.6))
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11)).monospacedDigit().lineLimit(1)
    }
}

// Keep the small status indicators in Core Animation. Updating SwiftUI on every
// display tick forced the entire transparent notch window to participate.
private struct IslandActivityIcon: NSViewRepresentable {
    let waiting: Bool
    let animated: Bool
    final class Icon: NSView {
        var mode: Int?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Icon {
        let view = Icon()
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: Icon, context: Context) {
        let mode = (waiting ? 2 : 0) + (animated ? 1 : 0)
        guard view.mode != mode, let parent = view.layer else { return }
        view.mode = mode
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        parent.sublayers = nil
        func add(_ frame: CGRect, _ color: NSColor) -> CALayer {
            let item = CALayer()
            item.frame = frame
            item.backgroundColor = color.cgColor
            item.cornerRadius = frame.width * 0.5
            parent.addSublayer(item)
            return item
        }
        func loop(_ key: String, _ from: Double, _ to: Double, _ duration: Double, phase: Double = 0) -> CABasicAnimation {
            let motion = CABasicAnimation(keyPath: key)
            motion.fromValue = from
            motion.toValue = to
            motion.duration = duration
            motion.timeOffset = phase
            motion.repeatCount = .infinity
            motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            return motion
        }
        if waiting {
            if animated {
                let halo = add(CGRect(x: 0, y: 0, width: 18, height: 18), .systemOrange)
                halo.add(loop("transform.scale", 0.45, 1, 1.4), forKey: "expand")
                halo.add(loop("opacity", 0.5, 0, 1.4), forKey: "fade")
            }
            _ = add(CGRect(x: 5, y: 5, width: 8, height: 8), .systemOrange)
        } else {
            for index in 0..<3 {
                let bar = add(CGRect(x: index * 5, y: animated ? 0 : 2, width: 3, height: animated ? 12 : 8), .systemBlue)
                if animated {
                    let motion = loop("transform.scale.y", 0.42, 1, 0.55, phase: Double(index) * 0.27)
                    motion.autoreverses = true
                    bar.add(motion, forKey: "rise")
                }
            }
        }
    }
}

/// A click on a row of the open island acts at once, without first activating Lunavect.
final class IslandHostingView: NSHostingView<IslandView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// AppKit reports entry and exit for this rectangle even on a click-through
/// panel. Do not subscribe to every mouse movement across all applications.
@MainActor final class IslandHoverTracker: NSResponder {
    private weak var view: NSView?
    private var area: NSTrackingArea?
    var onChange: (() -> Void)?

    /// AppKit screen coordinates grow upwards. Match NSTrackingArea's
    /// inclusive top edge, including a pointer resting at screen.frame.maxY.
    static func contains(_ point: NSPoint, in rect: NSRect?) -> Bool {
        guard let rect else { return false }
        return NSMouseInRect(point, rect, false)
    }

    func attach(to view: NSView, screenRect: NSRect) {
        guard let window = view.window else { return }
        let rect = view.convert(window.convertFromScreen(screenRect), from: nil)
        if self.view === view, let area, area.rect == rect, view.trackingAreas.contains(area) { return }
        detach()
        let next = NSTrackingArea(rect: rect, options: [.activeAlways, .mouseEnteredAndExited, .enabledDuringMouseDrag],
                                  owner: self, userInfo: nil)
        self.view = view
        area = next
        view.addTrackingArea(next)
    }

    func detach() {
        if let area, let view, view.trackingAreas.contains(area) { view.removeTrackingArea(area) }
        area = nil
        view = nil
    }

    override func mouseEntered(with event: NSEvent) { onChange?() }
    override func mouseExited(with event: NSEvent) { onChange?() }
}

/// A borderless panel around the camera housing. Closed, it lets every click
/// through; the pointer resting on it opens the session list, leaving closes it.
@MainActor final class NotchIslandController {
    let state = IslandState()
    let manual: ManualResetMonitor
    let resets: CodexResets
    private weak var store: AppStore?
    private var usageIDs = Set<String>()
    private var usageUpdatedAt = Date.distantPast
    private var completionTimer: Timer?
    private var lastFailure: String?
    private var lastAnnouncement: String?
    private let onOpen: (String) -> Void
    private let onOpenPanel: () -> Void
    private var panel: NSPanel?
    var anchor: NSView? { enabled ? panel?.contentView : nil }
    var showingSessionPanel = false {
        didSet {
            guard showingSessionPanel != oldValue else { return }
            if showingSessionPanel { cancelPending() }
            else { track() }
        }
    }
    private var subscriptions: Set<AnyCancellable> = []
    private let hover = IslandHoverTracker()
    private var refreshTimer: Timer?
    private var trackTimer: Timer?
    private var pendingTimer: Timer?
    private enum Transition { case expand, collapse }
    private var pendingTransition: Transition?
    private var geometry: NotchGeometry?
    private var screenTop: CGFloat = 0
    private var enabled = false
    private var rows: [AgentSession] = []
    /// Session ids in the order the island first saw them.
    private var order: [String] = []
    private var server: PermissionBridgeServer?
    private var prompts: [PermissionPrompt] = []
    /// The question each waiting request shows on its card.
    private var steps: [UUID: Int] = [:]
    /// A new request opens the island for a moment without the pointer.
    private var peekUntil: Date?

    init(manual: ManualResetMonitor, resets: CodexResets, onOpen: @escaping (String) -> Void, onOpenPanel: @escaping () -> Void) {
        self.manual = manual
        self.resets = resets
        self.onOpen = onOpen; self.onOpenPanel = onOpenPanel
    }

    func start(sessions: SessionStore, store: AppStore, appearance: MenuBarAppearance) {
        self.store = store
        manual.onUrgent = { [weak self] in self?.peek() }
        manual.$healthIssue.removeDuplicates().combineLatest(manual.$autoApply.removeDuplicates())
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.update() }.store(in: &subscriptions)
        manual.$options.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.update()
        }.store(in: &subscriptions)
        resets.$summaryNotice.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] event in
            guard let self else { return }
            self.update()
            if let event, event.kind != .watch, self.lastAnnouncement != event.key {
                self.lastAnnouncement = event.key
                if self.manual.options.peek, event.kind == .confirmed { self.peek() }
            }
        }.store(in: &subscriptions)
        store.tokenService.$ledger.dropFirst().map { _ in () }.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, self.enabled else { return }
            self.usageUpdatedAt = .distantPast
            if self.state.expanded { self.update() }
        }.store(in: &subscriptions)
        sessions.$sessions.receive(on: DispatchQueue.main).sink { [weak self] rows in
            guard let self else { return }
            self.rows = rows
            // Maintain stable ordering only on session changes, not on every
            // quota tick or tab transition.
            let ids = rows.map(\.id)
            let present = Set(ids)
            self.order.removeAll { !present.contains($0) }
            var known = Set(self.order)
            self.order += ids.filter { known.insert($0).inserted }
            self.update()
        }.store(in: &subscriptions)
        store.$snapshots.combineLatest(store.$preferences.map(\.providers).removeDuplicates())
            .receive(on: DispatchQueue.main).sink { [weak self] _, _ in
                self?.usageUpdatedAt = .distantPast
                self?.update()
            }.store(in: &subscriptions)
        appearance.$showsNotchIsland.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] on in
            self?.setEnabled(on)
        }.store(in: &subscriptions)
        let workspace = NSWorkspace.shared.notificationCenter
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.didWakeNotification),
                   workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                // The pointer can already be in the new area without an enter event.
                self?.layout()
                self?.track()
            }.store(in: &subscriptions)
    }

    private func setEnabled(_ on: Bool) {
        enabled = on
        if on {
            usageUpdatedAt = .distantPast
            if panel == nil { makePanel() }
            hover.onChange = { [weak self] in self?.track() }
            startBridge()
            // Phases expire with time (a stale row turns unknown) without a new store value.
            refreshTimer?.invalidate()
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { guard let self else { return }; self.update() }
            }
            update()
            track()
        } else {
            collapse()
            hover.detach()
            hover.onChange = nil
            server?.stop(); server = nil; prompts = []; steps = [:]
            refreshTimer?.invalidate(); refreshTimer = nil; completionTimer?.invalidate(); completionTimer = nil
            panel?.orderOut(nil)
        }
    }

    private func update() {
        let now = Date()
        if state.page == .credits { state.now = now }
        if state.hidePrompts != manual.options.privacy { state.hidePrompts = manual.options.privacy }
        let visible = rows.filter { row in
            row.isCurrent(now: now) && (row.effectivePhase(now: now) != .ready ||
                (manual.options.showCompleted && now.timeIntervalSince(row.updatedAt) < 30))
        }
        completionTimer?.invalidate()
        if enabled, let next = visible.filter({ $0.effectivePhase(now: now) == .ready }).map({ $0.updatedAt.addingTimeInterval(30) }).min() {
            completionTimer = Timer.scheduledTimer(withTimeInterval: max(0.1, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
                Task { @MainActor in self?.update() }
            }
        }
        let summary = IslandSummary.make(visible, order: order, prompts: prompts, steps: steps, now: now)
        if summary != state.summary { state.summary = summary }
        if let store {
            let limits = IslandLimit.make(snapshots: store.snapshots, providers: store.providers, now: now)
            if limits != state.limits { state.limits = limits; usageUpdatedAt = .distantPast }
            let signal = store.providers.contains(.codex) ? IslandSignal.make(manual: manual, resets: resets, now: now) : nil
            if signal != state.signal { state.signal = signal }
            // Activity labels change much more often than the token ledger.
            let shown = Set(summary.rows.map(\.id))
            if enabled && state.expanded && (usageIDs != shown || now.timeIntervalSince(usageUpdatedAt) >= 15) {
                usageIDs = shown
                usageUpdatedAt = now
                if state.page != .credits { state.now = now }
                var usage: [String: SessionTokenUsage] = [:]
                for row in visible where shown.contains(row.id) {
                    usage[row.id] = SessionTokenUsage.make(tokens: store.tokenService, snapshots: store.snapshots, session: row, now: now)
                }
                if state.shares != usage { state.shares = usage }
            }
        }
        let width: CGFloat = manual.options.size == 15 ? 464 : manual.options.size == 12 ? 388 : 420
        if state.panelWidth != width { state.panelWidth = width }
        layout()
        let failure = summary.rows.first { $0.phase == .failed }?.id
        if let failure, failure != lastFailure, manual.options.peek { peek() }
        lastFailure = failure
    }

    private func makePanel() {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        let view = IslandView(state: state, manual: manual, resets: resets,
                              onOpen: { [weak self] id in self?.open(rowID: id) },
                              onOpenPanel: { [weak self] in self?.collapse(); self?.onOpenPanel() },
                              onAnswer: { [weak self] id, answer in self?.answer(id, answer) },
                              onStep: { [weak self] id, step in self?.step(id, to: step) },
                              navigate: { [weak self] page in self?.navigate(page) },
                              close: { [weak self] in self?.collapse() })
        let host = IslandHostingView(rootView: view)
        host.sizingOptions = []
        panel.contentView = host
        self.panel = panel
    }

    private func startBridge() {
        guard server == nil else { return }
        let server = PermissionBridgeServer(
            onPrompt: { [weak self] prompt in MainActor.assumeIsolated { self?.received(prompt) } },
            onEnd: { [weak self] id in MainActor.assumeIsolated { self?.ended(id) } })
        // Without the socket the helper returns at once and Claude Code asks in its dialog.
        do { try server.start(); self.server = server } catch { self.server = nil }
    }
    private func received(_ prompt: PermissionPrompt) {
        guard enabled else { return }
        prompts.append(prompt)
        update()
        navigate(.jobs)
        peekUntil = Date().addingTimeInterval(8)
    }
    private func ended(_ id: UUID) {
        // An answer's outcome stays on the card until its own timer removes it.
        guard state.outcomes[id] == nil else { return }
        prompts.removeAll { $0.id == id }
        steps[id] = nil
        update()
    }
    func step(_ id: UUID, to step: Int) {
        guard prompts.contains(where: { $0.id == id }), state.outcomes[id] == nil else { return }
        steps[id] = step
        update()
    }
    func answer(_ id: UUID, _ answer: PermissionBridge.Reply) {
        guard prompts.contains(where: { $0.id == id }), state.outcomes[id] == nil else { return }
        guard answer.answer != .ask else { server?.answer(id, .ask); ended(id); return }
        let text = answer.answers != nil ? L("Ответ отправлен")
            : answer == .deny ? L("Запрещено") : answer == .always ? L("Разрешено всегда") : L("Разрешено")
        server?.answer(id, answer) { [weak self] delivered in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Claude Code stopped waiting before the click: say so instead of a false tick.
                self.state.outcomes[id] = IslandOutcome(text: delivered ? text : L("Запрос уже закрыт: ответьте в сессии"), delivered: delivered)
                Timer.scheduledTimer(withTimeInterval: delivered ? 1.6 : 3, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.state.outcomes[id] = nil
                        self.ended(id)
                    }
                }
            }
        }
    }
    /// Opening a session hands its waiting request back to the session's own dialog.
    private func open(rowID: String) {
        for prompt in prompts where prompt.rowID == rowID { answer(prompt.id, .ask) }
        collapse()
        onOpen(rowID)
    }

    private func layout() {
        guard enabled, let panel else { return }
        guard let screen = NotchGeometry.preferredScreen else {
            geometry = nil
            cancelPending()
            hover.detach()
            panel.orderOut(nil)
            return
        }
        let geometry = NotchGeometry.make(screen)
        self.geometry = geometry; screenTop = screen.frame.maxY
        if state.notch != geometry.notch.size { state.notch = geometry.notch.size }
        if state.hasNotch != geometry.hasNotch { state.hasNotch = geometry.hasNotch }
        let cap = max(120, min(590, screen.frame.height * 0.76))
        if state.maxHeight != cap { state.maxHeight = cap }
        let size = state.hostSize
        let frame = CGRect(x: geometry.notch.midX - size.width / 2, y: screenTop - size.height, width: size.width, height: size.height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        // Without a housing an idle island would be a black mark on the menu bar.
        if geometry.hasNotch || state.hasSignal || state.expanded {
            if !panel.isVisible { panel.orderFrontRegardless() }
            if let view = panel.contentView, let rect = state.expanded ? expandedRect : compactRect {
                hover.attach(to: view, screenRect: rect)
            }
        } else {
            hover.detach()
            panel.orderOut(nil)
        }
    }

    /// The closed island in screen coordinates, the area that opens it.
    private var compactRect: CGRect? {
        guard let geometry, geometry.hasNotch || state.hasSignal else { return nil }
        let size = state.closedSize
        let width = size.width + 2 * IslandLayout.compactFlare
        return CGRect(x: geometry.notch.midX - width / 2, y: screenTop - size.height - 2, width: width, height: size.height + 2)
    }
    private var expandedRect: CGRect? {
        guard let geometry else { return nil }
        let size = state.openSize
        let width = size.width + 2 * IslandLayout.expandedFlare
        return CGRect(x: geometry.notch.midX - width / 2, y: screenTop - size.height, width: width, height: size.height)
    }

    // Use the same live hit test on entry and at the end of the delay. A
    // pending close must not win a race with a pointer returning to the panel.
    private func track(elapsed: Transition? = nil) {
        guard enabled, !showingSessionPanel, panel?.isVisible == true else { return }
        let point = NSEvent.mouseLocation
        let rect = state.expanded ? expandedRect : compactRect
        let inside = IslandHoverTracker.contains(point, in: rect)
        if panel?.ignoresMouseEvents == inside { panel?.ignoresMouseEvents = !inside }

        if state.expanded {
            if IslandHoverTracker.contains(point, in: rect?.insetBy(dx: -8, dy: -8)) {
                cancelPending()
                peekUntil = nil
            } else if let peekUntil, peekUntil > Date() {
                cancelPending()
            } else {
                peekUntil = nil
                if elapsed == .collapse { collapse() }
                else { schedule(.collapse, after: 0.25) }
            }
        } else if inside {
            if elapsed == .expand { expand() }
            else { schedule(.expand, after: manual.options.delay) }
        } else {
            cancelPending()
        }
    }

    private func schedule(_ transition: Transition, after delay: TimeInterval) {
        guard pendingTransition != transition else { return }
        cancelPending()
        pendingTransition = transition
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.pendingTimer === timer else { return }
                self.pendingTimer = nil
                self.pendingTransition = nil
                self.track(elapsed: transition)
            }
        }
        pendingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelPending() {
        pendingTimer?.invalidate()
        pendingTimer = nil
        pendingTransition = nil
    }

    private func navigate(_ page: IslandPage) {
        cancelPending()
        if state.page != page {
            state.select(page)
            if state.expanded { update() }
        }
        if !state.expanded { expand() }
        let inside = IslandHoverTracker.contains(NSEvent.mouseLocation, in: expandedRect)
        panel?.ignoresMouseEvents = !inside
        if page == .credits { manual.tick() }
        if !inside { peekUntil = Date().addingTimeInterval(6) }
    }

    @discardableResult func present(_ page: IslandPage) -> Bool {
        guard enabled, panel != nil else { return false }
        navigate(page)
        peekUntil = Date().addingTimeInterval(12)
        return true
    }

    private func peek() {
        guard enabled, !state.expanded else { return }
        expand()
        peekUntil = Date().addingTimeInterval(6)
    }

    private func expand() {
        guard enabled, !state.expanded, let panel else { return }
        cancelPending()
        state.now = Date()
        state.expanded = true
        update()
        panel.ignoresMouseEvents = !IslandHoverTracker.contains(NSEvent.mouseLocation, in: expandedRect)
        // Mouse events stop while the pointer rests; leaving is also checked on a timer.
        trackTimer?.invalidate()
        trackTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; self.track() }
        }
    }
    func collapse() {
        cancelPending()
        peekUntil = nil
        trackTimer?.invalidate(); trackTimer = nil
        panel?.ignoresMouseEvents = true
        guard state.expanded else { return }
        state.expanded = false
        state.select(.summary)
        layout()
    }
}
