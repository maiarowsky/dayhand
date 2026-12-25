import CryptoKit
import DayhandLocalization
import Foundation
import GRDB

public enum RepositoryError: Error, Hashable, Sendable {
    case invalid(String)
}

/**
 * Every user action changes the local row and appends its server mutation to the outbox in one transaction, as the
 * Android app's `TaskRepository`, so the screen updates at once and the change cannot be lost or sent without being
 * shown. [onOutboxChanged] wakes the sync engine. Project management is the exception: it is online only, through
 * `SyncEngine`'s project calls (`ProjectCalls.swift`).
 */
public final class TaskRepository: Sendable {
    public static let trashRetentionMs: Int64 = 30 * 24 * 60 * 60 * 1000

    public let database: AppDatabase
    let clock: @Sendable () -> Int64
    let newId: @Sendable () -> String
    let onOutboxChanged: @Sendable () -> Void
    private let localTimezone: @Sendable () -> String
    private let repeatsOnMac: @Sendable () -> Bool

    /// [repeatsOnMac] is true only while the Mac has no server; the Mac then creates the next occurrence locally.
    /// With a server, even one out of reach, the server creates it and the Mac shows it meanwhile (see `complete`).
    public init(
        database: AppDatabase,
        clock: @escaping @Sendable () -> Int64 = Clock.nowMs,
        newId: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
        onOutboxChanged: @escaping @Sendable () -> Void = {},
        localTimezone: @escaping @Sendable () -> String = { TimeZone.current.identifier },
        repeatsOnMac: @escaping @Sendable () -> Bool = { false }
    ) {
        self.database = database
        self.clock = clock
        self.newId = newId
        self.onOutboxChanged = onOutboxChanged
        self.localTimezone = localTimezone
        self.repeatsOnMac = repeatsOnMac
    }

    var writer: DatabaseQueue { database.writer }

    // MARK: Reading

    public func allTasks() async throws -> [TaskItem] {
        try await writer.read { db in try TaskItem.fetchAll(db) }
    }

    public func task(_ localId: String) async throws -> TaskItem? {
        try await writer.read { db in try TaskItem.fetchOne(db, key: localId) }
    }

    public func pendingOps() async throws -> [OutboxOp] {
        try await writer.read { db in try OutboxOp.order(Column("seq")).fetchAll(db) }
    }

    /// Every task, again after each change.
    public func observeTasks() -> AsyncValueObservation<[TaskItem]> {
        ValueObservation.tracking { db in try TaskItem.fetchAll(db) }.values(in: writer)
    }

    /// The number of changes waiting for the server, again after each change.
    public func observePendingCount() -> AsyncValueObservation<Int> {
        ValueObservation.tracking { db in try OutboxOp.fetchCount(db) }.values(in: writer)
    }

    /// The cached change history of a task the server knows, newest first.
    public func history(_ serverId: String) async throws -> [TaskEvent] {
        try await writer.read { db in try Self.history(db, serverId) }
    }

    /// The cached change history of [serverId], newest first, again after each change.
    public func observeHistory(_ serverId: String) -> AsyncValueObservation<[TaskEvent]> {
        ValueObservation.tracking { db in try Self.history(db, serverId) }.values(in: writer)
    }

    private static func history(_ db: Database, _ serverId: String) throws -> [TaskEvent] {
        try TaskEvent.filter(Column("taskServerId") == serverId).order(Column("at").desc, Column("id")).fetchAll(db)
    }

    // MARK: Changes

    /// Adds a task, in project [projectLocalId] when given; [dueTime] is kept only together with [dueDate], as the
    /// backend requires.
    @discardableResult
    public func add(
        title: String, dueDate: String?, dueTime: String?, note: String? = nil, projectLocalId: String? = nil
    ) async throws -> TaskItem {
        guard let cleanTitle = TaskRules.title(title) else { throw RepositoryError.invalid(tr("The title must be 1 to \(TaskRules.maxTitle) characters.")) }
        let cleanNote = note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        guard (cleanNote?.jsLength ?? 0) <= TaskRules.maxNote else { throw RepositoryError.invalid(tr("The note is too long.")) }
        let date = dueDate.flatMap { CivilDate($0) == nil ? nil : $0 }
        let time = date == nil ? nil : dueTime.flatMap { ClockTime($0) == nil ? nil : $0 }
        let now = clock()
        let localId = newId()
        let task = TaskItem(
            localId: localId, clientId: localId, title: cleanTitle, note: cleanNote, dueDate: date, dueTime: time,
            createdAt: now, updatedAt: now, projectLocalId: projectLocalId
        )
        var args: [String: JSONValue] = ["title": .string(cleanTitle)]
        if let cleanNote { args["note"] = .string(cleanNote) }
        if let date { args["dueDate"] = .string(date) }
        if let time { args["dueTime"] = .string(time) }
        if let projectLocalId { args["projectId"] = .string(projectLocalId) }
        let op = makeOp(Mutations.add, localId, args, now: now, clientId: localId)
        try await writer.write { db in
            if let projectLocalId { try Self.checkTarget(db, projectLocalId) }
            try task.save(db)
            var op = op
            try op.insert(db)
        }
        onOutboxChanged()
        return task
    }

