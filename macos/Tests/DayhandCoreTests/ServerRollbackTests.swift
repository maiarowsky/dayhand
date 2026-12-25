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
    @Test func editsOfTheNextOccurrenceSurviveWhenTheCompletedTaskIsSentAgain() async throws {
        let (repo, engine) = try setUp()
        _ = server.addElsewhere("Before backup")
        let daily = server.addElsewhere("Water the plants", dueDate: "2026-10-22")
        server.editElsewhere(daily, ["repeat": RepeatRule(every: .day).wire])
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        try await repo.complete(daily)
        let next = try #require(try await repo.allTasks().first { $0.title == "Water the plants" && $0.status == .todo })
        try await repo.rename(next.localId, to: "Water the tomatoes")
        try await repo.complete(next.localId)
        let third = try #require(try await repo.allTasks().first { $0.title == "Water the tomatoes" && $0.status == .todo })
        try await repo.rename(third.localId, to: "Water the roses")
        server.purge(daily)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        let expected = ["Before backup", "Water the plants", "Water the roses", "Water the tomatoes"]
        #expect(server.allTasks.compactMap { $0["title"]?.string }.sorted() == expected)
        #expect(server.allTasks.filter { $0["status"] == "done" }.compactMap { $0["title"]?.string }.sorted() == ["Water the plants", "Water the tomatoes"])
        #expect(server.task(titled: "Water the roses")?["dueDate"] == "2026-10-24")
        #expect(try await repo.allTasks().map(\.title).sorted() == expected)
        #expect(try await repo.pendingOps().isEmpty)
    }

    @Test(arguments: [false, true])
    func theLastNowStaysWhenAnOlderNowTaskIsSentAgain(_ cleared: Bool) async throws {
        let (repo, engine) = try setUp()
        let last = server.addElsewhere("Last now")
        let older = server.addElsewhere("Older now")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        try await repo.setNow(older)
        if cleared { try await repo.clearNow() } else { try await repo.setNow(last) }
        server.purge(older)
        await engine.round()

        #expect(server.allTasks.filter { $0["isNow"] == true }.map { $0["title"] } == (cleared ? [] : ["Last now"]))
        #expect(server.task(titled: "Older now")?["status"] == "doing")
        #expect(try await repo.allTasks().filter(\.isNow).map(\.title) == (cleared ? [] : ["Last now"]))
    }

    @Test(arguments: [false, true])
    func aServerThatKnowsNoneOfTheTasksRemovesNothingAndGetsNothing(_ anotherDeployment: Bool) async throws {
        let (repo, engine) = try setUp()
        let first = server.addElsewhere("First")
        let second = server.addElsewhere("Second")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        try await repo.rename(first, to: "First, edited offline")
        if anotherDeployment {
            server.becomeAnotherDeployment()
        } else {
            server.purge(first)
            server.purge(second)
        }
        let before = try await repo.allTasks()

        clock.advance(31 * Self.dayMs)
        for _ in 0..<2 {
            #expect(await engine.round() == .offline(SyncEngine.unknownPlan))
            #expect(try await repo.allTasks() == before)
            #expect(try await repo.pendingOps().map(\.mutation) == [Mutations.update])
            #expect(server.allTasks.isEmpty)
        }
    }
}
