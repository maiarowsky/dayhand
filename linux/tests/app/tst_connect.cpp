// Connecting from the app to servers on this computer, over real sockets and with the real sync worker: which server
// gets the plan and the waiting changes, when the app asks first, and what a yes and a no do.
#include "AppModel.h"
#include "Database.h"
#include "FakeServer.h"
#include "HelmDates.h"

#include <QMutex>
#include <QSemaphore>
#include <QSignalSpy>
#include <QSqlDatabase>
#include <QSqlError>
#include <QSqlQuery>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTemporaryDir>
#include <QTest>
#include <QThread>

#include <functional>
#include <memory>

using namespace Qt::StringLiterals;
using namespace dayhand;
using dayhand::test::FakeServer;

namespace {

/// A [FakeServer] behind a real socket. It answers on a thread of its own, because the app's thread waits for the
/// round in progress when a connection ends.
class LocalServer final : public QThread {
public:
    LocalServer()
    {
        start();
        listening.acquire();
    }
    ~LocalServer() override
    {
        quit();
        wait();
    }

    QString url() const { return u"http://127.0.0.1:%1"_s.arg(port); }
    QString name() const { return u"127.0.0.1:%1"_s.arg(port); }

    void setOffline(bool offline)
    {
        const QMutexLocker locker(&mutex);
        server.offline = offline;
    }
    void addElsewhere(const QString &title)
    {
        const QMutexLocker locker(&mutex);
        server.addElsewhere(title);
    }
    /// The task leaves the server without a trace, as when the server goes back to an older copy.
    void purge(const QString &title)
    {
        const QMutexLocker locker(&mutex);
        if (const auto task = server.taskTitled(title))
            server.purge((*task)[u"id"].toString());
    }
    QStringList titles()
    {
        const QMutexLocker locker(&mutex);
        QStringList out;
        for (const QJsonObject &task : server.allTasks())
            out.append(task[u"title"].toString());
        return out;
    }
    /// The changes it was sent, applied or not.
    QStringList changes()
    {
        const QMutexLocker locker(&mutex);
        return server.mutationsSent();
    }
    /// The paths it was asked for.
    QStringList requests()
    {
        const QMutexLocker locker(&mutex);
        QStringList out;
        for (const FakeServer::Request &request : server.requests)
            out.append(request.path);
        return out;
    }

    /// Runs on the server's thread when a code has arrived, before it is answered.
    std::function<void()> whilePairing;

protected:
    void run() override
    {
        QTcpServer listener;
        listener.listen(QHostAddress::LocalHost);
        port = listener.serverPort();
        server.convexUrl = url();
        server.clock = &nowMs;
        QObject::connect(&listener, &QTcpServer::newConnection, &listener, [this, &listener] {
            while (QTcpSocket *socket = listener.nextPendingConnection()) {
                QObject::connect(socket, &QTcpSocket::disconnected, socket, &QObject::deleteLater);
                QObject::connect(socket, &QTcpSocket::readyRead, socket, [this, socket, received = QByteArray()]() mutable {
                    received += socket->readAll();
                    answer(*socket, received);
                });
            }
        });
        listening.release();
        exec();
    }

private:
    /// Answers once the whole request is here; "offline" hangs up without a word.
    void answer(QTcpSocket &socket, const QByteArray &received)
    {
        const qsizetype headEnd = received.indexOf("\r\n\r\n");
        if (headEnd < 0)
            return;
        const QList<QByteArray> lines = received.first(headEnd).split('\n');
        qsizetype length = 0;
        QByteArray bearer;
        for (const QByteArray &line : lines) {
            const qsizetype colon = line.indexOf(':');
            const QByteArray field = line.left(colon).toLower();
            const QByteArray value = line.mid(colon + 1).trimmed();
            if (field == "content-length")
                length = value.toLongLong();
            else if (field == "authorization")
                bearer = value.mid(qsizetype(qstrlen("Bearer ")));
        }
        const QByteArray body = received.mid(headEnd + 4);
        if (body.size() < length)
            return;
        const QUrl path(QString::fromLatin1(lines.first().split(' ').value(1)));
        if (path.path() == u"/auth/pair" && whilePairing)
            whilePairing();
        HttpReply reply;
        {
            const QMutexLocker locker(&mutex);
            reply = server.post(path, body, QString::fromLatin1(bearer));
        }
        if (!reply.answered()) {
            socket.abort();
            return;
        }
        socket.write("HTTP/1.1 " + QByteArray::number(reply.status) + " Answer\r\nContent-Type: application/json\r\n"
                     "Content-Length: " + QByteArray::number(reply.body.size()) + "\r\nConnection: close\r\n\r\n"
                     + reply.body);
        socket.disconnectFromHost();
    }

