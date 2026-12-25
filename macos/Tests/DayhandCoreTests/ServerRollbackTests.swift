import Foundation
import Testing
@testable import DayhandCore

/// A server rolled back to an older backup: tasks added after the backup must not disappear, while tasks truly
/// deleted through the 30-day trash must never come back.
struct ServerRollbackTests {
    static let dayMs: Int64 = 24 * 60 * 60 * 1000
    let clock = TestClock(utc("2026-10-22T09:00"))
    let server = FakeServer()

    func setUp() throws -> (TaskRepository, SyncEngine) {
        let clock = clock, ids = TestIds()
        server.clock = { clock.now }
        let repo = TaskRepository(database: try AppDatabase.inMemory(), clock: { clock.now }, newId: { ids.next() })
        let tokens = DeviceTokens(
            serverUrl: FakeServer.site, deviceToken: FakeServer.deviceToken, api: PairingAPI(transport: server),
            onRevoked: {}, clock: { clock.now }
        )
        let remote = ConvexRemote(deploymentUrl: FakeServer.cloud, tokens: tokens, transport: server)
        let engine = SyncEngine(repository: repo, sender: remote, source: remote, onStatus: { _ in })
        return (repo, engine)
    }

    @Test func aTaskAddedAfterTheBackupSurvivesARollbackAndReturnsToTheServer() async throws {
        let (repo, engine) = try setUp()
        let kept = server.addElsewhere("Before backup", dueDate: "2026-10-22")
        let added = server.addElsewhere("After backup", dueDate: "2026-10-23")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.allTasks().map(\.title).sorted() == ["After backup", "Before backup"])

        // The server is rolled back to the backup taken before "After backup" existed.
        clock.advance(60 * 60 * 1000)
        server.purge(added)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        #expect(try await repo.allTasks().map(\.title).sorted() == ["After backup", "Before backup"])
        #expect(server.allTasks.compactMap { $0["title"]?.string }.sorted() == ["After backup", "Before backup"])
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.task(titled: "Before backup")?["id"]?.string == kept)
    }

    @Test func aPendingEditToATaskMissingAfterRollbackSurvivesAndReachesTheServer() async throws {
        let (repo, engine) = try setUp()
        _ = server.addElsewhere("Before backup")
        let added = server.addElsewhere("After backup")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        try await repo.rename(added, to: "After backup, edited offline")
        clock.advance(60 * 60 * 1000)
        server.purge(added)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        #expect(try await repo.allTasks().map(\.title).sorted() == ["After backup, edited offline", "Before backup"])
        #expect(server.allTasks.compactMap { $0["title"]?.string }.sorted() == ["After backup, edited offline", "Before backup"])
        #expect(try await repo.pendingOps().isEmpty)
    }

    @Test func aTaskTrashedAndThenPurgedDoesNotComeBack() async throws {
        let (repo, engine) = try setUp()
        _ = server.addElsewhere("Kept")
        let trashed = server.addElsewhere("Deleted on purpose")
        server.editElsewhere(trashed, ["deletedAt": .of(clock.now)], action: "delete")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.task(trashed)?.inTrash == true)

        clock.advance(31 * Self.dayMs)
        server.purge(trashed)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        #expect(try await repo.allTasks().map(\.title) == ["Kept"])
        #expect(server.allTasks.compactMap { $0["title"]?.string } == ["Kept"])
    }

    @Test func aTaskPurgedWhileThisMacWasOfflineMoreThan30DaysDoesNotComeBack() async throws {
        let (repo, engine) = try setUp()
        _ = server.addElsewhere("Kept")
        let gone = server.addElsewhere("Trashed and purged while away")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        clock.advance(31 * Self.dayMs)
        server.purge(gone)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        #expect(try await repo.allTasks().map(\.title) == ["Kept"])
        #expect(server.allTasks.compactMap { $0["title"]?.string } == ["Kept"])
    }

    @Test func aSecondMacMatchesTheTaskTheFirstOneResentWithoutDoublingIt() async throws {
        let (mac1, engine1) = try setUp()
        let clock = clock, ids2 = TestIds()
        let mac2 = TaskRepository(database: try AppDatabase.inMemory(), clock: { clock.now }, newId: { ids2.next() })
        let tokens2 = DeviceTokens(
            serverUrl: FakeServer.site, deviceToken: FakeServer.deviceToken, api: PairingAPI(transport: server),
            onRevoked: {}, clock: { clock.now }
        )
        let remote2 = ConvexRemote(deploymentUrl: FakeServer.cloud, tokens: tokens2, transport: server)
        let engine2 = SyncEngine(repository: mac2, sender: remote2, source: remote2, onStatus: { _ in })

        _ = server.addElsewhere("Before backup")
        let added = server.addElsewhere("After backup")
        await engine1.round()
        await engine2.round()

        clock.advance(60 * 60 * 1000)
        server.purge(added)
        guard case .synced = await engine1.round() else { Issue.record("expected synced"); return }
        guard case .synced = await engine2.round() else { Issue.record("expected synced"); return }

        #expect(server.allTasks.compactMap { $0["title"]?.string }.sorted() == ["After backup", "Before backup"])
        #expect(try await mac1.allTasks().map(\.title).sorted() == ["After backup", "Before backup"])
        #expect(try await mac2.allTasks().map(\.title).sorted() == ["After backup", "Before backup"])
    }
}

/// Against a real local temporary Convex backend (never production), driven in two phases across a real DB rollback.
@Suite(.enabled(if: LiveRollbackEnv.url != nil && LiveRollbackEnv.token != nil && LiveRollbackEnv.dbPath != nil), .serialized)
struct LiveRollbackTests {
    @Test func syncAgainstLocalTemporaryBackend() async throws {
        let url = try #require(LiveRollbackEnv.url)
        let token = try #require(LiveRollbackEnv.token)
        let dbPath = try #require(LiveRollbackEnv.dbPath)
        let phase = LiveRollbackEnv.phase ?? "before"

        let db = try AppDatabase.onDisk(at: URL(fileURLWithPath: dbPath))
        let repo = TaskRepository(database: db)
        let tokens = StaticAppTokens(token: token)
        let remote = ConvexRemote(deploymentUrl: url, tokens: tokens)
        let engine = SyncEngine(repository: repo, sender: remote, source: remote, onStatus: { _ in })

        guard case .synced = await engine.round() else { Issue.record("round failed in phase \(phase)"); return }
        let titles = try await repo.allTasks().map(\.title).sorted()
        let onServer = try await remote.snapshot(knownTaskIds: []).get().tasks.map(\.title).sorted()

        if phase == "before" {
            #expect(titles == ["After backup", "Before backup", "Trashed after backup"])
        } else {
            #expect(titles == ["After backup", "Before backup"])
            #expect(onServer == ["After backup", "Before backup"])
            #expect(try await repo.pendingOps().isEmpty)
        }
    }
}

private enum LiveRollbackEnv {
    static let url = ProcessInfo.processInfo.environment["DAYHAND_ROLLBACK_URL"]
    static let token = ProcessInfo.processInfo.environment["DAYHAND_ROLLBACK_TOKEN"]
    static let dbPath = ProcessInfo.processInfo.environment["DAYHAND_ROLLBACK_DB"]
    static let phase = ProcessInfo.processInfo.environment["DAYHAND_ROLLBACK_PHASE"]
}

private struct StaticAppTokens: AppTokens {
    let token: String
    func token(forceRefresh: Bool) async -> TokenResult { .issued(token: token, expiresAt: Int64.max) }
}
