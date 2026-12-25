#pragma once

#include "ConvexRemote.h"
#include "TaskRepository.h"

#include <QSet>
#include <QString>

#include <functional>
#include <optional>

namespace dayhand {

enum class DrainResult { Done, MoreLeft, RetryLater, Unauthorized };

/**
 * Sends the outbox in order, one change at a time. A change leaves the queue only when the server applied it or
 * refused it for good. One that fails stays, and only what came later for the same task (or the settings) waits
 * behind it, so a stuck change never holds back the rest. Two failures in a row are the server's trouble, not the
 * change's, and end the run. Only changes that left the queue count towards [maxOps], so a run that ends with
 * [DrainResult::MoreLeft] always got further. Resending after a lost answer is safe because every change carries the
 * `clientId` the backend deduplicates on.
 */
class OutboxProcessor {
public:
    static constexpr int maxOpsPerRun = 200;

    OutboxProcessor(TaskRepository &store, MutationSender &sender, int maxOps = maxOpsPerRun);
    DrainResult drain();

private:
    /// The oldest change not [skipped] in this run (it failed or its task is held) that waits behind no other. Right
    /// after a failure it is the one tried least so far instead, so each gets its turn however many are stuck.
    std::optional<OutboxOp> next(const QSet<qint64> &skipped, bool afterFailure) const;
    /// Stored arguments plus the task's server id, which a task created offline gets only after its `add`.
    std::optional<QJsonValue> argsFor(const OutboxOp &op) const;

    TaskRepository &store;
    MutationSender &sender;
    int maxOps;
};

/// What the server connection is doing, for the status line on Today and the tray.
struct SyncStatus {
    enum class Kind {
        NotConnected,
        Connecting,
        Synced,
        /// The server answered no (revoked device); the user has to pair again.
        SignedOut,
        /// No answer or a server problem; changes wait in the outbox and the next round tries again.
        Offline,
    };

    Kind kind = Kind::NotConnected;
    qint64 at = 0;
    QString reason;

    bool operator==(const SyncStatus &) const = default;
};

/**
 * One round of keeping the local database and the server in step: send the outbox in order ([OutboxProcessor]),
 * then read the whole plan and merge it (`SnapshotMerger`). Sending and reading never overlap, so a snapshot is
 * always taken after the changes before it were sent. A server found not to know the plan is only read, without asking
 * about each task again, until it lists one of them. The worker thread ([SyncWorker]) runs rounds every 15
 * seconds and at once after a local change; tests call [round] directly.
 */
class SyncEngine {
public:
    /// The server answers but has none of the tasks this computer had from a server: nothing is removed or sent.
    static inline const QString unknownPlan = QStringLiteral("unknown plan");

    SyncEngine(TaskRepository &repository, MutationSender &sender, SnapshotSource &source,
               std::function<qint64()> clock);

    SyncStatus round();

private:
    TaskRepository &repository;
    MutationSender &sender;
    SnapshotSource &source;
    std::function<qint64()> clock;
};

} // namespace dayhand