    QMutex mutex;
    FakeServer server;
    QSemaphore listening;
    quint16 port = 0;
};

/// Keeps the sign-in in memory, and what was on the computer at the moment it was stored.
class WatchedStore final : public CredentialStore {
public:
    WatchedStore(QString databasePath, std::optional<DeviceCredential> credential)
        : credential(std::move(credential))
        , databasePath(std::move(databasePath))
    {
    }

    CredentialLoad load() override { return {credential, {}}; }
    QString save(const DeviceCredential &value) override
    {
        const auto database = Database::open(databasePath);
        tasksWhenStored = database->tasks().size();
        changesWhenStored = database->pendingCount();
        if (whileStoring)
            whileStoring();
        if (locked)
            return u"locked"_s;
        credential = value;
        return {};
    }
    QString remove() override
    {
        credential.reset();
        return {};
    }

    std::optional<DeviceCredential> credential;
    bool locked = false;
    /// Runs on the thread that stores, before the keyring answers.
    std::function<void()> whileStoring;
    /// -1 until something was stored.
    qint64 tasksWhenStored = -1;
    qint64 changesWhenStored = -1;

private:
    QString databasePath;
};

/// The app on one computer, with its database and preferences in a folder of its own.
class Computer {
    QTemporaryDir dir;

public:
    Computer() { start({}); }

    /// Quits and starts again on the same folder, with [credential] in the keyring.
    void restart(const std::optional<DeviceCredential> &credential)
    {
        app.reset();
        start(credential);
    }

    /// Asks to connect and waits for the end: the error, empty when connected.
    QString connectTo(const QString &address, const QString &code = FakeServer::pairingCode)
    {
        return finish([&] { app->connectServer(address, code); });
    }
    /// Agrees to replace the plan and waits for the end: the error, empty when connected.
    QString agree()
    {
        return finish([this] { app->confirmReplace(); });
    }

    QStringList titles() const
    {
        QStringList out;
        for (const TaskItem &task : app->tasks())
            out.append(task.title);
        out.sort();
        return out;
    }
    QStringList localIds() const
    {
        QStringList out;
        for (const TaskItem &task : app->tasks())
            out.append(task.localId);
        out.sort();
        return out;
    }
    QString databasePath() const { return dir.filePath(u"dayhand.sqlite"_s); }

    std::unique_ptr<AppModel> app;
    /// Owned by [app].
    WatchedStore *keyring = nullptr;

private:
    void start(const std::optional<DeviceCredential> &credential)
    {
        AppEnvironment env;
        env.databasePath = databasePath();
        auto store = std::make_unique<WatchedStore>(databasePath(), credential);
        keyring = store.get();
        env.credentials = std::move(store);
        env.preferences = std::make_unique<QSettings>(dir.filePath(u"dayhand-qt.conf"_s), QSettings::IniFormat);
        env.preferences->setValue(u"language"_s, u"en"_s);
        env.clock = &nowMs;
        env.localTimezone = [] { return u"UTC"_s; };
        env.deviceName = u"Test"_s;
        app = std::make_unique<AppModel>(std::move(env));
    }

    QString finish(const std::function<void()> &begin)
    {
        QSignalSpy finished(app.get(), &AppModel::connectFinished);
        begin();
        if (finished.isEmpty() && !finished.wait())
            return u"no answer"_s;
        return finished.first().first().toString();
    }
};

const QString onServer = u"Water the plants"_s;
const QString notSent = u"Call mum"_s;
const QString elsewhere = u"Book the train"_s;

} // namespace

class ConnectTest : public QObject {
    Q_OBJECT

private:
    /// Connected to [home], which has one of the two tasks and then stops answering, so the other one waits.
    void waitForHome(Computer &computer, LocalServer &home)
    {
        QCOMPARE(computer.connectTo(home.url()), QString());
        QVERIFY(computer.app->quickAdd(onServer));
        QTRY_COMPARE(home.titles(), QStringList{onServer});
        QTRY_COMPARE(computer.app->pendingCount(), 0);
        home.setOffline(true);
        QVERIFY(computer.app->quickAdd(notSent));
        QCOMPARE(computer.app->pendingCount(), 1);
    }