    /**
     * Marks a task done. Without a server the Mac creates its next occurrence from the locally stored fields,
     * clears the completed task's repeat rule, and queues the rule-clear, completion and new task together.
     * With a server, even one out of reach, the Mac shows the next occurrence at once and queues only completion,
     * with the local day (`completedOn`); the server creates the occurrence from its own copy (criteria and plan
     * included), and its answer links the one shown here to it or removes it (`acknowledge`, `reject`).
     */
    public func complete(_ localId: String) async throws {
        let onMac = repeatsOnMac()
        let zone = localTimezone()
        let now = clock()
        let completeOp = makeOp(Mutations.complete, localId, [:], now: now)
        let changed = try await writer.write { db -> Bool in
            guard var task = try TaskItem.fetchOne(db, key: localId), !task.inTrash else { return false }
            let rule = task.repeat
            let wasDone = task.status == .done
            task.status = .done
            task.completedAt = now
            task.isNow = false
            task.updatedAt = now
            var complete = completeOp
            guard let rule, !wasDone else {
                try task.save(db)
                try complete.insert(db)
                return true
            }
            let today = HelmDates.localDate(now, try Meta.settings(db, localTimezone: zone).timezone)
            guard onMac else {
                try task.save(db)
                var args: [String: JSONValue] = ["clientId": .string(complete.clientId), "completedOn": .string(today)]
                if let occurrence = Recurrence.advance(rule, dueDate: task.dueDate, today: today) {
                    var next = self.nextOccurrence(of: task, occurrence, now: now)
                    next.clientId = nil
                    next.acceptance = task.acceptance.map { AcceptanceItem(id: $0.id, text: $0.text) }
                    next.plan = task.plan
                    try next.save(db)
                    args[Mutations.shownNext] = .string(next.localId)
                }
                complete.argsJson = JSONValue.object(args).encoded()
                try complete.insert(db)
                return true
            }
            task.repeat = nil
            try task.save(db)
            var stopRepeating = self.makeOp(Mutations.update, localId, ["repeat": .null], now: now)
            try stopRepeating.insert(db)
            try complete.insert(db)
            if let occurrence = Recurrence.advance(rule, dueDate: task.dueDate, today: today) {
                let next = self.nextOccurrence(of: task, occurrence, now: now)
                try next.save(db)
                var add = self.makeOp(Mutations.add, next.localId, Self.addArgs(next), now: now, clientId: next.localId)
                try add.insert(db)
            }
            return true
        }
        if changed { onOutboxChanged() }
    }

    /// Back from done to the to-do list.
    public func reopen(_ localId: String) async throws {
        try await edit(localId, Mutations.setStatus, ["status": "todo"]) { task, _ in
            task.status = .todo
            task.completedAt = nil
            task.isNow = false
        }
    }

    /// To do and in progress through `setStatus`, done through `complete`, which creates the next occurrence
    /// locally only without a server. Leaving in progress clears the "now" flag, as on the server.
    public func move(_ localId: String, to status: TaskStatus) async throws {
        guard let current = try await task(localId), current.status != status else { return }
        switch status {
        case .done: try await complete(localId)
        case .todo: try await reopen(localId)
        case .doing:
            try await edit(localId, Mutations.setStatus, ["status": "doing"]) { task, _ in
                task.status = .doing
                task.completedAt = nil
            }
        }
    }

    public func rename(_ localId: String, to title: String) async throws {
        guard let clean = TaskRules.title(title) else { throw RepositoryError.invalid(tr("The title must be 1 to \(TaskRules.maxTitle) characters.")) }
        try await edit(localId, Mutations.update, ["title": .string(clean)]) { task, _ in task.title = clean }
    }

    /// Sets the note; a blank note clears it.
    public func setNote(_ localId: String, _ note: String) async throws {
        let clean = note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : note
        guard (clean?.jsLength ?? 0) <= TaskRules.maxNote else { throw RepositoryError.invalid(tr("The note is too long.")) }
        try await edit(localId, Mutations.update, ["note": .of(clean)]) { task, _ in task.note = clean }
    }

    /// Sets the day (YYYY-MM-DD) and the optional time (HH:MM); no day clears both.
    public func setDue(_ localId: String, date: String?, time: String?) async throws {
        if let date, CivilDate(date) == nil { throw RepositoryError.invalid(tr("That is not a date.")) }
        if let time, ClockTime(time) == nil { throw RepositoryError.invalid(tr("That is not a time.")) }
        let cleanTime = date == nil ? nil : time
        try await edit(localId, Mutations.update, ["dueDate": .of(date), "dueTime": .of(cleanTime)]) { task, _ in
            task.dueDate = date
            task.dueTime = cleanTime
        }
    }

