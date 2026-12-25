#include "SyncEngine.h"

#include "Json.h"

#include <QJsonObject>

using namespace Qt::StringLiterals;

namespace dayhand {

namespace {

/// What a snapshot that could not be read says about the connection.
SyncStatus failure(const SnapshotSource::Result &read)
{
    if (read.unauthorized)
        return {SyncStatus::Kind::SignedOut, 0, {}};
    return {SyncStatus::Kind::Offline, 0, read.reason};
}

} // namespace

OutboxProcessor::OutboxProcessor(TaskRepository &store, MutationSender &sender, int maxOps)
    : store(store)
    , sender(sender)
    , maxOps(maxOps)
{
}

DrainResult OutboxProcessor::drain()
{
    QSet<qint64> skipped;
    bool failed = false;
    bool afterFailure = false;
    int decided = 0;
    while (decided < maxOps) {
        const auto op = next(skipped, afterFailure);
        if (!op)
            return failed ? DrainResult::RetryLater : DrainResult::Done;
        if (op->taskLocalId && op->mutation != Mutations::add && !store.serverIdOf(*op->taskLocalId)) {
            // The server lost this task: its changes wait until another device sends it again.
            skipped.insert(op->seq);
            continue;
        }
        const auto args = argsFor(*op);
        if (!args) {
            store.reject(*op);
            ++decided;
            continue;
        }
        const SendResult result = sender.send(op->mutation, *args);
        switch (result.kind) {
        case SendResult::Kind::Applied:
            store.acknowledge(*op, result.value);
            ++decided;
            break;
        case SendResult::Kind::Rejected:
            if (const QString id = (*args)[u"taskId"].toString();
                !id.isEmpty() && RemoteJson::isTaskNotFound(result.message, id)) {
                store.recordFailure(*op, result.message);
                skipped.insert(op->seq);
                failed = true;
                afterFailure = false;
                continue;
            }
            store.reject(*op);
            ++decided;
            break;
        case SendResult::Kind::Unauthorized:
            store.recordFailure(*op, u"unauthorized"_s);
            return DrainResult::Unauthorized;
        case SendResult::Kind::Failed:
            store.recordFailure(*op, result.message);
            if (afterFailure)
                return DrainResult::RetryLater;
            skipped.insert(op->seq);
            failed = true;
            break;
        }
        afterFailure = result.kind == SendResult::Kind::Failed;
    }
    return store.next() ? DrainResult::MoreLeft : DrainResult::Done;
}

std::optional<OutboxOp> OutboxProcessor::next(const QSet<qint64> &skipped, bool afterFailure) const
{
    if (skipped.isEmpty())
        return store.next();
    std::optional<OutboxOp> chosen;
    QSet<QString> queues;
    for (const OutboxOp &op : store.pendingOps()) {
        // One queue for each task and one for the settings, whose changes name no task.
        const QString queue = op.taskLocalId.value_or(op.mutation);
        if (queues.contains(queue))
            continue;
        queues.insert(queue);
        if (skipped.contains(op.seq) || (chosen && chosen->attempts <= op.attempts))
            continue;
        chosen = op;
        if (!afterFailure)
            break;
    }
    return chosen;
}

std::optional<QJsonValue> OutboxProcessor::argsFor(const OutboxOp &op) const
{
    const QJsonValue stored = json::decode(op.argsJson);
    if (!stored.isObject())
        return std::nullopt;
    QJsonObject args = stored.toObject();
    if (!op.taskLocalId || op.mutation == Mutations::add)
        return QJsonValue(args);
    args.insert(u"taskId", json::orNull(store.serverIdOf(*op.taskLocalId)));
    return QJsonValue(args);
}

SyncEngine::SyncEngine(TaskRepository &repository, MutationSender &sender, SnapshotSource &source,
                       std::function<qint64()> clock)
    : repository(repository)
    , sender(sender)
    , source(source)
    , clock(std::move(clock))
{
}

SyncStatus SyncEngine::round()
{
    try {
        if (repository.planUnknown()) {
            const SnapshotSource::Result read = source.snapshot({});
            if (!read.snapshot)
                return failure(read);
            if (!repository.recognizePlan(*read.snapshot))
                return {SyncStatus::Kind::Offline, 0, unknownPlan};
        }
        OutboxProcessor processor(repository, sender);
        DrainResult drained = processor.drain();
        while (drained == DrainResult::MoreLeft)
            drained = processor.drain();
        if (drained == DrainResult::Unauthorized)
            return {SyncStatus::Kind::SignedOut, 0, {}};
        // On RetryLater the plan is read anyway: changes made elsewhere still show, and waiting ones keep their fields.
        QStringList knownTaskIds;
        for (const TaskItem &task : repository.allTasks()) {
            if (task.serverId)
                knownTaskIds.append(*task.serverId);
        }
        const SnapshotSource::Result read = source.snapshot(knownTaskIds);
        if (!read.snapshot)
            return failure(read);
        if (!repository.apply(*read.snapshot))
            return {SyncStatus::Kind::Offline, 0, unknownPlan};
        if (drained == DrainResult::RetryLater) {
            const QList<OutboxOp> held = repository.heldOps();
            for (const OutboxOp &waiting : repository.pendingOps()) {
                if (!held.contains(waiting))
                    return {SyncStatus::Kind::Offline, 0, waiting.lastError.value_or(u"a change could not be sent"_s)};
            }
        }
        return {SyncStatus::Kind::Synced, clock(), {}};
    } catch (const StoreError &error) {
        return {SyncStatus::Kind::Offline, 0, u"database: %1"_s.arg(QString::fromStdString(error.what()))};
    }
}

} // namespace dayhand
