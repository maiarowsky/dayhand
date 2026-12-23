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
        servers.oldIsDown = true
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

/// Two servers in memory: they pair, take new tasks and send them back in the snapshot. The old one can go down.
private final class TwoServers: HTTPTransport, @unchecked Sendable {
    static let old = "https://old.convex.site"
    static let new = "https://new.convex.site"
    static let code = "E6M8-FE02-XSNT"

    private let lock = NSLock()
    private var tasks: [String: [JSONValue]] = [:]
    private var hits: [String: Int] = [:]
    private var down = false

    var oldIsDown: Bool {
        get { lock.withLock { down } }
        set { lock.withLock { down = newValue } }
    }

    func calls(to server: String) -> Int { lock.withLock { hits[server] ?? 0 } }

    func added(to server: String) -> [String] { lock.withLock { (tasks[server] ?? []).compactMap { $0["title"]?.string } } }

    func post(_ url: URL, json: Data, bearer: String?) async throws -> HTTPReply {
        try lock.withLock {
            let server = url.host?.hasPrefix("old") == true ? Self.old : Self.new
            if server == Self.old, down { throw URLError(.cannotConnectToHost) }
            hits[server, default: 0] += 1
            return answer(server, url.path, JSONValue.decode(json) ?? .null)
        }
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
            let args = body["args"]?.array?.first ?? [:]
            let task: JSONValue = [
                "id": .string("task-\((tasks[server] ?? []).count + 1)"), "clientId": args["clientId"] ?? .null,
                "title": args["title"] ?? "", "status": "todo", "createdAt": 1, "updatedAt": 1,
            ]
            tasks[server, default: []].append(task)
            return success(task)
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