    /// Moves a task to [date] (YYYY-MM-DD), keeping its time.
    public func reschedule(_ localId: String, to date: String) async throws {
        guard CivilDate(date) != nil else { throw RepositoryError.invalid(tr("That is not a date.")) }
        try await edit(localId, Mutations.reschedule, ["dueDate": .string(date)]) { task, _ in task.dueDate = date }
    }

    /// Sets the repeat rule; nil stops repeating.
    public func setRepeat(_ localId: String, _ rule: RepeatRule?) async throws {
        if let rule, !TaskRules.isValid(rule) { throw RepositoryError.invalid(tr("The repeat rule is not valid.")) }
        try await edit(localId, Mutations.update, ["repeat": rule?.wire ?? .null]) { task, _ in task.repeat = rule }
    }

    /// The task's own reminders instead of the defaults; nil goes back to the defaults, an empty list means none.
    public func setReminders(_ localId: String, _ reminders: [TaskReminder]?) async throws {
        let clean: [TaskReminder]?
        if let reminders {
            guard let checked = TaskRules.reminders(reminders) else { throw RepositoryError.invalid(tr("The reminders are not valid.")) }
            clean = checked
        } else {
            clean = nil
        }
        try await edit(localId, Mutations.update, ["reminders": clean.map { .array($0.map(\.wire)) } ?? .null]) { task, _ in
            task.reminders = clean
        }
    }

    /// Ticks or unticks one checklist item; the backend replaces the list as a whole.
    public func toggleItem(_ localId: String, _ itemId: String) async throws {
        try await editChecklist(localId) { items in items.map { $0.id == itemId ? ChecklistItem(id: $0.id, title: $0.title, done: !$0.done) : $0 } }
    }

    public func addItem(_ localId: String, _ title: String) async throws {
        let id = newId()
        try await editChecklist(localId) { items in items + [ChecklistItem(id: id, title: title)] }
    }

    public func removeItem(_ localId: String, _ itemId: String) async throws {
        try await editChecklist(localId) { items in items.filter { $0.id != itemId } }
    }

    public func setResumeNote(_ localId: String, _ note: String) async throws {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = trimmed.isEmpty ? nil : trimmed
        guard (clean?.jsLength ?? 0) <= TaskRules.maxResumeNote else { throw RepositoryError.invalid(tr("The note is too long.")) }
        try await edit(localId, Mutations.update, ["resumeNote": .of(clean)]) { task, _ in task.resumeNote = clean }
    }

    public func archive(_ localId: String) async throws {
        try await edit(localId, Mutations.archive) { task, now in
            task.archivedAt = now
            task.isNow = false
        }
    }

    /// Moves a task to the trash; the server keeps it there for 30 days.
    public func moveToTrash(_ localId: String) async throws {
        try await edit(localId, Mutations.softDelete) { task, now in
            task.deletedAt = now
            task.isNow = false
        }
    }

    /// Brings a task back from the trash, or from the archive when it is not in the trash (backend `restore`).
    public func restore(_ localId: String) async throws {
        try await edit(localId, Mutations.restore) { task, _ in
            if task.deletedAt != nil { task.deletedAt = nil } else { task.archivedAt = nil }
        }
    }

    /// Makes [localId] the single "now" task (status doing), as the backend's `setNow` does.
    public func setNow(_ localId: String) async throws {
        let now = clock()
        let op = makeOp(Mutations.setNow, localId, [:], now: now)
        let changed = try await writer.write { db -> Bool in
            guard var target = try TaskItem.fetchOne(db, key: localId), !target.inTrash else { return false }
            for var other in try TaskItem.filter(Column("isNow") == true && Column("localId") != localId).fetchAll(db) {
                other.isNow = false
                other.updatedAt = now
                try other.save(db)
            }
            target.isNow = true
            target.status = .doing
            target.completedAt = nil
            target.updatedAt = now
            try target.save(db)
            var op = op
            try op.insert(db)
            return true
        }
        if changed { onOutboxChanged() }
    }

    /// No task is "now" any more.
    public func clearNow() async throws {
        let now = clock()
        let op = makeOp(Mutations.setNow, nil, ["taskId": .null], now: now)
        try await writer.write { db in
            for var task in try TaskItem.filter(Column("isNow") == true).fetchAll(db) {
                task.isNow = false
                task.updatedAt = now
                try task.save(db)
            }
            var op = op
            try op.insert(db)
        }
        onOutboxChanged()
    }

    // MARK: Server snapshots

    /// Writes a server snapshot into the database (see `ProjectMerger` and `SnapshotMerger`) and keeps its settings,
    /// except the fields a settings change still in the outbox sets. Returns whether the merged state changed,
    /// not whether SQLite executed a write (equal settings/support are written on every snapshot).
    @discardableResult
    public func apply(_ snapshot: Snapshot) async throws -> Bool {
        try await applySnapshot(snapshot).changed
    }

