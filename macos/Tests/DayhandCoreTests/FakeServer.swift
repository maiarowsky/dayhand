import Foundation
@testable import DayhandCore

/**
 * A Dayhand server in memory, behind the same `HTTPTransport` the app uses: `/auth/pair`, `/auth/token`, and the app
 * functions over `/api/mutation` and `/api/query`, with the backend's rules that sync depends on (one now task,
 * `clientId` idempotency, the trash, `updatedAt`, a repeating task's next occurrence on `complete`), each task's
 * change history (`app:getTask`), the settings (`app:updateSettings`), the agent reads the Mac shows (plan health,
 * approval requests, proposals) and the projects of backend 0.13.0 (`app:listProjects`, `addProject`, `updateProject`,
 * `deleteProject`, a task's `projectId`). With [hasProjects] off it is a 0.12.x server, answering as Convex does: a
 * project function is not found and a `projectId` argument fails the validator. It refuses a call with the backend's
 * codes. It can go offline, be paused, fail one change every time, lose an answer after applying a change, and revoke
 * the device. No network, no production.
 */
final class FakeServer: HTTPTransport, @unchecked Sendable {
    static let site = "https://fake.convex.site"
    static let cloud = "https://fake.convex.cloud"
    static let pairingCode = "E6M8-FE02-XSNT"
    static let deviceToken = "helmdev_fake.secret"

    private let lock = NSLock()
    private var tasks: [String: JSONValue] = [:]
    private var order: [String] = []
    private var seenClientIds: [String: JSONValue] = [:]
    private var projects: [String: JSONValue] = [:]
    private var nextProjectId = 1
    /// Backend 0.13.0 or later; off, a 0.12.x server without projects.
    var hasProjects = true
    /// False for a backend older than 0.14.1, whose `complete` refuses the `completedOn` argument.
    var takesCompletedOn = true
    /// Task id → its history, oldest first, as `taskEvents` holds it.
    private var events: [String: [JSONValue]] = [:]
    private var nextId = 1
    /// What this deployment's task ids start with; an id of another deployment is not a task id to it.
    private var idPrefix = "srv"
    private var nextJwt = 1
    private var validJwts: Set<String> = []
    private(set) var settings: JSONValue = ["timezone": "Europe/London", "summaryTime": "05:00", "defaultReminderMinutes": [0]]

    /// What `app:planHealth`, `app:listApprovals` and `app:listProposals` answer.
    var planHealth: JSONValue = ["at": 1_800_000_000_000, "agentsPaused": false, "overdue": ["count": 0, "tasks": []]]
    var approvals: [JSONValue] = []
    var proposals: [JSONValue] = []
    var clock: @Sendable () -> Int64 = { 1_800_000_000_000 }
    var offline = false
    /// The deployment is paused, as with the pause button of the Convex dashboard: it answers, but runs no function.
    var paused = false
    var revoked = false
    /// The next mutation is applied but its answer never arrives (a dropped connection).
    var loseNextAnswer = false
    /// The next mutation is refused with a 503 before it runs (a server hiccup).
    var failNextMutation = false
    var rejectNextMutation = false
    /// A mutation with this text in its arguments fails every time without a code, as one that runs out of time does.
    var failsOn: String?
    private(set) var requests: [(path: String, bearer: String?, body: JSONValue)] = []

    func post(_ url: URL, json: Data, bearer: String?) async throws -> HTTPReply {
        try lock.locked {
            let body = JSONValue.decode(json) ?? .null
            requests.append((url.path, bearer, body))
            if offline { throw URLError(.notConnectedToInternet) }
            if paused { return pausedReply(url.path) }
            switch url.path {
            case "/auth/pair": return pair(body)
            case "/auth/token": return token(body)
            case "/api/mutation", "/api/query":
                guard let bearer, validJwts.contains(bearer) else {
                    return HTTPReply(status: Self.udfFailed, json: ["status": "error", "errorMessage": "Sign in required", "errorData": ["code": "unauthenticated"]])
                }
                if url.path == "/api/mutation", failNextMutation {
                    failNextMutation = false
                    return HTTPReply(status: 503, body: Data("busy".utf8))
                }
                if url.path == "/api/mutation", rejectNextMutation {
                    rejectNextMutation = false
                    return refusal("invalid_argument", "Mutation refused")
                }
                let path = body["path"]?.string ?? ""
                let args = body["args"]?.array?.first ?? [:]
                if url.path == "/api/mutation", let failsOn, args.encoded().contains(failsOn) {
                    return fault("Function execution timed out (maximum duration: 1s)")
                }
                let reply = url.path == "/api/query" ? query(path, args) : mutation(path, args)
                if url.path == "/api/mutation", loseNextAnswer {
                    loseNextAnswer = false
                    throw URLError(.networkConnectionLost)
                }
                return reply
            default:
                return HTTPReply(status: 404, body: Data("<html>Not found</html>".utf8))
            }
        }
    }

