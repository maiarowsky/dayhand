import Foundation
import Testing
@testable import DayhandCore

struct ConvexRemoteTests {
    @Test func onlyARefusalWithACodeOfTheBackendIsFinal() throws {
        #expect(ConvexRemote.classify(HTTPReply(status: 200, json: ["status": "success", "value": ["id": "s1"]])) == .applied(["id": "s1"]))
        #expect(ConvexRemote.classify(HTTPReply(status: 401, body: Data())) == .unauthorized)
        #expect(ConvexRemote.classify(HTTPReply(status: 502, body: Data())) == .undecided("HTTP 502"))
        #expect(ConvexRemote.classify(HTTPReply(status: 404, body: Data("<html>".utf8))) == .undecided("HTTP 404"))
        #expect(ConvexRemote.classify(HTTPReply(status: 200, body: Data("not json".utf8))) == .undecided("unreadable answer"))
        // What a live server answers while it is paused, and to an argument it does not know.
        let paused = "[Request ID: 2987a72aead74cd6] Server Error\nCannot run functions while this deployment is paused. Resume the deployment in the dashboard settings to allow functions to run.\n"
        let unknown = "[Request ID: 3fc0d48977fe961d] Server Error\nArgumentValidationError: Object contains extra field `color` that is not in the validator.\n"
        for message in [paused, unknown] {
            #expect(ConvexRemote.classify(HTTPReply(status: 200, json: ["status": "error", "errorMessage": .string(message)])) == .undecided(message))
        }

        func answer(_ code: String) -> SendResult {
            ConvexRemote.classify(HTTPReply(status: 200, json: ["status": "error", "errorMessage": "x", "errorData": ["code": .string(code), "message": "No"]]))
        }
        let codes = try Self.backendCodes()
        #expect(codes.count >= 8)
        for code in codes { #expect(answer(code) == (code == "unauthenticated" ? .unauthorized : .rejected("No")), "\(code)") }
        #expect(answer("a_code_of_a_later_server") == .undecided("No"))
    }

    /// `ErrorCode` as the backend declares it.
    private static func backendCodes() throws -> [String] {
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { repository.deleteLastPathComponent() }
        let core = try String(contentsOf: repository.appendingPathComponent("backend/convex/lib/core.ts"), encoding: .utf8)
        let declaration = try #require(core.components(separatedBy: "export type ErrorCode =").last?.components(separatedBy: ";").first)
        return declaration.components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
    }

    @Test func aConvexErrorRefusalComesBackInTheServersWordsWithoutTheStackTrace() {
        // What a live 0.13 deployment answers when `fail(...)` throws a ConvexError.
        let raw = "[Request ID: 8e01d82b9dfe54f2] Server Error\nUncaught ConvexError: {\"code\":\"invalid_argument\",\"message\":\"A project named \\\"Taken\\\" already exists\"}\n    at fail (../../convex/lib/core.ts:50:0)\n"
        let reply = HTTPReply(status: 560, json: [
            "status": "error", "errorMessage": .string(raw),
            "errorData": ["code": "invalid_argument", "message": "A project named \"Taken\" already exists"],
        ])
        #expect(ConvexRemote.classify(reply) == .rejected("A project named \"Taken\" already exists"))
    }

    @Test func theRequestIsTheConvexHTTPAPIsShape() {
        let body = JSONValue.decode(ConvexRemote.requestBody(path: "app:add", args: ["title": "Milk", "interval": 1]))
        #expect(body == ["path": "app:add", "format": "convex_encoded_json", "args": [["title": "Milk", "interval": 1]]])
        // Whole numbers go out as integers, not `1.0`.
        #expect(ConvexRemote.requestBody(path: "p", args: ["n": 1]).contains("\"n\":1}"))
    }

    @Test func aRefusedTokenIsRefreshedAndTheCallTriedOnceMore() async {
        let server = FakeServer()
        let tokens = DeviceTokens(serverUrl: FakeServer.site, deviceToken: FakeServer.deviceToken, api: PairingAPI(transport: server), onRevoked: {})
        let remote = ConvexRemote(deploymentUrl: FakeServer.cloud, tokens: tokens, transport: server)
        guard case .applied = await remote.send(mutation: Mutations.add, args: ["title": "First"]) else { Issue.record("not applied"); return }
        server.expireTokens()
        guard case .applied = await remote.send(mutation: Mutations.add, args: ["title": "Second"]) else { Issue.record("not applied"); return }
        let bearers = server.requests.filter { $0.path == "/api/mutation" }.map(\.bearer)
        #expect(bearers == ["jwt-srv-1", "jwt-srv-1", "jwt-srv-2"])
        #expect(server.allTasks.count == 2)
    }

    @Test func aSnapshotHasTheTasksTheTrashAndTheSettings() async throws {
        let server = FakeServer()
        let kept = server.addElsewhere("Kept", dueDate: "2026-10-22")
        let trashed = server.addElsewhere("Trashed")
        server.editElsewhere(trashed, ["deletedAt": 5])
        let remote = ConvexRemote(
            deploymentUrl: FakeServer.cloud,
            tokens: DeviceTokens(serverUrl: FakeServer.site, deviceToken: FakeServer.deviceToken, api: PairingAPI(transport: server), onRevoked: {}),
            transport: server
        )
        let snapshot = try await remote.snapshot(knownTaskIds: []).get()
        #expect(Set(snapshot.tasks.map(\.id)) == [kept, trashed])
        #expect(snapshot.tasks.first { $0.id == trashed }?.deletedAt == 5)
        #expect(snapshot.settings == ReminderSettings(timezone: "Europe/London", summaryTime: "05:00", reminderMinutes: [0]))
    }

    @Test func remoteTasksAreReadWithNumbersAsDoubles() throws {
        // An older server still sends labels, which Dayhand no longer has: they are ignored.
        let json = JSONValue.decode(#"""
        {"id":"s1","clientId":"c1","title":"T","status":"doing","isNow":true,"createdAt":1.0,"updatedAt":2.0,
         "repeat":{"every":"month","interval":1.0,"weekdayOfMonth":{"nth":-1.0,"weekday":5.0}},
         "reminders":[{"minutesBefore":15.0},{"time":"18:00","daysBefore":1.0}],
         "checklist":[{"id":"a","title":"Milk","done":true}],"labels":["home"],"links":[{"url":"https://a.pl"}]}
        """#)
        let task = try #require(json.flatMap(RemoteJSON.task))
        #expect(task.repeat == RepeatRule(every: .month, weekdayOfMonth: WeekdayOfMonth(nth: -1, weekday: 5)))
        #expect(task.reminders == [.before(15), .at("18:00", daysBefore: 1)])
        #expect(task.checklist == [ChecklistItem(id: "a", title: "Milk", done: true)])
        #expect(task.updatedAt == 2)
        #expect(task.isNow)
    }
}

/// The repository changes the row and queues the mutation together, as the Android app's `TaskRepository`.
struct RepositoryTests {
    let clock = TestClock(utc("2026-10-22T09:00"))
    let ids = TestIds()

    func repository() throws -> TaskRepository {
        let clock = clock, ids = ids
        return TaskRepository(database: try AppDatabase.inMemory(), clock: { clock.now }, newId: { ids.next() })
    }

    @Test func withoutAServerTheDayFollowsThisMacsZoneUntilTheServerSendsItsSettings() async throws {
        let repo = TaskRepository(database: try AppDatabase.inMemory(), localTimezone: { "Europe/Warsaw" })
        #expect(try await repo.settings() == ReminderSettings(timezone: "Europe/Warsaw"))
        try await repo.apply(Snapshot(tasks: [], settings: ReminderSettings(timezone: "America/New_York")))
        #expect(try await repo.settings().timezone == "America/New_York")
        try await repo.eraseAll()
        #expect(try await repo.settings().timezone == "Europe/Warsaw")
    }

    @Test func addingWritesTheRowAndQueuesAddWithItsClientId() async throws {
        let repo = try repository()
        let added = try await repo.add(title: "  Call the accountant ", dueDate: "2026-10-23", dueTime: "14:00")
        #expect(added.localId == "id-1")
        #expect(added.title == "Call the accountant")
        let ops = try await repo.pendingOps()
        #expect(ops.map(\.mutation) == [Mutations.add])
        #expect(JSONValue.decode(ops[0].argsJson) == ["title": "Call the accountant", "dueDate": "2026-10-23", "dueTime": "14:00", "clientId": "id-1"])
        #expect(try await repo.task("id-1") == added)
    }

    @Test func aTimeWithoutADayIsDroppedAndBadInputIsRefused() async throws {
        let repo = try repository()
        let added = try await repo.add(title: "Untimed", dueDate: nil, dueTime: "14:00")
        #expect(added.dueTime == nil)
        await #expect(throws: RepositoryError.self) { try await repo.add(title: "   ", dueDate: nil, dueTime: nil) }
        await #expect(throws: RepositoryError.self) { try await repo.setDue(added.localId, date: "2026-02-30", time: nil) }
        #expect(try await repo.pendingOps().count == 1)
    }

    @Test func editsChangeTheRowAndQueueInOrder() async throws {
        let repo = try repository()
        let t = try await repo.add(title: "Task", dueDate: "2026-10-22", dueTime: nil)
        try await repo.rename(t.localId, to: "Renamed")
        try await repo.setDue(t.localId, date: "2026-10-24", time: "09:30")
        try await repo.setNote(t.localId, "Ask about VAT")
        try await repo.complete(t.localId)
        let row = try #require(try await repo.task(t.localId))
        #expect(row.title == "Renamed")
        #expect(row.dueDate == "2026-10-24")
        #expect(row.dueTime == "09:30")
        #expect(row.note == "Ask about VAT")
        #expect(row.status == .done)
        #expect(row.completedAt == clock.now)
        let ops = try await repo.pendingOps()
        #expect(ops.map(\.mutation) == [Mutations.add, Mutations.update, Mutations.update, Mutations.update, Mutations.complete])
        #expect(JSONValue.decode(ops[2].argsJson)?["dueTime"] == "09:30")
        #expect(Set(ops.map(\.clientId)).count == ops.count)
    }

    @Test func oneNowTaskAtATime() async throws {
        let repo = try repository()
        let a = try await repo.add(title: "A", dueDate: nil, dueTime: nil)
        let b = try await repo.add(title: "B", dueDate: nil, dueTime: nil)
        try await repo.setNow(a.localId)
        try await repo.setNow(b.localId)
        #expect(try await repo.task(a.localId)?.isNow == false)
        #expect(try await repo.task(b.localId)?.isNow == true)
        #expect(try await repo.task(b.localId)?.status == .doing)
        try await repo.clearNow()
        #expect(try await repo.allTasks().allSatisfy { !$0.isNow })
        let last = try #require(try await repo.pendingOps().last)
        #expect(last.taskLocalId == nil)
        #expect(JSONValue.decode(last.argsJson)?["taskId"] == .null)
    }

    @Test func aTaskInTheTrashTakesNoChangeButRestore() async throws {
        let repo = try repository()
        let t = try await repo.add(title: "T", dueDate: nil, dueTime: nil)
        try await repo.moveToTrash(t.localId)
        try await repo.rename(t.localId, to: "Ignored")
        #expect(try await repo.task(t.localId)?.title == "T")
        try await repo.restore(t.localId)
        #expect(try await repo.task(t.localId)?.deletedAt == nil)
        #expect(try await repo.pendingOps().map(\.mutation) == [Mutations.add, Mutations.softDelete, Mutations.restore])
    }

    @Test func aRefusedAddTakesTheTaskAndItsLaterChangesAway() async throws {
        let repo = try repository()
        let t = try await repo.add(title: "T", dueDate: nil, dueTime: nil)
        try await repo.complete(t.localId)
        let add = try #require(try await repo.next())
        try await repo.reject(add, reason: "bad")
        #expect(try await repo.task(t.localId) == nil)
        #expect(try await repo.pendingOps().isEmpty)
    }

    @Test func anAcknowledgedAddGivesTheRowItsServerId() async throws {
        let repo = try repository()
        let t = try await repo.add(title: "T", dueDate: nil, dueTime: nil)
        let add = try #require(try await repo.next())
        try await repo.acknowledge(add, value: ["id": "srv1"])
        #expect(try await repo.task(t.localId)?.serverId == "srv1")
        #expect(try await repo.serverIdOf(t.localId) == "srv1")
        #expect(try await repo.next() == nil)
    }

    @Test func checklistChangesBuildOnTheCurrentList() async throws {
        let repo = try repository()
        let t = try await repo.add(title: "T", dueDate: nil, dueTime: nil)
        try await repo.addItem(t.localId, "Milk")
        try await repo.addItem(t.localId, "Bread")
        let items = try #require(try await repo.task(t.localId)?.checklist)
        try await repo.toggleItem(t.localId, items[0].id)
        #expect(try await repo.task(t.localId)?.checklist.map(\.done) == [true, false])
        let last = try #require(try await repo.pendingOps().last)
        #expect(JSONValue.decode(last.argsJson)?["checklist"]?.array?.count == 2)
    }
}

/// The outbox and the poll together, against the fake server: offline first, in order, once.
struct SyncEngineTests {
    let clock = TestClock(utc("2026-10-22T09:00"))
    let server = FakeServer()

    func setUp(onRevoked: @escaping @Sendable () async -> Void = {}) throws -> (TaskRepository, SyncEngine, StatusLog) {
        let clock = clock, ids = TestIds()
        server.clock = { clock.now }
        let repo = TaskRepository(database: try AppDatabase.inMemory(), clock: { clock.now }, newId: { ids.next() })
        let tokens = DeviceTokens(
            serverUrl: FakeServer.site, deviceToken: FakeServer.deviceToken, api: PairingAPI(transport: server),
            onRevoked: onRevoked, clock: { clock.now }
        )
        let remote = ConvexRemote(deploymentUrl: FakeServer.cloud, tokens: tokens, transport: server)
        let log = StatusLog()
        let engine = SyncEngine(repository: repo, sender: remote, source: remote, onStatus: { log.append($0) })
        return (repo, engine, log)
    }

    @Test func changesMadeOfflineReachTheServerInOrderWhenItIsBack() async throws {
        let (repo, engine, _) = try setUp()
        server.offline = true
        let t = try await repo.add(title: "Written on a plane", dueDate: "2026-10-22", dueTime: nil)
        try await repo.rename(t.localId, to: "Written on a plane, renamed")
        try await repo.complete(t.localId)
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        #expect(try await repo.pendingOps().count == 3)
        #expect(try await repo.task(t.localId)?.title == "Written on a plane, renamed")

        server.offline = false
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.mutationsSent().suffix(3) == [Mutations.add, Mutations.update, Mutations.complete])
        let onServer = try #require(server.task(titled: "Written on a plane, renamed"))
        #expect(onServer["status"] == "done")
        #expect(onServer["clientId"] == .string(t.localId))
        let row = try #require(try await repo.task(t.localId))
        #expect(row.serverId == onServer["id"]?.string)
        #expect(row.serverUpdatedAt != nil)
    }

    @Test func changesMadeWhileTheServerIsPausedWaitAndReachItWhenItResumes() async throws {
        let (repo, engine, _) = try setUp()
        let known = server.addElsewhere("Call the bank")
        await engine.round() // The app already runs, with a token of its own, when the server is paused.

        server.paused = true
        let added = try await repo.add(title: "Buy milk", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setNote(known, "Ask about the card")
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        #expect(try await repo.task(added.localId)?.title == "Buy milk")
        #expect(try await repo.task(known)?.note == "Ask about the card")
        #expect(try await repo.pendingOps().map(\.mutation) == [Mutations.add, Mutations.update])

        server.paused = false
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(server.task(titled: "Buy milk")?["clientId"] == .string(added.localId))
        #expect(server.task(titled: "Call the bank")?["note"] == "Ask about the card")
        #expect(try await repo.pendingOps().isEmpty)
    }

    @Test func aChangeTheServerKeepsFailingHoldsUpOnlyItsOwnTaskAndNothingIsLost() async throws {
        let (repo, engine, _) = try setUp()
        let bank = server.addElsewhere("Call the bank")
        await engine.round()

        server.failsOn = "Ask about the card"
        try await repo.setNote(bank, "Ask about the card")
        try await repo.rename(bank, to: "Call the bank before noon")
        _ = try await repo.add(title: "Buy milk", dueDate: nil, dueTime: nil)
        for _ in 0..<2 {
            guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
            #expect(server.task(titled: "Buy milk") == nil) // It may still be the server itself that is in trouble.
        }
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        #expect(server.task(titled: "Buy milk") != nil)
        _ = try await repo.add(title: "Buy bread", dueDate: nil, dueTime: nil)
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        #expect(server.task(titled: "Buy bread") != nil)
        #expect(server.task(titled: "Call the bank") != nil)
        #expect(try await repo.pendingOps().map(\.taskLocalId) == [bank, bank])
        #expect(try await repo.task(bank)?.title == "Call the bank before noon")
        #expect(try await repo.task(bank)?.note == "Ask about the card")

        server.failsOn = nil
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(server.task(titled: "Call the bank before noon")?["note"] == "Ask about the card")
        #expect(try await repo.pendingOps().isEmpty)
    }

    @Test func changesToTheNextOccurrenceWaitForTheCompletionThatMakesIt() async throws {
        let (repo, engine, _) = try setUp()
        let plants = try await repo.add(title: "Water the plants", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setRepeat(plants.localId, RepeatRule(every: .day))
        await engine.round()

        server.failsOn = "completedOn"
        try await repo.complete(plants.localId)
        let next = try #require(try await repo.allTasks().first { $0.status == .todo })
        try await repo.rename(next.localId, to: "Water the plants and the herbs")
        _ = try await repo.add(title: "Buy milk", dueDate: nil, dueTime: nil)
        for _ in 0..<3 { await engine.round() }
        #expect(server.task(titled: "Buy milk") != nil)
        #expect(try await repo.pendingOps().map(\.mutation) == [Mutations.complete, Mutations.update])
        #expect(try await repo.task(next.localId)?.title == "Water the plants and the herbs")

        server.failsOn = nil
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(server.task(titled: "Water the plants and the herbs")?["dueDate"] == "2026-10-23")
        #expect(server.allTasks.count == 3)

        // The server has this occurrence, so it no longer depends on the one before.
        server.failsOn = "Late note"
        try await repo.setNote(plants.localId, "Late note")
        try await repo.complete(next.localId)
        for _ in 0..<3 { await engine.round() }
        #expect(server.task(titled: "Water the plants and the herbs")?["status"] == "done")
        #expect(try await repo.pendingOps().map(\.taskLocalId) == [plants.localId])
    }

    @Test func theNowFlagEndsOnTheTaskPickedLast() async throws {
        let (repo, engine, _) = try setUp()
        let first = server.addElsewhere("Picked first"), last = server.addElsewhere("Picked last")
        await engine.round()
        server.failsOn = "\"\(first)\""
        try await repo.setNow(first)
        try await repo.setNow(last)
        for _ in 0..<3 { await engine.round() }
        #expect(server.task(titled: "Picked last")?["isNow"] == false)
        server.failsOn = nil
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(server.task(titled: "Picked first")?["isNow"] == false)
        #expect(server.task(titled: "Picked last")?["isNow"] == true)
    }

    @Test func aChangeWhoseAnswerWasLostIsResentAndAppliedOnce() async throws {
        let (repo, engine, _) = try setUp()
        _ = try await repo.add(title: "Once", dueDate: nil, dueTime: nil)
        server.loseNextAnswer = true
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        #expect(try await repo.pendingOps().count == 1)
        await engine.round()
        #expect(server.allTasks.filter { $0["title"] == "Once" }.count == 1)
        #expect(try await repo.allTasks().count == 1)
    }

    @Test func tasksAddedElsewhereArriveAndEditsElsewhereWinWhereNothingWaits() async throws {
        let (repo, engine, _) = try setUp()
        let id = server.addElsewhere("From the agent", dueDate: "2026-10-22")
        await engine.round()
        let row = try #require(try await repo.task(id))
        #expect(row.title == "From the agent")
        #expect(row.serverId == id)

        clock.advance(1000)
        server.editElsewhere(id, ["title": "Renamed by the agent", "updatedAt": .of(clock.now)])
        await engine.round()
        #expect(try await repo.task(id)?.title == "Renamed by the agent")
    }

    @Test func aProposalRestoredFromTheTrashLeavesThePlan() async throws {
        let (repo, engine, _) = try setUp()
        let id = server.addElsewhere("Proposed by the agent")
        server.editElsewhere(id, ["proposedAt": .of(clock.now), "deletedAt": .of(clock.now)])
        await engine.round()
        #expect(try await repo.task(id)?.inTrash == true)

        server.editElsewhere(id, ["deletedAt": .null])
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.task(id) == nil)
    }

    @Test func theOnlyTaskOfAnotherDeploymentIsSentToThisOneAndSyncGoesOn() async throws {
        let (repo, engine, _) = try setUp()
        let id = server.addElsewhere("From the old server")
        await engine.round()
        #expect(try await repo.task(id) != nil)

        server.becomeAnotherDeployment()
        let kept = server.addElsewhere("From the new server")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.task(id)?.title == "From the old server")
        #expect(server.task(titled: "From the old server") != nil)
        #expect(try await repo.task(kept)?.title == "From the new server")
    }

    @Test func aWaitingLocalChangeKeepsItsFieldAgainstTheSnapshot() async throws {
        let (repo, engine, _) = try setUp()
        let id = server.addElsewhere("Shared", dueDate: "2026-10-22")
        await engine.round()
        try await repo.rename(id, to: "Mine")
        clock.advance(1000)
        server.editElsewhere(id, ["note": "agent note", "updatedAt": .of(clock.now)])
        // Sending fails, but the snapshot read in the same round must not undo the waiting rename.
        server.failNextMutation = true
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        #expect(server.task(titled: "Mine") == nil)
        let row = try #require(try await repo.task(id))
        #expect(row.title == "Mine")
        #expect(row.note == "agent note")
        await engine.round()
        #expect(server.task(titled: "Mine") != nil)
    }

    @Test func aRevokedDeviceStopsWithChangesKept() async throws {
        let revoked = Counter()
        let (repo, engine, log) = try setUp(onRevoked: { revoked.increment() })
        _ = try await repo.add(title: "Kept", dueDate: nil, dueTime: nil)
        server.revoked = true
        #expect(await engine.round() == .signedOut)
        #expect(revoked.value == 1)
        #expect(try await repo.pendingOps().count == 1)
        #expect(log.last == .signedOut)
    }

    @Test func aChangeTheServerRefusesIsDroppedAndTheNextSnapshotRepairsTheRow() async throws {
        let (repo, engine, _) = try setUp()
        let id = server.addElsewhere("Exists", dueDate: "2026-10-22")
        await engine.round()
        server.editElsewhere(id, ["deletedAt": .of(clock.now)])
        try await repo.rename(id, to: "Too late")
        await engine.round()
        #expect(try await repo.pendingOps().isEmpty)
        let row = try #require(try await repo.task(id))
        #expect(row.title == "Exists")
        #expect(row.inTrash)
    }

    @Test func theLoopRunsAtOnceWhenPoked() async throws {
        let (repo, engine, log) = try setUp()
        await engine.start()
        try await waitUntil { log.count >= 2 }
        _ = try await repo.add(title: "Poked", dueDate: nil, dueTime: nil)
        engine.poke()
        try await waitUntil { server.task(titled: "Poked") != nil }
        await engine.stop()
    }

    func waitUntil(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out")
    }
}

final class StatusLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [SyncStatus] = []
    func append(_ status: SyncStatus) { lock.locked { entries.append(status) } }
    var last: SyncStatus? { lock.locked { entries.last } }
    var count: Int { lock.locked { entries.count } }
}
