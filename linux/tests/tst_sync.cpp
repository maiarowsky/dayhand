// The outbox, the repository and sync against the fake server: offline first, in order, once. The macOS app's
// SyncTests (ConvexRemoteTests, RepositoryTests, SyncEngineTests), case for case where the Linux app has the action.
#include "ConvexRemote.h"
#include "FakeServer.h"
#include "Formatting.h"
#include "Json.h"
#include "SyncEngine.h"
#include "SyncWorker.h"
#include "TaskRepository.h"
#include "TaskRules.h"

#include <QJsonArray>
#include "TestSupport.h"

#include <QSignalSpy>
#include <QSqlError>
#include <QSqlQuery>
#include <QTemporaryDir>
#include <QTest>

#include <algorithm>

using namespace dayhand;
using namespace dayhand::test;
using namespace Qt::StringLiterals;

namespace {

/// A repository on a database in memory, a clock the test moves and ids `id-1`, `id-2`, …
struct Local {
    std::unique_ptr<Database> database = Database::open(u":memory:"_s);
    qint64 clock = utc(u"2026-10-22T09:00"_s);
    TestIds ids;
    int changes = 0;
    TaskRepository repo{*database,
                        {[this] { return clock; }, [this] { return ids.next(); }, [] { return u"Europe/Warsaw"_s; },
                         [this] { ++changes; }}};
};

/// The local side, the fake server and the engine between them.
struct World {
    Local local;
    FakeServer server;
    int revoked = 0;
    PairingApi api{server};
    DeviceTokens tokens{FakeServer::site, FakeServer::deviceToken, api, [this] { ++revoked; }, [this] { return local.clock; }};
    ConvexRemote remote{FakeServer::cloud, tokens, server};
    SyncEngine engine{local.repo, remote, remote, [this] { return local.clock; }};

    World() { server.clock = [this] { return local.clock; }; }
};

/// One address behind which the server can be exchanged for another.
struct Address final : HttpTransport {
    explicit Address(FakeServer &first)
        : server(&first)
    {
    }

    HttpReply post(const QUrl &url, const QByteArray &json, const QString &bearer) override
    {
        return server->post(url, json, bearer);
    }

    FakeServer *server;
};

/// A paired app on [transport]; a second one on the same repository is the app after a restart.
struct App {
    App(Local &local, HttpTransport &transport)
        : api(transport)
        , tokens(FakeServer::site, FakeServer::deviceToken, api, [] {}, [&local] { return local.clock; })
        , remote(FakeServer::cloud, tokens, transport)
        , engine(local.repo, remote, remote, [&local] { return local.clock; })
    {
    }

    PairingApi api;
    DeviceTokens tokens;
    ConvexRemote remote;
    SyncEngine engine;
};

/// How often [server] was asked about a single task.
qsizetype lookUps(const FakeServer &server)
{
    return std::count_if(server.requests.begin(), server.requests.end(), [](const FakeServer::Request &request) {
        return request.body[u"path"].toString() == RemoteJson::queryTask;
    });
}

QStringList mutations(const QList<OutboxOp> &ops)
{
    QStringList out;
    for (const auto &op : ops)
        out.append(op.mutation);
    return out;
}

/// A server that answers [answer] to every call with one of these titles, and runs the rest.
auto stuckOn(const QStringList &titles, const HttpReply &answer)
{
    return [titles, answer](const QString &, const QJsonObject &args) {
        return titles.contains(args[u"title"].toString()) ? std::optional<HttpReply>(answer) : std::nullopt;
    };
}

} // namespace

class SyncTest : public QObject {
    Q_OBJECT

private slots:
    void onlyARefusalWithAKnownCodeIsFinal()
    {
        const auto classify = [](int status, const QByteArray &body) { return ConvexRemote::classify({status, body, {}, {}}).kind; };
        const auto refused = [&classify](const QByteArray &code) {
            return classify(560, R"({"status":"error","errorMessage":"x","errorData":{"code":")" + code + R"(","message":"x"}})");
        };
        using K = SendResult::Kind;
        QCOMPARE(classify(200, R"({"status":"success","value":{"id":"s1"}})"), K::Applied);
        for (const char *code : {"invalid_argument", "not_found", "precondition_failed", "conflict", "forbidden"})
            QVERIFY2(refused(code) == K::Rejected, code);
        QCOMPARE(refused("unauthenticated"), K::Unauthorized);
        // These ask to wait, and a code this version does not know may mean anything.
        for (const char *code : {"agents_paused", "approval_required", "a_code_of_a_newer_server"})
            QVERIFY2(refused(code) == K::Failed, code);
        QCOMPARE(classify(200, R"({"status":"error","errorMessage":"[Request ID: 0a1b] Server Error"})"), K::Failed);
        QCOMPARE(classify(560, R"({"status":"error","errorMessage":"Task not found"})"), K::Failed);
        QCOMPARE(classify(401, {}), K::Unauthorized);
        QCOMPARE(ConvexRemote::classify({502, {}, {}, {}}).message, u"HTTP 502"_s);
        QCOMPARE(ConvexRemote::classify({404, "<html>", {}, {}}).message, u"HTTP 404"_s);
        QCOMPARE(ConvexRemote::classify({200, "not json", {}, {}}).message, u"unreadable answer"_s);
    }

    void theRequestIsTheConvexHTTPAPIsShape()
    {
        const QByteArray body = ConvexRemote::requestBody(u"app:add"_s, QJsonObject{{u"title"_s, u"Milk"_s}, {u"interval"_s, 1}});
        QCOMPARE(body, QByteArray(R"({"args":[{"interval":1,"title":"Milk"}],"format":"convex_encoded_json","path":"app:add"})"));
    }

    void aRefusedTokenIsRefreshedAndTheCallTriedOnceMore()
    {
        World w;
        QCOMPARE(w.remote.send(Mutations::add, QJsonObject{{u"title"_s, u"First"_s}}).kind, SendResult::Kind::Applied);
        w.server.expireTokens();
        QCOMPARE(w.remote.send(Mutations::add, QJsonObject{{u"title"_s, u"Second"_s}}).kind, SendResult::Kind::Applied);
        QStringList bearers;
        for (const auto &request : w.server.requests) {
            if (request.path == u"/api/mutation")
                bearers.append(request.bearer);
        }
        QCOMPARE(bearers, (QStringList{u"jwt-srv-1"_s, u"jwt-srv-1"_s, u"jwt-srv-2"_s}));
        QCOMPARE(w.server.allTasks().size(), 2);
    }

    void aSnapshotHasTheTasksTheTrashAndTheSettings()
    {
        World w;
        const QString kept = w.server.addElsewhere(u"Kept"_s, u"2026-10-22"_s);
        const QString trashed = w.server.addElsewhere(u"Trashed"_s);
        w.server.editElsewhere(trashed, {{u"deletedAt"_s, 5}});
        const auto read = w.remote.snapshot({});
        QVERIFY(read.snapshot);
        QCOMPARE(read.snapshot->tasks.size(), 2);
        QCOMPARE(read.snapshot->tasks[1].deletedAt, 5);
        QCOMPARE(read.snapshot->settings, (ReminderSettings{u"Europe/London"_s, u"05:00"_s, {0}}));
    }

