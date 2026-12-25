import Foundation
import Testing
@testable import DayhandCore

/// The repeat editor's choices make the rules the Android app's `RepeatDialog` makes, and only valid ones.
struct RepeatDraftTests {
    @Test func noChoiceIsNoRule() {
        let draft = RepeatDraft(nil)
        #expect(draft.every == nil)
        #expect(draft.rule == nil)
        #expect(draft.isValid)
        #expect(draft.end == .never)
        #expect(draft.count == RepeatDraft.defaultCount)
    }

    @Test func everyRuleOpensAsItIsAndSavesUnchanged() {
        let rules = [
            RepeatRule(every: .day, interval: 3),
            RepeatRule(every: .week, interval: 2, weekdays: [1, 4]),
            RepeatRule(every: .month, monthDay: -1, count: 5),
            RepeatRule(every: .month, from: .completion, weekdayOfMonth: WeekdayOfMonth(nth: -1, weekday: 5)),
            RepeatRule(every: .month, monthDay: 15, until: "2027-06-30"),
            RepeatRule(every: .year),
        ]
        for rule in rules { #expect(RepeatDraft(rule).rule == rule) }
    }

    @Test func weekdaysCountOnlyForWeeksAndNoneMeansTheDueDatesWeekday() {
        var draft = RepeatDraft(nil)
        draft.every = .week
        #expect(draft.rule == RepeatRule(every: .week))
        draft.weekdays = [7, 1]
        #expect(draft.rule?.weekdays == [1, 7])
        draft.every = .day
        #expect(draft.rule == RepeatRule(every: .day))
    }

    @Test func monthChoicesFollowTheDueDate() {
        // Friday 30 October 2026: the fifth Friday, and the last one.
        let lastFriday = RepeatDraft.monthDays(due: day("2026-10-30"), current: nil)
        #expect(lastFriday == [.sameDay, .lastDay, .weekday(WeekdayOfMonth(nth: 5, weekday: 5)), .weekday(WeekdayOfMonth(nth: -1, weekday: 5))])
        // Thursday 22 October 2026: the fourth Thursday, not the last week.
        #expect(RepeatDraft.monthDays(due: day("2026-10-22"), current: nil) == [.sameDay, .lastDay, .weekday(WeekdayOfMonth(nth: 4, weekday: 4))])
        // A day set elsewhere stays a choice.
        let kept = RepeatDraft.monthDays(due: day("2026-10-22"), current: RepeatRule(every: .month, monthDay: 15))
        #expect(kept.last == .day(15))
    }

    @Test func monthChoicesMakeTheirRules() {
        var draft = RepeatDraft(nil)
        draft.every = .month
        draft.monthDay = .lastDay
        #expect(draft.rule == RepeatRule(every: .month, monthDay: -1))
        draft.monthDay = .weekday(WeekdayOfMonth(nth: 2, weekday: 2))
        #expect(draft.rule == RepeatRule(every: .month, weekdayOfMonth: WeekdayOfMonth(nth: 2, weekday: 2)))
        draft.every = .year
        #expect(draft.rule == RepeatRule(every: .year))
    }

    @Test func endsAndCounting() {
        var draft = RepeatDraft(nil)
        draft.every = .day
        draft.fromCompletion = true
        draft.end = .count
        draft.count = 4
        #expect(draft.rule == RepeatRule(every: .day, from: .completion, count: 4))
        draft.end = .until
        #expect(draft.rule == RepeatRule(every: .day, from: .completion))
        #expect(!draft.isValid, "an end day must be picked")
        draft.until = "2026-12-24"
        #expect(draft.rule == RepeatRule(every: .day, from: .completion, until: "2026-12-24"))
        #expect(draft.isValid)
        #expect(RepeatDraft.defaultUntil(due: day("2026-10-22"), today: day("2026-10-24")) == "2026-11-24")
    }

    @Test func whatTheBackendRefusesIsNotValid() {
        var draft = RepeatDraft(nil)
        draft.every = .week
        for interval in [0, -1, TaskRules.maxRepeatInterval + 1] {
            draft.interval = interval
            #expect(!draft.isValid && draft.intervalInvalid, "interval \(interval)")
        }
        draft.interval = TaskRules.maxRepeatInterval
        #expect(draft.isValid)
        draft.end = .count
        for count in [0, TaskRules.maxRepeatCount + 1] {
            draft.count = count
            #expect(!draft.isValid && draft.countInvalid, "count \(count)")
        }
        draft.weekdays = [8]
        draft.count = 3
        #expect(!draft.isValid)
    }
}

/// The reminder editor's choices make the reminders the Android app's `RemindersDialog` makes, and only valid ones.
struct ReminderDraftTests {
    @Test func theThreeModes() {
        #expect(ReminderDraft(nil, defaults: [0, 15]).mode == .defaults)
        #expect(ReminderDraft(nil, defaults: [0, 15]).reminders == nil)
        #expect(ReminderDraft([], defaults: [0]).mode == .none)
        #expect(ReminderDraft([], defaults: [0]).reminders == [])
        let own = ReminderDraft([.before(30), .at("09:00"), .at("18:00", daysBefore: 1)], defaults: [0])
        #expect(own.mode == .custom)
        #expect(own.reminders == [.before(30), .at("09:00"), .at("18:00", daysBefore: 1)])
    }