    static let udfFailed = 560

    // MARK: Test helpers

    /// A task added by someone else (an agent through MCP).
    @discardableResult
    func addElsewhere(_ title: String, dueDate: String? = nil) -> String {
        lock.locked {
            var args: [String: JSONValue] = ["title": .string(title)]
            if let dueDate { args["dueDate"] = .string(dueDate) }
            return add(.object(args))["id"]?.string ?? ""
        }
    }

    /// The Mac now talks to another Convex deployment: none of the tasks, and ids of a table of its own.
    func becomeAnotherDeployment() {
        lock.locked {
            tasks = [:]
            order = []
            events = [:]
            seenClientIds = [:]
            idPrefix = "other"
        }
    }

    /// A change made by someone else, recorded in the history as theirs (an agent through MCP by default).
    func editElsewhere(_ id: String, _ fields: [String: JSONValue], actor: String = "agent", actorName: String? = "claude", action: String = "update") {
        lock.locked {
            change(id, action: action, by: (actor, actorName)) { task in
                for (key, value) in fields {
                    if value.isNull { task.removeValue(forKey: key) } else { task[key] = value }
                }
            }
        }
    }

    /// Settings changed on the phone or with `dayhand`.
    func editSettingsElsewhere(_ fields: [String: JSONValue]) {
        lock.locked {
            var next = settings.object ?? [:]
            for (key, value) in fields { next[key] = value }
            settings = .object(next)
        }
    }

    /// The task leaves the server for good, as the daily purge of the trash does, with its history.
    func purge(_ id: String) {
        lock.locked {
            tasks[id] = nil
            order.removeAll { $0 == id }
            events[id] = nil
        }
    }

    var allTasks: [JSONValue] { lock.locked { order.compactMap { tasks[$0] } } }

    /// The projects in menu order.
    var allProjects: [JSONValue] { lock.locked { sortedProjects() } }

    func project(named name: String) -> JSONValue? { allProjects.first { $0["name"]?.string == name } }

    /// A project made by someone else (another Mac, the phone, `dayhand project add`).
    @discardableResult
    func addProjectElsewhere(_ name: String, archived: Bool = false) -> String {
        lock.locked {
            let id = addProject(["name": .string(name)])["project"]?["id"]?.string ?? ""
            if archived { projects[id] = patched(projects[id], ["archivedAt": .of(clock()), "archived": true]) }
            return id
        }
    }

    func editProjectElsewhere(_ id: String, _ fields: [String: JSONValue]) {
        lock.locked { projects[id] = patched(projects[id], fields) }
    }

    func deleteProjectElsewhere(_ id: String) {
        lock.locked {
            projects[id] = nil
            for taskId in order where tasks[taskId]?["projectId"]?.string == id {
                change(taskId, action: "update") { _ = $0.removeValue(forKey: "projectId") }
            }
        }
    }

    func task(titled title: String) -> JSONValue? { allTasks.first { $0["title"]?.string == title } }

    func mutationsSent() -> [String] {
        lock.locked { requests.filter { $0.path == "/api/mutation" }.compactMap { $0.body["path"]?.string } }
    }

    func queriesSent() -> [String] {
        lock.locked { requests.filter { $0.path == "/api/query" }.compactMap { $0.body["path"]?.string } }
    }

    func expireTokens() { lock.locked { validJwts.removeAll() } }

    // MARK: Auth

    private func pair(_ body: JSONValue) -> HTTPReply {
        guard body["code"]?.string == Self.pairingCode else {
            return HTTPReply(status: 401, json: ["error": "invalid_grant", "error_description": "The code or token is not valid"])
        }
        return HTTPReply(status: 200, json: [
            "deviceId": "dev1", "deviceName": body["deviceName"] ?? "Phone", "deviceToken": .string(Self.deviceToken),
            "convexUrl": .string(Self.cloud),
        ])
    }