    void remoteTasksAreReadWithNumbersAsDoubles()
    {
        // moc cannot read a raw string literal that spans lines, so this one is spelled out. The labels are what an
        // older server may still send; the app has no labels and reads the task without them.
        const QByteArray sample = "{\"id\":\"s1\",\"clientId\":\"c1\",\"title\":\"T\",\"status\":\"doing\",\"isNow\":true,"
                                  "\"createdAt\":1.0,\"updatedAt\":2.0,\"repeat\":{\"every\":\"month\",\"interval\":1.0,"
                                  "\"weekdayOfMonth\":{\"nth\":-1.0,\"weekday\":5.0}},"
                                  "\"reminders\":[{\"minutesBefore\":15.0},{\"time\":\"18:00\",\"daysBefore\":1.0}],"
                                  "\"checklist\":[{\"id\":\"a\",\"title\":\"Milk\",\"done\":true}],\"labels\":[\"home\"],"
                                  "\"links\":[{\"url\":\"https://a.pl\"}]}";
        const auto t = RemoteJson::task(json::decode(sample));
        QVERIFY(t);
        QCOMPARE(t->repeat->weekdayOfMonth, (WeekdayOfMonth{-1, 5}));
        QCOMPARE(t->reminders, (QList<TaskReminder>{TaskReminder::before(15), TaskReminder::at(u"18:00"_s, 1)}));
        QCOMPARE(t->updatedAt, 2);
        QCOMPARE(t->links.size(), 1);
        QVERIFY(t->isNow);
    }

    void aVersion1DatabaseLosesItsLabelsAndKeepsTheRest()
    {
        QTemporaryDir dir;
        const QString path = dir.filePath(u"dayhand.sqlite"_s);
        {
            // The schema and data as version 1 of the app left them, labels included.
            QSqlDatabase old = QSqlDatabase::addDatabase(u"QSQLITE"_s, u"version-1"_s);
            old.setDatabaseName(path);
            QVERIFY(old.open());
            QSqlQuery q(old);
            for (const QString &sql : {
                     u"CREATE TABLE task (localId TEXT PRIMARY KEY NOT NULL, serverId TEXT UNIQUE, clientId TEXT,"
                     " title TEXT NOT NULL, note TEXT, dueDate TEXT, dueTime TEXT, status TEXT NOT NULL,"
                     " isNow INTEGER NOT NULL DEFAULT 0, resumeNote TEXT, completedAt INTEGER, archivedAt INTEGER,"
                     " createdAt INTEGER NOT NULL, updatedAt INTEGER NOT NULL, serverUpdatedAt INTEGER, repeat TEXT,"
                     " labels TEXT NOT NULL DEFAULT '[]', links TEXT NOT NULL DEFAULT '[]', deletedAt INTEGER,"
                     " checklist TEXT NOT NULL DEFAULT '[]', reminders TEXT)"_s,
                     u"CREATE INDEX task_clientId ON task (clientId)"_s,
                     u"CREATE TABLE outbox (seq INTEGER PRIMARY KEY AUTOINCREMENT, opId TEXT NOT NULL UNIQUE,"
                     " mutation TEXT NOT NULL, argsJson TEXT NOT NULL, taskLocalId TEXT, clientId TEXT NOT NULL,"
                     " createdAt INTEGER NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, lastError TEXT)"_s,
                     u"CREATE INDEX outbox_taskLocalId ON outbox (taskLocalId)"_s,
                     u"CREATE TABLE meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)"_s,
                     u"INSERT INTO task (localId, serverId, title, status, createdAt, updatedAt, labels, links, checklist)"
                     " VALUES ('a', 's1', 'Water the plants', 'todo', 1, 2, '[\"home\"]',"
                     " '[{\"url\":\"https://example.com\"}]', '[{\"id\":\"c1\",\"title\":\"Can\",\"done\":false}]')"_s,
                     u"INSERT INTO outbox (opId, mutation, argsJson, taskLocalId, clientId, createdAt)"
                     " VALUES ('op1', 'app:update', '{\"labels\":[\"home\"]}', 'a', 'c', 3)"_s,
                     u"PRAGMA user_version = 1"_s})
                QVERIFY2(q.exec(sql), qPrintable(q.lastError().text()));
            q = QSqlQuery();
            old.close();
        }
        QSqlDatabase::removeDatabase(u"version-1"_s);

        auto database = Database::open(path);
        QSqlQuery q(database->handle());
        QVERIFY(q.exec(u"PRAGMA user_version"_s) && q.next());
        QCOMPARE(q.value(0).toInt(), Database::schemaVersion);
        QStringList columns;
        QVERIFY(q.exec(u"PRAGMA table_info(task)"_s));
        while (q.next())
            columns.append(q.value(1).toString());
        QVERIFY(!columns.contains(u"labels"_s));
        QVERIFY(columns.contains(u"links"_s));
        const auto task = database->task(u"a"_s);
        QVERIFY(task);
        QCOMPARE(task->title, u"Water the plants"_s);
        QCOMPARE(task->links, (QList<TaskLink>{TaskLink{u"https://example.com"_s, std::nullopt}}));
        QCOMPARE(task->checklist.size(), 1);
        // A change queued before the upgrade still waits; the server ignores its labels.
        QCOMPARE(database->pendingCount(), 1);
        database->save(*task);
        QCOMPARE(database->tasks().size(), 1);
    }

    void withoutAServerTheDayFollowsThisComputersZoneUntilTheServerSendsItsSettings()
    {
        Local l;
        QCOMPARE(l.repo.settings().timezone, u"Europe/Warsaw"_s);
        l.repo.apply({{}, {u"America/New_York"_s, u"05:00"_s, {0}}});
        QCOMPARE(l.repo.settings().timezone, u"America/New_York"_s);
        l.repo.eraseAll();
        QCOMPARE(l.repo.settings().timezone, u"Europe/Warsaw"_s);
    }

    void addingWritesTheRowAndQueuesAddWithItsClientId()
    {
        Local l;
        const TaskItem added = l.repo.add(u"  Call the accountant "_s, u"2026-10-23"_s, u"14:00"_s);
        QCOMPARE(added.localId, u"id-1"_s);
        QCOMPARE(added.title, u"Call the accountant"_s);
        const auto ops = l.repo.pendingOps();
        QCOMPARE(mutations(ops), QStringList{Mutations::add});
        QCOMPARE(json::decode(ops[0].argsJson),
                 QJsonValue(QJsonObject{{u"title"_s, u"Call the accountant"_s}, {u"dueDate"_s, u"2026-10-23"_s},
                                        {u"dueTime"_s, u"14:00"_s}, {u"clientId"_s, u"id-1"_s}}));
        QCOMPARE(l.repo.task(u"id-1"_s), added);
        QCOMPARE(l.changes, 1);
    }

    void aTimeWithoutADayIsDroppedAndBadInputIsRefused()
    {
        Local l;
        const TaskItem added = l.repo.add(u"Untimed"_s, std::nullopt, u"14:00"_s);
        QVERIFY(!added.dueTime);
        QVERIFY_THROWS_EXCEPTION(InvalidChange, l.repo.add(u"   "_s, std::nullopt, std::nullopt));
        QVERIFY_THROWS_EXCEPTION(InvalidChange, l.repo.setDue(added.localId, u"2026-02-30"_s, std::nullopt));
        QCOMPARE(l.repo.pendingCount(), 1);
    }

