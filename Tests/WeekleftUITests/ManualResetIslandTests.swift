import AppKit
import XCTest
import WeekleftCore
import UserNotifications
@testable import Weekleft

final class ManualResetIslandTests: XCTestCase {
    let end = ISO8601DateFormatter().date(from: "2030-04-04T05:30:00Z")!
    func balance(_ dates: [Date]) -> ManualResetBalance {
        let credits: [[String: Any]] = dates.enumerated().map { index, date in
            ["id": String(index), "expiresAt": date.timeIntervalSince1970, "status": "available"]
        }
        return ManualResetBalance(["availableCount": dates.count, "credits": credits])!
    }
    func testMorningScheduleAndTokens() throws {
        let credits = balance([end]).credits
        let plan = ResetAlarm.plan(credits, options: IslandOptions(), snoozes: [:], now: end - 8 * 86400)
        XCTAssertEqual(plan.map { Int(end.timeIntervalSince($0.when)) }, [259200,86400,52200,21600,3600])
        XCTAssertEqual(Set(plan.map(\.key)).count, 5)
        for alarm in plan {
            let trigger = try XCTUnwrap(alarm.request.trigger as? UNCalendarNotificationTrigger)
            XCTAssertEqual(trigger.dateComponents.timeZone, ResetAlarm.zone)
        }
    }
    func testConsumptionAndSnooze() {
        let credit = balance([end]).credits
        let key = ResetAlarm.token(credit[0].id)
        let now = end - 1800
        let plan = ResetAlarm.plan(credit, options: IslandOptions(), snoozes: [key: now + 600], now: now)
        XCTAssertEqual(plan.map(\.when), [now + 600])
        XCTAssertTrue(ResetAlarm.plan(credit, options: IslandOptions(), snoozes: [key:end + 1], now: now).isEmpty)
        XCTAssertTrue(ResetAlarm.plan([], options: IslandOptions(), snoozes: [key:now + 60], now: now).isEmpty)
        XCTAssertTrue(ResetAlarm.plan(credit, options: IslandOptions(), snoozes: [:], now: end).isEmpty)
    }
    func testOnlyKnownExpirationsAndEarliestFirst() throws {
        let unknown = try XCTUnwrap(ManualResetBalance(["availableCount": 2, "credits": NSNull()]))
        XCTAssertEqual(unknown.count, 2)
        XCTAssertTrue(unknown.credits.isEmpty)
        XCTAssertNil(ManualResetBalance(NSNull()))
        XCTAssertEqual(balance([end+86400,end]).credits.first?.expiry, end)
        let data: [String:Any] = ["rateLimits":["primary":["usedPercent":31,"windowDurationMins":10080]],
                                  "rateLimitResetCredits":["availableCount":0,"credits":[]]]
        let snapshot = try UsageParser.codex(data)
        XCTAssertEqual(snapshot.manualResets?.count, 0)
        let copy = try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(copy, snapshot)
    }
    @MainActor func testShortSummaryAndHeightCap() {
        let state = IslandState()
        state.summary.rows = (1...30).map { IslandRow(id: String($0), title: "Test", activity: "Error", phase: .failed, provider: .codex, since: nil) }
        XCTAssertTrue(state.summary.hasSignal)
        XCTAssertEqual(state.briefRows.count, 2)
        state.page = .jobs
        state.maxHeight = 400
        XCTAssertEqual(state.openSize.height, 400)
    }
    @MainActor func testHostRemainsStableWhileNavigating() {
        let state = IslandState()
        let original = state.hostSize
        state.expanded = true
        for page in [IslandPage.jobs, .credits, .credits, .options, .options, .credits, .summary] {
            state.select(page)
            XCTAssertEqual(state.hostSize, original)
            XCTAssertTrue(state.expanded)
            XCTAssertEqual(state.page, page)
            if page == .options { XCTAssertEqual(state.previousTab, IslandPage.credits) }
        }
        state.select(.jobs)
        state.select(.options)
        XCTAssertEqual(state.previousTab, IslandPage.jobs)
    }
    func testConfirmationLeavesSummaryButStaysInResets() throws {
        let post = ResetPost(id: "test", resetType: "automatic", announcedAt: end,
                             scheduledFor: nil, text: "Reset", source: nil)
        let feed = ResetFeed(latestReset: post, scheduledReset: nil, activeWatch: nil,
                             stats: .init(total: 1, avgIntervalDays: nil))
        let event = try XCTUnwrap(ResetNotice.make(feed: feed, confirmedID: post.id, now: end + 100))
        XCTAssertEqual(event.kind, .confirmed)
        XCTAssertEqual(event.forSummary(at: end + 1799), event)
        XCTAssertNil(event.forSummary(at: end + 1800))
        let restored = try XCTUnwrap(ResetNotice.make(feed: feed, confirmedID: post.id, now: end + 3600))
        XCTAssertEqual(restored, event)
        XCTAssertNil(restored.forSummary(at: end + 3600))
        let pending = try XCTUnwrap(ResetNotice.make(feed: feed, confirmedID: nil, now: end + 3600))
        XCTAssertEqual(pending.forSummary(at: end + 3600), pending)
        XCTAssertNil(ResetNotice.make(feed: feed, confirmedID: post.id, now: end + 86400))
    }
    func testAutoResetTimeBoundaries() throws {
        let c = balance([end]).credits[0]
        XCTAssertFalse(CodexProvider.isDue(c, at: end - 601))
        XCTAssertTrue(CodexProvider.isDue(c, at: end - 600))
        XCTAssertTrue(CodexProvider.isDue(c, at: end - 1))
        XCTAssertFalse(CodexProvider.isDue(c, at: end))
        XCTAssertFalse(CodexProvider.isDue(c, at: end + 1))
        let unknown = try XCTUnwrap(ManualResetBalance(["availableCount":1, "credits":[["id":"1","status":"available"]]]))
        XCTAssertFalse(CodexProvider.isDue(unknown.credits[0], at: end))
    }