    /// Applies [snapshot] and also reports whether missing active tasks were re-queued to be sent again after a
    /// server rollback within the 30-day trash window. With [planUnknown] the server has none of the tasks this Mac
    /// had from a server, and only that and the time were written ([planUnknown]).
    func applySnapshot(_ snapshot: Snapshot) async throws -> (changed: Bool, requeued: Bool, planUnknown: Bool) {
        let now = clock()
        let zone = localTimezone()
        let result = try await writer.write { db -> (changed: Bool, requeued: Bool, planUnknown: Bool) in
            if snapshot.lacksPlan(of: try TaskItem.fetchAll(db)) {
                try Meta.writePlanUnknown(db, true)
                try Meta.writeLastSnapshotAt(db, now)
                return (false, false, true)
            }
            let previousProjects = try Self.allProjects(db)
            let previousSupport = try Meta.projectSupport(db)
            let projects = try ProjectSync.apply(db, snapshot.projects)
            let lastSnapshot = try Meta.lastSnapshotAt(db)
            let withinTrashWindow = lastSnapshot.map { now - $0 < Self.trashRetentionMs } ?? true
            let allLocal = try TaskItem.fetchAll(db)
            var toDelete: [String] = []
            var toResend: [TaskItem] = []
            for task in snapshot.missing(from: allLocal) {
                if task.inTrash || (task.cameFromServer && !withinTrashWindow) {
                    toDelete.append(task.localId)
                } else {
                    toResend.append(task)
                }
            }
            for localId in toDelete {
                _ = try OutboxOp.filter(Column("taskLocalId") == localId).deleteAll(db)
                _ = try TaskItem.deleteOne(db, key: localId)
                try Self.dropUnsent(db, try Self.unsentNext(db, localId))
            }
            if !toResend.isEmpty {
                try self.sendAgain(db, toResend, allTasks: allLocal, now: now, preserveProjects: projects.preservesLocalMembership)
            }
            let local = try TaskItem.fetchAll(db)
            let pending = try OutboxOp.order(Column("seq")).fetchAll(db)
            let plan = SnapshotMerger.merge(local: local, pending: pending, remote: snapshot.tasks, nowMs: now, projects: projects)
            for task in plan.upserts { try task.save(db) }
            if !plan.deletes.isEmpty { _ = try TaskItem.deleteAll(db, keys: plan.deletes) }
            // History of tasks that no longer exist on the Mac (purged from the trash on the server).
            try db.execute(sql: "DELETE FROM taskEvent WHERE taskServerId NOT IN (SELECT serverId FROM task WHERE serverId IS NOT NULL)")
            let mine = try Meta.settings(db, localTimezone: zone)
            let settings = SnapshotMerger.settings(local: mine, pending: pending, remote: snapshot.settings)
            try Meta.write(db, settings)
            try Meta.writeLastSnapshotAt(db, now)
            let projectsChanged = try previousProjects != Self.allProjects(db) || previousSupport != Meta.projectSupport(db)
            let changed = !toDelete.isEmpty || !toResend.isEmpty || !plan.upserts.isEmpty || !plan.deletes.isEmpty || settings != mine || projectsChanged
            return (changed, !toResend.isEmpty, false)
        }
        if result.requeued { onOutboxChanged() }
        return result
    }

    /// Whether the last snapshot came from a server without this Mac's plan. Nothing is sent to it until
    /// [recognizePlan], also after a restart.
    func planUnknown() async throws -> Bool {
        try await writer.read { db in try Meta.planUnknown(db) }
    }

    /// Whether [snapshot], read while [planUnknown], lists a task this Mac had from a server, which ends that. The time
    /// spent waiting does not count towards the 30 days after which a missing task goes.
    func recognizePlan(in snapshot: Snapshot) async throws -> Bool {
        let now = clock()
        return try await writer.write { db in
            try Meta.writeLastSnapshotAt(db, now)
            guard snapshot.listsAny(of: try TaskItem.fetchAll(db)) else { return false }
            try Meta.writePlanUnknown(db, false)
            return true
        }
    }