    void editsChangeTheRowAndQueueInOrder()
    {
        Local l;
        const TaskItem t = l.repo.add(u"Task"_s, u"2026-10-22"_s, std::nullopt);
        l.repo.rename(t.localId, u"Renamed"_s);
        l.repo.setDue(t.localId, u"2026-10-24"_s, u"09:30"_s);
        l.repo.reschedule(t.localId, u"2026-10-25"_s);
        l.repo.complete(t.localId);
        const TaskItem row = *l.repo.task(t.localId);
        QCOMPARE(row.title, u"Renamed"_s);
        QCOMPARE(row.dueDate, u"2026-10-25"_s);
        QCOMPARE(row.dueTime, u"09:30"_s);
        QCOMPARE(row.status, TaskStatus::Done);
        QCOMPARE(row.completedAt, l.clock);
        const auto ops = l.repo.pendingOps();
        QCOMPARE(mutations(ops), (QStringList{Mutations::add, Mutations::update, Mutations::update, Mutations::reschedule, Mutations::complete}));
        QCOMPARE(json::decode(ops[2].argsJson)[u"dueTime"].toString(), u"09:30"_s);
        QSet<QString> clientIds;
        for (const auto &op : ops)
            clientIds.insert(op.clientId);
        QCOMPARE(clientIds.size(), ops.size());
    }

    void detailEditsWaitInTheOutboxAndReachTheFakeServer()
    {
        World w;
        const QString id = w.server.addElsewhere(u"Synthetic task"_s, u"2026-10-22"_s);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        w.server.offline = true;
        TaskRepository &repo = w.local.repo;
        repo.rename(id, u"Synthetic edited task"_s);
        repo.setChecklist(id, {{u"stable-1"_s, u" Build "_s, false}});
        repo.setChecklist(id, {{u"stable-1"_s, u"Verify build"_s, true}, {u"stable-2"_s, u"Ship"_s, false}});
        repo.setChecklist(id, {{u"stable-1"_s, u"Verify build"_s, true}});
        repo.setNote(id, u"A note saved explicitly\nwith a second line"_s);
        repo.setStatus(id, TaskStatus::Doing);
        repo.setNow(id);
        repo.setResumeNote(id, u"Next: verify package"_s);
        repo.setDue(id, u"2026-10-24"_s, u"09:00"_s);
        repo.setDue(id, u"2026-10-24"_s, std::nullopt);
        repo.setDue(id, std::nullopt, std::nullopt);
        const QStringList expected{Mutations::update, Mutations::update, Mutations::update, Mutations::update,
                                   Mutations::update, Mutations::setStatus, Mutations::setNow, Mutations::update,
                                   Mutations::update, Mutations::update, Mutations::update};
        QCOMPARE(mutations(repo.pendingOps()), expected);
        const TaskItem edited = *repo.task(id);
        QCOMPARE(edited.title, u"Synthetic edited task"_s);
        QCOMPARE(edited.checklist, (QList<ChecklistItem>{{u"stable-1"_s, u"Verify build"_s, true}}));
        QVERIFY(edited.isNow);
        QCOMPARE(edited.status, TaskStatus::Doing);
        QVERIFY(!edited.dueDate);
        QVERIFY(!edited.dueTime);
        const auto pending = repo.pendingOps();
        QCOMPARE(json::decode(pending[3].argsJson)[u"checklist"][0][u"id"].toString(), u"stable-1"_s);
        for (const auto &op : pending)
            QVERIFY2(!json::decode(op.argsJson).toObject().contains(u"labels"), qPrintable(op.argsJson));
        QVERIFY(json::decode(pending.last().argsJson)[u"dueDate"].isNull());
        QVERIFY(json::decode(pending.last().argsJson)[u"dueTime"].isNull());
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QCOMPARE(repo.pendingCount(), expected.size());
        QCOMPARE(w.server.taskTitled(u"Synthetic task"_s)->value(u"title"), QJsonValue(u"Synthetic task"_s));
        w.server.offline = false;
        // A failed send still reads a snapshot; dirty detail fields must survive it.
        w.local.clock += 1000;
        w.server.editElsewhere(id, {{u"title"_s, u"Remote old title"_s}, {u"updatedAt"_s, w.local.clock}});
        w.server.failNextMutation = true;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QCOMPARE(repo.task(id)->title, edited.title);
        QCOMPARE(repo.task(id)->checklist, edited.checklist);
        QCOMPARE(repo.task(id)->note, edited.note);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QCOMPARE(repo.pendingCount(), 0);
        QCOMPARE(w.server.mutationsSent().last(expected.size()), expected);
        const auto onServer = w.server.taskTitled(edited.title);
        QVERIFY(onServer);
        QVERIFY(!onServer->contains(u"labels"));
        QCOMPARE((*onServer)[u"checklist"], QJsonValue(QJsonArray{edited.checklist.first().wire()}));
        QCOMPARE((*onServer)[u"note"].toString(), *edited.note);
        QCOMPARE((*onServer)[u"resumeNote"].toString(), *edited.resumeNote);
        QCOMPARE((*onServer)[u"status"].toString(), u"doing"_s);
        QVERIFY((*onServer)[u"isNow"].toBool());
        QVERIFY(!onServer->contains(u"dueDate"));
        QVERIFY(!onServer->contains(u"dueTime"));
        QCOMPARE(repo.task(id)->checklist, edited.checklist);

        repo.setStatus(id, TaskStatus::Done);
        QCOMPARE(repo.pendingOps().last().mutation, Mutations::complete);
        QVERIFY(!repo.task(id)->isNow);
        QVERIFY(repo.task(id)->completedAt);
        repo.setStatus(id, TaskStatus::Todo);
        QVERIFY(!repo.task(id)->completedAt);
        repo.setNote(id, QString());
        repo.setChecklist(id, {});
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        const auto cleared = w.server.taskTitled(edited.title);
        QVERIFY(cleared);
        QVERIFY(!cleared->contains(u"note"));
        QVERIFY((*cleared)[u"checklist"].toArray().isEmpty());
        QCOMPARE((*cleared)[u"status"].toString(), u"todo"_s);
    }

    void invalidDetailEditsNeverEnterTheOutbox()
    {
        Local l;
        const TaskItem task = l.repo.add(u"Synthetic"_s, std::nullopt, std::nullopt);
        QVERIFY_THROWS_EXCEPTION(InvalidChange, l.repo.setNote(task.localId, QString(TaskRules::maxNote + 1, u'x')));
        QVERIFY_THROWS_EXCEPTION(InvalidChange,
                                l.repo.setChecklist(task.localId, {{u"same"_s, u"A"_s, false}, {u"same"_s, u"B"_s, false}}));
        QList<ChecklistItem> items;
        for (int n = 0; n <= TaskRules::maxChecklist; ++n)
            items.append({QString::number(n), u"Item"_s, false});
        QVERIFY_THROWS_EXCEPTION(InvalidChange, l.repo.setChecklist(task.localId, items));
        QCOMPARE(l.repo.pendingCount(), 1);
        QCOMPARE(l.repo.task(task.localId), task);
    }

    void oneNowTaskAtATime()
    {
        Local l;
        const TaskItem a = l.repo.add(u"A"_s, std::nullopt, std::nullopt);
        const TaskItem b = l.repo.add(u"B"_s, std::nullopt, std::nullopt);
        l.repo.setNow(a.localId);
        l.repo.setNow(b.localId);
        QCOMPARE(l.repo.task(a.localId)->isNow, false);
        QCOMPARE(l.repo.task(b.localId)->isNow, true);
        QCOMPARE(l.repo.task(b.localId)->status, TaskStatus::Doing);
        l.repo.clearNow();
        for (const auto &task : l.repo.allTasks())
            QVERIFY(!task.isNow);
        const OutboxOp last = l.repo.pendingOps().last();
        QVERIFY(!last.taskLocalId);
        QVERIFY(json::decode(last.argsJson)[u"taskId"].isNull());
    }