    @Test func customStartsFromTheDefaults() {
        var draft = ReminderDraft(nil, defaults: [15, 0])
        draft.mode = .custom
        #expect(draft.reminders == [.before(0), .before(15)])
    }

    @Test func choicesAddAndRemove() {
        var draft = ReminderDraft([], defaults: [0])
        draft.mode = .custom
        draft.minutes = []
        draft.toggle(minutes: 10)
        draft.addTime("09:00", daysBefore: 0)
        draft.addTime("09:00", daysBefore: 0)
        draft.addTime("18:00", daysBefore: 1)
        #expect(draft.reminders == [.before(10), .at("09:00"), .at("18:00", daysBefore: 1)])
        draft.toggle(minutes: 10)
        draft.removeTime(.at("09:00"))
        #expect(draft.reminders == [.at("18:00", daysBefore: 1)])
    }

    @Test func aMinutesChoiceSetElsewhereIsOffered() {
        let draft = ReminderDraft([.before(45), .at("07:00", daysBefore: 3)], defaults: [0])
        #expect(draft.beforeChoices == [0, 5, 10, 15, 30, 45, 60, 120, 1440])
        #expect(draft.times == [.at("07:00", daysBefore: 3)])
    }

    @Test func moreThanFiveIsNotValid() {
        var draft = ReminderDraft([], defaults: [0])
        draft.mode = .custom
        draft.minutes = [0, 5, 10, 15, 30]
        #expect(draft.isValid)
        draft.addTime("09:00", daysBefore: 0)
        #expect(!draft.isValid)
    }
}

/// A rule or reminders the backend would refuse never reach the outbox.
struct InvalidEditTests {
    let clock = TestClock(utc("2026-10-22T09:00"))

    @Test func refusedRepeatRulesAndRemindersQueueNothing() async throws {
        let clock = clock, ids = TestIds()
        let repo = TaskRepository(database: try AppDatabase.inMemory(), clock: { clock.now }, newId: { ids.next() })
        let t = try await repo.add(title: "T", dueDate: "2026-10-22", dueTime: "14:00")
        let refused = [
            RepeatRule(every: .day, interval: 0),
            RepeatRule(every: .day, interval: TaskRules.maxRepeatInterval + 1),
            RepeatRule(every: .month, weekdays: [1]),
            RepeatRule(every: .week, weekdays: []),
            RepeatRule(every: .week, weekdays: [2, 2]),
            RepeatRule(every: .week, monthDay: 3),
            RepeatRule(every: .month, monthDay: 32),
            RepeatRule(every: .month, monthDay: 1, weekdayOfMonth: WeekdayOfMonth(nth: 1, weekday: 1)),
            RepeatRule(every: .month, weekdayOfMonth: WeekdayOfMonth(nth: 0, weekday: 1)),
            RepeatRule(every: .day, until: "2026-12-01", count: 3),
            RepeatRule(every: .day, until: "soon"),
            RepeatRule(every: .day, count: 0),
        ]
        for rule in refused {
            #expect(!TaskRules.isValid(rule), "\(rule)")
            await #expect(throws: RepositoryError.self) { try await repo.setRepeat(t.localId, rule) }
        }
        let tooMany: [TaskReminder] = [.before(0), .before(5), .before(10), .before(15), .before(30), .at("09:00")]
        await #expect(throws: RepositoryError.self) { try await repo.setReminders(t.localId, tooMany) }
        await #expect(throws: RepositoryError.self) { try await repo.setReminders(t.localId, [.at("25:00")]) }
        await #expect(throws: RepositoryError.self) { try await repo.setReminders(t.localId, [.before(TaskRules.maxReminderMinutes + 1)]) }
        #expect(try await repo.pendingOps().map(\.mutation) == [Mutations.add])
        let row = try #require(try await repo.task(t.localId))
        #expect(row.repeat == nil && row.reminders == nil)
    }

