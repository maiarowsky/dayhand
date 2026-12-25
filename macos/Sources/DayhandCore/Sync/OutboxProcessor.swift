import Foundation

/// Durable queue of local changes, as the processor needs it.
public protocol OutboxStore: Sendable {
    /// The oldest waiting change, with [seq] the oldest after that one; nil when there is none.
    func next(after seq: Int64?) async throws -> OutboxOp?
    func serverIdOf(_ taskLocalId: String) async throws -> String?
    /// The server id of the project with [localId], or nil when it is not on this Mac.
    func projectRef(_ localId: String) async throws -> String?
    /// Whether the server has projects, as the last snapshot or project call said.
    func projectSupport() async throws -> ProjectSupport
    /// The server applied [op]: forget it (and remember the server id of a new task).
    func acknowledge(_ op: OutboxOp, value: JSONValue) async throws
    /// The server refused [op] for good: forget it and let the next snapshot repair the row.
    func reject(_ op: OutboxOp, reason: String) async throws
    /// The server does not know an argument of [op], as its error [reason] says: true when [op] now goes without it,
    /// false when the error is about something else.
    func adapt(_ op: OutboxOp, reason: String) async throws -> Bool
    func recordFailure(_ op: OutboxOp, reason: String) async throws
}

public enum DrainResult: Hashable, Sendable {
    case done, moreLeft, retryLater, unauthorized
}

/**
 * Sends the outbox in order, one change at a time. A change leaves the queue only when the server decided about it; on
 * any doubt the processor stops, so nothing behind it can overtake it. Only a change the server keeps answering without
 * a decision, [patience] times by now, is stepped over: it stays in the queue and is tried again in every run, and of the
 * changes behind it only those that build on it wait ([waits]), so it cannot hold up the rest for good. A change to a
 * task the server does not have is stepped over the same way at once: the next snapshot decides about the task.
 * Resending after a lost answer is safe because every change carries the `clientId` the backend deduplicates on.
 * The outbox holds task changes and settings only.
 */
public struct OutboxProcessor: Sendable {
    public static let maxOpsPerRun = 200
    /// Until a change has failed this often the server itself may be in trouble, so it is not asked about the others.
    static let patience = 3
    /// The changes about no single task: the "now" flag moves from task to task.
    private static let acrossTasks: Set<String> = [Mutations.setNow, Mutations.updateSettings]

    let store: OutboxStore
    let sender: MutationSender
    let maxOps: Int

    public init(store: OutboxStore, sender: MutationSender, maxOps: Int = OutboxProcessor.maxOpsPerRun) {
        self.store = store
        self.sender = sender
        self.maxOps = maxOps
    }

    public func drain() async throws -> DrainResult {
        var stuck: [OutboxOp] = []
        var missingTasks: Set<String> = []
        var decided = 0
        while let op = try await store.next(after: stuck.last?.seq) {
            if try await waits(op, for: stuck, missingTasks: missingTasks) {
                if let localId = op.taskLocalId,
                   missingTasks.contains(where: { localId.hasPrefix(TaskRepository.nextOccurrencePrefix($0)) }) {
                    missingTasks.insert(localId)
                }
                stuck.append(op)
                continue
            }
            guard decided < maxOps else { return .moreLeft }
            switch try await send(op) {
            case .decided:
                decided += 1
            case .taskMissing:
                if let localId = op.taskLocalId { missingTasks.insert(localId) }
                stuck.append(op)
            case .undecided:
                guard op.attempts + 1 >= Self.patience else { return .retryLater }
                stuck.append(op)
            case .noAnswer:
                return .retryLater
            case .unauthorized:
                return .unauthorized
            }
        }
        return stuck.isEmpty ? .done : .retryLater
    }

    private enum Outcome {
        /// Gone from the queue, or changed so that it goes again at once.
        case decided
        /// The server has no such task; hold back only this task's ops until the snapshot decides rollback vs purge.
        case taskMissing
        case undecided, noAnswer, unauthorized
    }

    private func send(_ op: OutboxOp) async throws -> Outcome {
        let args: JSONValue
        switch try await argsFor(op) {
        case .send(let ready): args = ready
        case .refuse(let reason):
            try await store.reject(op, reason: reason)
            return .decided
        }
        switch await sender.send(mutation: op.mutation, args: args) {
        case .applied(let value):
            try await store.acknowledge(op, value: value)
            return .decided
        case .rejected(let message):
            if let id = args["taskId"]?.string, RemoteJSON.isTaskNotFound(message, id: id) {
                try await store.recordFailure(op, reason: message)
                return .taskMissing
            }
            try await store.reject(op, reason: message)
            return .decided
        case .undecided(let message):
            if try await store.adapt(op, reason: message) { return .decided }
            try await store.recordFailure(op, reason: message)
            return .undecided
        case .unauthorized:
            try await store.recordFailure(op, reason: "unauthorized")
            return .unauthorized
        case .failed(let message):
            try await store.recordFailure(op, reason: message)
            return .noAnswer
        }
    }

    /// Whether [op] builds on a stuck change: one about the same task, the completion that makes the task of [op] on the
    /// server, an unsent occurrence of a parent missing on the server, or, when both are [acrossTasks], one of the same kind.
    private func waits(_ op: OutboxOp, for stuck: [OutboxOp], missingTasks: Set<String>) async throws -> Bool {
        if Self.acrossTasks.contains(op.mutation), stuck.contains(where: { $0.mutation == op.mutation }) { return true }
        guard let localId = op.taskLocalId else { return false }
        if stuck.contains(where: { $0.taskLocalId == localId }) { return true }
        if missingTasks.contains(where: { localId.hasPrefix(TaskRepository.nextOccurrencePrefix($0)) }) {
            return try await store.serverIdOf(localId) == nil
        }
        guard stuck.contains(where: { $0.shownNext == localId }) else { return false }
        return try await store.serverIdOf(localId) == nil
    }

    /// The arguments as sent, or why the change cannot be sent at all.
    enum Prepared {
        case send(JSONValue)
        case refuse(String)
    }

    /// Stored arguments plus the task's server id, which a task created offline gets only after its `add`, and the
    /// server id of the task's project.
    private func argsFor(_ op: OutboxOp) async throws -> Prepared {
        guard case .object(var args) = JSONValue.decode(op.argsJson) else { return .refuse("unreadable change") }
        args.removeValue(forKey: Mutations.shownNext)
        if let reason = try await resolveProject(op, &args) { return .refuse(reason) }
        guard let localId = op.taskLocalId, op.mutation != Mutations.add else { return .send(.object(args)) }
        guard let serverId = try await store.serverIdOf(localId) else { return .refuse("task never reached the server") }
        args["taskId"] = .string(serverId)
        return .send(.object(args))
    }

    /**
     * Swaps the project's `localId` in `projectId` for its server id. A server without projects gets no `projectId`,
     * nor does a change sent again after the server refused its project. A project no longer on this Mac is refused
     * as the server words it, so the change goes again without it. Returns the reason for a refusal.
     */
    private func resolveProject(_ op: OutboxOp, _ args: inout [String: JSONValue]) async throws -> String? {
        guard let project = args["projectId"] else { return nil }
        let unsupported = try await store.projectSupport() == .unsupported
        if unsupported || op.lastError.map(RemoteJSON.refusesProject) == true {
            args.removeValue(forKey: "projectId")
            return nil
        }
        // null takes the task out of its project.
        guard let localId = project.string else { return nil }
        guard let serverId = try await store.projectRef(localId) else { return "Project \"\(localId)\" not found" }
        args["projectId"] = .string(serverId)
        return nil
    }
}