    /// [title] is added on [computer] while [server] has the code and has not answered yet.
    static void addWhilePairing(LocalServer &server, Computer &computer, const QString &title)
    {
        server.whilePairing = [&computer, title] {
            QMetaObject::invokeMethod(computer.app.get(), [&computer, title] { computer.app->quickAdd(title); },
                                      Qt::BlockingQueuedConnection);
        };
    }

    /// Long enough for a request that must not be made.
    static void giveItTime() { QTest::qWait(300); }

private slots:
    void aPlanMadeWithoutAServerGoesToTheFirstOne()
    {
        LocalServer home;
        Computer computer;
        QVERIFY(computer.app->quickAdd(notSent));
        QCOMPARE(computer.connectTo(home.url()), QString());
        QTRY_COMPARE(home.titles(), QStringList{notSent});
        QTRY_COMPARE(computer.app->pendingCount(), 0);
    }

    void anotherServerGetsNothingBeforeTheAnswer()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        giveItTime();
        QCOMPARE(other.titles(), QStringList());
        QCOMPARE(other.requests(), QStringList());
        QVERIFY(!computer.app->connecting());
        QCOMPARE(computer.app->replaceQuestion(),
                 u"This computer holds the plan of %1. Connecting to %2 replaces it with the plan there and removes 2 tasks "
                 "from this computer. What reached %1 stays there.\n\n1 change not sent to %1 yet will be lost. To keep "
                 "it, connect to %1 again."_s.arg(home.name(), other.name()));
    }

    void theQuestionWarnsWhenTheServerLacksTasksThatAreHere_data()
    {
        QTest::addColumn<QStringList>("lost");
        QTest::newRow("one task") << QStringList{elsewhere};
        QTest::newRow("the whole plan") << QStringList{onServer, elsewhere};
    }

    void theQuestionWarnsWhenTheServerLacksTasksThatAreHere()
    {
        QFETCH(const QStringList, lost);
        LocalServer home;
        LocalServer other;
        home.addElsewhere(onServer);
        home.addElsewhere(elsewhere);
        Computer computer;
        QCOMPARE(computer.connectTo(home.url()), QString());
        QTRY_COMPARE(computer.app->tasks().size(), 2);
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        QCOMPARE(computer.app->replaceQuestion(),
                 u"This computer holds the plan of %1. Connecting to %2 replaces it with the plan there and removes 2 tasks "
                 "from this computer. What reached %1 stays there."_s.arg(home.name(), other.name()));

        for (const QString &title : lost)
            home.purge(title);
        computer.app->syncNow();
        const QString warning = u"This computer holds the plan of %1. Connecting to %2 replaces it with the plan there and "
                                "removes %3 tasks from this computer.\n\nThis server no longer has some of these tasks. The "
                                "only copy is on this computer, and connecting to another server deletes it."_s;
        QTRY_COMPARE(computer.app->replaceQuestion(), warning.arg(home.name(), other.name(), u"2"_s));

        home.setOffline(true);
        QVERIFY(computer.app->quickAdd(notSent));
        QCOMPARE(computer.app->replaceQuestion(),
                 warning.arg(home.name(), other.name(), u"3"_s)
                     + u"\n\n1 change not sent to %1 yet will be lost."_s.arg(home.name()));
    }

    void theQuestionCountsWhatWaitsNow()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        QVERIFY(computer.app->replaceQuestion().contains(u"1 change not sent"_s));
        // The server comes back while the question is open and gets the change.
        QSignalSpy changed(computer.app.get(), &AppModel::replaceQuestionChanged);
        home.setOffline(false);
        computer.app->syncNow();
        QTRY_VERIFY(!computer.app->replaceQuestion().contains(u"not sent"_s));
        QVERIFY(computer.app->replaceQuestion().contains(u"removes 2 tasks"_s));
        QVERIFY(!changed.isEmpty());
    }

    void noKeepsThePlanTheQueueAndTheConnection()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        computer.app->cancelReplace();
        QCOMPARE(computer.app->replaceQuestion(), QString());
        QCOMPARE(computer.titles(), (QStringList{notSent, onServer}));
        QCOMPARE(computer.app->pendingCount(), 1);
        home.setOffline(false);
        computer.app->syncNow();
        QTRY_COMPARE(home.titles(), (QStringList{onServer, notSent}));
        QCOMPARE(other.requests(), QStringList());
        QCOMPARE(computer.app->serverUrl(), home.url());
        QCOMPARE(computer.keyring->credential->serverUrl, home.url());
    }

    void yesClearsThePlanAndTheQueueAndOnlyThenConnects()
    {
        LocalServer home;
        LocalServer other;
        other.addElsewhere(elsewhere);
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        QCOMPARE(computer.agree(), QString());
        QCOMPARE(computer.app->replaceQuestion(), QString());
        QCOMPARE(computer.keyring->tasksWhenStored, 0);
        QCOMPARE(computer.keyring->changesWhenStored, 0);
        QCOMPARE(computer.keyring->credential->serverUrl, other.url());
        QTRY_COMPARE(computer.titles(), QStringList{elsewhere});
        QCOMPARE(computer.app->pendingCount(), 0);
        QCOMPARE(other.changes(), QStringList());
        QCOMPARE(home.titles(), QStringList{onServer});
        // From here on the plan is the new server's.
        QVERIFY(computer.app->quickAdd(u"Read a book"_s));
        QTRY_COMPARE(other.titles(), (QStringList{elsewhere, u"Read a book"_s}));
    }

    void aTaskAddedWhileTheSignInIsStoredGoesToTheNewServer()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        home.setOffline(false);
        computer.app->syncNow();
        QTRY_COMPARE(home.titles(), (QStringList{onServer, notSent}));
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        // The keyring can wait long for the user to unlock it.
        computer.keyring->whileStoring = [&computer] {
            QMetaObject::invokeMethod(computer.app.get(), [&computer] { computer.app->quickAdd(u"Read a book"_s); },
                                      Qt::BlockingQueuedConnection);
            QThread::msleep(300);
        };
        QCOMPARE(computer.agree(), QString());
        QTRY_COMPARE(other.titles(), QStringList{u"Read a book"_s});
        QCOMPARE(home.titles(), (QStringList{onServer, notSent}));
    }

    void aTaskAddedAfterTheYesWhileTheCodeIsExchangedStopsTheChange()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        addWhilePairing(other, computer, u"Read a book"_s);
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        QCOMPARE(computer.agree(), DevicePairing::message(ConnectError::PlanChanged, std::nullopt));
        QCOMPARE(computer.titles(), (QStringList{notSent, u"Read a book"_s, onServer}));
        QCOMPARE(computer.app->pendingCount(), 2);
        QCOMPARE(computer.app->serverUrl(), home.url());
        QCOMPARE(computer.keyring->credential->serverUrl, home.url());
        home.setOffline(false);
        computer.app->syncNow();
        QTRY_COMPARE(home.titles(), (QStringList{onServer, notSent, u"Read a book"_s}));
        QCOMPARE(other.changes(), QStringList());
    }

    void aTaskAddedToAnEmptyPlanWhileTheCodeIsExchangedStaysWithItsServer()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        QCOMPARE(computer.connectTo(home.url()), QString());
        addWhilePairing(other, computer, notSent);
        QCOMPARE(computer.connectTo(other.url()), DevicePairing::message(ConnectError::PlanChanged, std::nullopt));
        QCOMPARE(computer.app->serverUrl(), home.url());
        QCOMPARE(computer.keyring->credential->serverUrl, home.url());
        QTRY_COMPARE(home.titles(), QStringList{notSent});
        QCOMPARE(computer.titles(), QStringList{notSent});
        QCOMPARE(other.changes(), QStringList());
    }

    void theSameServerIsNotAskedAboutAndGetsWhatWaits()
    {
        LocalServer home;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        computer.app->disconnectServer();
        const QStringList before = computer.localIds();
        home.setOffline(false);
        QCOMPARE(computer.connectTo(home.url() + u"/"_s), QString());
        QTRY_COMPARE(home.titles(), (QStringList{onServer, notSent}));
        QTRY_COMPARE(computer.app->pendingCount(), 0);
        QCOMPARE(computer.localIds(), before);
    }

    void changesMadeAfterDisconnectStillWaitForTheirServer()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        QCOMPARE(computer.connectTo(home.url()), QString());
        computer.app->disconnectServer();
        QVERIFY(computer.app->quickAdd(notSent));
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        giveItTime();
        QCOMPARE(other.titles(), QStringList());
        QVERIFY(computer.app->replaceQuestion().contains(home.name()));
        computer.app->cancelReplace();
        QCOMPARE(computer.connectTo(home.url()), QString());
        QTRY_COMPARE(home.titles(), QStringList{notSent});
    }

    void aRefusedCodeAfterYesLosesNothing()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        computer.app->connectServer(other.url(), u"AAAA-AAAA-AAAA"_s);
        QCOMPARE(computer.agree(), DevicePairing::message(ConnectError::InvalidCode, std::nullopt));
        QCOMPARE(computer.titles(), (QStringList{notSent, onServer}));
        QCOMPARE(computer.app->pendingCount(), 1);
        QCOMPARE(computer.keyring->credential->serverUrl, home.url());
        home.setOffline(false);
        computer.app->syncNow();
        QTRY_COMPARE(home.titles(), (QStringList{onServer, notSent}));
        QCOMPARE(other.changes(), QStringList());
    }

    void aPlanThatCannotBeClearedIsNotConnected()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        inDatabase(computer, u"CREATE TRIGGER stop BEFORE DELETE ON outbox BEGIN SELECT RAISE(ABORT, 'disk full'); END"_s);
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        QCOMPARE(computer.agree(), DevicePairing::message(ConnectError::NotCleared, std::nullopt));
        QCOMPARE(computer.titles(), (QStringList{notSent, onServer}));
        QCOMPARE(computer.app->pendingCount(), 1);
        QCOMPARE(computer.keyring->credential->serverUrl, home.url());
        inDatabase(computer, u"DROP TRIGGER stop"_s);
        home.setOffline(false);
        computer.app->syncNow();
        QTRY_COMPARE(home.titles(), (QStringList{onServer, notSent}));
        QCOMPARE(other.changes(), QStringList());
    }

    void aSignInThatCannotBeStoredGoesOnWithThePreviousServer()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        home.setOffline(false);
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        computer.keyring->locked = true;
        QCOMPARE(computer.agree(), DevicePairing::message(ConnectError::Storage, std::nullopt));
        QCOMPARE(computer.app->serverUrl(), home.url());
        // The plan is read from it again.
        QTRY_VERIFY(computer.titles().contains(onServer));
        QCOMPARE(other.changes(), QStringList());
    }

    void aClearedPlanBelongsToNoServer()
    {
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        computer.app->disconnectServer();
        computer.app->connectServer(other.url(), FakeServer::pairingCode);
        computer.keyring->locked = true;
        QCOMPARE(computer.agree(), DevicePairing::message(ConnectError::Storage, std::nullopt));
        QCOMPARE(computer.titles(), QStringList());
        // What is added now was never the old server's, so there is nothing to ask and nothing to clear.
        QVERIFY(computer.app->quickAdd(u"Read a book"_s));
        computer.keyring->locked = false;
        QCOMPARE(computer.connectTo(other.url()), QString());
        QTRY_COMPARE(other.titles(), QStringList{u"Read a book"_s});
    }

    void aSignInForAnotherServerDoesNotGetThePlan()
    {
        // The keyring has one sign-in for this app, whatever folder its database is in (DAYHAND_DATA_DIR).
        LocalServer home;
        LocalServer other;
        Computer computer;
        waitForHome(computer, home);
        if (QTest::currentTestFailed())
            return;
        computer.restart(DeviceCredential{other.url(), other.url(), u"dev1"_s, u"Test"_s, FakeServer::deviceToken});
        giveItTime();
        QCOMPARE(other.titles(), QStringList());
        QCOMPARE(other.requests(), QStringList());
        QVERIFY(!computer.app->connected());
        QCOMPARE(computer.app->serverUrl(), home.url());
        home.setOffline(false);
        QCOMPARE(computer.connectTo(home.url()), QString());
        QTRY_COMPARE(home.titles(), (QStringList{onServer, notSent}));
    }

private:
    /// Runs [sql] on the computer's database from outside the app.
    static void inDatabase(const Computer &computer, const QString &sql)
    {
        {
            QSqlDatabase database = QSqlDatabase::addDatabase(u"QSQLITE"_s, u"outside"_s);
            database.setDatabaseName(computer.databasePath());
            database.setConnectOptions(u"QSQLITE_BUSY_TIMEOUT=5000"_s);
            QVERIFY(database.open());
            QSqlQuery query(database);
            QVERIFY2(query.exec(sql), qPrintable(query.lastError().text()));
        }
        QSqlDatabase::removeDatabase(u"outside"_s);
    }
};

QTEST_GUILESS_MAIN(ConnectTest)
#include "tst_connect.moc"