    @Test func savedRulesAndRemindersAreQueuedAsTheBackendTakesThem() async throws {
        let clock = clock, ids = TestIds()
        let repo = TaskRepository(database: try AppDatabase.inMemory(), clock: { clock.now }, newId: { ids.next() })
        let t = try await repo.add(title: "T", dueDate: "2026-10-22", dueTime: "14:00")
        try await repo.setRepeat(t.localId, RepeatRule(every: .month, from: .completion, weekdayOfMonth: WeekdayOfMonth(nth: -1, weekday: 5), count: 3))
        try await repo.setReminders(t.localId, [.before(30), .at("18:00", daysBefore: 1)])
        try await repo.setReminders(t.localId, nil)
        let ops = try await repo.pendingOps()
        #expect(ops.map(\.mutation) == [Mutations.add, Mutations.update, Mutations.update, Mutations.update])
        #expect(JSONValue.decode(ops[1].argsJson)?["repeat"] == [
            "every": "month", "interval": 1, "from": "completion", "weekdayOfMonth": ["nth": -1, "weekday": 5], "count": 3,
        ])
        #expect(JSONValue.decode(ops[2].argsJson)?["reminders"] == [["minutesBefore": 30], ["time": "18:00", "daysBefore": 1]])
        #expect(JSONValue.decode(ops[3].argsJson)?["reminders"] == .null)
    }
}

struct OfflineRepeatTests {
    let clock = TestClock(utc("2026-10-22T09:00"))
    let server = FakeServer()

    func setUp(repeatsOnMac: Bool = true) throws -> (TaskRepository, SyncEngine, ConvexRemote) {
        let clock = clock, ids = TestIds()
        server.clock = { clock.now }
        let repo = TaskRepository(
            database: try AppDatabase.inMemory(), clock: { clock.now }, newId: { ids.next() },
            localTimezone: { "Europe/London" }, repeatsOnMac: { repeatsOnMac }
        )
        let tokens = DeviceTokens(
            serverUrl: FakeServer.site, deviceToken: FakeServer.deviceToken, api: PairingAPI(transport: server),
            onRevoked: {}, clock: { clock.now }
        )
        let remote = ConvexRemote(deploymentUrl: FakeServer.cloud, tokens: tokens, transport: server)
        return (repo, SyncEngine(repository: repo, sender: remote, source: remote, onStatus: { _ in }), remote)
    }

    /// Thursday 22 October 2026, repeating on Thursdays and Sundays, with a ticked item and its reminders.
    func plants(_ repo: TaskRepository) async throws -> TaskItem {
        let t = try await repo.add(title: "Water the plants", dueDate: "2026-10-22", dueTime: "08:00")
        try await repo.setRepeat(t.localId, RepeatRule(every: .week, weekdays: [4, 7]))
        try await repo.setReminders(t.localId, [.before(15)])
        try await repo.addItem(t.localId, "Balcony")
        let item = try #require(try await repo.task(t.localId)?.checklist.first)
        try await repo.toggleItem(t.localId, item.id)
        return try #require(try await repo.task(t.localId))
    }