    void aTaskInTheTrashTakesNoChangeButRestore()
    {
        Local l;
        const TaskItem t = l.repo.add(u"T"_s, std::nullopt, std::nullopt);
        l.repo.moveToTrash(t.localId);
        l.repo.rename(t.localId, u"Ignored"_s);
        l.repo.setNote(t.localId, u"Ignored"_s);
        l.repo.setChecklist(t.localId, {{u"item"_s, u"Ignored"_s, false}});
        l.repo.setStatus(t.localId, TaskStatus::Doing);
        l.repo.setNow(t.localId);
        l.repo.setDue(t.localId, u"2026-10-25"_s, u"09:00"_s);
        l.repo.setResumeNote(t.localId, u"Ignored"_s);
        QCOMPARE(l.repo.task(t.localId)->title, u"T"_s);
        QVERIFY(!l.repo.task(t.localId)->note);
        QVERIFY(l.repo.task(t.localId)->checklist.isEmpty());
        QCOMPARE(l.repo.task(t.localId)->status, TaskStatus::Todo);
        QVERIFY(!l.repo.task(t.localId)->isNow);
        QVERIFY(!l.repo.task(t.localId)->dueDate);
        QVERIFY(!l.repo.task(t.localId)->resumeNote);
        l.repo.restore(t.localId);
        QVERIFY(!l.repo.task(t.localId)->deletedAt);
        QCOMPARE(mutations(l.repo.pendingOps()), (QStringList{Mutations::add, Mutations::softDelete, Mutations::restore}));
    }

    void aRefusedAddTakesTheTaskAndItsLaterChangesAwayAndAnAcknowledgedOneGetsItsServerId()
    {
        Local l;
        const TaskItem t = l.repo.add(u"T"_s, std::nullopt, std::nullopt);
        l.repo.complete(t.localId);
        l.repo.reject(*l.repo.next());
        QVERIFY(!l.repo.task(t.localId));
        QCOMPARE(l.repo.pendingCount(), 0);
        const TaskItem u = l.repo.add(u"U"_s, std::nullopt, std::nullopt);
        l.repo.acknowledge(*l.repo.next(), QJsonObject{{u"id"_s, u"srv1"_s}});
        QCOMPARE(l.repo.serverIdOf(u.localId), u"srv1"_s);
        QVERIFY(!l.repo.next());
    }

    void changesMadeOfflineReachTheServerInOrderWhenItIsBack()
    {
        World w;
        w.server.offline = true;
        const TaskItem t = w.local.repo.add(u"Written on a plane"_s, u"2026-10-22"_s, std::nullopt);
        w.local.repo.rename(t.localId, u"Written on a plane, renamed"_s);
        w.local.repo.complete(t.localId);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QCOMPARE(w.local.repo.pendingCount(), 3);
        w.server.offline = false;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QCOMPARE(w.local.repo.pendingCount(), 0);
        QCOMPARE(w.server.mutationsSent().mid(w.server.mutationsSent().size() - 3),
                 (QStringList{Mutations::add, Mutations::update, Mutations::complete}));
        const auto onServer = w.server.taskTitled(u"Written on a plane, renamed"_s);
        QVERIFY(onServer);
        QCOMPARE((*onServer)[u"status"].toString(), u"done"_s);
        QCOMPARE((*onServer)[u"clientId"].toString(), t.localId);
        const TaskItem row = *w.local.repo.task(t.localId);
        QCOMPARE(row.serverId, (*onServer)[u"id"].toString());
        QVERIFY(row.serverUpdatedAt);
    }

    void aChangeWhoseAnswerWasLostIsResentAndAppliedOnce()
    {
        World w;
        w.local.repo.add(u"Once"_s, std::nullopt, std::nullopt);
        w.server.loseNextAnswer = true;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QCOMPARE(w.local.repo.pendingCount(), 1);
        w.engine.round();
        int onServer = 0;
        for (const auto &task : w.server.allTasks())
            onServer += task[u"title"].toString() == u"Once" ? 1 : 0;
        QCOMPARE(onServer, 1);
        QCOMPARE(w.local.repo.allTasks().size(), 1);
    }

    void tasksAddedElsewhereArriveAndEditsElsewhereWinWhereNothingWaits()
    {
        World w;
        const QString id = w.server.addElsewhere(u"From the agent"_s, u"2026-10-22"_s);
        w.engine.round();
        QCOMPARE(w.local.repo.task(id)->title, u"From the agent"_s);
        w.local.clock += 1000;
        w.server.editElsewhere(id, {{u"title"_s, u"Renamed by the agent"_s}, {u"updatedAt"_s, w.local.clock}});
        w.engine.round();
        QCOMPARE(w.local.repo.task(id)->title, u"Renamed by the agent"_s);
    }

    void aWaitingLocalChangeKeepsItsFieldAgainstTheSnapshot()
    {
        World w;
        const QString id = w.server.addElsewhere(u"Shared"_s, u"2026-10-22"_s);
        w.engine.round();
        w.local.repo.rename(id, u"Mine"_s);
        w.local.clock += 1000;
        w.server.editElsewhere(id, {{u"note"_s, u"agent note"_s}, {u"updatedAt"_s, w.local.clock}});
        // Sending fails, but the snapshot read in the same round must not undo the waiting rename.
        w.server.failNextMutation = true;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QVERIFY(!w.server.taskTitled(u"Mine"_s));
        QCOMPARE(w.local.repo.task(id)->title, u"Mine"_s);
        QCOMPARE(w.local.repo.task(id)->note, u"agent note"_s);
        w.engine.round();
        QVERIFY(w.server.taskTitled(u"Mine"_s));
    }

    void aServerThatFailsWithoutACodeLosesNoChange()
    {
        World w;
        TaskRepository &repo = w.local.repo;
        const QString known = w.server.addElsewhere(u"Known"_s, u"2026-10-22"_s);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        // The server is paused while the app runs: its token is still good, and every function fails.
        w.server.breakdown = [](const QString &, const QJsonObject &) { return FakeServer::errorWithoutCode(); };
        const TaskItem first = repo.add(u"First"_s, u"2026-10-22"_s, std::nullopt);
        const TaskItem second = repo.add(u"Second"_s, std::nullopt, std::nullopt);
        repo.setNote(known, u"Changed while it was paused"_s);
        for (int round = 0; round < 3; ++round)
            QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QCOMPARE(mutations(repo.pendingOps()), (QStringList{Mutations::add, Mutations::add, Mutations::update}));
        QVERIFY(repo.task(first.localId));
        QVERIFY(repo.task(second.localId));
        QCOMPARE(repo.task(known)->note, u"Changed while it was paused"_s);

        w.server.breakdown = {};
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QCOMPARE(repo.pendingCount(), 0);
        QStringList onServer;
        for (const auto &task : w.server.allTasks())
            onServer.append(task[u"title"].toString());
        QCOMPARE(onServer, (QStringList{u"Known"_s, u"First"_s, u"Second"_s}));
        QCOMPARE((*w.server.taskTitled(u"Known"_s))[u"note"].toString(), u"Changed while it was paused"_s);
        QCOMPARE(repo.allTasks().size(), 3);
    }

