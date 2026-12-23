#pragma once

#include <QString>

#include <optional>

namespace dayhand {

/// Connecting to [newServer] would replace the plan of [oldServer] on this computer.
struct PlanReplace {
    QString oldServer;
    QString newServer;

    bool operator==(const PlanReplace &) const = default;
};

/**
 * The plan on a computer belongs to the server it was last connected to, also after Disconnect (the changes made then
 * wait for that server). Its tasks and waiting changes must not reach another server, which has another plan:
 * connecting to one clears them first, after the user agreed. A computer that never had a server takes its plan to
 * the first one it connects to. The same rule as the Android app's `PlanSwitch`.
 */
namespace PlanSwitch {

/// The plan's server and the one at [address] when they are two servers, whatever the plan holds.
std::optional<PlanReplace> otherServer(const QString &planServer, const QString &address);

/// What connecting to [address] would replace, or nothing when it replaces nothing and needs no question.
std::optional<PlanReplace> check(const QString &planServer, const QString &address, qint64 tasks, qint64 pending);

} // namespace PlanSwitch
} // namespace dayhand