    /// Re-queues tasks confirmed missing on the server without any trace of deletion. Their `add` goes before every
    /// waiting change, and the waiting changes keep their order among all tasks: a next occurrence stays behind the
    /// completion that makes it, and the last "now" stays the last.
    private func sendAgain(_ db: Database, _ missing: [TaskItem], allTasks: [TaskItem], now: Int64, preserveProjects: Bool) throws {
        let allOutbox = try OutboxOp.order(Column("seq")).fetchAll(db)
        let completing = Set(allOutbox.filter { $0.mutation == Mutations.complete }.compactMap(\.taskLocalId))
        let activeProjects = Set(try Project.fetchAll(db).filter { $0.serverId != nil && !$0.isArchived }.map(\.localId))
        var before: [OutboxOp] = []
        var after: [OutboxOp] = []
        for task in missing {
            guard let formerId = task.serverId else { continue }
            let following = allOutbox.filter { $0.taskLocalId == task.localId && $0.mutation != Mutations.add }
            let nextIsDue = completing.contains(task.localId) || (task.serverUpdatedAt == nil && !allTasks.contains { Self.follows($0, done: task) })
            var sent = task
            sent.serverId = nil
            sent.clientId = task.clientId ?? formerId
            sent.serverUpdatedAt = nil
            sent.updatedAt = now
            sent.isNow = false
            if !preserveProjects, let projectId = sent.projectLocalId, !activeProjects.contains(projectId) {
                sent.projectLocalId = nil
            }
            if sent.status == .done && !nextIsDue { sent.repeat = nil }
            sent.proof = nil
            sent.claimedBy = nil
            sent.claimExpiresAt = nil
            sent.ref = nil
            sent.dependsOn = []
            try sent.save(db)
            let done = sent.status == .done
            var addTask = sent
            if done { addTask.status = .todo }
            before.append(makeOp(Mutations.add, sent.localId, Self.resendAddArgs(addTask), now: now, clientId: sent.clientId))
            let completesLater = following.last { $0.mutation == Mutations.complete || $0.mutation == Mutations.setStatus }?.mutation == Mutations.complete
            if done && !completesLater { before.append(makeOp(Mutations.complete, sent.localId, [:], now: now)) }
            let archivesLater = following.last { $0.mutation == Mutations.archive || $0.mutation == Mutations.restore }?.mutation == Mutations.archive
            if sent.archivedAt != nil && !archivesLater { after.append(makeOp(Mutations.archive, sent.localId, [:], now: now)) }
        }
        let resent = Set(missing.map(\.localId))
        let kept = allOutbox.compactMap { op -> OutboxOp? in
            guard let localId = op.taskLocalId, resent.contains(localId) else { return op }
            guard op.mutation != Mutations.add else { return nil }
            var fresh = op
            fresh.attempts = 0
            fresh.lastError = nil
            return fresh
        }
        _ = try OutboxOp.deleteAll(db)
        for op in before + kept + after {
            var queued = op
            queued.seq = nil
            try queued.insert(db)
        }
    }

    private static func follows(_ candidate: TaskItem, done: TaskItem) -> Bool {
        func rule(_ task: TaskItem) -> RepeatRule? {
            guard var r = task.repeat else { return nil }
            r.count = nil
            r.monthDay = nil
            return r
        }
        return candidate.status != .done && !candidate.inTrash && candidate.title == done.title
            && candidate.dueTime == done.dueTime && rule(candidate) == rule(done)
    }

    private static func resendAddArgs(_ task: TaskItem) -> [String: JSONValue] {
        var args = addArgs(task)
        if task.status == .doing { args["status"] = .string(TaskStatus.doing.rawValue) }
        if let resumeNote = task.resumeNote { args["resumeNote"] = .string(resumeNote) }
        if !task.acceptance.isEmpty {
            args["acceptance"] = .array(task.acceptance.map { ["id": .string($0.id), "text": .string($0.text), "met": .bool($0.met)] })
        }
        if let plan = task.plan { args["plan"] = .string(plan) }
        if let blockedReason = task.blockedReason { args["blockedReason"] = .string(blockedReason) }
        return args
    }

    /// Replaces the cached history of [serverId] with the server's copy: the server's history is the whole truth.
    public func saveHistory(_ serverId: String, _ events: [TaskEvent]) async throws {
        try await writer.write { db in
            _ = try TaskEvent.filter(Column("taskServerId") == serverId).deleteAll(db)
            for event in events { try event.insert(db) }
        }
    }

    /// The server's settings; until a server has sent them (no server yet, or Not now), the day and the reminders
    /// follow this Mac's time zone, as the Android app's on this phone only.
    public func settings() async throws -> ReminderSettings {
        let zone = localTimezone()
        return try await writer.read { db in try Meta.settings(db, localTimezone: zone) }
    }

    public func observeSettings() -> AsyncValueObservation<ReminderSettings> {
        let zone = localTimezone()
        return ValueObservation.tracking { db in try Meta.settings(db, localTimezone: zone) }.values(in: writer)
    }

