#include "AppModel.h"

#include "Formatting.h"
#include "HelmDates.h"
#include "PairingInput.h"
#include "QuickAdd.h"
#include "TaskRules.h"
#include "Translations.h"

#include <QDir>
#include <QStandardPaths>
#include <QSysInfo>
#include <QTimeZone>
#include <QUrl>
#include <QUuid>
#include <QtConcurrent>

#include <algorithm>
#include <utility>

using namespace Qt::StringLiterals;

namespace dayhand {

namespace {

const QString useOfflineKey = u"useOffline"_s;
const QString lastServerKey = u"lastServerUrl"_s;
const QString languageKey = u"language"_s;

QString upperFirst(const QString &text)
{
    return text.isEmpty() ? text : text.left(1).toUpper() + text.mid(1);
}

} // namespace

AppEnvironment AppEnvironment::standard()
{
    AppEnvironment environment;
    const QString custom = qEnvironmentVariable("DAYHAND_DATA_DIR");
    const QString dataDir = custom.isEmpty() ? QStandardPaths::writableLocation(QStandardPaths::AppDataLocation) : custom;
    environment.databasePath = QDir(dataDir).filePath(u"dayhand.sqlite"_s);
    if (qEnvironmentVariable("DAYHAND_CREDENTIALS") == u"memory")
        environment.credentials = std::make_unique<MemoryCredentialStore>();
    else
        environment.credentials = std::make_unique<SecretServiceStore>();
    environment.preferences = custom.isEmpty()
        ? std::make_unique<QSettings>(u"dayhand"_s, u"dayhand-qt"_s)
        : std::make_unique<QSettings>(QDir(custom).filePath(u"dayhand-qt.conf"_s), QSettings::IniFormat);
    environment.clock = &nowMs;
    environment.localTimezone = [] { return QString::fromUtf8(QTimeZone::systemTimeZoneId()); };
    environment.deviceName = QSysInfo::machineHostName();
    return environment;
}

AppModel::AppModel(AppEnvironment env, QObject *parent)
    : QObject(parent)
    , environment(std::move(env))
    , clock(environment.clock ? environment.clock : std::function<qint64()>(&nowMs))
{
    Translations::install(Translations::resolve(language()));
    db = Database::open(environment.databasePath);
    const auto timezone = environment.localTimezone;
    repository = std::make_unique<TaskRepository>(
        *db, TaskRepository::Hooks{clock, [] { return QUuid::createUuid().toString(QUuid::WithoutBraces); }, timezone,
                                   [this] {
                                       if (worker)
                                           worker->poke();
                                   }});
    connect(&clockTimer, &QTimer::timeout, this, &AppModel::reload);
    clockTimer.start(30'000);
    reload();
    const CredentialLoad loaded = environment.credentials->load();
    if (!loaded.error.isEmpty())
        showAlert(tr("The keyring could not be read (%1), so Dayhand starts without a server.").arg(loaded.error));
    credential = loaded.credential;
    // The keyring has one sign-in for this app, whatever folder the plan is in (DAYHAND_DATA_DIR). One for another
    // server than the plan's is not used.
    if (credential && PlanSwitch::check(environment.preferences->value(lastServerKey).toString(), credential->serverUrl,
                                        allTasks.size(), pending))
        credential.reset();
    if (credential)
        startSession(*credential);
}

AppModel::~AppModel()
{
    stopSession();
}

QVariantMap AppModel::nowTask() const
{
    return sections.now ? row(*sections.now, false) : QVariantMap();
}

QString AppModel::dateTitle() const
{
    return Formatting::dayName(sections.date);
}

QVariantList AppModel::days() const
{
    QVariantList out;
    for (const TodayOverview::Day &day : overview.days) {
        const auto civil = CivilDate::parse(day.date);
        out.append(QVariantMap{
            {u"date"_s, day.date},
            {u"weekday"_s, Formatting::shortWeekday(day.date)},
            {u"number"_s, civil ? civil->day : 0},
            {u"open"_s, day.open},
            {u"today"_s, day.date == sections.date},
            {u"label"_s, tr("%1: %n open", "a day of the strip: Sat 24 Oct: 2 open", day.open).arg(Formatting::dayName(day.date))},
        });
    }
    return out;
}

QString AppModel::greeting() const
{
    const int hour = HelmDates::localAt(clock(), reminderSettings.timezone).time.hour;
    if (hour >= 5 && hour < 12)
        return tr("Good morning.");
    if (hour >= 12 && hour < 18)
        return tr("Good afternoon.");
    return tr("Good evening.");
}

QVariantMap AppModel::daySummary() const
{
    const int planned = int(sections.today.size()) + (sections.now ? 1 : 0);
    const int overdueTasks = int(sections.overdue.size());
    const QString day = planned == 0 ? tr("Nothing planned for today.") : tr("%n on today's plan.", nullptr, planned);
    return {{u"sentence"_s, tr("%1 %2", "a greeting, then how many tasks today has: Good morning. 6 on today's plan.")
                                .arg(greeting(), day)},
            {u"timed"_s, overview.timed > 0 ? tr("%n at a set time", nullptr, overview.timed) : QString()},
            {u"repeating"_s, overview.repeating > 0 ? tr("%n repeating", nullptr, overview.repeating) : QString()},
            {u"overdue"_s, overdueTasks > 0 ? tr("%n overdue", nullptr, overdueTasks) : QString()}};
}

QString AppModel::statusText() const
{
    return Formatting::status(status, pending - held, offlineMode()).value_or(QString());
}

bool AppModel::offlineMode() const
{
    return environment.preferences->value(useOfflineKey, false).toBool();
}

QString AppModel::serverUrl() const
{
    return credential ? credential->serverUrl : environment.preferences->value(lastServerKey).toString();
}

void AppModel::setOverdueColor(const QColor &color)
{
    if (!color.isValid() || color == overdueTint)
        return;
    overdueTint = color;
    emit themeChanged();
}

QVariantList AppModel::rows(const QList<TaskItem> &tasks, bool showsDay) const
{
    QVariantList out;
    for (const TaskItem &task : tasks)
        out.append(row(task, showsDay));
    return out;
}

QVariantList AppModel::trash() const
{
    QList<TaskItem> deleted;
    for (const TaskItem &task : allTasks)
        if (task.inTrash())
            deleted.append(task);
    std::sort(deleted.begin(), deleted.end(), [](const TaskItem &a, const TaskItem &b) {
        return a.deletedAt != b.deletedAt ? a.deletedAt > b.deletedAt : a.localId < b.localId;
    });
    QVariantList out;
    for (const TaskItem &task : deleted) {
        QVariantMap entry = row(task, false);
        entry.insert(u"expiry"_s, Formatting::trashExpiry(*task.deletedAt, sections.date, reminderSettings.timezone));
        out.append(entry);
    }
    return out;
}

QVariantList AppModel::defaultReminderMinutes() const
{
    QVariantList out;
    for (int minutes : reminderSettings.reminderMinutes)
        out.append(minutes);
    return out;
}

QVariantMap AppModel::selectedTask() const
{
    for (const TaskItem &task : allTasks) {
        if (task.localId != selectedId)
            continue;
        QVariantMap detail = row(task, false);
        QVariantList checklist;
        for (const ChecklistItem &item : task.checklist)
            checklist.append(QVariantMap{{u"id"_s, item.id}, {u"title"_s, item.title}, {u"done"_s, item.done}});
        QVariantList links;
        for (const TaskLink &link : task.links)
            links.append(QVariantMap{{u"url"_s, link.url}, {u"title"_s, link.title.value_or(link.url)}});
        detail.insert(u"note"_s, task.note.value_or(QString()));
        detail.insert(u"dueDate"_s, task.dueDate.value_or(QString()));
        detail.insert(u"dueTime"_s, task.dueTime.value_or(QString()));
        detail.insert(u"due"_s, Formatting::due(task, sections.date).value_or(tr("No day")));
        detail.insert(u"checklist"_s, checklist);
        detail.insert(u"repeat"_s, Formatting::repeat(task, sections.date));
        detail.insert(u"reminders"_s, Formatting::reminders(task, reminderSettings));
        detail.insert(u"links"_s, links);
        detail.insert(u"inTrash"_s, task.inTrash());
        detail.insert(u"archived"_s, task.archivedAt.has_value());
        return detail;
    }
    return {};
}

void AppModel::openDetails(const QString &id)
{
    if (id == selectedId)
        return;
    selectedId = id;
    emit selectedTaskChanged();
}

void AppModel::closeDetails()
{
    if (selectedId.isEmpty())
        return;
    selectedId.clear();
    emit selectedTaskChanged();
}

QVariantMap AppModel::row(const TaskItem &task, bool showsDay) const
{
    const bool today = task.dueDate == sections.date;
    return {{u"id"_s, task.localId},
            {u"title"_s, task.title},
            {u"detail"_s, Formatting::detailLine(task, sections.date, showsDay)},
            // The agenda's time column: a time on today, nothing for other days.
            {u"time"_s, today && !showsDay ? task.dueTime.value_or(QString()) : QString()},
            {u"status"_s, statusWire(task.status)},
            {u"done"_s, task.status == TaskStatus::Done},
            {u"isNow"_s, task.isNow},
            {u"overdue"_s, !task.isNow && HelmDates::isOverdue(task, sections.date)},
            {u"resumeNote"_s, task.resumeNote.value_or(QString())}};
}

void AppModel::reload()
{
    try {
        const QVariantMap previousDetail = selectedTask();
        const QVariantList previousTrash = trash();
        QList<TaskItem> tasks = repository->allTasks();
        const ReminderSettings settings = repository->settings();
        const qint64 waiting = repository->pendingCount();
        const qint64 waitingHeld = repository->heldOps().size();
        onlyCopies = repository->holdsOnlyCopies();
        const TodaySections next = dayhand::todaySections(tasks, clock(), settings.timezone);
        const TodayOverview nextOverview = dayhand::todayOverview(tasks, next);
        const bool settingsMoved = settings != reminderSettings;
        const bool tasksMoved = tasks != allTasks || settingsMoved;
        allTasks = std::move(tasks);
        reminderSettings = settings;
        const QString nextGreeting = greeting();
        if (next != sections || nextOverview != overview || nextGreeting != shownGreeting) {
            sections = next;
            overview = nextOverview;
            shownGreeting = nextGreeting;
            emit sectionsChanged();
        }
        if (waiting != pending || waitingHeld != held) {
            pending = waiting;
            held = waitingHeld;
            emit statusChanged();
        }
        if (settingsMoved)
            emit reminderSettingsChanged();
        if (tasksMoved)
            emit tasksChanged();
        if (previousTrash != trash())
            emit trashChanged();
        if (previousDetail != selectedTask())
            emit selectedTaskChanged();
        // An open question counts what is here and what waits now.
        if (asked)
            emit replaceQuestionChanged();
    } catch (const StoreError &error) {
        showAlert(tr("Reading tasks failed: %1").arg(QString::fromStdString(error.what())));
    }
}

bool AppModel::quickAdd(const QString &line, bool readPhrase)
{
    const QuickAddInput input = readPhrase ? QuickAdd::parse(line, clock(), reminderSettings.timezone)
                                           : QuickAddInput{line.trimmed(), std::nullopt, std::nullopt};
    if (!TaskRules::title(input.title))
        return false;
    const QString date = input.when ? input.when->date : sections.date;
    const std::optional<QString> time = input.when ? input.when->time : std::nullopt;
    run([&](TaskRepository &repo) { repo.add(input.title, date, time); });
    return true;
}

QVariantMap AppModel::preview(const QString &line, bool readPhrase) const
{
    const QString trimmed = line.trimmed();
    if (trimmed.isEmpty())
        return {};
    if (!readPhrase)
        return {{u"title"_s, trimmed}, {u"when"_s, tr("Today")}, {u"phrase"_s, QString()}};
    const QuickAddInput input = QuickAdd::parse(trimmed, clock(), reminderSettings.timezone);
    const QString when = input.when ? Formatting::when(*input.when, sections.date) : tr("Today");
    return {{u"title"_s, input.title}, {u"when"_s, when}, {u"phrase"_s, input.phrase.value_or(QString())}};
}

void AppModel::toggleDone(const QString &id)
{
    run([&id](TaskRepository &repo) {
        const auto task = repo.task(id);
        if (task && task->status == TaskStatus::Done)
            repo.reopen(id);
        else if (task)
            repo.complete(id);
    });
}

void AppModel::setNow(const QString &id)
{
    run([&id](TaskRepository &repo) { repo.setNow(id); });
}

void AppModel::clearNow()
{
    run([](TaskRepository &repo) { repo.clearNow(); });
}

void AppModel::moveToToday(const QString &id)
{
    const QString day = sections.date;
    run([&](TaskRepository &repo) { repo.reschedule(id, day); });
}

void AppModel::moveToTomorrow(const QString &id)
{
    const auto tomorrow = HelmDates::addDays(sections.date, 1);
    if (tomorrow)
        run([&](TaskRepository &repo) { repo.reschedule(id, *tomorrow); });
}

void AppModel::archive(const QString &id)
{
    run([&id](TaskRepository &repo) { repo.archive(id); });
}

void AppModel::moveToTrash(const QString &id)
{
    run([&id](TaskRepository &repo) { repo.moveToTrash(id); });
}

bool AppModel::rename(const QString &id, const QString &title)
{
    if (!TaskRules::title(title)) {
        showAlert(tr("Enter a title (up to 500 characters)."));
        return false;
    }
    return run([&](TaskRepository &repo) { repo.rename(id, title); });
}

void AppModel::setStatus(const QString &id, const QString &status)
{
    if (status != u"todo" && status != u"doing" && status != u"done")
        return;
    run([&](TaskRepository &repo) { repo.setStatus(id, statusFromWire(status)); });
}

void AppModel::setResumeNote(const QString &id, const QString &note)
{
    if (note.trimmed().size() > TaskRules::maxResumeNote) {
        showAlert(tr("Use up to 2000 characters for where you stopped."));
        return;
    }
    run([&](TaskRepository &repo) { repo.setResumeNote(id, note); });
}

bool AppModel::saveNote(const QString &id, const QString &note)
{
    return run([&](TaskRepository &repo) { repo.setNote(id, note); });
}

bool AppModel::addChecklistItem(const QString &id, const QString &title)
{
    if (!TaskRules::title(title))
        return false;
    return run([&](TaskRepository &repo) {
        if (const auto task = repo.task(id)) {
            QList<ChecklistItem> items = task->checklist;
            items.append({QUuid::createUuid().toString(QUuid::WithoutBraces), title, false});
            repo.setChecklist(id, items);
        }
    });
}

void AppModel::renameChecklistItem(const QString &id, const QString &itemId, const QString &title)
{
    if (!TaskRules::title(title)) {
        showAlert(tr("Enter a title (up to 500 characters)."));
        return;
    }
    run([&](TaskRepository &repo) {
        if (const auto task = repo.task(id)) {
            QList<ChecklistItem> items = task->checklist;
            for (ChecklistItem &item : items)
                if (item.id == itemId)
                    item.title = title;
            repo.setChecklist(id, items);
        }
    });
}

void AppModel::toggleChecklistItem(const QString &id, const QString &itemId)
{
    run([&](TaskRepository &repo) {
        if (const auto task = repo.task(id)) {
            QList<ChecklistItem> items = task->checklist;
            for (ChecklistItem &item : items)
                if (item.id == itemId)
                    item.done = !item.done;
            repo.setChecklist(id, items);
        }
    });
}

void AppModel::removeChecklistItem(const QString &id, const QString &itemId)
{
    run([&](TaskRepository &repo) {
        if (const auto task = repo.task(id)) {
            QList<ChecklistItem> items = task->checklist;
            items.removeIf([&](const ChecklistItem &item) { return item.id == itemId; });
            repo.setChecklist(id, items);
        }
    });
}

QVariantMap AppModel::previewDue(const QString &phrase) const
{
    const WhenResult result = WhenParser::parse(phrase, clock(), reminderSettings.timezone);
    return {{u"valid"_s, result.ok()},
            {u"text"_s, result.when ? Formatting::when(*result.when, sections.date)
                                   : tr("Date not understood. Try: tomorrow 9am, fri, 2026-10-30.")}};
}

bool AppModel::setDuePhrase(const QString &id, const QString &phrase)
{
    const WhenResult result = WhenParser::parse(phrase, clock(), reminderSettings.timezone);
    if (!result.when)
        return false;
    return run([&](TaskRepository &repo) { repo.setDue(id, result.when->date, result.when->time); });
}

void AppModel::clearDue(const QString &id)
{
    run([&](TaskRepository &repo) { repo.setDue(id, std::nullopt, std::nullopt); });
}

void AppModel::removeDueTime(const QString &id)
{
    run([&](TaskRepository &repo) {
        if (const auto task = repo.task(id))
            repo.setDue(id, task->dueDate, std::nullopt);
    });
}

void AppModel::restore(const QString &id)
{
    run([&](TaskRepository &repo) { repo.restore(id); });
}

bool AppModel::run(const std::function<void(TaskRepository &)> &action)
{
    bool saved = false;
    try {
        action(*repository);
        saved = true;
    } catch (const InvalidChange &error) {
        QString message = upperFirst(QString::fromStdString(error.what()));
        showAlert(message.endsWith(u'.') ? message : message + u'.');
    } catch (const StoreError &error) {
        showAlert(tr("The change could not be saved: %1").arg(QString::fromStdString(error.what())));
    }
    reload();
    return saved;
}

void AppModel::connectServer(const QString &address, const QString &code)
{
    if (connectInFlight)
        return;
    if (const auto replace = PlanSwitch::check(serverUrl(), address, allTasks.size(), pending)) {
        asked = Asked{*replace, code};
        emit replaceQuestionChanged();
        return;
    }
    std::optional<PlanSize> agreed;
    if (PlanSwitch::otherServer(serverUrl(), address)) {
        // The old session would bring its plan back, or send on what is added while the code is exchanged.
        stopSession();
        agreed = PlanSize{};
    }
    pair(address, code, agreed);
}

QString AppModel::replaceQuestion() const
{
    if (!asked)
        return {};
    const QString oldServer = QUrl(asked->plan.oldServer).authority();
    const QString newServer = QUrl(asked->plan.newServer).authority();
    if (onlyCopies) {
        QString text = tr("This computer holds the plan of %1. Connecting to %2 replaces it with the plan there and "
                          "removes %n task(s) from this computer.", nullptr, int(allTasks.size()))
                           .arg(oldServer, newServer);
        text += u"\n\n"_s + tr("This server no longer has some of these tasks. The only copy is on this computer, and "
                             "connecting to another server deletes it.");
        if (pending > 0)
            text += u"\n\n"_s + tr("%n change(s) not sent to %1 yet will be lost.", nullptr, int(pending)).arg(oldServer);
        return text;
    }
    QString text = tr("This computer holds the plan of %1. Connecting to %2 replaces it with the plan there and removes "
                      "%n task(s) from this computer. What reached %1 stays there.", nullptr, int(allTasks.size()))
                       .arg(oldServer, newServer);
    if (pending > 0)
        text += u"\n\n"_s + tr("%n change(s) not sent to %1 yet will be lost. To keep them, connect to %1 again.", nullptr,
                             int(pending)).arg(oldServer);
    return text;
}

void AppModel::confirmReplace()
{
    if (!asked)
        return;
    const Asked agreed = *std::exchange(asked, std::nullopt);
    emit replaceQuestionChanged();
    // Ended first: the old session would send the changes on, or bring its plan back.
    stopSession();
    reload();
    pair(agreed.plan.newServer, agreed.code, PlanSize{allTasks.size(), pending});
}

void AppModel::cancelReplace()
{
    if (!asked)
        return;
    asked.reset();
    emit replaceQuestionChanged();
}

void AppModel::pair(const QString &address, const QString &code, const std::optional<PlanSize> &agreed)
{
    connectInFlight = true;
    emit connectingChanged();
    CredentialStore *store = environment.credentials.get();
    // The network and the keyring can take long, so both are used off the UI thread (the call with its own network
    // access). The plan is cleared in between, on the UI thread, where every other change is made.
    QtConcurrent::run([address, code, name = environment.deviceName] {
        NetworkTransport transport;
        return DevicePairing::exchange(PairingApi(transport), address, code, name);
    }).then(this, [this, agreed](const ConnectResult &result) {
        return agreed && result.credential ? clearPlan(result, *agreed) : result;
    }).then(QtFuture::Launch::Async, [store](const ConnectResult &result) {
        return DevicePairing::save(*store, result);
    }).then(this, [this](const ConnectResult &result) { finishConnect(result); });
}

ConnectResult AppModel::clearPlan(const ConnectResult &accepted, const PlanSize &agreed)
{
    try {
        if (PlanSize{repository->allTasks().size(), repository->pendingCount()} != agreed)
            return {ConnectError::PlanChanged, {}, {}};
        repository->eraseAll();
    } catch (const StoreError &) {
        return {ConnectError::NotCleared, {}, {}};
    }
    // An empty plan is no server's.
    environment.preferences->remove(lastServerKey);
    reload();
    return accepted;
}

void AppModel::finishConnect(const ConnectResult &result)
{
    connectInFlight = false;
    emit connectingChanged();
    if (result.error != ConnectError::None || !result.credential) {
        // The previous connection goes on, also when its session was already ended for another server.
        if (credential && !worker)
            startSession(*credential);
        emit connectFinished(DevicePairing::message(result.error, result.retryAfterSeconds));
        return;
    }
    environment.preferences->setValue(useOfflineKey, false);
    credential = result.credential;
    startSession(*credential);
    emit statusChanged();
    emit connectFinished(QString());
}

void AppModel::useOffline()
{
    environment.preferences->setValue(useOfflineKey, true);
    emit statusChanged();
}

void AppModel::disconnectServer()
{
    stopSession();
    const QString error = environment.credentials->remove();
    if (!error.isEmpty())
        showAlert(tr("The sign-in could not be removed from the keyring: %1").arg(error));
    credential.reset();
    status = {};
    emit statusChanged();
}

QString AppModel::language() const
{
    return environment.preferences->value(languageKey).toString();
}

QVariantList AppModel::languages() const
{
    QVariantList out{QVariantMap{
        {u"code"_s, QString()},
        {u"name"_s, tr("System (%1)").arg(Translations::nativeName(Translations::resolve(QString())))}}};
    for (const QString &code : Translations::available())
        out.append(QVariantMap{{u"code"_s, code}, {u"name"_s, Translations::nativeName(code)}});
    return out;
}

void AppModel::setLanguage(const QString &code)
{
    if (code == language())
        return;
    if (code.isEmpty())
        environment.preferences->remove(languageKey);
    else
        environment.preferences->setValue(languageKey, code);
    Translations::install(Translations::resolve(code));
    emit languageChanged();
    // The texts made here (dates, the status line) are read again in the new language.
    emit sectionsChanged();
    emit statusChanged();
    emit selectedTaskChanged();
    emit trashChanged();
}

void AppModel::setSummaryTime(const QString &time)
{
    run([&](TaskRepository &repo) { repo.setSummaryTime(time); });
}

void AppModel::setDefaultReminder(int minutes, bool enabled)
{
    if (minutes < 0 || minutes > 7 * 24 * 60)
        return;
    run([&](TaskRepository &repo) {
        QList<int> values = repo.settings().reminderMinutes;
        if (enabled && !values.contains(minutes))
            values.append(minutes);
        else if (!enabled)
            values.removeAll(minutes);
        repo.setReminderMinutes(values);
    });
}

void AppModel::syncNow()
{
    if (worker)
        worker->poke();
}

void AppModel::dismissAlert()
{
    showAlert(QString());
}

bool AppModel::openLink(const QString &url)
{
    const auto link = PairingInput::parseLink(url);
    if (!link)
        return false;
    emit connectRequested(link->serverUrl.value_or(serverUrl()), link->code.value_or(QString()));
    return true;
}

void AppModel::startSession(const DeviceCredential &paired)
{
    stopSession();
    // From here on the plan is this server's, also after Disconnect.
    environment.preferences->setValue(lastServerKey, paired.serverUrl);
    if (!environment.sync)
        return;
    worker = std::make_unique<SyncWorker>(environment.databasePath, paired);
    connect(worker.get(), &SyncWorker::statusChanged, this, [this](int kind, qint64 at, const QString &reason) {
        status = {SyncStatus::Kind(kind), at, reason};
        emit statusChanged();
    });
    connect(worker.get(), &SyncWorker::databaseChanged, this, &AppModel::reload);
    connect(worker.get(), &SyncWorker::revoked, this, &AppModel::signedOut);
    worker->start();
}

void AppModel::stopSession()
{
    if (!worker)
        return;
    worker->disconnect(this);
    worker->stop();
    worker.reset();
}

void AppModel::signedOut()
{
    if (!credential)
        return;
    stopSession();
    environment.credentials->remove();
    credential.reset();
    status = {SyncStatus::Kind::SignedOut, 0, {}};
    emit statusChanged();
}

void AppModel::showAlert(const QString &text)
{
    if (text == alertText)
        return;
    alertText = text;
    emit alertChanged();
}

} // namespace dayhand