    private func token(_ body: JSONValue) -> HTTPReply {
        guard !revoked, body["deviceToken"]?.string == Self.deviceToken else {
            return HTTPReply(status: 401, json: ["error": "invalid_grant", "error_description": "The code or token is not valid"])
        }
        let jwt = "jwt-\(idPrefix)-\(nextJwt)"
        nextJwt += 1
        validJwts.insert(jwt)
        return HTTPReply(status: 200, json: ["token": .string(jwt), "tokenType": "Bearer", "expiresIn": 3600, "expiresAt": .of(clock() + 3_600_000)])
    }

    // MARK: App functions

    private func success(_ value: JSONValue) -> HTTPReply { HTTPReply(status: 200, json: ["status": "success", "value": value]) }

    /// What `fail(code, message)` in `backend/convex/lib/core.ts` makes of a call.
    private func refusal(_ code: String, _ message: String) -> HTTPReply {
        HTTPReply(status: Self.udfFailed, json: [
            "status": "error", "errorMessage": .string("[Request ID: 1] Server Error\nUncaught ConvexError: \(message)\n"),
            "errorData": ["code": .string(code), "message": .string(message)],
        ])
    }

    private func refusal(_ refusal: Refusal) -> HTTPReply { self.refusal(refusal.code, refusal.message) }

    /// What Convex itself answers when it did not run a function to its end: HTTP 200 and no `errorData`.
    private func fault(_ reason: String) -> HTTPReply {
        HTTPReply(status: 200, json: ["status": "error", "errorMessage": .string("[Request ID: 1] Server Error\n\(reason)\n")])
    }

    private func missing(_ path: String) -> HTTPReply { fault("Could not find public function for '\(path)'.") }

    private func unknownArgument(_ name: String) -> HTTPReply {
        fault("ArgumentValidationError: Object contains extra field `\(name)` that is not in the validator.")
    }

    /// What a paused deployment answers: a function call fails as any other, `/auth/*` with 500.
    private func pausedReply(_ urlPath: String) -> HTTPReply {
        let reason = "Cannot run functions while this deployment is paused. Resume the deployment in the dashboard settings to allow functions to run."
        if urlPath.hasPrefix("/api/") { return fault(reason) }
        return HTTPReply(status: 500, json: ["code": .string("[Request ID: 1] Server Error: \(reason)"), "trace": .string(reason)])
    }

    private func query(_ path: String, _ args: JSONValue) -> HTTPReply {
        switch path {
        case "app:listAll": return success(.array(listedTasks(inTrash: false)))
        case "app:listTrash": return success(.array(listedTasks(inTrash: true)))
        case "app:getSettings": return success(settings)
        case "app:listProjects": return hasProjects ? success(.array(sortedProjects())) : missing(path)
        case "app:planHealth": return success(planHealth)
        case "app:listApprovals": return success(["approvals": .array(approvals)])
        case "app:listProposals": return success(.array(proposals))
        case "app:getTask":
            let id = args["taskId"]?.string ?? ""
            guard id.hasPrefix(idPrefix) else {
                return refusal("invalid_argument", "Invalid arguments: taskId must be a task id or \"#<number>\", got \"\(id)\"")
            }
            guard let task = tasks[id] else { return refusal("not_found", "Task \(id) not found") }
            return success(["task": task, "history": .array(events[id] ?? [])])
        default: return missing(path)
        }
    }

    private func listedTasks(inTrash: Bool) -> [JSONValue] {
        order.compactMap { tasks[$0] }.filter { ($0["deletedAt"] != nil) == inTrash && (inTrash || $0["proposedAt"] == nil) }.map { task in
            guard !hasProjects, var fields = task.object else { return task }
            fields.removeValue(forKey: "projectId")
            return .object(fields)
        }
    }