    /**
     * Changes the morning summary time (HH:MM) or the default reminders (minutes before the due time) on this Mac at
     * once and queues `updateSettings`, so the reminders are planned again without waiting for the server. Until the
     * server has the change, snapshots keep the fields it sets (`SnapshotMerger.settings`).
     */
    public func updateSettings(summaryTime: String? = nil, reminderMinutes: [Int]? = nil) async throws {
        if let summaryTime, ClockTime(summaryTime) == nil { throw RepositoryError.invalid(tr("That is not a time.")) }
        // Sorted and once each, as the backend stores them.
        let minutes = reminderMinutes.map { Array(Set($0)).sorted() }
        if let minutes, minutes.contains(where: { $0 < 0 || $0 > TaskRules.maxReminderMinutes }) {
            throw RepositoryError.invalid(tr("The reminders are not valid."))
        }
        var args: [String: JSONValue] = [:]
        if let summaryTime { args["summaryTime"] = .string(summaryTime) }
        if let minutes { args["defaultReminderMinutes"] = .array(minutes.map(JSONValue.of)) }
        guard !args.isEmpty else { return }
        let zone = localTimezone()
        let op = makeOp(Mutations.updateSettings, nil, args, now: clock())
        try await writer.write { db in
            var settings = try Meta.settings(db, localTimezone: zone)
            if let summaryTime { settings.summaryTime = summaryTime }
            if let minutes { settings.reminderMinutes = minutes }
            try Meta.write(db, settings)
            var op = op
            try op.insert(db)
        }
        onOutboxChanged()
    }

    // MARK: Plan health

    /// Keeps the last plan health report the server sent (`app:planHealth`), so Today's plan health stays offline.
    public func savePlanHealth(_ report: JSONValue) async throws {
        try await writer.write { db in try Meta.write(db, key: Meta.planHealthKey, report.encoded()) }
    }

    /// The last plan health report, or nil when no server has sent one.
    public func planHealth() async throws -> PlanHealth? {
        try await writer.read { db in try Meta.planHealth(db) }
    }

    public func observePlanHealth() -> AsyncValueObservation<PlanHealth?> {
        ValueObservation.tracking { db in try Meta.planHealth(db) }.values(in: writer)
    }

