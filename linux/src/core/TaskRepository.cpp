#include "TaskRepository.h"

#include "CivilDate.h"
#include "Json.h"
#include "SnapshotMerger.h"
#include "TaskRules.h"

#include <QCoreApplication>
#include <QJsonArray>

#include <algorithm>

using namespace Qt::StringLiterals;

namespace dayhand {

namespace {

const QString settingsKey = u"settings"_s;
const QString lastSnapshotKey = u"lastSnapshotAt"_s;
const QString planUnknownKey = u"planUnknown"_s;
const QString yes = u"true"_s;
const QString no = u"false"_s;

bool follows(const TaskItem &candidate, const TaskItem &done)
{
    auto norm = [](const std::optional<RepeatRule> &rule) -> std::optional<RepeatRule> {
        if (!rule)
            return std::nullopt;
        RepeatRule copy = *rule;
        copy.count.reset();
        copy.monthDay.reset();
        return copy;
    };
    return candidate.status != TaskStatus::Done && !candidate.inTrash() && candidate.title == done.title
        && candidate.dueTime == done.dueTime && norm(candidate.repeat) == norm(done.repeat);
}

QJsonObject resendAddArgs(const TaskItem &task)
{
    QJsonObject args{{u"title"_s, task.title}};
    if (task.note)
        args.insert(u"note", *task.note);
    if (task.dueDate)
        args.insert(u"dueDate", *task.dueDate);
    if (task.dueTime)
        args.insert(u"dueTime", *task.dueTime);
    if (task.status == TaskStatus::Doing)
        args.insert(u"status", statusWire(TaskStatus::Doing));
    if (task.resumeNote)
        args.insert(u"resumeNote", *task.resumeNote);
    if (task.repeat)
        args.insert(u"repeat", task.repeat->wire());
    if (!task.links.isEmpty()) {
        QJsonArray links;
        for (const TaskLink &link : task.links)
            links.append(link.wire());
        args.insert(u"links", links);
    }
    if (!task.checklist.isEmpty()) {
        QJsonArray checklist;
        for (const ChecklistItem &item : task.checklist)
            checklist.append(item.wire());
        args.insert(u"checklist", checklist);
    }
    if (task.reminders) {
        QJsonArray reminders;
        for (const TaskReminder &reminder : *task.reminders)
            reminders.append(reminder.wire());
        args.insert(u"reminders", reminders);
    }
    return args;
}

QString titleError()
{
    return u"title must be 1 to %1 characters"_s.arg(TaskRules::maxTitle);
}

} // namespace

TaskRepository::TaskRepository(Database &database, Hooks hooks)
    : db(database)
    , hooks(std::move(hooks))
{
}

ReminderSettings TaskRepository::settings() const
{
    const auto stored = db.meta(settingsKey);
    const QJsonValue value = stored ? json::decode(*stored) : QJsonValue();
    if (!value.isObject()) {
        ReminderSettings local;
        local.timezone = hooks.localTimezone ? hooks.localTimezone() : HelmDates::defaultTimezone;
        if (!HelmDates::isTimezone(local.timezone))
            local.timezone = HelmDates::defaultTimezone;
        return local;
    }
    return RemoteJson::settings(value);
}

TaskItem TaskRepository::add(const QString &title, const std::optional<QString> &dueDate,
                             const std::optional<QString> &dueTime, const std::optional<QString> &note)
{
    const auto cleanTitle = TaskRules::title(title);
    if (!cleanTitle)
        throw InvalidChange(titleError());
    const std::optional<QString> cleanNote = note && !note->trimmed().isEmpty() ? note : std::nullopt;
    if (cleanNote && cleanNote->size() > TaskRules::maxNote)
        throw InvalidChange(u"note is too long"_s);
    const std::optional<QString> date = dueDate && CivilDate::parse(*dueDate) ? dueDate : std::nullopt;
    const std::optional<QString> time = date && dueTime && ClockTime::parse(*dueTime) ? dueTime : std::nullopt;
    const qint64 now = hooks.clock();
    const QString localId = hooks.newId();
    TaskItem task;
    task.localId = localId;
    task.clientId = localId;
    task.title = *cleanTitle;
    task.note = cleanNote;
    task.dueDate = date;
    task.dueTime = time;
    task.createdAt = now;
    task.updatedAt = now;
    QJsonObject args{{u"title"_s, *cleanTitle}};
    if (cleanNote)
        args.insert(u"note", *cleanNote);
    if (date)
        args.insert(u"dueDate", *date);
    if (time)
        args.insert(u"dueTime", *time);
    OutboxOp op = makeOp(Mutations::add, localId, args, now, localId);
    Transaction transaction(db);
    db.save(task);
    db.insert(op);
    transaction.commit();
    changed();
    return task;
}

void TaskRepository::complete(const QString &localId)
{
    edit(localId, Mutations::complete, {}, [](TaskItem &task, qint64 now) {
        task.status = TaskStatus::Done;
        task.completedAt = now;
        task.isNow = false;
    });
}

void TaskRepository::reopen(const QString &localId)
{
    edit(localId, Mutations::setStatus, {{u"status"_s, u"todo"_s}}, [](TaskItem &task, qint64) {
        task.status = TaskStatus::Todo;
        task.completedAt.reset();
        task.isNow = false;
    });
}

void TaskRepository::rename(const QString &localId, const QString &title)
{
    const auto clean = TaskRules::title(title);
    if (!clean)
        throw InvalidChange(titleError());
    edit(localId, Mutations::update, {{u"title"_s, *clean}}, [&clean](TaskItem &task, qint64) { task.title = *clean; });
}

void TaskRepository::setStatus(const QString &localId, TaskStatus status)
{
    if (status == TaskStatus::Done) {
        complete(localId);
        return;
    }
    edit(localId, Mutations::setStatus, {{u"status"_s, statusWire(status)}}, [status](TaskItem &task, qint64) {
        task.status = status;
        task.completedAt.reset();
        if (status != TaskStatus::Doing)
            task.isNow = false;
    });
}

void TaskRepository::setNote(const QString &localId, const QString &note)
{
    if (note.size() > TaskRules::maxNote)
        throw InvalidChange(QCoreApplication::translate("TaskRepository", "The note is too long."));
    const std::optional<QString> clean = note.trimmed().isEmpty() ? std::nullopt : std::optional<QString>(note);
    edit(localId, Mutations::update, {{u"note"_s, json::orNull(clean)}},
         [&clean](TaskItem &task, qint64) { task.note = clean; });
}

void TaskRepository::setChecklist(const QString &localId, const QList<ChecklistItem> &items)
{
    const auto clean = TaskRules::checklist(items);
    if (!clean)
        throw InvalidChange(QCoreApplication::translate("TaskRepository", "Use up to 100 checklist items, at most 500 characters each."));
    QJsonArray wire;
    for (const ChecklistItem &item : *clean)
        wire.append(item.wire());
    edit(localId, Mutations::update, {{u"checklist"_s, wire}},
         [&clean](TaskItem &task, qint64) { task.checklist = *clean; });
}

void TaskRepository::setDue(const QString &localId, const std::optional<QString> &date, const std::optional<QString> &time)
{
    if (date && !CivilDate::parse(*date))
        throw InvalidChange(u"not a date"_s);
    if (time && !ClockTime::parse(*time))
        throw InvalidChange(u"not a time"_s);
    const std::optional<QString> cleanTime = date ? time : std::nullopt;
    const QJsonObject args{{u"dueDate"_s, json::orNull(date)}, {u"dueTime"_s, json::orNull(cleanTime)}};
    edit(localId, Mutations::update, args, [&](TaskItem &task, qint64) {
        task.dueDate = date;
        task.dueTime = cleanTime;
    });
}

void TaskRepository::reschedule(const QString &localId, const QString &date)
{
    if (!CivilDate::parse(date))
        throw InvalidChange(u"not a date"_s);
    edit(localId, Mutations::reschedule, {{u"dueDate"_s, date}}, [&date](TaskItem &task, qint64) { task.dueDate = date; });
}

void TaskRepository::setResumeNote(const QString &localId, const QString &note)
{
    const QString trimmed = note.trimmed();
    const std::optional<QString> clean = trimmed.isEmpty() ? std::nullopt : std::optional<QString>(trimmed);
    if (clean && clean->size() > TaskRules::maxResumeNote)
        throw InvalidChange(u"note is too long"_s);
    edit(localId, Mutations::update, {{u"resumeNote"_s, json::orNull(clean)}},
         [&clean](TaskItem &task, qint64) { task.resumeNote = clean; });
}

void TaskRepository::archive(const QString &localId)
{
    edit(localId, Mutations::archive, {}, [](TaskItem &task, qint64 now) {
        task.archivedAt = now;
        task.isNow = false;
    });
}

void TaskRepository::moveToTrash(const QString &localId)
{
    edit(localId, Mutations::softDelete, {}, [](TaskItem &task, qint64 now) {
        task.deletedAt = now;
        task.isNow = false;
    });
}

void TaskRepository::restore(const QString &localId)
{
    edit(localId, Mutations::restore, {}, [](TaskItem &task, qint64) {
        if (task.deletedAt)
            task.deletedAt.reset();
        else
            task.archivedAt.reset();
    });
}

void TaskRepository::setNow(const QString &localId)
{
    const qint64 now = hooks.clock();
    OutboxOp op = makeOp(Mutations::setNow, localId, {}, now);
    Transaction transaction(db);
    auto target = db.task(localId);
    if (!target || target->inTrash())
        return;
    for (TaskItem other : db.nowTasks()) {
        if (other.localId == localId)
            continue;
        other.isNow = false;
        other.updatedAt = now;
        db.save(other);
    }
    target->isNow = true;
    target->status = TaskStatus::Doing;
    target->completedAt.reset();
    target->updatedAt = now;
    db.save(*target);
    db.insert(op);
    transaction.commit();
    changed();
}

void TaskRepository::clearNow()
{
    const qint64 now = hooks.clock();
    OutboxOp op = makeOp(Mutations::setNow, std::nullopt, {{u"taskId"_s, QJsonValue::Null}}, now);
    Transaction transaction(db);
    for (TaskItem task : db.nowTasks()) {
        task.isNow = false;
        task.updatedAt = now;
        db.save(task);
    }
    db.insert(op);
    transaction.commit();
    changed();
}

void TaskRepository::setSummaryTime(const QString &time)
{
    if (!ClockTime::parse(time))
        return;
    updateSettings({{u"summaryTime"_s, time}});
}

void TaskRepository::setReminderMinutes(const QList<int> &minutes)
{
    QList<int> clean = minutes;
    if (std::any_of(clean.begin(), clean.end(), [](int m) { return m < 0 || m > 7 * 24 * 60; }))
        return;
    std::sort(clean.begin(), clean.end());
    clean.erase(std::unique(clean.begin(), clean.end()), clean.end());
    QJsonArray values;
    for (int m : clean)
        values.append(m);
    updateSettings({{u"defaultReminderMinutes"_s, values}});
}

void TaskRepository::updateSettings(const QJsonObject &patch)
{
    Transaction transaction(db);
    QJsonObject current = RemoteJson::settingsJson(settings()).toObject();
    bool different = false;
    for (auto it = patch.begin(); it != patch.end(); ++it) {
        if (current.value(it.key()) != it.value())
            different = true;
        current.insert(it.key(), it.value());
    }
    if (!different)
        return;
    OutboxOp op = makeOp(Mutations::updateSettings, std::nullopt, patch, hooks.clock());
    db.setMeta(settingsKey, json::encode(current));
    db.insert(op);
    transaction.commit();
    changed();
}

TaskRepository::SnapshotResult TaskRepository::applySnapshot(const Snapshot &snapshot)
{
    const qint64 now = hooks.clock();
    Transaction transaction(db);
    const QList<TaskItem> allLocal = db.tasks();
    if (snapshot.lacksPlanOf(allLocal)) {
        db.setMeta(planUnknownKey, yes);
        transaction.commit();
        return SnapshotResult::PlanUnknown;
    }
    std::optional<qint64> lastSnapshot;
    if (const auto stored = db.meta(lastSnapshotKey)) {
        bool ok = false;
        const qint64 value = stored->toLongLong(&ok);
        if (ok)
            lastSnapshot = value;
    }
    const bool withinTrashWindow = !lastSnapshot || (now - *lastSnapshot < trashRetentionMs);
    QStringList toDelete;
    QList<TaskItem> toResend;
    for (const TaskItem &task : snapshot.missingFrom(allLocal)) {
        if (task.inTrash() || (task.serverUpdatedAt && !withinTrashWindow))
            toDelete.append(task.localId);
        else
            toResend.append(task);
    }
    for (const QString &localId : toDelete) {
        db.removeOpsOf(localId);
        db.removeTask(localId);
    }
    if (!toResend.isEmpty())
        sendAgain(toResend, allLocal, now);
    const QList<OutboxOp> pending = db.pendingOps();
    const MergePlan plan = SnapshotMerger::merge(db.tasks(), pending, snapshot.tasks, now);
    // Deletes first: a task purged on the server frees its serverId before another row could take it.
    for (const QString &localId : plan.deletes)
        db.removeTask(localId);
    for (const TaskItem &task : plan.upserts)
        db.save(task);
    const ReminderSettings merged = SnapshotMerger::mergeSettings(settings(), pending, snapshot.settings);
    db.setMeta(settingsKey, json::encode(RemoteJson::settingsJson(merged).toObject()));
    db.setMeta(lastSnapshotKey, QString::number(now));
    transaction.commit();
    if (toResend.isEmpty())
        return SnapshotResult::Applied;
    changed();
    return SnapshotResult::Requeued;
}

bool TaskRepository::planUnknown() const
{
    return db.meta(planUnknownKey) == yes;
}

bool TaskRepository::recognizePlan(const Snapshot &snapshot)
{
    if (!snapshot.listsAnyOf(db.tasks()))
        return false;
    db.setMeta(planUnknownKey, no);
    return true;
}

void TaskRepository::sendAgain(const QList<TaskItem> &missing, const QList<TaskItem> &allTasks, qint64 now)
{
    const QList<OutboxOp> allOutbox = db.pendingOps();
    QSet<QString> completing;
    for (const OutboxOp &op : allOutbox) {
        if (op.mutation == Mutations::complete && op.taskLocalId)
            completing.insert(*op.taskLocalId);
    }
    QList<OutboxOp> queue;
    QList<OutboxOp> after;
    QSet<QString> resent;
    for (const TaskItem &task : missing) {
        if (!task.serverId)
            continue;
        resent.insert(task.localId);
        const QString formerId = *task.serverId;
        QList<OutboxOp> following;
        for (const OutboxOp &op : allOutbox) {
            if (op.taskLocalId == task.localId && op.mutation != Mutations::add)
                following.append(op);
        }
        const bool hasFollowup = std::any_of(allTasks.begin(), allTasks.end(),
                                             [&task](const TaskItem &other) { return follows(other, task); });
        const bool nextIsDue = completing.contains(task.localId) || (!task.serverUpdatedAt && !hasFollowup);
        TaskItem sent = task;
        sent.serverId.reset();
        if (!sent.clientId)
            sent.clientId = formerId;
        sent.serverUpdatedAt.reset();
        sent.updatedAt = now;
        sent.isNow = false;
        if (sent.status == TaskStatus::Done && !nextIsDue)
            sent.repeat.reset();
        db.save(sent);

        const bool done = sent.status == TaskStatus::Done;
        TaskItem addTask = sent;
        if (done)
            addTask.status = TaskStatus::Todo;
        queue.append(makeOp(Mutations::add, sent.localId, resendAddArgs(addTask), now, sent.clientId));

        QString lastStatusMutation;
        QString lastArchiveMutation;
        for (const OutboxOp &op : following) {
            if (op.mutation == Mutations::complete || op.mutation == Mutations::setStatus)
                lastStatusMutation = op.mutation;
            if (op.mutation == Mutations::archive || op.mutation == Mutations::restore)
                lastArchiveMutation = op.mutation;
        }
        if (done && lastStatusMutation != Mutations::complete)
            queue.append(makeOp(Mutations::complete, sent.localId, {}, now));
        if (sent.archivedAt && lastArchiveMutation != Mutations::archive)
            after.append(makeOp(Mutations::archive, sent.localId, {}, now));
    }
    for (OutboxOp kept : allOutbox) {
        db.removeOp(kept.seq);
        if (kept.taskLocalId && resent.contains(*kept.taskLocalId)) {
            if (kept.mutation == Mutations::add)
                continue;
            kept.attempts = 0;
            kept.lastError.reset();
        }
        queue.append(kept);
    }
    for (OutboxOp &op : queue)
        db.insert(op);
    for (OutboxOp &op : after)
        db.insert(op);
}

std::optional<QString> TaskRepository::serverIdOf(const QString &taskLocalId) const
{
    const auto task = db.task(taskLocalId);
    return task ? task->serverId : std::nullopt;
}

void TaskRepository::acknowledge(const OutboxOp &op, const QJsonValue &value)
{
    Transaction transaction(db);
    db.removeOp(op.seq);
    const auto serverId = json::string(value[u"id"]);
    if (op.mutation == Mutations::add && op.taskLocalId && serverId) {
        if (auto task = db.task(*op.taskLocalId)) {
            task->serverId = serverId;
            db.save(*task);
        }
    }
    if (op.mutation == Mutations::setNow)
        overtakeNow(op.seq);
    transaction.commit();
}

void TaskRepository::recordFailure(const OutboxOp &op, const QString &reason)
{
    Transaction transaction(db);
    db.recordFailure(op.seq, reason);
    if (op.mutation == Mutations::setNow)
        overtakeNow(op.seq);
    transaction.commit();
}

void TaskRepository::overtakeNow(qint64 seq)
{
    for (OutboxOp op : db.pendingOps()) {
        if (op.mutation != Mutations::setNow || op.seq >= seq)
            continue;
        if (!op.taskLocalId) {
            db.removeOp(op.seq);
            continue;
        }
        op.mutation = Mutations::setStatus;
        op.argsJson = json::encode(QJsonObject{{u"status"_s, statusWire(TaskStatus::Doing)}, {u"clientId"_s, op.clientId}});
        db.update(op);
    }
}

void TaskRepository::reject(const OutboxOp &op)
{
    Transaction transaction(db);
    db.removeOp(op.seq);
    if (op.taskLocalId) {
        if (op.mutation == Mutations::add) {
            // The task never existed on the server: drop it and every change made to it since.
            db.removeOpsOf(*op.taskLocalId);
            db.removeTask(*op.taskLocalId);
        } else if (auto task = db.task(*op.taskLocalId)) {
            // Forget the server version so the next snapshot overwrites the refused local change.
            task->serverUpdatedAt.reset();
            db.save(*task);
        }
    }
    transaction.commit();
}

void TaskRepository::edit(const QString &localId, const QString &mutation, const QJsonObject &args, const Change &change)
{
    const qint64 now = hooks.clock();
    OutboxOp op = makeOp(mutation, localId, args, now);
    Transaction transaction(db);
    auto task = db.task(localId);
    // The server refuses every other change to a task in the trash; restore it first.
    if (!task || (task->inTrash() && mutation != Mutations::restore))
        return;
    change(*task, now);
    task->updatedAt = now;
    db.save(*task);
    db.insert(op);
    transaction.commit();
    changed();
}

OutboxOp TaskRepository::makeOp(const QString &mutation, const std::optional<QString> &taskLocalId, QJsonObject args,
                                qint64 now, const std::optional<QString> &clientId)
{
    const QString id = clientId ? *clientId : hooks.newId();
    args.insert(u"clientId", id);
    OutboxOp op;
    op.opId = mutation == Mutations::add ? hooks.newId() : id;
    op.mutation = mutation;
    op.argsJson = json::encode(args);
    op.taskLocalId = taskLocalId;
    op.clientId = id;
    op.createdAt = now;
    return op;
}

void TaskRepository::changed()
{
    if (hooks.onChanged)
        hooks.onChanged();
}

} // namespace dayhand
