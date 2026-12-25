import Foundation
import Testing
@testable import DayhandCore

/// A server rolled back to an older backup: tasks added after the backup must not disappear, while tasks truly
/// deleted through the 30-day trash must never come back.
struct ServerRollbackTests {
    static let dayMs: Int64 = 24 * 60 * 60 * 1000
    let clock = TestClock(utc("2026-10-22T09:00"))
    let server = FakeServer()

    func setUp(transport: HTTPTransport? = nil) throws -> (TaskRepository, SyncEngine) {
        let clock = clock, ids = TestIds()
        server.clock = { clock.now }
        let repo = TaskRepository(database: try AppDatabase.inMemory(), clock: { clock.now }, newId: { ids.next() })
        return (repo, engine(repo, transport ?? server))
    }

    func remote(_ transport: HTTPTransport) -> ConvexRemote {
        let clock = clock
        let tokens = DeviceTokens(
            serverUrl: FakeServer.site, deviceToken: FakeServer.deviceToken, api: PairingAPI(transport: transport),
            onRevoked: {}, clock: { clock.now }
        )
        return ConvexRemote(deploymentUrl: FakeServer.cloud, tokens: tokens, transport: transport)
    }

    func engine(_ repo: TaskRepository, _ transport: HTTPTransport) -> SyncEngine {
        let remote = remote(transport)
        return SyncEngine(repository: repo, sender: remote, source: remote, onStatus: { _ in })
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

    @Test func changesWaitWhileTheServerDoesNotKnowThePlanAndReachTheRightOne() async throws {
        let address = SwitchingTransport(server)
        let (repo, engine) = try setUp(transport: address)
        let first = server.addElsewhere("First")
        _ = server.addElsewhere("Second")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        try await repo.setNow(first)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        let other = FakeServer()
        other.becomeAnotherDeployment()
        address.server = other
        #expect(await engine.round() == .offline(SyncEngine.unknownPlan))
        let lookUps = other.queriesSent().filter { $0 == RemoteJSON.queryTask }.count

        _ = try await repo.add(title: "Added meanwhile", dueDate: nil, dueTime: nil)
        try await repo.updateSettings(summaryTime: "07:30")
        try await repo.clearNow()
        // The second engine is the app after a restart.
        for engine in [engine, engine, self.engine(repo, address)] {
            #expect(await engine.round() == .offline(SyncEngine.unknownPlan))
            await #expect(throws: RepositoryError.self) { try await engine.addProject(name: "Garden") }
        }
        #expect(try await repo.pendingOps().map(\.mutation) == [Mutations.add, Mutations.updateSettings, Mutations.setNow])
        #expect(other.mutationsSent().isEmpty)
        #expect(other.queriesSent().filter { $0 == RemoteJSON.queryTask }.count == lookUps)

        address.server = server
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.allTasks.compactMap { $0["title"]?.string } == ["First", "Second", "Added meanwhile"])
        #expect(server.settings["summaryTime"] == "07:30")
        #expect(server.allTasks.allSatisfy { $0["isNow"] == false })
        #expect(try await repo.settings().summaryTime == "07:30")
    }

    @Test func sendingGoesOnOnceThePhoneSentTheTasksToTheNewServer() async throws {
        let address = SwitchingTransport(server)
        let (repo, engine) = try setUp(transport: address)
        let first = server.addElsewhere("First")
        let second = server.addElsewhere("Second")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        let other = FakeServer()
        other.becomeAnotherDeployment()
        address.server = other
        #expect(await engine.round() == .offline(SyncEngine.unknownPlan))
        try await repo.rename(first, to: "First, edited")
        _ = try await repo.add(title: "Added meanwhile", dueDate: nil, dueTime: nil)
        #expect(await engine.round() == .offline(SyncEngine.unknownPlan))

        // "Send to the server" on the phone: each task goes under the id it had on the first server as its client id.
        let phone = remote(other)
        for (title, id) in [("First", first), ("Second", second)] {
            _ = await phone.send(mutation: Mutations.add, args: ["title": .string(title), "clientId": .string(id)])
        }
        // The first round learns the new ids, the second sends what waited for them.
        await engine.round()
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        let expected = ["Added meanwhile", "First, edited", "Second"]
        #expect(other.allTasks.compactMap { $0["title"]?.string }.sorted() == expected)
        #expect(try await repo.allTasks().map(\.title).sorted() == expected)
        #expect(try await repo.pendingOps().isEmpty)
    }

    @Test func tasksHeldForMoreThan30DaysStayWhenTheServerKnowsOneOfThemAgain() async throws {
        let address = SwitchingTransport(server)
        let (repo, engine) = try setUp(transport: address)
        _ = server.addElsewhere("First")
        let second = server.addElsewhere("Second")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }

        let other = FakeServer()
        other.becomeAnotherDeployment()
        address.server = other
        #expect(await engine.round() == .offline(SyncEngine.unknownPlan))
        try await repo.rename(second, to: "Second, edited")
        clock.advance(31 * Self.dayMs)
        #expect(await engine.round() == .offline(SyncEngine.unknownPlan))

        server.purge(second)
        address.server = server
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.allTasks().map(\.title).sorted() == ["First", "Second, edited"])
        #expect(server.allTasks.compactMap { $0["title"]?.string }.sorted() == ["First", "Second, edited"])
        #expect(try await repo.pendingOps().isEmpty)
    }
}

/// One address behind which the server can be exchanged for another.
private final class SwitchingTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var current: FakeServer

    init(_ server: FakeServer) { current = server }

    var server: FakeServer {
        get { lock.locked { current } }
        set { lock.locked { current = newValue } }
    }

    func post(_ url: URL, json: Data, bearer: String?) async throws -> HTTPReply {
        try await server.post(url, json: json, bearer: bearer)
    }
}