    /// Forgets the last report (Disconnect): without a server the card goes.
    public func forgetPlanHealth() async throws {
        try await writer.write { db in try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [Meta.planHealthKey]) }
    }

    /// How much of a plan this Mac holds: every task (the trash included), project and change waiting for the server,
    /// and whether the server lacks tasks it had ([planUnknown], [sendAgain]).
    public func planSize() async throws -> PlanSize {
        try await writer.read { db in try Self.planSize(db) }
    }

    private static func planSize(_ db: Database) throws -> PlanSize {
        let onlyCopies = try Meta.planUnknown(db) || waitsToBeSentAgain(db)
        return (try TaskItem.fetchCount(db), try OutboxOp.fetchCount(db), try Project.fetchCount(db), onlyCopies)
    }

    /// Whether an `add` of [sendAgain] waits. It is younger than its task; that of a new task is made with the task.
    private static func waitsToBeSentAgain(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM outbox JOIN task ON task.localId = outbox.taskLocalId
                WHERE outbox.mutation = ? AND task.serverId IS NULL AND outbox.createdAt <> task.createdAt
            )
            """, arguments: [Mutations.add]) ?? false
    }

    /**
     * Forgets every task, project, history and waiting change (before connecting to another server). With a [size], a
     * plan that is no longer of that size stays whole and the answer is false.
     */
    @discardableResult
    public func eraseAll(ifStill size: PlanSize? = nil) async throws -> Bool {
        try await writer.write { db in
            if let size, try Self.planSize(db) != size { return false }
            _ = try TaskItem.deleteAll(db)
            _ = try Project.deleteAll(db)
            _ = try TaskEvent.deleteAll(db)
            _ = try OutboxOp.deleteAll(db)
            _ = try db.execute(sql: "DELETE FROM meta")
            return true
        }
    }

    // MARK: Helpers

    private func edit(
        _ localId: String, _ mutation: String, _ args: [String: JSONValue] = [:],
        change: @escaping @Sendable (inout TaskItem, Int64) -> Void
    ) async throws {
        let now = clock()
        let op = makeOp(mutation, localId, args, now: now)
        let changed = try await writer.write { db -> Bool in
            guard var task = try TaskItem.fetchOne(db, key: localId) else { return false }
            // The server refuses every other change to a task in the trash; restore it first.
            if task.inTrash, mutation != Mutations.restore { return false }
            change(&task, now)
            task.updatedAt = now
            try task.save(db)
            var op = op
            try op.insert(db)
            return true
        }
        if changed { onOutboxChanged() }
    }

    private func editChecklist(_ localId: String, change: @escaping @Sendable ([ChecklistItem]) -> [ChecklistItem]) async throws {
        let now = clock()
        let opTemplate = makeOp(Mutations.update, localId, [:], now: now)
        let changed = try await writer.write { db -> Bool in
            guard var task = try TaskItem.fetchOne(db, key: localId), !task.inTrash else { return false }
            guard let items = TaskRules.checklist(change(task.checklist)) else {
                throw RepositoryError.invalid(tr("There are too many checklist items, or one is too long."))
            }
            if items == task.checklist { return false }
            task.checklist = items
            task.updatedAt = now
            try task.save(db)
            var op = opTemplate
            var args = JSONValue.decode(op.argsJson)?.object ?? [:]
            args["checklist"] = .array(items.map(\.wire))
            op.argsJson = JSONValue.object(args).encoded()
            try op.insert(db)
            return true
        }
        if changed { onOutboxChanged() }
    }

    static func nextOccurrencePrefix(_ localId: String) -> String {
        "repeat-" + SHA256.hash(data: Data(localId.utf8)).map { String(format: "%02x", $0) }.joined() + "-"
    }

    /// A next occurrence made without a server: the locally stored fields on the next date, with the checklist unticked.
    private func nextOccurrence(of task: TaskItem, _ occurrence: Recurrence.Next, now: Int64) -> TaskItem {
        let id = Self.nextOccurrencePrefix(task.localId) + newId()
        return TaskItem(
            localId: id, clientId: id, title: task.title, note: task.note, dueDate: occurrence.dueDate,
            dueTime: task.dueTime, createdAt: now, updatedAt: now, repeat: occurrence.repeat,
            links: task.links, checklist: task.checklist.map { ChecklistItem(id: $0.id, title: $0.title) },
            reminders: task.reminders, projectLocalId: task.projectLocalId
        )
    }

    /// The `add` arguments of a whole task, unset fields left out.
    private static func addArgs(_ task: TaskItem) -> [String: JSONValue] {
        var args: [String: JSONValue] = ["title": .string(task.title)]
        if let note = task.note { args["note"] = .string(note) }
        if let dueDate = task.dueDate { args["dueDate"] = .string(dueDate) }
        if let dueTime = task.dueTime { args["dueTime"] = .string(dueTime) }
        if let rule = task.repeat { args["repeat"] = rule.wire }
        if !task.links.isEmpty { args["links"] = .array(task.links.map(\.wire)) }
        if !task.checklist.isEmpty { args["checklist"] = .array(task.checklist.map(\.wire)) }
        if let reminders = task.reminders { args["reminders"] = .array(reminders.map(\.wire)) }
        if let project = task.projectLocalId { args["projectId"] = .string(project) }
        return args
    }

    /// A change with its own `clientId`, which makes the server apply it once however often it is sent.
    func makeOp(_ mutation: String, _ taskLocalId: String?, _ args: [String: JSONValue], now: Int64, clientId: String? = nil) -> OutboxOp {
        let clientId = clientId ?? newId()
        var withClientId = args
        withClientId["clientId"] = .string(clientId)
        return OutboxOp(
            opId: mutation == Mutations.add ? newId() : clientId,
            mutation: mutation,
            argsJson: JSONValue.object(withClientId).encoded(),
            taskLocalId: taskLocalId,
            clientId: clientId,
            createdAt: now
        )
    }
}

// MARK: - Outbox store

extension TaskRepository: OutboxStore {
    public func next(after seq: Int64? = nil) async throws -> OutboxOp? {
        try await writer.read { db in try OutboxOp.filter(Column("seq") > (seq ?? 0)).order(Column("seq")).fetchOne(db) }
    }

    public func serverIdOf(_ taskLocalId: String) async throws -> String? {
        try await writer.read { db in try TaskItem.fetchOne(db, key: taskLocalId)?.serverId }
    }

    public func projectRef(_ localId: String) async throws -> String? {
        try await writer.read { db in try Project.fetchOne(db, key: localId)?.serverId }
    }

    public func projectSupport() async throws -> ProjectSupport {
        try await writer.read { db in try Meta.projectSupport(db) }
    }

    public func acknowledge(_ op: OutboxOp, value: JSONValue) async throws {
        try await writer.write { db in
            _ = try OutboxOp.deleteOne(db, key: op.seq)
            if op.mutation == Mutations.add, let localId = op.taskLocalId, let serverId = value["id"]?.string,
               var task = try TaskItem.fetchOne(db, key: localId) {
                task.serverId = serverId
                try task.save(db)
            }
            // The next occurrence shown since a completion becomes the server's, or goes when the server made none
            // (the task was already done elsewhere, or its rule changed there).
            guard let shown = op.shownNext, var next = try TaskItem.fetchOne(db, key: shown), next.serverId == nil else { return }
            if let serverId = value["next"]?["id"]?.string {
                if let arrived = try TaskItem.filter(Column("serverId") == serverId).fetchOne(db) {
                    // A snapshot read while the answer was lost brought it already: the changes made here move onto it.
                    try db.execute(sql: "UPDATE outbox SET taskLocalId = ? WHERE taskLocalId = ?", arguments: [arrived.localId, shown])
                    _ = try TaskItem.deleteOne(db, key: shown)
                } else {
                    next.serverId = serverId
                    try next.save(db)
                }
            } else {
                try Self.dropUnsent(db, [shown])
            }
        }
    }

    public func reject(_ op: OutboxOp, reason: String) async throws {
        try await writer.write { db in
            guard let op = try OutboxOp.fetchOne(db, key: op.seq) else { return }
            // A task change refused for its project stays and goes again without it; see `ProjectSync.refused`.
            if try ProjectSync.refused(db, op, reason: reason) { return }
            _ = try OutboxOp.deleteOne(db, key: op.seq)
            guard let localId = op.taskLocalId else { return }
            let creating = try op.mutation == Mutations.add && TaskItem.fetchOne(db, key: localId)?.serverId == nil
            let clearsRepeat = op.mutation == Mutations.update && JSONValue.decode(op.argsJson)?["repeat"] == .null
            if creating || op.mutation == Mutations.complete || clearsRepeat {
                try Self.dropUnsent(db, try Self.unsentNext(db, localId))
            }
            if creating {
                // The task never existed on the server: drop it and every change made to it since.
                _ = try OutboxOp.filter(Column("taskLocalId") == localId).deleteAll(db)
                _ = try TaskItem.deleteOne(db, key: localId)
            } else if var task = try TaskItem.fetchOne(db, key: localId) {
                // Forget the server version so the next snapshot overwrites the refused local change.
                task.serverUpdatedAt = nil
                try task.save(db)
            }
        }
    }

    public func adapt(_ op: OutboxOp, reason: String) async throws -> Bool {
        try await writer.write { db in
            guard var op = try OutboxOp.fetchOne(db, key: op.seq) else { return false }
            if RemoteJSON.refusesProjectField(reason) { return try ProjectSync.unknownToServer(db, op) }
            // A server older than 0.14.1 does not take the completion day.
            guard op.mutation == Mutations.complete, RemoteJSON.refusesCompletedOnField(reason),
                  var args = JSONValue.decode(op.argsJson)?.object, args.removeValue(forKey: "completedOn") != nil else { return false }
            op.argsJson = JSONValue.object(args).encoded()
            try op.update(db)
            return true
        }
    }

    /// The next occurrences of [parent] made on this Mac that the server does not have.
    private static func unsentNext(_ db: Database, _ parent: String) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT localId FROM task WHERE serverId IS NULL AND localId LIKE ?",
                            arguments: [nextOccurrencePrefix(parent) + "%"])
    }

    /// Removes [localIds], next occurrences the server does not have, with their waiting changes and their own.
    private static func dropUnsent(_ db: Database, _ localIds: [String]) throws {
        var pending = localIds
        while let localId = pending.popLast() {
            _ = try OutboxOp.filter(Column("taskLocalId") == localId).deleteAll(db)
            _ = try TaskItem.deleteOne(db, key: localId)
            pending += try unsentNext(db, localId)
        }
    }

    public func recordFailure(_ op: OutboxOp, reason: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE outbox SET attempts = attempts + 1, lastError = ? WHERE seq = ?",
                arguments: [reason, op.seq]
            )
        }
    }
}

/// The server settings, the last plan health report and whether the server has projects, kept in the key-value table.
enum Meta {
    static let settingsKey = "settings"
    static let planHealthKey = "planHealth"
    static let projectSupportKey = "projects"
    static let lastSnapshotKey = "lastSnapshotAt"
    static let planUnknownKey = "planUnknown"

    static func planUnknown(_ db: Database) throws -> Bool {
        try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [planUnknownKey]) == String(true)
    }

    static func writePlanUnknown(_ db: Database, _ unknown: Bool) throws {
        try write(db, key: planUnknownKey, String(unknown))
    }

    static func lastSnapshotAt(_ db: Database) throws -> Int64? {
        try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [lastSnapshotKey]).flatMap(Int64.init)
    }

    static func writeLastSnapshotAt(_ db: Database, _ at: Int64) throws {
        try write(db, key: lastSnapshotKey, String(at))
    }

    static func projectSupport(_ db: Database) throws -> ProjectSupport {
        try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [projectSupportKey])
            .flatMap(ProjectSupport.init(rawValue:)) ?? .unknown
    }

    static func write(_ db: Database, _ support: ProjectSupport) throws {
        try write(db, key: projectSupportKey, support.rawValue)
    }

    static func settings(_ db: Database, localTimezone: String) throws -> ReminderSettings {
        guard let text = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [settingsKey]),
              let value = JSONValue.decode(text) else { return ReminderSettings(timezone: localTimezone) }
        return RemoteJSON.settings(value)
    }

    static func write(_ db: Database, _ settings: ReminderSettings) throws {
        let value: JSONValue = [
            "timezone": .string(settings.timezone),
            "summaryTime": .string(settings.summaryTime),
            "defaultReminderMinutes": .array(settings.reminderMinutes.map(JSONValue.of)),
        ]
        try write(db, key: settingsKey, value.encoded())
    }

    static func planHealth(_ db: Database) throws -> PlanHealth? {
        try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [planHealthKey])
            .flatMap(JSONValue.decode)
            .flatMap(PlanHealth.parse)
    }

    static func write(_ db: Database, key: String, _ text: String) throws {
        try db.execute(
            sql: "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            arguments: [key, text]
        )
    }
}