    private func mutation(_ path: String, _ args: JSONValue) -> HTTPReply {
        if let clientId = args["clientId"]?.string, let earlier = seenClientIds[clientId] { return success(earlier) }
        if args["projectId"] != nil, ["app:add", "app:update"].contains(path), !hasProjects {
            return unknownArgument("projectId")
        }
        let value: JSONValue
        switch path {
        case "app:addProject", "app:updateProject", "app:deleteProject":
            guard hasProjects else { return missing(path) }
            switch projectMutation(path, args) {
            case .success(let result): value = result
            case .failure(let reason): return refusal(reason)
            }
        case "app:add":
            if let ref = args["projectId"]?.string {
                if case .failure(let reason) = projectTarget(ref, current: nil) { return refusal(reason) }
            }
            value = add(args)
        case "app:updateSettings":
            var next = settings.object ?? [:]
            for key in ["timezone", "summaryTime", "defaultReminderMinutes"] {
                if let field = args[key] { next[key] = field }
            }
            settings = .object(next)
            value = settings
        case "app:setNow" where args["taskId"]?.isNull == true:
            for id in order where tasks[id]?["isNow"]?.bool == true { change(id, action: "setNow") { $0["isNow"] = false } }
            value = .null
        default:
            let id = args["taskId"]?.string ?? ""
            guard tasks[id] != nil else { return refusal("not_found", "Task \(id) not found") }
            if tasks[id]?["deletedAt"] != nil, path != "app:restore" {
                return refusal("invalid_argument", "Task is in the trash; restore it first")
            }
            var resolved = args.object ?? [:]
            if let ref = args["projectId"]?.string {
                switch projectTarget(ref, current: tasks[id]?["projectId"]?.string) {
                case .success(let projectId): resolved["projectId"] = projectId.map(JSONValue.string) ?? .null
                case .failure(let reason): return refusal(reason)
                }
            }
            switch path {
            case "app:update":
                change(id, action: "update") { task in
                    for (key, field) in resolved where key != "taskId" && key != "clientId" {
                        task[key] = field.isNull ? nil : field
                    }
                }
            case "app:complete":
                if args["completedOn"] != nil, !takesCompletedOn {
                    return unknownArgument("completedOn")
                }
                let wasDone = tasks[id]?["status"]?.string == "done"
                change(id, action: "complete") { $0["status"] = "done"; $0["completedAt"] = .of(clock()); $0["isNow"] = false }
                let next = wasDone ? nil : repeatAfter(id, completedOn: args["completedOn"]?.string)
                value = ["task": tasks[id] ?? .null, "next": next.flatMap { tasks[$0] } ?? .null]
                if let clientId = args["clientId"]?.string { seenClientIds[clientId] = value }
                return success(value)
            case "app:setStatus":
                change(id, action: "setStatus") { task in
                    task["status"] = args["status"]
                    if args["status"]?.string != "doing" { task["isNow"] = false }
                    if args["status"]?.string != "done" { task["completedAt"] = nil }
                }
            case "app:setNow":
                for other in order where other != id {
                    change(other, action: "setNow", touch: tasks[other]?["isNow"]?.bool == true) { $0["isNow"] = false }
                }
                change(id, action: "setNow") { $0["isNow"] = true; $0["status"] = "doing" }
            case "app:reschedule":
                change(id, action: "update") { $0["dueDate"] = args["dueDate"] }
            case "app:archive":
                change(id, action: "archive") { $0["archivedAt"] = .of(clock()); $0["isNow"] = false }
            case "app:softDelete":
                change(id, action: "delete") { $0["deletedAt"] = .of(clock()); $0["isNow"] = false }
            case "app:restore":
                change(id, action: "restore") { task in if task["deletedAt"] != nil { task["deletedAt"] = nil } else { task["archivedAt"] = nil } }
            default:
                return missing(path)
            }
            value = tasks[id] ?? .null
        }
        if let clientId = args["clientId"]?.string { seenClientIds[clientId] = value }
        return success(value)
    }

    private func add(_ args: JSONValue) -> JSONValue {
        let id = "\(idPrefix)\(nextId)"
        nextId += 1
        var task: [String: JSONValue] = [
            "id": .string(id), "ref": .of(nextId - 1), "title": args["title"] ?? "", "status": "todo", "isNow": false,
            "links": [], "checklist": [], "createdAt": .of(clock()), "updatedAt": .of(clock()),
        ]
        for key in ["note", "dueDate", "dueTime", "clientId", "status", "resumeNote", "repeat", "links", "checklist", "reminders"] {
            if let value = args[key] { task[key] = value }
        }
        if let ref = args["projectId"]?.string, case .success(let projectId?) = projectTarget(ref, current: nil) { task["projectId"] = .string(projectId) }
        tasks[id] = .object(task)
        order.append(id)
        record(id, "create", by: ("app", nil), before: nil, after: .object(task))
        return .object(task)
    }

