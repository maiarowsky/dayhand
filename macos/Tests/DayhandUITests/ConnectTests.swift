@testable import DayhandCore
import DayhandLocalization
import Foundation
import Testing
@testable import DayhandUI

/// Connecting through the app's model, with two Dayhand servers behind one transport.
@MainActor
struct ConnectTests {
    private let servers = TwoServers()

    private func makeModel() throws -> AppModel {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.register(defaults: [AppModel.Keys.useOffline: true, AppModel.Keys.language: "en"])
        return AppModel(AppEnvironment(
            database: try AppDatabase.inMemory(), credentials: MemoryCredentialStore(), notifications: false,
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

    @Test func theSameServerAgainAsksNothingAndGetsTheWaitingChanges() async throws {
        let model = try makeModel()
        #expect(await model.connect(address: TwoServers.old, code: TwoServers.code) == .connected)
        model.disconnect()
        try await model.repository.add(title: "Added while disconnected", dueDate: nil, dueTime: nil)
        #expect(await model.connect(address: TwoServers.old + "/", code: TwoServers.code) == .connected)
        try await eventually { servers.added(to: TwoServers.old) == ["Added while disconnected"] }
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

/// Two servers in memory: they pair, take new tasks and send them back in the snapshot. Each can go down, and the old
/// one can hold its answers to one function; a held request that is cancelled throws, as `URLSession` does.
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

    var down: Set<String> {
        get { lock.withLock { unreachable } }
        set { lock.withLock { unreachable = newValue } }
    }

    /// How many answers of the old server were held so far.
    var heldCalls: Int { lock.withLock { held } }

    func holdOld(_ function: String) { lock.withLock { heldFunction = function } }

    func releaseOld() { lock.withLock { heldFunction = nil } }

    /// A task made by someone else.
    func addElsewhere(_ title: String, to server: String) { lock.withLock { _ = add(["title": .string(title)], to: server) } }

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
        while isHeld, lock.withLock({ heldFunction != nil }) {
            do { try await Task.sleep(nanoseconds: 5_000_000) } catch { throw URLError(.cancelled) }
        }
        return reply
    }

    private func add(_ args: JSONValue, to server: String) -> JSONValue {
        let task: JSONValue = [
            "id": .string("task-\((tasks[server] ?? []).count + 1)"), "clientId": args["clientId"] ?? .null,
            "title": args["title"] ?? "", "status": "todo", "createdAt": 1, "updatedAt": 1,
        ]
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
            default: return success([:])
            }
        }
    }

    private func success(_ value: JSONValue) -> HTTPReply { HTTPReply(status: 200, json: ["status": "success", "value": value]) }
}