    @Test func withoutAServerTheNextOccurrenceIsMadeOnTheMacAndTheServerAddsNoSecond() async throws {
        let (repo, engine, _) = try setUp()
        let t = try await plants(repo)
        try await repo.complete(t.localId)

        let done = try #require(try await repo.task(t.localId))
        #expect(done.status == .done)
        #expect(done.repeat == nil, "the done task loses its rule, so the server does not repeat it again")
        let next = try #require(try await repo.allTasks().first { $0.localId != t.localId })
        #expect(next.dueDate == "2026-10-25")
        #expect(next.dueTime == "08:00")
        #expect(next.status == .todo)
        #expect(next.repeat == RepeatRule(every: .week, weekdays: [4, 7]))
        #expect(next.reminders == [.before(15)])
        #expect(next.checklist.map(\.done) == [false])
        #expect(next.clientId == next.localId)
        #expect(try await repo.pendingOps().suffix(3).map(\.mutation) == [Mutations.update, Mutations.complete, Mutations.add])

        // A server is connected later: everything waiting goes out in order.
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        let onServer = server.allTasks.filter { $0["title"] == "Water the plants" }
        #expect(onServer.count == 2)
        #expect(onServer.filter { $0["status"] == "done" }.count == 1)
        let serverNext = try #require(onServer.first { $0["status"] == "todo" })
        #expect(serverNext["dueDate"] == "2026-10-25")
        #expect(serverNext["clientId"] == .string(next.localId))
        #expect(RepeatRule.parse(serverNext["repeat"]) == RepeatRule(every: .week, weekdays: [4, 7]))
        let local = try await repo.allTasks()
        #expect(local.count == 2)
        #expect(local.allSatisfy { $0.serverId != nil })

        // The next round changes nothing.
        await engine.round()
        #expect(server.allTasks.count == 2)
        #expect(try await repo.allTasks().count == 2)
    }

    @Test(arguments: [false, true])
    func withAServerTheNextOccurrenceShowsAtOnceAndBecomesTheServers(_ offline: Bool) async throws {
        let (repo, engine, _) = try setUp(repeatsOnMac: false)
        let t = try await plants(repo)
        let rule = RepeatRule(every: .day, interval: 2, from: .completion)
        try await repo.setRepeat(t.localId, rule)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        // An agent adds criteria and a plan the Mac has not seen yet.
        let serverId = try #require(try await repo.task(t.localId)?.serverId)
        server.editElsewhere(serverId, ["acceptance": [["id": "a1", "text": "Soil is damp", "met": true]], "plan": "Use the can"])
        server.offline = offline
        clock.set(utc("2026-10-24T14:00"))
        try await repo.move(t.localId, to: .done)

        let shown = try #require(try await repo.allTasks().first { $0.status == .todo })
        #expect(shown.dueDate == "2026-10-26")
        #expect(shown.repeat == rule)
        #expect(shown.checklist.map(\.done) == [false])
        #expect(shown.serverId == nil)
        #expect(try await repo.task(t.localId)?.repeat == rule, "the server keeps the rule and repeats the task itself")
        let ops = try await repo.pendingOps()
        #expect(ops.map(\.mutation) == [Mutations.complete])
        #expect(JSONValue.decode(ops[0].argsJson)?["completedOn"] == "2026-10-24")
        if offline {
            guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
            #expect(try await repo.task(shown.localId) != nil)
            clock.advance(4 * HelmDates.dayMs)
        }
        server.offline = false
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.allTasks.count == 2)
        let serverNext = try #require(server.allTasks.first { $0["status"] == "todo" })
        #expect(serverNext["dueDate"] == "2026-10-26", "counted from the day of completion on the Mac, not of sync")
        #expect(server.requests.allSatisfy { $0.body["args"]?.array?.first?["shownNext"] == nil })
        let next = try #require(try await repo.task(shown.localId))
        #expect(next.serverId == serverNext["id"]?.string)
        #expect(next.dueDate == "2026-10-26")
        #expect(next.acceptance == [AcceptanceItem(id: "a1", text: "Soil is damp")])
        #expect(next.plan == "Use the can")
        #expect(try await repo.allTasks().count == 2)

