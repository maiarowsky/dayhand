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
    QSet<qint64> failed;
    bool afterFailure = false;
    int decided = 0;
    while (decided < maxOps) {
        const auto op = next(failed, afterFailure);
        if (!op)
            return failed.isEmpty() ? DrainResult::Done : DrainResult::RetryLater;
        const auto args = argsFor(*op);
        if (!args) {
            // "task never reached the server": its add was refused or lost for good.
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
            if (op->taskLocalId && op->mutation != Mutations::add && RemoteJson::isTaskNotFound(result.message)) {
                store.recordFailure(*op, result.message);
                failed.insert(op->seq);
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
            failed.insert(op->seq);
            break;
        }
        afterFailure = result.kind == SendResult::Kind::Failed;
    }
    return store.next() ? DrainResult::MoreLeft : DrainResult::Done;
}

std::optional<OutboxOp> OutboxProcessor::next(const QSet<qint64> &failed, bool afterFailure) const
{
    if (failed.isEmpty())
        return store.next();
    std::optional<OutboxOp> chosen;
    QSet<QString> queues;
    for (const OutboxOp &op : store.pendingOps()) {
        // One queue for each task and one for the settings, whose changes name no task.
        const QString queue = op.taskLocalId.value_or(op.mutation);
        if (queues.contains(queue))
            continue;
        queues.insert(queue);
        if (failed.contains(op.seq) || (chosen && chosen->attempts <= op.attempts))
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
    const auto serverId = store.serverIdOf(*op.taskLocalId);
    if (!serverId)
        return std::nullopt;
    args.insert(u"taskId", *serverId);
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
        for (int pass = 0; pass < 2; ++pass) {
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
            const TaskRepository::SnapshotResult applied = repository.applySnapshot(*read.snapshot);
            if (applied == TaskRepository::SnapshotResult::PlanUnknown)
                return {SyncStatus::Kind::Offline, 0, unknownPlan};
            if (applied == TaskRepository::SnapshotResult::Requeued && pass == 0)
                continue;
            if (drained == DrainResult::RetryLater) {
                if (const auto waiting = repository.next()) {
                    const QString reason = waiting->lastError ? *waiting->lastError : u"a change could not be sent"_s;
                    return {SyncStatus::Kind::Offline, 0, reason};
                }
            }
            return {SyncStatus::Kind::Synced, clock(), {}};
        }
        return {SyncStatus::Kind::Synced, clock(), {}};
    } catch (const StoreError &error) {
        return {SyncStatus::Kind::Offline, 0, u"database: %1"_s.arg(QString::fromStdString(error.what()))};
    }
}

} // namespace dayhand