    /// The next occurrence a completed repeating task creates, as the backend's `complete`: the same fields (agent
    /// work included) on the date `Recurrence.advance` gives for today in the settings' zone, or for an earlier
    /// [completedOn], the checklist and the criteria unticked. Returns its id.
    private func repeatAfter(_ id: String, completedOn: String?) -> String? {
        guard let done = tasks[id]?.object, let rule = RepeatRule.parse(done["repeat"]) else { return nil }
        let today = HelmDates.localDate(clock(), settings["timezone"]?.string)
        let day = completedOn.map { min($0, today) } ?? today
        guard let occurrence = Recurrence.advance(rule, dueDate: done["dueDate"]?.string, today: day) else { return nil }
        var next = done.filter { ["title", "note", "dueTime", "links", "reminders", "projectId", "plan"].contains($0.key) }
        if let acceptance = done["acceptance"]?.array {
            next["acceptance"] = .array(acceptance.map { item in
                var unmet = item.object ?? [:]
                unmet["met"] = false
                return .object(unmet)
            })
        }
        next["dueDate"] = .string(occurrence.dueDate)
        next["repeat"] = occurrence.repeat.wire
        next["checklist"] = .array((done["checklist"]?.array ?? []).map { item in
            var unticked = item.object ?? [:]
            unticked["done"] = false
            return .object(unticked)
        })
        let newId = "\(idPrefix)\(nextId)"
        nextId += 1
        next["id"] = .string(newId)
        next["ref"] = .of(nextId - 1)
        next["status"] = "todo"
        next["isNow"] = false
        next["createdAt"] = .of(clock())
        next["updatedAt"] = .of(clock())
        tasks[newId] = .object(next)
        order.append(newId)
        record(newId, "repeat", by: ("app", nil), before: nil, after: ["dueDate": .string(occurrence.dueDate), "repeatedFrom": .string(id)])
        return newId
    }

    /// Changes a task and records the fields that changed, as the backend's `patchTask`; an edit that changes
    /// nothing is not recorded.
    private func change(
        _ id: String, action: String = "update", by actor: (String, String?) = ("app", nil), touch: Bool = true,
        _ edit: (inout [String: JSONValue]) -> Void
    ) {
        guard var task = tasks[id]?.object else { return }
        let old = task
        edit(&task)
        let keys = Set(old.keys).union(task.keys).filter { $0 != "updatedAt" && old[$0] != task[$0] }
        if touch && !keys.isEmpty { task["updatedAt"] = .of(max(clock(), (task["updatedAt"]?.int64 ?? 0) + 1)) }
        tasks[id] = .object(task)
        guard !keys.isEmpty else { return }
        let before = Dictionary(uniqueKeysWithValues: keys.map { ($0, old[$0] ?? .null) })
        let after = Dictionary(uniqueKeysWithValues: keys.map { ($0, task[$0] ?? .null) })
        record(id, action, by: actor, before: .object(before), after: .object(after))
    }

    // MARK: Projects (backend 0.13.0, convex/lib/projectOps.ts)

    struct Refusal: Error {
        var code = "invalid_argument"
        let message: String
    }

    private func sortedProjects() -> [JSONValue] {
        projects.values.sorted { ($0["position"]?.double ?? 0, $0["id"]?.string ?? "") < ($1["position"]?.double ?? 0, $1["id"]?.string ?? "") }
    }

    private func nameKey(_ name: String) -> String { ProjectRules.nameKey(name) }

    /// A project by id, or by name in any case.
    private func findProject(_ ref: String) -> JSONValue? {
        projects[ref] ?? projects.values.first { nameKey($0["name"]?.string ?? "") == nameKey(ref) }
    }

    /// The project a task goes to: nil for "none"; an archived project takes only the task already in it.
    private func projectTarget(_ ref: String, current: String?) -> Result<String?, Refusal> {
        if nameKey(ref) == ProjectRules.noProject { return .success(nil) }
        guard let project = findProject(ref), let id = project["id"]?.string else {
            return .failure(Refusal(code: "not_found", message: "Project \"\(ref)\" not found"))
        }
        if project["archived"]?.bool == true, id != current {
            return .failure(Refusal(message: "Project \"\(project["name"]?.string ?? "")\" is archived; restore it first"))
        }
        return .success(id)
    }

    private func patched(_ project: JSONValue?, _ fields: [String: JSONValue]) -> JSONValue {
        var next = project?.object ?? [:]
        for (key, value) in fields { next[key] = value.isNull ? nil : value }
        next["updatedAt"] = .of(max(clock(), (next["updatedAt"]?.int64 ?? 0) + 1))
        return .object(next)
    }