    void aStuckChangeHoldsBackOnlyItsOwnTask_data()
    {
        QTest::addColumn<HttpReply>("answer");
        QTest::newRow("an error without a code") << FakeServer::errorWithoutCode();
        QTest::newRow("an HTTP error") << HttpReply{413, "too large", {}, {}};
        QTest::newRow("no answer") << HttpReply::unreachable(u"OperationCanceledError"_s);
    }

    void aStuckChangeHoldsBackOnlyItsOwnTask()
    {
        QFETCH(HttpReply, answer);
        World w;
        TaskRepository &repo = w.local.repo;
        const TaskItem stuck = repo.add(u"Stuck"_s, std::nullopt, std::nullopt);
        repo.rename(stuck.localId, u"Stuck, renamed"_s);
        const TaskItem fine = repo.add(u"Fine"_s, std::nullopt, std::nullopt);
        repo.complete(fine.localId);
        w.server.breakdown = stuckOn({u"Stuck"_s}, answer);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QVERIFY(w.server.taskTitled(u"Fine"_s));
        QCOMPARE((*w.server.taskTitled(u"Fine"_s))[u"status"].toString(), u"done"_s);
        // Its own later change waits behind it: sent alone, it would name a task the server does not have.
        QCOMPARE(mutations(repo.pendingOps()), (QStringList{Mutations::add, Mutations::update}));
        QCOMPARE(repo.task(stuck.localId)->title, u"Stuck, renamed"_s);

        w.server.breakdown = {};
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY(w.server.taskTitled(u"Stuck, renamed"_s));
        QCOMPARE(repo.pendingCount(), 0);
    }

    void everyChangeGetsItsTurnHoweverManyAreStuck()
    {
        World w;
        const QStringList stuck{u"Stuck 1"_s, u"Stuck 2"_s, u"Stuck 3"_s, u"Stuck 4"_s};
        for (const QString &title : stuck)
            w.local.repo.add(title, std::nullopt, std::nullopt);
        w.local.repo.add(u"Fine"_s, std::nullopt, std::nullopt);
        w.server.breakdown = stuckOn(stuck, HttpReply::unreachable(u"OperationCanceledError"_s));
        for (int round = 0; round <= stuck.size(); ++round)
            QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QVERIFY(w.server.taskTitled(u"Fine"_s));
        QCOMPARE(w.local.repo.pendingCount(), stuck.size());
    }

    void anOutageCostsTwoTriesARoundNotOneForEachChange()
    {
        World w;
        w.engine.round(); // It has a token from here on, so every try reaches for the function itself.
        QStringList titles;
        for (int n = 1; n <= 5; ++n) {
            titles.append(u"Task %1"_s.arg(n));
            w.local.repo.add(titles.last(), std::nullopt, std::nullopt);
        }
        w.server.requests.clear();
        w.server.offline = true;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QVERIFY(w.server.mutationsSent().size() <= 2);
        QCOMPARE(w.local.repo.pendingCount(), 5);
        w.server.offline = false;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QStringList onServer;
        for (const auto &task : w.server.allTasks())
            onServer.append(task[u"title"].toString());
        QCOMPARE(onServer, titles);
    }

    void aStuckNowTaskNeitherHoldsBackTheNextOneNorTakesNowBack()
    {
        World w;
        TaskRepository &repo = w.local.repo;
        const QString next = w.server.addElsewhere(u"Next"_s);
        w.engine.round();
        const TaskItem stuck = repo.add(u"Stuck"_s, std::nullopt, std::nullopt);
        repo.setNow(stuck.localId);
        repo.setNow(next);
        w.server.breakdown = stuckOn({u"Stuck"_s}, FakeServer::errorWithoutCode());
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QVERIFY((*w.server.taskTitled(u"Next"_s))[u"isNow"].toBool());

        w.server.breakdown = {};
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY((*w.server.taskTitled(u"Next"_s))[u"isNow"].toBool());
        const auto late = *w.server.taskTitled(u"Stuck"_s);
        QVERIFY(!late[u"isNow"].toBool());
        QCOMPARE(late[u"status"].toString(), u"doing"_s);
        QVERIFY(repo.task(next)->isNow);
        QVERIFY(!repo.task(stuck.localId)->isNow);
        QCOMPARE(repo.task(stuck.localId)->status, TaskStatus::Doing);
    }

    void aStuckNoTaskIsNowDoesNotClearALaterOne()
    {
        World w;
        TaskRepository &repo = w.local.repo;
        const QString next = w.server.addElsewhere(u"Next"_s);
        w.engine.round();
        repo.clearNow();
        repo.setNow(next);
        w.server.breakdown = [](const QString &function, const QJsonObject &args) {
            const bool clears = function == Mutations::setNow && args[u"taskId"].isNull();
            return clears ? std::optional<HttpReply>(FakeServer::errorWithoutCode()) : std::nullopt;
        };
        w.engine.round();
        w.server.breakdown = {};
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QCOMPARE(repo.pendingCount(), 0);
        QVERIFY((*w.server.taskTitled(u"Next"_s))[u"isNow"].toBool());
        QVERIFY(repo.task(next)->isNow);
    }

    void theLastNowStaysWhenItsAnswerIsLostAfterAnOlderOneFailed_data()
    {
        QTest::addColumn<bool>("olderClears");
        QTest::newRow("older task") << false;
        QTest::newRow("older no task") << true;
    }

    void theLastNowStaysWhenItsAnswerIsLostAfterAnOlderOneFailed()
    {
        QFETCH(const bool, olderClears);
        World w;
        TaskRepository &repo = w.local.repo;
        const QString older = w.server.addElsewhere(u"Older"_s);
        const QString last = w.server.addElsewhere(u"Last"_s);
        w.engine.round();
        if (olderClears)
            repo.clearNow();
        else
            repo.setNow(older);
        repo.setNow(last);
        w.server.breakdown = [last](const QString &function, const QJsonObject &args) {
            const bool breaks = function == Mutations::setNow && args[u"taskId"].toString() != last;
            return breaks ? std::optional<HttpReply>(FakeServer::errorWithoutCode()) : std::nullopt;
        };
        w.server.loseNextAnswer = true;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QVERIFY(!w.server.loseNextAnswer);
        QVERIFY((*w.server.taskTitled(u"Last"_s))[u"isNow"].toBool());

        w.server.breakdown = {};
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QCOMPARE(repo.pendingCount(), 0);
        QVERIFY((*w.server.taskTitled(u"Last"_s))[u"isNow"].toBool());
        QVERIFY(!(*w.server.taskTitled(u"Older"_s))[u"isNow"].toBool());
        QVERIFY(repo.task(last)->isNow);
        QCOMPARE(repo.task(older)->status, olderClears ? TaskStatus::Todo : TaskStatus::Doing);
    }