        await engine.round()
        #expect(server.allTasks.count == 2)
        #expect(try await repo.allTasks().count == 2)
    }

    @Test func aShownOccurrenceCanBeChangedAndCompletedBeforeSync() async throws {
        let (repo, engine, _) = try setUp(repeatsOnMac: false)
        let t = try await repo.add(title: "Daily", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setRepeat(t.localId, RepeatRule(every: .day))
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        server.offline = true
        try await repo.complete(t.localId)
        let first = try #require(try await repo.allTasks().first { $0.status == .todo })
        try await repo.complete(first.localId)
        let second = try #require(try await repo.allTasks().first { $0.status == .todo })
        try await repo.rename(second.localId, to: "Daily, renamed")
        #expect(try await repo.allTasks().compactMap(\.dueDate).sorted() == ["2026-10-22", "2026-10-23", "2026-10-24"])
        server.offline = false
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.allTasks.count == 3)
        #expect(server.allTasks.filter { $0["status"] == "done" }.count == 2)
        #expect(server.task(titled: "Daily, renamed")?["dueDate"] == "2026-10-24")
        let local = try await repo.allTasks()
        #expect(local.count == 3)
        #expect(local.allSatisfy { $0.serverId != nil })
        #expect(try await repo.task(second.localId)?.title == "Daily, renamed")
    }

    @Test func anOccurrenceAlreadyCompletedElsewhereKeepsOnlyTheServersNext() async throws {
        let (repo, engine, remote) = try setUp(repeatsOnMac: false)
        let t = try await repo.add(title: "Daily", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setRepeat(t.localId, RepeatRule(every: .day))
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        let serverId = try #require(try await repo.task(t.localId)?.serverId)
        // The phone completes the same occurrence first; the Mac has not synced since.
        _ = await remote.send(mutation: Mutations.complete, args: ["taskId": .string(serverId), "clientId": "phone-1"])
        try await repo.complete(t.localId)
        let shown = try #require(try await repo.allTasks().first { $0.status == .todo })
        try await repo.rename(shown.localId, to: "Edited on the Mac")
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.allTasks.count == 2)
        #expect(try await repo.task(shown.localId) == nil)
        let local = try await repo.allTasks()
        #expect(local.count == 2)
        #expect(local.allSatisfy { $0.serverId != nil })
        #expect(local.filter { $0.status == .todo }.map(\.title) == ["Daily"])
    }

    @Test func aRefusedCompletionDropsTheShownOccurrencesAndTheirChanges() async throws {
        let (repo, engine, _) = try setUp(repeatsOnMac: false)
        let t = try await repo.add(title: "Daily", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setRepeat(t.localId, RepeatRule(every: .day))
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        let serverId = try #require(try await repo.task(t.localId)?.serverId)
        server.editElsewhere(serverId, ["deletedAt": .of(clock.now)])
        try await repo.complete(t.localId)
        let first = try #require(try await repo.allTasks().first { $0.status == .todo })
        try await repo.complete(first.localId)
        let second = try #require(try await repo.allTasks().first { $0.status == .todo })
        try await repo.rename(second.localId, to: "Renamed")
        let unrelated = try await repo.add(title: "Unrelated", dueDate: nil, dueTime: nil)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(Set(try await repo.allTasks().map(\.localId)) == [t.localId, unrelated.localId])
        #expect(server.allTasks.count == 2)
        #expect(server.task(titled: "Daily")?["deletedAt"] != nil)
    }

    @Test func aSnapshotReadWhileTheCompletionWaitsKeepsTheShownOccurrence() async throws {
        let (repo, engine, _) = try setUp(repeatsOnMac: false)
        let t = try await plants(repo)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        try await repo.complete(t.localId)
        let shown = try #require(try await repo.allTasks().first { $0.status == .todo })
        clock.advance(SnapshotMerger.unseenGraceMs * 2)
        server.failNextMutation = true
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        #expect(try await repo.task(shown.localId) != nil)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.task(shown.localId)?.serverId != nil)
        #expect(try await repo.allTasks().count == 2)
    }

    @Test func aLostAnswerWithASnapshotBeforeTheRetryLeavesOneNextOccurrence() async throws {
        let (repo, engine, _) = try setUp(repeatsOnMac: false)
        let t = try await plants(repo)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        try await repo.complete(t.localId)
        let shown = try #require(try await repo.allTasks().first { $0.status == .todo })
        try await repo.rename(shown.localId, to: "Water the plants, renamed")
        server.loseNextAnswer = true
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.allTasks.count == 2)
        #expect(server.task(titled: "Water the plants, renamed") != nil)
        let local = try await repo.allTasks()
        #expect(local.count == 2)
        #expect(Set(local.compactMap(\.serverId)).count == 2)
        #expect(local.contains { $0.title == "Water the plants, renamed" })
    }

    @Test func aChangeToAShownOccurrenceWaitsThoughTheTaskBeforeItBecameTheServersRow() async throws {
        let (repo, engine, _) = try setUp(repeatsOnMac: false)
        let t = try await repo.add(title: "Daily", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setRepeat(t.localId, RepeatRule(every: .day))
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        try await repo.complete(t.localId)
        let first = try #require(try await repo.allTasks().first { $0.status == .todo })
        server.loseNextAnswer = true
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        let arrived = try #require(try await repo.allTasks().first { $0.status == .todo && $0.serverId != nil })
        #expect(arrived.localId != first.localId)
        let known = Set(try await repo.allTasks().map(\.localId))
        try await repo.complete(first.localId)
        let second = try #require(try await repo.allTasks().first { !known.contains($0.localId) })
        try await repo.rename(second.localId, to: "Daily, renamed")

        // The server answers the first completion now and keeps failing the one of its next task.
        let arrivedId = try #require(arrived.serverId)
        server.failsOn = "\"\(arrivedId)\""
        for _ in 0..<(OutboxProcessor.patience + 2) {
            guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        }
        let waiting = try await repo.pendingOps()
        #expect(waiting.map(\.mutation) == [Mutations.complete, Mutations.update])
        #expect(waiting.map(\.taskLocalId) == [arrived.localId, second.localId])
        #expect(try await repo.task(second.localId)?.title == "Daily, renamed")
        #expect(server.allTasks.count == 2)

        server.failsOn = nil
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.allTasks.count == 3)
        #expect(server.task(titled: "Daily, renamed")?["dueDate"] == "2026-10-24")
        #expect(server.task(titled: "Daily, renamed")?["status"] == "todo")
        #expect(try await repo.task(second.localId)?.serverId == server.task(titled: "Daily, renamed")?["id"]?.string)
    }

    @Test func anOccurrenceMadeWithoutAServerDoesNotWaitForTheTaskBeforeIt() async throws {
        let (repo, engine, _) = try setUp()
        let t = try await repo.add(title: "Daily", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setRepeat(t.localId, RepeatRule(every: .day))
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        server.failsOn = "Late note"
        try await repo.setResumeNote(t.localId, "Late note")
        try await repo.complete(t.localId)
        let next = try #require(try await repo.allTasks().first { $0.status == .todo })
        for _ in 0..<OutboxProcessor.patience {
            guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        }
        #expect(server.allTasks.filter { $0["clientId"] == .string(next.localId) }.map { $0["dueDate"] } == ["2026-10-23"])
        #expect(try await repo.pendingOps().map(\.mutation) == [Mutations.update, Mutations.update, Mutations.complete])
        #expect(try await repo.pendingOps().allSatisfy { $0.taskLocalId == t.localId })

        server.failsOn = nil
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.allTasks.count == 2)
        #expect(server.allTasks.filter { $0["status"] == "done" }.map { $0["resumeNote"] } == ["Late note"])
    }

    @Test func aServerOlderThanTheCompletionDayStillTakesTheCompletion() async throws {
        let (repo, engine, _) = try setUp(repeatsOnMac: false)
        server.takesCompletedOn = false
        let t = try await plants(repo)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        try await repo.complete(t.localId)
        let shown = try #require(try await repo.allTasks().first { $0.status == .todo })
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.allTasks.count == 2)
        #expect(server.allTasks.filter { $0["status"] == "done" }.count == 1)
        #expect(try await repo.task(shown.localId)?.serverId != nil)
        #expect(try await repo.allTasks().count == 2)
    }

    @Test(arguments: ["trash", "purge"], [false, true])
    func rejectedParentChangesDropUnsentGeneratedDescendants(_ removal: String, _ ruleAlreadySent: Bool) async throws {
        let (repo, engine, remote) = try setUp(repeatsOnMac: false)
        let t = try await plants(repo)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        let parent = try #require(try await repo.task(t.localId))
        let serverId = try #require(parent.serverId)
        let clock = clock
        let disconnected = TaskRepository(database: repo.database, clock: { clock.now }, repeatsOnMac: { true })
        try await disconnected.complete(t.localId)
        let next = try #require(try await disconnected.allTasks().first { $0.status == .todo })
        try await disconnected.complete(next.localId)
        try await disconnected.reopen(t.localId)
        try await disconnected.setRepeat(t.localId, RepeatRule(every: .week))
        try await disconnected.complete(t.localId)
        let generated = try await disconnected.allTasks().filter { $0.localId != t.localId }.map(\.localId)
        #expect(generated.count == 3)
        let unrelated = try await disconnected.add(title: "Unrelated", dueDate: nil, dueTime: nil)
        if ruleAlreadySent {
            #expect(try await OutboxProcessor(store: repo, sender: remote, maxOps: 1).drain() == .moreLeft)
        }
        if removal == "trash" { server.editElsewhere(serverId, ["deletedAt": .of(clock.now)]) }
        else { clock.advance(31 * 24 * 60 * 60 * 1000); server.purge(serverId) }
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await disconnected.pendingOps().isEmpty)
        let remaining = try await disconnected.allTasks()
        #expect(remaining.allSatisfy { !generated.contains($0.localId) })
        #expect(remaining.first { $0.localId == unrelated.localId }?.serverId != nil)
        #expect(server.allTasks.filter { $0["title"] == "Water the plants" && $0["status"] == "todo" && $0["deletedAt"] == nil }.isEmpty)
        #expect(server.task(titled: "Unrelated") != nil)
    }

    @Test func aRejectedParentAddDropsItsUnsentGeneratedDescendants() async throws {
        let (repo, engine, _) = try setUp()
        let t = try await plants(repo)
        try await repo.complete(t.localId)
        let next = try #require(try await repo.allTasks().first { $0.status == .todo })
        try await repo.complete(next.localId)
        try await repo.reopen(t.localId)
        try await repo.setRepeat(t.localId, RepeatRule(every: .week))
        try await repo.complete(t.localId)
        #expect(try await repo.allTasks().count == 4)
        _ = try await repo.add(title: "Unrelated", dueDate: nil, dueTime: nil)
        server.rejectNextMutation = true
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(try await repo.allTasks().map(\.title) == ["Unrelated"])
        #expect(server.allTasks.map { $0["title"] } == ["Unrelated"])
    }

    @Test(arguments: [false, true])
    func retryableFailuresKeepTheGeneratedOccurrence(_ lostAnswer: Bool) async throws {
        let (repo, engine, _) = try setUp()
        let t = try await plants(repo)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        try await repo.complete(t.localId)
        let next = try #require(try await repo.allTasks().first { $0.status == .todo })
        server.loseNextAnswer = lostAnswer
        server.failNextMutation = !lostAnswer
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        #expect(try await repo.task(next.localId) != nil)
        #expect(try await repo.pendingOps().contains { $0.mutation == Mutations.add && $0.taskLocalId == next.localId })
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(server.allTasks.count == 2)
        #expect(try await repo.allTasks().count == 2)
    }

    @Test func recompletingWithANewRuleCreatesADistinctNextOccurrence() async throws {
        let (repo, engine, _) = try setUp()
        let task = try await repo.add(title: "Repeating", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setRepeat(task.localId, RepeatRule(every: .day))
        try await repo.complete(task.localId)
        let daily = try #require(try await repo.allTasks().first { $0.status == .todo })
        #expect(daily.dueDate == "2026-10-23")
        try await repo.rename(daily.localId, to: "Keep my edit")
        try await repo.reopen(task.localId)
        try await repo.setRepeat(task.localId, RepeatRule(every: .week))
        try await repo.move(task.localId, to: .done)
        let successors = try await repo.allTasks().filter { $0.localId != task.localId }
        #expect(successors.count == 2)
        #expect(Set(successors.map(\.localId)).count == 2)
        #expect(successors.allSatisfy { $0.clientId == $0.localId })
        let weekly = try #require(successors.first { $0.localId != daily.localId })
        #expect(weekly.dueDate == "2026-10-29")
        #expect(weekly.repeat == RepeatRule(every: .week))
        #expect(try await repo.task(daily.localId)?.title == "Keep my edit")
        #expect(try await repo.pendingOps().filter { $0.mutation == Mutations.add }.count == 3)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(server.allTasks.count == 3)
        #expect(server.allTasks.filter { $0["status"] == "todo" }.compactMap { $0["dueDate"]?.string }.sorted() == ["2026-10-23", "2026-10-29"])
        #expect(try await repo.allTasks().count == 3)
    }

    @Test func aGeneratedAdditionWhoseAnswerWasLostKeepsItsIdentity() async throws {
        let (repo, engine, remote) = try setUp()
        let task = try await repo.add(title: "Repeating", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setRepeat(task.localId, RepeatRule(every: .day))
        try await repo.complete(task.localId)
        let next = try #require(try await repo.allTasks().first { $0.status == .todo })
        #expect(try await OutboxProcessor(store: repo, sender: remote, maxOps: 4).drain() == .moreLeft)
        server.loseNextAnswer = true
        guard case .offline = await engine.round() else { Issue.record("expected offline"); return }
        #expect(try await repo.pendingOps().map(\.clientId) == [next.localId])
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.pendingOps().isEmpty)
        #expect(server.allTasks.count == 2)
        #expect(try await repo.allTasks().count == 2)
        #expect(try await repo.task(next.localId)?.serverId != nil)
    }

    @Test func rejectingARecompletionKeepsAnAlreadyUploadedSuccessor() async throws {
        let (repo, engine, _) = try setUp()
        let task = try await plants(repo)
        try await repo.complete(task.localId)
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        let uploaded = try #require(try await repo.allTasks().first { $0.status == .todo })
        let parentId = try #require(try await repo.task(task.localId)?.serverId)
        try await repo.reopen(task.localId)
        try await repo.setRepeat(task.localId, RepeatRule(every: .day))
        try await repo.complete(task.localId)
        let unsent = try #require(try await repo.allTasks().first { $0.localId != task.localId && $0.localId != uploaded.localId })
        server.editElsewhere(parentId, ["deletedAt": .of(clock.now)])
        guard case .synced = await engine.round() else { Issue.record("expected synced"); return }
        #expect(try await repo.task(unsent.localId) == nil)
        #expect(try await repo.task(uploaded.localId)?.serverId == uploaded.serverId)
        #expect(server.allTasks.filter { $0["status"] == "todo" && $0["deletedAt"] == nil }.count == 1)
    }

    @Test func theLastOfACountedSeriesAddsNothing() async throws {
        let (repo, engine, _) = try setUp()
        let t = try await repo.add(title: "Last time", dueDate: "2026-10-22", dueTime: nil)
        try await repo.setRepeat(t.localId, RepeatRule(every: .day, count: 1))
        try await repo.complete(t.localId)
        #expect(try await repo.allTasks().count == 1)
        #expect(try await repo.task(t.localId)?.repeat == nil)
        await engine.round()
        #expect(server.allTasks.count == 1)
    }

    @Test func aLateCompletionSkipsTheMissedDatesAndCompletingTwiceAddsOne() async throws {
        let (repo, _, _) = try setUp()
        let t = try await repo.add(title: "Daily", dueDate: "2026-10-19", dueTime: nil)
        try await repo.setRepeat(t.localId, RepeatRule(every: .day, count: 10))
        try await repo.complete(t.localId)
        try await repo.complete(t.localId)
        let next = try await repo.allTasks().filter { $0.localId != t.localId }
        #expect(next.count == 1)
        // Due Monday the 19th, done on Thursday the 22nd: the 20th to the 22nd are skipped and count against it.
        #expect(next.first?.dueDate == "2026-10-23")
        #expect(next.first?.repeat?.count == 6)
    }
}