    private func addProject(_ args: JSONValue) -> JSONValue {
        let id = "prj\(nextProjectId)"
        nextProjectId += 1
        let last = projects.values.compactMap { $0["position"]?.double }.max() ?? 0
        var project: [String: JSONValue] = [
            "id": .string(id), "name": args["name"] ?? "", "position": .number(max(last, 0) + 1024), "archived": false,
            "createdAt": .of(clock()), "updatedAt": .of(clock()),
        ]
        for key in ["color", "icon", "note", "clientId"] {
            if let value = args[key] { project[key] = value }
        }
        projects[id] = .object(project)
        return ["project": .object(project), "moved": [], "skipped": []]
    }

    private func projectMutation(_ path: String, _ args: JSONValue) -> Result<JSONValue, Refusal> {
        if path == "app:addProject" {
            let name = args["name"]?.string ?? ""
            if let taken = projects.values.first(where: { nameKey($0["name"]?.string ?? "") == nameKey(name) }) {
                let archived = taken["archived"]?.bool == true ? " (archived)" : ""
                return .failure(Refusal(message: "A project named \"\(taken["name"]?.string ?? "")\" already exists\(archived)"))
            }
            return .success(addProject(args))
        }
        guard let ref = args["projectId"]?.string, let project = findProject(ref), let id = project["id"]?.string else {
            return .failure(Refusal(code: "not_found", message: "Project \"\(args["projectId"]?.string ?? "")\" not found"))
        }
        if path == "app:updateProject" {
            if let name = args["name"]?.string,
               let taken = projects.values.first(where: { $0["id"]?.string != id && nameKey($0["name"]?.string ?? "") == nameKey(name) }) {
                let archived = taken["archived"]?.bool == true ? " (archived)" : ""
                return .failure(Refusal(message: "A project named \"\(taken["name"]?.string ?? "")\" already exists\(archived)"))
            }
            var fields: [String: JSONValue] = [:]
            for key in ["name", "color", "icon", "note", "position"] {
                if let value = args[key] { fields[key] = value }
            }
            if let archived = args["archived"]?.bool {
                fields["archived"] = .bool(archived)
                fields["archivedAt"] = archived ? .of(clock()) : .null
            }
            projects[id] = patched(project, fields)
            return .success(projects[id] ?? .null)
        }
        let moveTo = args["moveTasksTo"]?.string
        var target: String?
        if let moveTo {
            switch projectTarget(moveTo, current: nil) {
            case .success(let resolved): target = resolved
            case .failure(let reason): return .failure(reason)
            }
        }
        let owned = order.filter { tasks[$0]?["projectId"]?.string == id }
        if !owned.isEmpty, moveTo == nil {
            return .failure(Refusal(
                code: "precondition_failed",
                message: "Project \"\(project["name"]?.string ?? "")\" has \(owned.count) tasks: pass moveTasksTo, a project or \"none\""
            ))
        }
        for taskId in owned {
            change(taskId, action: "update") { $0["projectId"] = target.map(JSONValue.string) }
        }
        projects[id] = nil
        return .success(["project": project, "moved": .array(owned.map(JSONValue.string))])
    }

    private func record(_ id: String, _ action: String, by actor: (String, String?), before: JSONValue?, after: JSONValue?) {
        var event: [String: JSONValue] = [
            "at": .of(clock()), "actor": .string(actor.0), "actorName": .of(actor.1), "action": .string(action),
            "before": before ?? .null, "after": after ?? .null,
        ]
        event["by"] = .string(actor.0 == "agent" && actor.1 != nil ? "agent: \(actor.1!)" : actor.0)
        events[id, default: []].append(.object(event))
    }
}

/// Restores a task elsewhere right after the next `app:listAll` answer, before `app:listTrash` is read.
actor RestoringTaskTransport: HTTPTransport {
    private let server: FakeServer
    private var taskId: String?

    init(_ server: FakeServer) { self.server = server }

    func restoreAfterNextActiveQuery(_ id: String) { taskId = id }

    func post(_ url: URL, json: Data, bearer: String?) async throws -> HTTPReply {
        let reply = try await server.post(url, json: json, bearer: bearer)
        if let id = taskId, JSONValue.decode(json)?["path"]?.string == RemoteJSON.queryTasks {
            taskId = nil
            server.editElsewhere(id, ["deletedAt": .null])
        }
        return reply
    }
}
