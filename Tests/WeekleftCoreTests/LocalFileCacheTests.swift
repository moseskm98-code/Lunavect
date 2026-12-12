import XCTest
import SQLite3
@testable import WeekleftCore

/// Pollers reuse decoded local files; every change must still be observed.
final class LocalFileCacheTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalFileCache-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Replace atomically, as the hook helper and Claude Desktop do, then age the file.
    private func write(_ data: Data, to url: URL, age: TimeInterval = 60) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    func testSettledFileDecodesOnceUntilReplaced() throws {
        let file = root.appendingPathComponent("value.txt")
        let cache = LocalFileCache<String>()
        var decodes = 0
        func read() throws -> String? {
            let identity = try XCTUnwrap(LocalFileIdentity(path: file.path))
            return cache.value(for: file.path, identity: identity) {
                decodes += 1
                return try? String(contentsOf: file, encoding: .utf8)
            }
        }
        try write(Data("first".utf8), to: file)
        XCTAssertEqual(try read(), "first")
        XCTAssertEqual(try read(), "first")
        XCTAssertEqual(decodes, 1)
        try write(Data("other".utf8), to: file)
        XCTAssertEqual(try read(), "other", "An equal-size replacement has a new identity")
        XCTAssertEqual(decodes, 2)
        cache.retain([])
        XCTAssertEqual(try read(), "other")
        XCTAssertEqual(decodes, 3, "A forgotten file is decoded again")
    }

    func testPermissionRecoveryInvalidatesCachedReadFailure() throws {
        let file = root.appendingPathComponent("permissions.txt"), cache = LocalFileCache<String>()
        try write(Data("first".utf8), to: file)
        func read() throws -> String? {
            let identity = try XCTUnwrap(LocalFileIdentity(path: file.path))
            return cache.value(for: file.path, identity: identity) { try? String(contentsOf: file, encoding: .utf8) }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        XCTAssertNil(try read())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try read(), "first", "Restoring read access must recover without a content write")
    }

    func testSameSizeRewriteWithRestoredModificationTimeInvalidatesCache() throws {
        let file = root.appendingPathComponent("restored-mtime.txt"), cache = LocalFileCache<String>()
        try write(Data("first".utf8), to: file)
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        func read() throws -> String? {
            let identity = try XCTUnwrap(LocalFileIdentity(path: file.path))
            return cache.value(for: file.path, identity: identity) { try? String(contentsOf: file, encoding: .utf8) }
        }
        XCTAssertEqual(try read(), "first")
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("other".utf8)); try handle.close()
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        XCTAssertEqual(try read(), "other", "A same-size rewrite with restored mtime still changed the file")
    }

    func testUnchangedFileRecoversAfterTransientDecodeFailureAndClockRollback() throws {
        let file = root.appendingPathComponent("temporary-failure.txt")
        try write(Data("healthy".utf8), to: file)
        let identity = try XCTUnwrap(LocalFileIdentity(path: file.path)), now = Date()
        for recoveredAt in [now.addingTimeInterval(60), now.addingTimeInterval(-10)] {
            let cache = LocalFileCache<String>()
            var attempts = 0
            XCTAssertNil(cache.value(for: file.path, identity: identity, now: now) { attempts += 1; return nil })
            // Avoid retrying every poll, but never cache a transient read failure
            // forever when filesystem metadata did not change.
            XCTAssertNil(cache.value(for: file.path, identity: identity, now: now.addingTimeInterval(1)) { attempts += 1; return "healthy" })
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(cache.value(for: file.path, identity: identity, now: recoveredAt) { attempts += 1; return "healthy" }, "healthy")
            XCTAssertEqual(attempts, 2)
        }
    }

    func testRecentlyModifiedFileIsNeverReused() throws {
        let file = root.appendingPathComponent("recent.txt")
        try Data("value".utf8).write(to: file)
        let cache = LocalFileCache<String>()
        var decodes = 0
        for _ in 0..<3 {
            let identity = try XCTUnwrap(LocalFileIdentity(path: file.path))
            _ = cache.value(for: file.path, identity: identity) { decodes += 1; return "value" }
        }
        XCTAssertEqual(decodes, 3)
        XCTAssertNil(LocalFileIdentity(path: root.appendingPathComponent("missing").path))
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(LocalFileIdentity(path: link.path), "Links are not followed")
    }

    func testHookRecordsFollowNewEventsAndRemovedFiles() throws {
        func event(_ name: String) -> Data {
            Data(#"{"session_id":"cache-session","hook_event_name":"\#(name)","cwd":"/tmp/project"}"#.utf8)
        }
        try SessionHooks.capture(event("UserPromptSubmit"), provider: .claude, at: root)
        let file = root.appendingPathComponent("claude-cache-session.json")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: file.path)
        XCTAssertEqual(SessionHooks.load(at: root).map(\.phase), [.running])
        XCTAssertEqual(SessionHooks.load(at: root).map(\.phase), [.running])
        try SessionHooks.capture(event("Stop"), provider: .claude, at: root)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: file.path)
        XCTAssertEqual(SessionHooks.load(at: root).map(\.phase), [.ready])
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(SessionHooks.load(at: root), [])
    }

    func testPollReaderSeesAtomicUpdatesImmediatelyAndRechecksQuietFiles() throws {
        let reader = SessionHooks.PollReader(directory: root)
        let start = Date()
        func capture(_ name: String) throws {
            let event = Data(#"{"session_id":"fixture","hook_event_name":"\#(name)","cwd":"/sample"}"#.utf8)
            try SessionHooks.capture(event, provider: .codex, at: root)
        }
        try capture("UserPromptSubmit")
        XCTAssertEqual(reader.read(now: start).map(\.phase), [.running])
        XCTAssertEqual(reader.read(now: start + 1).map(\.phase), [.running])
        try capture("Stop")
        XCTAssertEqual(reader.read(now: start + 1).map(\.phase), [.ready])
        let file = root.appendingPathComponent("codex-fixture.json")
        let bytes = try Data(contentsOf: file)
        try Data().write(to: file)
        XCTAssertTrue(reader.read(now: start + 12).isEmpty)
        try bytes.write(to: file)
        XCTAssertEqual(reader.read(now: start).map(\.phase), [.ready])
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(reader.read(now: start).isEmpty)
    }

    func testHookRecordReplacedByLinkAndRestored() throws {
        let event = Data(#"{"session_id":"linked","hook_event_name":"UserPromptSubmit","cwd":"/tmp/project"}"#.utf8)
        try SessionHooks.capture(event, provider: .codex, at: root)
        let file = root.appendingPathComponent("codex-linked.json")
        let original = root.appendingPathComponent("saved-record")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: file.path)
        XCTAssertEqual(SessionHooks.load(at: root).map(\.sessionID), ["linked"])
        try FileManager.default.moveItem(at: file, to: original)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: original)
        XCTAssertEqual(SessionHooks.load(at: root), [])
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: original, to: file)
        XCTAssertEqual(SessionHooks.load(at: root).map(\.sessionID), ["linked"])
    }

    func testFolderClassificationIsScopedToPollAndProvider() throws {
        let home = root.resolvingSymlinksInPath()
        let link = home.appendingPathComponent("memories")
        let first = home.appendingPathComponent("first"), second = home.appendingPathComponent("second")
        for dir in [first, second] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let now = Date()
        func row(_ id: String, _ path: String, _ provider: ProviderID = .codex) -> AgentSession {
            AgentSession(provider: provider, sessionID: id, title: "", cwd: path, phase: .running,
                         updatedAt: now, observedAt: now, evidence: .hook)
        }
        let rows = [row("a", first.path), row("b", first.path), row("c", first.path, .claude),
                    row("d", first.path + "-extra"), row("e", second.path + "/nested")]
        func children() -> [String] {
            CodexSessionMetadata.markingSubagents(in: rows, at: home).filter { $0.isCodexSubagent == true }.map(\.sessionID)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        XCTAssertEqual(children(), ["a", "b"])
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second)
        XCTAssertEqual(children(), ["e"])
    }

    func testDesktopTitleChangeIsReadAfterCaching() throws {
        let workspace = root.appendingPathComponent("account/workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = workspace.appendingPathComponent("local_cache-route.json")
        for title in ["First title", "Second title"] {
            try write(JSONSerialization.data(withJSONObject: ["cliSessionId": "cache-id", "title": title]), to: file)
            XCTAssertEqual(ClaudeSessionMetadata.titles(for: ["cache-id"], at: root), ["cache-id": title])
            XCTAssertEqual(ClaudeSessionMetadata.titles(for: ["cache-id"], at: root), ["cache-id": title])
        }
        try write(JSONSerialization.data(withJSONObject: ["cliSessionId": "cache-id", "title": "Second title", "isArchived": true]), to: file)
        XCTAssertEqual(ClaudeSessionMetadata.records(for: ["cache-id"], at: root).count, 0)
    }

    func testThreadRecordedAfterFirstLookupIsClassified() throws {
        let path = root.appendingPathComponent("state_5.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE threads(id TEXT,title TEXT,source TEXT); INSERT INTO threads VALUES ('parent','Parent','vscode');", nil, nil, nil), SQLITE_OK)
        let start = Date()
        XCTAssertEqual(CodexSessionMetadata.subagentIDs(for: ["parent", "late-child"], at: root, now: start), [])
        XCTAssertEqual(sqlite3_exec(db, #"INSERT INTO threads VALUES ('late-child','Child','{"subagent":{"review":{}}}');"#, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(CodexSessionMetadata.subagentIDs(for: ["parent", "late-child"], at: root, now: start.addingTimeInterval(5)), [],
                       "A missing thread is not queried on every poll")
        XCTAssertEqual(CodexSessionMetadata.subagentIDs(for: ["parent", "late-child"], at: root, now: start.addingTimeInterval(31)), ["late-child"])
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM threads;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(CodexSessionMetadata.subagentIDs(for: ["late-child"], at: root, now: start.addingTimeInterval(32)), ["late-child"],
                       "A recorded origin is immutable and served without the database")
    }
}