    @MainActor func testAutoResetScheduleAndPersistence() throws {
        let suite = "lunavect-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let monitor = ManualResetMonitor(defaults: defaults)
        XCTAssertFalse(monitor.autoApply)
        monitor.autoApply = true
        XCTAssertTrue(ManualResetMonitor(defaults: defaults).autoApply)
        monitor.autoApply = false
        XCTAssertFalse(ManualResetMonitor(defaults: defaults).autoApply)
        let ledger = AutoResetLedger(defaults: defaults)
        let items = balance([end, end+3600]).credits
        XCTAssertEqual(ledger.next(in: items, now: end-900, retries: [:])?.when, end-600)
        XCTAssertEqual(ledger.next(in: items, now: end-60, retries: [items[0].id:end-30])?.when, end-30)
        let key = ledger.attempt(for: items[0])
        let restored = AutoResetLedger(defaults: defaults)
        XCTAssertEqual(restored.attempt(for: items[0]), key)
        XCTAssertFalse(restored.attempt(for: items[1]) == key)
        ledger.finish(items[0])
        XCTAssertEqual(restored.next(in: items, now: end-100, retries: [:])?.credit, items[1])
        XCTAssertNil(restored.next(in: items, now: end+3601, retries: [:]))
        XCTAssertNil(restored.next(in: [], now: end-30, retries: [:]))
    }
    func testMovedCodexAndUpdateDetection() throws {
        let fm = FileManager.default
        let box = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: box) }
        let app = box.appendingPathComponent("ChatGPT.app")
        let info = app.appendingPathComponent("Contents/Info.plist")
        let file = app.appendingPathComponent("Contents/Resources/NewLocation/codex")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let props = ["CFBundleIdentifier":"com.openai.codex","CFBundleVersion":"1"]
        try PropertyListEncoder().encode(props).write(to: info)
        let old = app.appendingPathComponent("Contents/Resources/old/codex").path
        let first = CodexInstallation.stamp(old)
        XCTAssertNil(CodexInstallation.locate(configured: old, roots: [app.path]))
        try Data("#!/bin/sh\\nexit 1".utf8).write(to: file)
        try fm.setAttributes([.posixPermissions:0o700], ofItemAtPath: file.path)
        XCTAssertNil(CodexInstallation.locate(configured: old, roots: [app.path]))
        XCTAssertEqual(CodexInstallation.locate(configured: old, roots: [app.path], verify: { $0 == file }), file.path)
        XCTAssertNil(CodexInstallation.locate(configured: "/custom/missing", roots: [app.path], verify: { _ in true }))
        XCTAssertEqual(first, CodexInstallation.stamp(old))
        try PropertyListEncoder().encode(["CFBundleIdentifier":"com.openai.codex","CFBundleVersion":"2"]).write(to: info, options:.atomic)
        XCTAssertFalse(first == CodexInstallation.stamp(old))
        try fm.removeItem(at:file)
        try fm.createSymbolicLink(at: file, withDestinationURL: URL(fileURLWithPath:"/bin/sh"))
        XCTAssertNil(CodexInstallation.locate(configured: old, roots: [app.path], verify: { _ in true }))
    }

    func testHealthReadsAndUnknownCreditDetails() {
        var r = UsageSnapshot(provider: .codex, unlimited: true)
        XCTAssertEqual(CodexInstallation.problem(nil), .account)
        XCTAssertEqual(CodexInstallation.problem(r), .details)
        r.manualResets = balance([])
        XCTAssertNil(CodexInstallation.problem(r))
        r.manualResets = balance([end])
        XCTAssertNil(CodexInstallation.problem(r))
        r.manualResets = ManualResetBalance(["availableCount":1, "credits":NSNull()])
        XCTAssertEqual(CodexInstallation.problem(r), .details)
        r.issue = "signed out"
        XCTAssertEqual(CodexInstallation.problem(r), .account)
    }
    @MainActor func testSessionMetricsAndFallback() {
        let sample = SessionTokenUsage(total: 93_000_000, share: (5.5, 2.9))
        XCTAssertTrue(sample.tokenLabel.contains("93"))
        XCTAssertEqual(sample.weekLabel, "≈" + TokenMonitorView.percent(5.5) + " недели")
        XCTAssertEqual(sample.paceLabel, "≈" + TokenMonitorView.percent(2.9) + "/ч")
        XCTAssertTrue(sample.detail.contains(TokenMonitorView.percent(2.9)))
        let small = SessionTokenUsage(total: 1520, share: (0.03, 0.02))
        XCTAssertTrue(small.paceLabel?.hasPrefix("<") == true)
        let unknown = SessionTokenUsage(total: 1520, share: nil)
        XCTAssertNil(unknown.paceLabel)
        XCTAssertNil(unknown.weekLabel)
        XCTAssertFalse(unknown.tokenLabel.isEmpty)
    }

    @MainActor func testOnlyDetailedRowsGainUsageHeight() {
        let state = IslandState()
        state.summary.rows = (1...2).map { IslandRow(id: String($0), title: "Session", activity: "Working", phase: .running, provider: .codex, since: nil) }
        let brief = state.openSize
        state.select(.jobs)
        let baseline = state.openSize.height
        state.shares["1"] = SessionTokenUsage(total: 93_000_000, share: (5.5, 2.9))
        XCTAssertEqual(state.openSize.height, baseline + IslandLayout.usageHeight)
        state.shares["2"] = SessionTokenUsage(total: 100, share: nil)
        XCTAssertEqual(state.openSize.height, baseline + 2 * IslandLayout.usageHeight)
        state.select(.summary)
        XCTAssertEqual(state.openSize, brief)
    }
    @MainActor func testPublicResetFeedRequiresOptIn() throws {
        let suite = "lunavect-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let resets = CodexResets(defaults: defaults)
        XCTAssertFalse(resets.feedEnabled)
        defaults.set(false, forKey: CodexResets.notificationKey)
        resets.update(snapshot: nil, enabled: true, offline: true, now: end)
        resets.feedEnabled = true
        XCTAssertTrue(CodexResets(defaults: defaults).feedEnabled)
        resets.feedEnabled = false
        XCTAssertFalse(CodexResets(defaults: defaults).feedEnabled)
        XCTAssertNil(resets.notice)
        XCTAssertNil(resets.summaryNotice)
    }
    @MainActor func testHoverPaceIncludesAllActiveChatsWithoutChangingSize() throws {
        let state = IslandState()
        state.limits = [IslandLimit(provider: .codex, week: "94%", fiveHour: "—", remaining: 94)]
        func row(_ id: String, _ phase: SessionPhase, _ provider: ProviderID = .codex) -> IslandRow {
            IslandRow(id: id, title: "Test", activity: "Working", phase: phase, provider: provider, since: nil)
        }
        state.summary.rows = [row("a", .running), row("b", .permission), row("c", .input),
                              row("d", .ready), row("e", .failed), row("f", .running, .claude)]
        let geometry = [state.closedSize, state.openSize, state.hostSize]
        XCTAssertNil(state.activePace)
        for id in ["a","b","c","d","e","f"] {
            state.shares[id] = SessionTokenUsage(total: 100, share: (4.4, 1.24))
        }
        XCTAssertNil(state.activePace, "The closed notch must not display a burn rate")
        state.expanded = true
        XCTAssertEqual(state.briefRows.count, 2)
        XCTAssertTrue(abs((try XCTUnwrap(state.activePace)) - 3.72) < 0.00001)
        XCTAssertEqual([state.closedSize, state.openSize, state.hostSize], geometry)
        state.summary.rows.append(row("a", .running))
        XCTAssertTrue(abs((try XCTUnwrap(state.activePace)) - 3.72) < 0.00001)
        state.select(.jobs)
        XCTAssertTrue(abs((try XCTUnwrap(state.activePace)) - 3.72) < 0.00001)
        state.expanded = false
        XCTAssertNil(state.activePace)
        state.expanded = true
        state.limits[0].remaining = nil
        XCTAssertNil(state.activePace)
    }
    @MainActor func testForecastUsesUnroundedActiveRatesAndKeepsGeometry() {
        let state = IslandState()
        state.now = end
        state.limits = [IslandLimit(provider:.codex,week:"92%",fiveHour:"—",remaining:92,resetsAt:end + 86400)]
        state.summary.rows = [IslandRow(id:"a",title:"A",activity:"Working",phase:.running,provider:.codex,since:nil),
                              IslandRow(id:"b",title:"B",activity:"Working",phase:.running,provider:.codex,since:nil)]
        let size = [state.closedSize,state.openSize,state.hostSize]
        state.shares["a"] = SessionTokenUsage(total:100,share:(3.7,2.7))
        state.shares["b"] = SessionTokenUsage(total:110,share:(4.1,2.4))
        XCTAssertNil(state.forecast)
        state.expanded = true
        XCTAssertEqual(state.forecast?.compact,"≈18 ч 2 м")
        state.limits[0].resetsAt = end + 600
        XCTAssertEqual(state.forecast?.compact,"до сброса")
        state.shares["b"] = nil
        XCTAssertNil(state.forecast)
        XCTAssertNil(IslandForecast.make(remaining: 25, pace: 0, reset: nil, now: end))
        XCTAssertNil(IslandForecast.make(remaining: 25, pace: 4, reset: end, now: end))
        XCTAssertNil(IslandForecast.make(remaining: nil, pace: 5, reset: nil, now: end))
        XCTAssertEqual(size,[state.closedSize,state.openSize,state.hostSize])
    }
    @MainActor func testMonitorOnlyCountsActiveSessions() {
        func session(_ id: String, _ phase: SessionPhase, _ provider: ProviderID = .codex) -> AgentSession {
            var item = AgentSession(provider: provider, sessionID: id, title: id, cwd: "/fixture", client: .desktop,
                                    phase: phase, updatedAt: end, observedAt: end, evidence: .hook)
            if phase == .running { item.turnStartedAt = end - 60 }
            return item
        }
        let a = session("a", .running), b = session("b", .permission)
        let done = session("done", .ready), other = session("c", .running, .claude)
        let rates = [a.id: 1.25, b.id: 2.25, done.id: 10, other.id: 50]
        XCTAssertEqual(TokenMonitorRow.activeRate(.codex, sessions: [a, b, a, done, other], now: end) { rates[$0] }, 3.5)
        XCTAssertNil(TokenMonitorRow.activeRate(.codex, sessions: [a, b], now: end) { $0 == a.id ? 1 : nil })
        XCTAssertEqual(TokenMonitorRow.activeRate(.codex, sessions: [done, other], now: end) { rates[$0] }, 0)
        XCTAssertEqual(TokenMonitorRow.activeRate(.codex, sessions: [a, b], now: end) { $0 == a.id ? 1 : 0 }, 1)
        XCTAssertNil(TokenMonitorRow.activeRate(.codex, sessions: [a], now: end) { _ in .infinity })
    }

    func testPartialCreditResponsesPreserveOutstandingReminders() throws {
        let known = balance([end])
        let plan = ResetAlarm.plan(known.credits, options: IslandOptions(), snoozes: [:], now: end - 7200)
        let keys = plan.map(\.key)
        XCTAssertEqual(keys.count, 1)
        let partial = try XCTUnwrap(ManualResetBalance(["availableCount": 1, "credits": NSNull()]))
        XCTAssertFalse(partial.hasCompleteDetails)
        XCTAssertTrue(ResetAlarm.obsolete(keys, planned: [], balance: partial, connected: true).isEmpty)
        XCTAssertEqual(ResetAlarm.obsolete(keys, planned: [], balance: partial, connected: false), keys)
        XCTAssertEqual(ResetAlarm.obsolete(keys + ["other"], planned: [], balance: balance([]), connected: true), keys)
        XCTAssertTrue(ResetAlarm.obsolete(keys, planned: plan, balance: known, connected: true).isEmpty)
        XCTAssertEqual(ResetAlarm.obsolete(keys, planned: [], balance: known, connected: true), keys)
    }

    func testMalformedCreditCannotBlockAnotherAutomaticReset() throws {
        let rows: [[String:Any]] = [
            ["id":"  ", "status":"available", "expiresAt":end.timeIntervalSince1970],
            ["id":"valid", "status":"available", "expiresAt":end.timeIntervalSince1970 + 1]
        ]
        XCTAssertNil(ManualResetBalance(["availableCount": 0.1, "credits": rows]))
        let fresh = try XCTUnwrap(ManualResetBalance(["availableCount": 1, "credits": rows]))
        XCTAssertEqual(fresh.credits.map(\.id), ["valid"])
        XCTAssertTrue(fresh.hasCompleteDetails)
        let bad = try XCTUnwrap(ManualResetBalance(["availableCount": 1, "credits": [
            ["id":"known", "status":"available", "expiresAt":true] as [String:Any]
        ]]))
        XCTAssertFalse(bad.hasCompleteDetails)
        XCTAssertNil(bad.credits.first?.expiry)
    }

    @MainActor func testHoverAreaFollowsPanelAndUsesAppKitSelectors() {
        let window = NSPanel(contentRect: NSRect(x: 150, y: 200, width: 480, height: 608),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.ignoresMouseEvents = true
        let view = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
        window.contentView = view
        let tracker = IslandHoverTracker()
        XCTAssertTrue(tracker.responds(to: #selector(NSResponder.mouseEntered(with:))))
        XCTAssertTrue(tracker.responds(to: #selector(NSResponder.mouseExited(with:))))
        let compact = NSRect(x: 100, y: 578, width: 280, height: 30)
        for _ in 0..<3 { tracker.attach(to: view, screenRect: window.convertToScreen(compact)) }
        XCTAssertEqual(view.trackingAreas.filter { $0.owner === tracker }.map(\.rect), [compact])
        let expanded = NSRect(x: 20, y: 408, width: 440, height: 200)
        tracker.attach(to: view, screenRect: window.convertToScreen(expanded))
        XCTAssertEqual(view.trackingAreas.filter { $0.owner === tracker }.map(\.rect), [expanded])
        tracker.detach()
        XCTAssertTrue(view.trackingAreas.allSatisfy { $0.owner !== tracker })
    }
}
