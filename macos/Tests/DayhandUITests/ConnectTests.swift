@testable import DayhandCore
import DayhandLocalization
import Foundation
import Testing
@testable import DayhandUI

/// Connecting through the app's model, with two Dayhand servers behind one transport.
@MainActor
struct ConnectTests {
    private let servers = TwoServers()

    private func makeModel(_ credentials: CredentialStore = MemoryCredentialStore()) throws -> AppModel {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.register(defaults: [AppModel.Keys.useOffline: true, AppModel.Keys.language: "en"])
        return AppModel(AppEnvironment(
            database: try AppDatabase.inMemory(), credentials: credentials, notifications: false,
            defaults: defaults, transport: servers
        ))
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out")
    }

    @Test func anotherServerIsConnectedOnlyAfterAYesAndNeverGetsTheWaitingChanges() async throws {
        let model = try makeModel()
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await model.repository.add(title: "Reached the old server", dueDate: nil, dueTime: nil)
        try await eventually { try await model.repository.pendingOps().isEmpty }
        servers.down = [TwoServers.old]
        try await model.repository.add(title: "Waits for the old server", dueDate: nil, dueTime: nil)

        let replace = PlanReplace(oldServer: TwoServers.old, newServer: TwoServers.new, tasks: 2, pending: 1, projects: 0)
        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code) == .replacesPlan(replace))
        #expect(servers.calls(to: TwoServers.new) == 0)
        #expect(await model.connect(address: TwoServers.new, code: "AAAA-AAAA-AAAA", agreed: replace) == .failed(.invalidCode))
        #expect(try await model.repository.allTasks().count == 2)
        #expect(try await model.repository.pendingOps().count == 1)
        #expect(model.credential?.serverUrl == TwoServers.old)

        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code, agreed: replace) == .connected)
        try await model.repository.add(title: "Made for the new server", dueDate: nil, dueTime: nil)
        try await eventually { !servers.added(to: TwoServers.new).isEmpty }
        #expect(servers.added(to: TwoServers.new) == ["Made for the new server"])
        #expect(try await model.repository.allTasks().map(\.title) == ["Made for the new server"])
        #expect(model.credential?.serverUrl == TwoServers.new)
        model.disconnect()
    }

    private func isSynced(_ model: AppModel) -> Bool {
        if case .synced = model.status { return true }
        return false
    }

    @Test(.timeLimit(.minutes(1)))
    func aManualRoundOfTheOldServerNeverSendsItWhatIsMadeForTheNewOne() async throws {
        let model = try makeModel()
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        servers.down = [TwoServers.old]
        try await model.repository.add(title: "Waits first", dueDate: nil, dueTime: nil)
        try await model.repository.add(title: "Waits second", dueDate: nil, dueTime: nil)
        servers.holdOld(Mutations.add)
        servers.down = []
        let manual = Task { await model.syncNow() }
        try await eventually { servers.heldCalls > 0 }
        model.disconnect()

        guard case .replacesPlan(let replace) = await model.connect(address: TwoServers.new, code: TwoServers.code) else {
            Issue.record("expected the question")
            return
        }
        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code, agreed: replace) == .connected)
        servers.down = [TwoServers.new] // The new task is still waiting when the old server answers.
        try await model.repository.add(title: "Made for the new server", dueDate: nil, dueTime: nil)
        servers.releaseOld()
        await manual.value
        #expect(!servers.added(to: TwoServers.old).contains("Made for the new server"))
        #expect(try await model.repository.pendingOps().count == 1)

        servers.down = []
        await model.syncNow()
        #expect(servers.added(to: TwoServers.new) == ["Made for the new server"])
        #expect(!servers.added(to: TwoServers.old).contains("Made for the new server"))
        #expect(try await model.repository.pendingOps().isEmpty)
        #expect(try await model.repository.allTasks().map(\.title) == ["Made for the new server"])
        model.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func aSnapshotOfTheOldServerStillOnItsWayNeverReachesAnEmptyPlan() async throws {
        let model = try makeModel()
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await eventually { isSynced(model) }
        servers.addElsewhere("Of the old server", to: TwoServers.old)
        servers.holdOld(RemoteJSON.queryTasks)
        let manual = Task { await model.syncNow() }
        try await eventually { servers.heldCalls > 0 }
        model.disconnect()

        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code) == .connected)
        try await eventually { isSynced(model) }
        servers.releaseOld()
        await manual.value
        #expect(try await model.repository.allTasks().isEmpty)
        #expect(model.credential?.serverUrl == TwoServers.new)
        model.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func aManualRoundEndedByDisconnectLeavesTheStatusAlone() async throws {
        let model = try makeModel()
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await eventually { isSynced(model) }
        servers.holdOld(RemoteJSON.queryTasks)
        let manual = Task { await model.syncNow() }
        try await eventually { servers.heldCalls > 0 }
        model.disconnect()
        await manual.value
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(model.status == .notConnected)
    }

    private func question(_ model: AppModel) async throws -> PlanReplace {
        guard case .replacesPlan(let replace) = await model.connect(address: TwoServers.new, code: TwoServers.code) else {
            throw URLError(.badServerResponse)
        }
        return replace
    }

    @Test(.timeLimit(.minutes(1)))
    func aTaskAddedWhileTheNewServerTakesTheCodeKeepsThePlanAndTheOldServer() async throws {
        let store = MemoryCredentialStore()
        let model = try makeModel(store)
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await eventually { isSynced(model) }
        servers.down = [TwoServers.old]
        try await model.repository.add(title: "Waits", dueDate: nil, dueTime: nil)
        let agreed = try await question(model)
        let repository = model.repository
        servers.whilePairing { _ = try await repository.add(title: "Added meanwhile", dueDate: nil, dueTime: nil) }

        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code, agreed: agreed) == .failed(.planChanged))
        #expect(Set(try await repository.allTasks().map(\.title)) == ["Waits", "Added meanwhile"])
        #expect(try await repository.pendingOps().count == 2)
        #expect(model.credential?.serverUrl == TwoServers.old)
        #expect(try store.load()?.serverUrl == TwoServers.old)

        servers.down = []
        await model.syncNow()
        #expect(servers.added(to: TwoServers.old) == ["Waits", "Added meanwhile"])
        #expect(try await repository.pendingOps().isEmpty)
        #expect(servers.added(to: TwoServers.new).isEmpty)
        #expect(servers.calls(to: TwoServers.new) == 1) // The code, nothing else.
        model.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func aTaskAddedToAnEmptyPlanWhileTheNewServerTakesTheCodeStaysWithTheOldServer() async throws {
        let store = MemoryCredentialStore()
        let model = try makeModel(store)
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await eventually { isSynced(model) }
        servers.down = [TwoServers.old]
        let repository = model.repository
        servers.whilePairing { _ = try await repository.add(title: "Added meanwhile", dueDate: nil, dueTime: nil) }

        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code) == .failed(.planChanged))
        #expect(try await repository.allTasks().map(\.title) == ["Added meanwhile"])
        #expect(try await repository.pendingOps().count == 1)
        #expect(try store.load()?.serverUrl == TwoServers.old)

        servers.down = []
        await model.syncNow()
        #expect(servers.added(to: TwoServers.old) == ["Added meanwhile"])
        #expect(servers.added(to: TwoServers.new).isEmpty)
        #expect(servers.calls(to: TwoServers.new) == 1)
        model.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func aTaskAddedWhileTheSameServerTakesTheCodeReachesIt() async throws {
        let model = try makeModel()
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await model.repository.add(title: "Before", dueDate: nil, dueTime: nil)
        let repository = model.repository
        servers.whilePairing { _ = try await repository.add(title: "Added meanwhile", dueDate: nil, dueTime: nil) }
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await eventually { servers.added(to: TwoServers.old) == ["Before", "Added meanwhile"] }
        #expect(try await repository.allTasks().count == 2)
        model.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func theOldServerStillSyncsAfterEveryFailedConnection() async throws {
        let store = RefusingStore()
        let model = try makeModel(store)
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await model.repository.add(title: "Before", dueDate: nil, dueTime: nil)
        try await eventually { try await model.repository.pendingOps().isEmpty && isSynced(model) }

        var agreed = try await question(model)
        #expect(await model.connect(address: TwoServers.new, code: "AAAA-AAAA-AAAA", agreed: agreed) == .failed(.invalidCode))
        try await model.repository.add(title: "After a refused code", dueDate: nil, dueTime: nil)
        try await eventually { servers.added(to: TwoServers.old).last == "After a refused code" }
        try await eventually { try await model.repository.pendingOps().isEmpty }

        servers.down = [TwoServers.new]
        agreed = try await question(model)
        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code, agreed: agreed) == .failed(.unreachable))
        try await model.repository.add(title: "After no answer", dueDate: nil, dueTime: nil)
        try await eventually { servers.added(to: TwoServers.old).last == "After no answer" }
        try await eventually { try await model.repository.pendingOps().isEmpty }

        servers.down = []
        store.refuses = true
        agreed = try await question(model)
        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code, agreed: agreed) == .failed(.storage))
        try await model.repository.add(title: "After a refused sign-in", dueDate: nil, dueTime: nil)
        try await eventually { servers.added(to: TwoServers.old).last == "After a refused sign-in" }
        #expect(servers.added(to: TwoServers.new).isEmpty)
        #expect(model.credential?.serverUrl == TwoServers.old)
        model.disconnect()
    }

    /// A Mac signed in to the old server, with its daily task that has a criterion and a plan; the old server is down.
    private func modelWithADailyTask() async throws -> (AppModel, TaskItem) {
        let model = try makeModel()
        servers.addElsewhere("Water the plants", [
            "dueDate": "2026-10-24", "repeat": ["every": "day", "interval": 1],
            "acceptance": [["id": "a1", "text": "Soil is damp", "met": true]], "plan": "Use the can",
        ], to: TwoServers.old)
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await eventually { isSynced(model) }
        servers.down = [TwoServers.old]
        return (model, try #require(try await model.repository.allTasks().first))
    }

    @Test(.timeLimit(.minutes(1)))
    func aRepeatingTaskCompletedWhileConnectingIsStillRepeatedByTheOldServer() async throws {
        let (model, task) = try await modelWithADailyTask()
        let repository = model.repository
        let agreed = try await question(model)
        servers.whilePairing { try await repository.complete(task.localId) }
        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code, agreed: agreed) == .failed(.planChanged))

        let ops = try await repository.pendingOps()
        #expect(ops.map(\.mutation) == [Mutations.complete])
        #expect(ops.first?.taskLocalId == task.localId)
        let args = ops.first.flatMap { JSONValue.decode($0.argsJson) }
        #expect(args?["completedOn"]?.string == model.today)
        #expect(try await repository.task(task.localId)?.repeat == task.repeat)
        let next = try #require(try await repository.allTasks().first { $0.status == .todo })
        #expect(args?["shownNext"]?.string == next.localId)
        #expect(next.acceptance == [AcceptanceItem(id: "a1", text: "Soil is damp")])
        #expect(next.plan == "Use the can")
        model.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func aRepeatingTaskCompletedAfterDisconnectIsRepeatedByTheMac() async throws {
        let (model, task) = try await modelWithADailyTask()
        model.disconnect()
        try await model.repository.complete(task.localId)
        let ops = try await model.repository.pendingOps()
        #expect(ops.map(\.mutation) == [Mutations.update, Mutations.complete, Mutations.add])
        #expect(ops.first.flatMap { JSONValue.decode($0.argsJson) }?["repeat"] == .null)
        #expect(try await model.repository.allTasks().filter { $0.status == .todo }.count == 1)
    }

    @Test func theSameServerAgainAsksNothingAndGetsTheWaitingChanges() async throws {
        let model = try makeModel()
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        model.disconnect()
        try await model.repository.add(title: "Added while disconnected", dueDate: nil, dueTime: nil)
        #expect(await model.connect(address: TwoServers.old + "/", code: TwoServers.code) == .connected)
        try await eventually { servers.added(to: TwoServers.old) == ["Added while disconnected"] }
        model.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func theQuestionWarnsWhileATaskTheOldServerLostWaitsToBeSentAgain() async throws {
        let model = try makeModel()
        servers.addElsewhere("Before the backup", to: TwoServers.old)
        servers.addElsewhere("After the backup", to: TwoServers.old)
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await eventually { isSynced(model) }
        #expect(try await !question(model).onlyCopies)

        servers.purge("After the backup", from: TwoServers.old)
        servers.holdOld(Mutations.add)
        let manual = Task { await model.syncNow() }
        try await eventually { servers.heldCalls > 0 }
        #expect(ConnectView.question(try await question(model)) == """
            This Mac holds the plan of old.convex.site. Connecting to new.convex.site replaces it with the plan there and removes 2 tasks from this Mac.

            This server no longer has some of these tasks. The only copy is on this Mac, and connecting to another server deletes it.

            1 change not sent to old.convex.site yet will be lost.
            """)

        servers.releaseOld()
        await manual.value
        try await eventually { try await model.repository.pendingOps().isEmpty }
        #expect(try await !question(model).onlyCopies)
        model.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func theQuestionWarnsWhenTheOldServerDoesNotKnowThePlan() async throws {
        let model = try makeModel()
        servers.addElsewhere("First", to: TwoServers.old)
        servers.addElsewhere("Second", to: TwoServers.old)
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        try await eventually { isSynced(model) }
        servers.purge("First", from: TwoServers.old)
        servers.purge("Second", from: TwoServers.old)
        await model.syncNow()

        let replace = try await question(model)
        #expect(ConnectView.question(replace) == """
            This Mac holds the plan of old.convex.site. Connecting to new.convex.site replaces it with the plan there and removes 2 tasks from this Mac.

            This server no longer has some of these tasks. The only copy is on this Mac, and connecting to another server deletes it.
            """)
        #expect(await model.connect(address: TwoServers.new, code: TwoServers.code, agreed: replace) == .connected)
        #expect(try await model.repository.allTasks().isEmpty)
        #expect(try await !model.repository.planSize().onlyCopies)
        model.disconnect()
    }

    @Test func theQuestionSaysWhatGoesAndHowToKeepIt() {
        let replace = PlanReplace(oldServer: "https://old.example", newServer: "http://127.0.0.1:3211", tasks: 5, pending: 1, projects: 2)
        #expect(ConnectView.question(replace) == """
            This Mac holds the plan of old.example. Connecting to 127.0.0.1:3211 replaces it with the plan there and removes 5 tasks from this Mac. What reached old.example stays there.

            Projects removed from this Mac: 2 (including their notes).

            1 change not sent to old.example yet will be lost.

            To keep them, connect to old.example again.
            """)
        let polish = Localization.$override.withValue(Localization(language: "pl")) {
            ConnectView.question(PlanReplace(oldServer: "https://old.example", newServer: "https://new.example", tasks: 3, pending: 0, projects: 0))
        }
        #expect(polish == """
            Na tym Macu jest plan z old.example. Połączenie z new.example zastąpi go planem stamtąd i usunie z Maca: 3 zadania. To, co dotarło do old.example, tam zostaje.

            Aby je zachować, połącz się znów z old.example.
            """)
    }
}

/// A Keychain that can refuse to store a sign-in.
private final class RefusingStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private let kept = MemoryCredentialStore()
    private var refusing = false

    var refuses: Bool {
        get { lock.withLock { refusing } }
        set { lock.withLock { refusing = newValue } }
    }

    func load() throws -> DeviceCredential? { try kept.load() }
    func save(_ credential: DeviceCredential) throws {
        if refuses { throw CredentialError.keychain(-1) }
        try kept.save(credential)
    }
    func delete() throws { try kept.delete() }
}

/// Two servers in memory: they pair, take new tasks (one sent again only once, by its `clientId`) and send them back in
/// the snapshot. Each can go down, and the old one can hold its answers to one function; a held request that is
/// cancelled throws, as `URLSession` does.
private final class TwoServers: HTTPTransport, @unchecked Sendable {
    static let old = "https://old.convex.site"
    static let new = "https://new.convex.site"
    static let code = "E6M8-FE02-XSNT"

    private let lock = NSLock()
    private var tasks: [String: [JSONValue]] = [:]
    private var hits: [String: Int] = [:]
    private var unreachable: Set<String> = []
    private var heldFunction: String?
    private var held = 0
    private var duringPairing: (@Sendable () async throws -> Void)?

    var down: Set<String> {
        get { lock.withLock { unreachable } }
        set { lock.withLock { unreachable = newValue } }
    }

    /// How many answers of the old server were held so far.
    var heldCalls: Int { lock.withLock { held } }

    func holdOld(_ function: String) { lock.withLock { heldFunction = function } }

    func releaseOld() { lock.withLock { heldFunction = nil } }

    /// Runs [action] once, while a server is answering the next pairing request.
    func whilePairing(_ action: @escaping @Sendable () async throws -> Void) { lock.withLock { duringPairing = action } }

    /// A task made by someone else, with more [fields] than its title.
    func addElsewhere(_ title: String, _ fields: [String: JSONValue] = [:], to server: String) {
        lock.withLock { _ = add(["title": .string(title)], fields, to: server) }
    }

    /// The task leaves the server without a trace, as when the server goes back to an older copy.
    func purge(_ title: String, from server: String) {
        lock.withLock { tasks[server]?.removeAll { $0["title"]?.string == title } }
    }

    func calls(to server: String) -> Int { lock.withLock { hits[server] ?? 0 } }

    func added(to server: String) -> [String] { lock.withLock { (tasks[server] ?? []).compactMap { $0["title"]?.string } } }

    func post(_ url: URL, json: Data, bearer: String?) async throws -> HTTPReply {
        let (reply, isHeld) = try lock.withLock {
            let server = url.host?.hasPrefix("old") == true ? Self.old : Self.new
            if unreachable.contains(server) { throw URLError(.cannotConnectToHost) }
            hits[server, default: 0] += 1
            let body = JSONValue.decode(json) ?? .null
            let isHeld = server == Self.old && heldFunction != nil && body["path"]?.string == heldFunction
            if isHeld { held += 1 }
            return (answer(server, url.path, body), isHeld)
        }
        if url.path == "/auth/pair" {
            let action = lock.withLock {
                defer { duringPairing = nil }
                return duringPairing
            }
            try await action?()
        }
        while isHeld, lock.withLock({ heldFunction != nil }) {
            do { try await Task.sleep(nanoseconds: 5_000_000) } catch { throw URLError(.cancelled) }
        }
        return reply
    }

    private func add(_ args: JSONValue, _ fields: [String: JSONValue] = [:], to server: String) -> JSONValue {
        if let id = args["clientId"]?.string, let earlier = tasks[server]?.first(where: { $0["clientId"]?.string == id }) {
            return earlier
        }
        let made: [String: JSONValue] = [
            "id": .string("task-\((tasks[server] ?? []).count + 1)"), "clientId": args["clientId"] ?? .null,
            "title": args["title"] ?? "", "status": "todo", "createdAt": 1, "updatedAt": 1,
        ]
        let task = JSONValue.object(made.merging(fields) { _, field in field })
        tasks[server, default: []].append(task)
        return task
    }

    private func answer(_ server: String, _ path: String, _ body: JSONValue) -> HTTPReply {
        switch path {
        case "/auth/pair":
            guard body["code"]?.string == Self.code else { return HTTPReply(status: 401, json: ["error": "invalid_grant"]) }
            return HTTPReply(status: 200, json: [
                "deviceId": "dev1", "deviceName": "Mac", "deviceToken": "helmdev_test.secret",
                "convexUrl": .string(server.replacingOccurrences(of: ".site", with: ".cloud")),
            ])
        case "/auth/token":
            return HTTPReply(status: 200, json: ["token": "jwt", "expiresAt": .of(Clock.nowMs() + 3_600_000)])
        case "/api/mutation":
            return success(add(body["args"]?.array?.first ?? [:], to: server))
        default:
            switch body["path"]?.string {
            case RemoteJSON.queryTasks: return success(.array(tasks[server] ?? []))
            case RemoteJSON.queryTrash, RemoteJSON.queryProjects: return success([])
            case RemoteJSON.queryTask:
                let id = body["args"]?.array?.first?["taskId"]?.string ?? ""
                if let task = tasks[server]?.first(where: { $0["id"]?.string == id }) { return success(["task": task, "history": []]) }
                let message = JSONValue.string("Task \(id) not found")
                return HTTPReply(status: 560, json: [
                    "status": "error", "errorMessage": message, "errorData": ["code": "not_found", "message": message],
                ])
            default: return success([:])
            }
        }
    }

    private func success(_ value: JSONValue) -> HTTPReply { HTTPReply(status: 200, json: ["status": "success", "value": value]) }
}