    void aLaterSettingWaitsForAStuckEarlierOne()
    {
        World w;
        TaskRepository &repo = w.local.repo;
        repo.setSummaryTime(u"06:00"_s);
        repo.setSummaryTime(u"06:45"_s);
        w.server.breakdown = [](const QString &, const QJsonObject &args) {
            return args[u"summaryTime"].toString() == u"06:00" ? std::optional<HttpReply>(FakeServer::errorWithoutCode())
                                                               : std::nullopt;
        };
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Offline);
        QCOMPARE(repo.pendingCount(), 2);
        QCOMPARE(w.server.settings[u"summaryTime"].toString(), u"05:00"_s);
        w.server.breakdown = {};
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QCOMPARE(w.server.settings[u"summaryTime"].toString(), u"06:45"_s);
        QCOMPARE(repo.settings().summaryTime, u"06:45"_s);
    }

    void aRevokedDeviceStopsWithChangesKept()
    {
        World w;
        w.local.repo.add(u"Kept"_s, std::nullopt, std::nullopt);
        w.server.revoked = true;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::SignedOut);
        QCOMPARE(w.revoked, 1);
        QCOMPARE(w.local.repo.pendingCount(), 1);
    }

    void aChangeTheServerRefusesIsDroppedAndTheNextSnapshotRepairsTheRow()
    {
        World w;
        const QString id = w.server.addElsewhere(u"Exists"_s, u"2026-10-22"_s);
        w.engine.round();
        w.server.editElsewhere(id, {{u"deletedAt"_s, w.local.clock}});
        w.local.repo.rename(id, u"Too late"_s);
        w.engine.round();
        QCOMPARE(w.local.repo.pendingCount(), 0);
        QCOMPARE(w.local.repo.task(id)->title, u"Exists"_s);
        QVERIFY(w.local.repo.task(id)->inTrash());
    }

    void aTaskRestoredBetweenTheTwoListsStays()
    {
        World w;
        const QString id = w.server.addElsewhere(u"Restored"_s, u"2026-10-22"_s);
        w.server.editElsewhere(id, {{u"deletedAt"_s, w.local.clock}});
        w.engine.round();
        QVERIFY(w.local.repo.task(id)->inTrash());
        w.local.clock += 1000;
        // Restored elsewhere after the active list was read and before the trash was: in neither list.
        w.server.restoreAfterNextActiveQuery = id;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY(w.local.repo.task(id));
        QVERIFY(!w.local.repo.task(id)->inTrash());
    }

    void aTaskPurgedFromTheServerLeavesThisComputer()
    {
        World w;
        const QString id = w.server.addElsewhere(u"Purged"_s, u"2026-10-22"_s);
        w.server.editElsewhere(id, {{u"deletedAt"_s, w.local.clock}});
        w.engine.round();
        QVERIFY(w.local.repo.task(id));
        w.server.purge(id);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY(!w.local.repo.task(id));
    }

    void aProposalRestoredFromTheTrashLeavesThisComputer()
    {
        World w;
        const QString id = w.server.addElsewhere(u"Proposed by the agent"_s, u"2026-10-22"_s);
        w.server.editElsewhere(id, {{u"proposedAt"_s, w.local.clock}, {u"deletedAt"_s, w.local.clock}});
        w.engine.round();
        QVERIFY(w.local.repo.task(id)->inTrash());
        w.local.clock += 1000;
        w.server.restoreAfterNextActiveQuery = id;
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY(!w.local.repo.task(id));
    }

    void theOnlyTaskOfAnotherDeploymentStaysWithoutBeingSentAndSyncGoesOn()
    {
        World w;
        const QString id = w.server.addElsewhere(u"From the old server"_s, u"2026-10-22"_s);
        w.engine.round();
        QVERIFY(w.local.repo.task(id));
        w.server.becomeAnotherDeployment();
        const QString kept = w.server.addElsewhere(u"From the new server"_s, u"2026-10-22"_s);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY(w.local.repo.task(id));
        QVERIFY(w.local.repo.task(kept));
        QVERIFY(w.server.mutationsSent().isEmpty());
    }

    void aServerThatKnowsNoneOfTheTasksRemovesNothingAndGetsNothing_data()
    {
        QTest::addColumn<bool>("anotherDeployment");
        QTest::newRow("emptied") << false;
        QTest::newRow("another deployment") << true;
    }

    void aServerThatKnowsNoneOfTheTasksRemovesNothingAndGetsNothing()
    {
        QFETCH(const bool, anotherDeployment);
        World w;
        const QString first = w.server.addElsewhere(u"First"_s);
        const QString second = w.server.addElsewhere(u"Second"_s);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        w.local.repo.rename(first, u"First, edited offline"_s);
        if (anotherDeployment) {
            w.server.becomeAnotherDeployment();
        } else {
            w.server.purge(first);
            w.server.purge(second);
        }
        const QList<TaskItem> before = w.local.repo.allTasks();

        w.local.clock += 31LL * 24 * 60 * 60 * 1000;
        for (int round = 0; round < 2; ++round) {
            const SyncStatus status = w.engine.round();
            QCOMPARE(status.kind, SyncStatus::Kind::Offline);
            QCOMPARE(*Formatting::status(status, 1, false),
                     u"This server does not know this plan. Your tasks stay on this computer."_s);
            QCOMPARE(w.local.repo.allTasks(), before);
            QCOMPARE(mutations(w.local.repo.pendingOps()), QStringList{Mutations::update});
            QVERIFY(w.server.allTasks().isEmpty());
        }
    }

    void changesWaitWhileTheServerDoesNotKnowThePlanAndReachTheRightOne()
    {
        Local local;
        TaskRepository &repo = local.repo;
        FakeServer server;
        FakeServer other;
        server.clock = other.clock = [&local] { return local.clock; };
        other.becomeAnotherDeployment();
        Address address(server);
        App app(local, address);
        const QString first = server.addElsewhere(u"First"_s);
        server.addElsewhere(u"Second"_s);
        QCOMPARE(app.engine.round().kind, SyncStatus::Kind::Synced);
        repo.setNow(first);
        QCOMPARE(app.engine.round().kind, SyncStatus::Kind::Synced);

        address.server = &other;
        QCOMPARE(app.engine.round().reason, SyncEngine::unknownPlan);
        const qsizetype asked = lookUps(other);
        QCOMPARE(asked, 2);

        repo.add(u"Added meanwhile"_s, std::nullopt, std::nullopt);
        repo.setSummaryTime(u"07:30"_s);
        repo.clearNow();
        App restarted(local, address);
        for (SyncEngine *engine : {&app.engine, &app.engine, &restarted.engine})
            QCOMPARE(engine->round().reason, SyncEngine::unknownPlan);
        QCOMPARE(mutations(repo.pendingOps()), (QStringList{Mutations::add, Mutations::updateSettings, Mutations::setNow}));
        QVERIFY(other.mutationsSent().isEmpty());
        QCOMPARE(lookUps(other), asked);

        address.server = &server;
        QCOMPARE(app.engine.round().kind, SyncStatus::Kind::Synced);
        QCOMPARE(repo.pendingCount(), 0);
        QCOMPARE(server.allTasks().size(), 3);
        QVERIFY(server.taskTitled(u"Added meanwhile"_s));
        QCOMPARE(server.settings[u"summaryTime"].toString(), u"07:30"_s);
        QVERIFY(!(*server.taskTitled(u"First"_s))[u"isNow"].toBool());
        QCOMPARE(repo.settings().summaryTime, u"07:30"_s);
    }

    void sendingGoesOnOnceThePhoneSentTheTasksToTheNewServer()
    {
        Local local;
        TaskRepository &repo = local.repo;
        FakeServer server;
        FakeServer other;
        server.clock = other.clock = [&local] { return local.clock; };
        other.becomeAnotherDeployment();
        Address address(server);
        App app(local, address);
        const QString first = server.addElsewhere(u"First"_s);
        const QString second = server.addElsewhere(u"Second"_s);
        QCOMPARE(app.engine.round().kind, SyncStatus::Kind::Synced);

        address.server = &other;
        QCOMPARE(app.engine.round().reason, SyncEngine::unknownPlan);
        repo.rename(first, u"First, edited"_s);
        repo.add(u"Added meanwhile"_s, std::nullopt, std::nullopt);
        QCOMPARE(app.engine.round().reason, SyncEngine::unknownPlan);

        // "Send to the server" on the phone: each task goes under the id it had on the first server as its client id.
        App phone(local, other);
        phone.remote.send(Mutations::add, QJsonObject{{u"title"_s, u"First"_s}, {u"clientId"_s, first}});
        phone.remote.send(Mutations::add, QJsonObject{{u"title"_s, u"Second"_s}, {u"clientId"_s, second}});
        // The first round learns the new ids, the second sends what waited for them.
        app.engine.round();
        QCOMPARE(app.engine.round().kind, SyncStatus::Kind::Synced);

        QCOMPARE(other.allTasks().size(), 3);
        for (const QString &title : {u"Added meanwhile"_s, u"First, edited"_s, u"Second"_s})
            QVERIFY2(other.taskTitled(title), qPrintable(title));
        QCOMPARE(repo.allTasks().size(), 3);
        QCOMPARE(repo.pendingCount(), 0);
    }

    void tasksHeldForMoreThan30DaysStayWhenTheServerListsOneOfThem()
    {
        Local local;
        TaskRepository &repo = local.repo;
        FakeServer server;
        FakeServer other;
        server.clock = other.clock = [&local] { return local.clock; };
        other.becomeAnotherDeployment();
        Address address(server);
        App app(local, address);
        const QString first = server.addElsewhere(u"First"_s);
        const QString second = server.addElsewhere(u"Second"_s);
        QCOMPARE(app.engine.round().kind, SyncStatus::Kind::Synced);

        address.server = &other;
        QCOMPARE(app.engine.round().reason, SyncEngine::unknownPlan);
        repo.rename(second, u"Second, edited"_s);
        local.clock += 31LL * 24 * 60 * 60 * 1000;
        QCOMPARE(app.engine.round().reason, SyncEngine::unknownPlan);

        // The phone sends one task after the other, and this computer reads the server in between.
        App phone(local, other);
        phone.remote.send(Mutations::add, QJsonObject{{u"title"_s, u"First"_s}, {u"clientId"_s, first}});
        app.engine.round();
        QCOMPARE(repo.task(second)->title, u"Second, edited"_s);
        QCOMPARE(mutations(repo.pendingOps()), QStringList{Mutations::update});

        phone.remote.send(Mutations::add, QJsonObject{{u"title"_s, u"Second"_s}, {u"clientId"_s, second}});
        app.engine.round();
        QCOMPARE(app.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY(other.taskTitled(u"Second, edited"_s));
        QCOMPARE(other.allTasks().size(), 2);
        QCOMPARE(repo.allTasks().size(), 2);
        QCOMPARE(repo.pendingCount(), 0);
    }

    void aTaskLostInARollbackWaitsForADeviceWithTheFullCopy()
    {
        World w;
        TaskRepository &repo = w.local.repo;
        w.server.addElsewhere(u"Before backup"_s);
        const QString added = w.server.addElsewhere(u"After backup"_s);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);

        w.server.purge(added);
        repo.rename(added, u"After backup, edited offline"_s);
        w.engine.round();
        const qsizetype asked = lookUps(w.server);
        // Even a long time without the server does not remove it.
        w.local.clock += 31LL * 24 * 60 * 60 * 1000;
        w.engine.round();
        QCOMPARE(lookUps(w.server), asked);
        QCOMPARE(repo.task(added)->title, u"After backup, edited offline"_s);
        QCOMPARE(mutations(repo.pendingOps()), QStringList{Mutations::update});
        QVERIFY(!w.server.mutationsSent().contains(Mutations::add));
        QCOMPARE(w.server.allTasks().size(), 1);

        const QJsonArray acceptance{QJsonObject{{u"id"_s, u"a1"_s}, {u"text"_s, u"Tests pass"_s}, {u"met"_s, false}}};
        App phone(w.local, w.server);
        phone.remote.send(Mutations::add, QJsonObject{{u"title"_s, u"After backup"_s}, {u"clientId"_s, added},
                                                      {u"acceptance"_s, acceptance}, {u"plan"_s, u"First the tests"_s},
                                                      {u"projectId"_s, u"prj1"_s}});
        // The first round learns the new id, the second sends what waited for it.
        w.engine.round();
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);

        const auto task = w.server.taskTitled(u"After backup, edited offline"_s);
        QVERIFY(task);
        QCOMPARE((*task)[u"acceptance"].toArray(), acceptance);
        QCOMPARE((*task)[u"plan"].toString(), u"First the tests"_s);
        QCOMPARE((*task)[u"projectId"].toString(), u"prj1"_s);
        QCOMPARE(repo.task(added)->serverId, (*task)[u"id"].toString());
        QCOMPARE(w.server.allTasks().size(), 2);
        QCOMPARE(repo.allTasks().size(), 2);
        QCOMPARE(repo.pendingCount(), 0);
    }

    void aTaskLostInARollbackMeetsItsOwnServerAgain()
    {
        Local local;
        TaskRepository &repo = local.repo;
        FakeServer server;
        FakeServer backup;
        server.clock = backup.clock = [&local] { return local.clock; };
        Address address(server);
        App app(local, address);
        // The backup holds the first task, under the same id.
        QCOMPARE(server.addElsewhere(u"Before backup"_s), backup.addElsewhere(u"Before backup"_s));
        const QString added = server.addElsewhere(u"After backup"_s);
        QCOMPARE(app.engine.round().kind, SyncStatus::Kind::Synced);

        // Signed in at the backup too, so that it takes the app's token.
        App(local, backup).remote.query(RemoteJson::queryTasks, RemoteJson::tasksArgs());
        address.server = &backup;
        repo.rename(added, u"After backup, edited"_s);
        app.engine.round();
        QCOMPARE(repo.allTasks().size(), 2);
        QCOMPARE(backup.allTasks().size(), 1);

        address.server = &server;
        app.engine.round();
        QCOMPARE(app.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY(server.taskTitled(u"After backup, edited"_s));
        QCOMPARE(server.allTasks().size(), 2);
        QCOMPARE(repo.allTasks().size(), 2);
        QCOMPARE(repo.pendingCount(), 0);
    }

    void theLastNowStaysWhenAnOlderNowTaskComesBack_data()
    {
        QTest::addColumn<bool>("cleared");
        QTest::newRow("another task") << false;
        QTest::newRow("no task") << true;
    }

    void theLastNowStaysWhenAnOlderNowTaskComesBack()
    {
        QFETCH(const bool, cleared);
        World w;
        TaskRepository &repo = w.local.repo;
        const QString last = w.server.addElsewhere(u"Last now"_s);
        const QString older = w.server.addElsewhere(u"Older now"_s);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        repo.setNow(older);
        if (cleared)
            repo.clearNow();
        else
            repo.setNow(last);
        w.server.purge(older);
        w.engine.round();

        App phone(w.local, w.server);
        phone.remote.send(Mutations::add, QJsonObject{{u"title"_s, u"Older now"_s}, {u"clientId"_s, older}});
        w.engine.round();
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);

        QCOMPARE((*w.server.taskTitled(u"Last now"_s))[u"isNow"].toBool(), !cleared);
        QVERIFY(!(*w.server.taskTitled(u"Older now"_s))[u"isNow"].toBool());
        QCOMPARE((*w.server.taskTitled(u"Older now"_s))[u"status"].toString(), u"doing"_s);
        QCOMPARE(repo.pendingCount(), 0);
    }

    void waitingChangesOfALostTaskAreNoFailureAndHideNone()
    {
        World w;
        TaskRepository &repo = w.local.repo;
        w.server.addElsewhere(u"Before backup"_s);
        const QString lost = w.server.addElsewhere(u"After backup"_s);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        const auto line = [&repo](const SyncStatus &status) {
            return Formatting::status(status, repo.pendingCount() - repo.heldOps().size(), false);
        };

        w.server.purge(lost);
        repo.rename(lost, u"After backup, edited"_s);
        for (int round = 0; round < 2; ++round) {
            const SyncStatus status = w.engine.round();
            QCOMPARE(status.kind, SyncStatus::Kind::Synced);
            QVERIFY(!line(status));
        }
        QCOMPARE(mutations(repo.pendingOps()), QStringList{Mutations::update});

        repo.add(u"Stuck"_s, std::nullopt, std::nullopt);
        w.server.breakdown = stuckOn({u"Stuck"_s}, HttpReply{503, "busy", {}, {}});
        const SyncStatus failing = w.engine.round();
        QCOMPARE(failing.kind, SyncStatus::Kind::Offline);
        QVERIFY(line(failing)->startsWith(u"Offline: 1 change"_s));
        QVERIFY(line(failing)->endsWith(u"The server has a problem."_s));

        w.server.breakdown = {};
        const SyncStatus after = w.engine.round();
        QCOMPARE(after.kind, SyncStatus::Kind::Synced);
        QVERIFY(!line(after));
        QVERIFY(w.server.taskTitled(u"Stuck"_s));
        QCOMPARE(mutations(repo.pendingOps()), QStringList{Mutations::update});
    }

    void nowOfALostTaskDoesNotHideALaterOneSetElsewhere_data()
    {
        QTest::addColumn<bool>("lostBefore");
        QTest::newRow("set before the task was lost") << false;
        QTest::newRow("set after the task was lost") << true;
    }

    void nowOfALostTaskDoesNotHideALaterOneSetElsewhere()
    {
        QFETCH(const bool, lostBefore);
        World w;
        TaskRepository &repo = w.local.repo;
        const QString other = w.server.addElsewhere(u"Before backup"_s);
        const QString lost = w.server.addElsewhere(u"After backup"_s);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        w.server.purge(lost);
        if (lostBefore)
            w.engine.round();
        repo.setNow(lost);
        w.engine.round();
        QCOMPARE(mutations(repo.pendingOps()), QStringList{Mutations::setStatus});

        App agent(w.local, w.server);
        agent.remote.send(Mutations::setNow, QJsonObject{{u"taskId"_s, other}, {u"clientId"_s, u"agent-1"_s}});
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY(repo.task(other)->isNow);
        QVERIFY(!repo.task(lost)->isNow);
        QCOMPARE(repo.task(lost)->status, TaskStatus::Doing);
    }

    void nowGoesBackToTheTaskTheServerHasWhenALostOneTookIt_data()
    {
        QTest::addColumn<bool>("lostBefore");
        QTest::newRow("set before the task was lost") << false;
        QTest::newRow("set after the task was lost") << true;
    }

    void nowGoesBackToTheTaskTheServerHasWhenALostOneTookIt()
    {
        QFETCH(const bool, lostBefore);
        World w;
        TaskRepository &repo = w.local.repo;
        const QString onServer = w.server.addElsewhere(u"Now on the server"_s);
        const QString lost = w.server.addElsewhere(u"After backup"_s);
        w.server.editElsewhere(onServer, {{u"isNow"_s, true}, {u"status"_s, u"doing"_s}});
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QVERIFY(repo.task(onServer)->isNow);
        const QJsonValue version = (*w.server.taskTitled(u"Now on the server"_s))[u"updatedAt"];

        w.server.purge(lost);
        if (lostBefore)
            w.engine.round();
        repo.setNow(lost);
        QVERIFY(repo.task(lost)->isNow);
        QVERIFY(!repo.task(onServer)->isNow);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        QCOMPARE((*w.server.taskTitled(u"Now on the server"_s))[u"updatedAt"], version);
        QVERIFY(repo.task(onServer)->isNow);
        QVERIFY(!repo.task(lost)->isNow);
        QCOMPARE(repo.task(lost)->status, TaskStatus::Doing);
        QCOMPARE(mutations(repo.pendingOps()), QStringList{Mutations::setStatus});
    }

    void moreChangesOfLostTasksThanOneRunSendsDoNotKeepTheRoundGoing()
    {
        World w;
        w.server.addElsewhere(u"Before backup"_s);
        QStringList added;
        for (int i = 0; i <= OutboxProcessor::maxOpsPerRun; ++i)
            added.append(w.server.addElsewhere(u"After backup %1"_s.arg(i)));
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);
        for (const QString &id : added) {
            w.local.repo.setNote(id, u"Edited offline"_s);
            w.server.purge(id);
        }

        OutboxProcessor processor(w.local.repo, w.remote);
        QCOMPARE(processor.drain(), DrainResult::RetryLater);
        w.engine.round();
        const qsizetype sent = w.server.mutationsSent().size();
        w.engine.round();
        QCOMPARE(w.server.mutationsSent().size(), sent);
        QCOMPARE(w.local.repo.allTasks().size(), added.size() + 1);
        QCOMPARE(w.local.repo.pendingCount(), added.size());
    }

    void aTaskPurgedWhileOfflineMoreThan30DaysDoesNotComeBack()
    {
        World w;
        w.server.addElsewhere(u"Kept"_s);
        const QString gone = w.server.addElsewhere(u"Trashed and purged while away"_s);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);

        w.local.clock += 31LL * 24 * 60 * 60 * 1000;
        w.server.purge(gone);
        QCOMPARE(w.engine.round().kind, SyncStatus::Kind::Synced);

        QCOMPARE(w.local.repo.allTasks().size(), 1);
        QCOMPARE(w.local.repo.allTasks().first().title, u"Kept"_s);
        QCOMPARE(w.server.allTasks().size(), 1);
    }

    void theWorkerSyncsOnItsOwnThreadAndAgainWhenPoked()
    {
        // A real worker needs a reachable server; without one it reports Offline and keeps the change waiting.
        QTemporaryDir dir;
        const QString path = dir.filePath(u"dayhand.sqlite"_s);
        {
            auto database = Database::open(path);
            TaskRepository repo(*database, {[] { return qint64(1); }, [] { return u"local-1"_s; }, [] { return u"UTC"_s; }, {}});
            repo.add(u"Waiting"_s, std::nullopt, std::nullopt);
        }
        SyncWorker worker(path, {u"http://127.0.0.1:9"_s, u"http://127.0.0.1:9"_s, u"d"_s, u"Linux"_s, u"t"_s});
        QSignalSpy status(&worker, &SyncWorker::statusChanged);
        worker.start();
        QTRY_VERIFY_WITH_TIMEOUT(status.size() >= 2, 20'000);
        QCOMPARE(status[0][0].toInt(), int(SyncStatus::Kind::Connecting));
        QCOMPARE(status[1][0].toInt(), int(SyncStatus::Kind::Offline));
        worker.poke();
        QTRY_VERIFY_WITH_TIMEOUT(status.size() >= 3, 20'000);
        worker.stop();
        auto database = Database::open(path);
        QCOMPARE(database->pendingCount(), 1);
    }
};

QTEST_GUILESS_MAIN(SyncTest)
#include "tst_sync.moc"
