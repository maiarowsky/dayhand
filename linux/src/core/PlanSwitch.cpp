#include "PlanSwitch.h"

#include "PairingInput.h"

namespace dayhand::PlanSwitch {

std::optional<PlanReplace> otherServer(const QString &planServer, const QString &address)
{
    const auto newServer = PairingInput::normalizeServerUrl(address);
    if (planServer.isEmpty() || !newServer)
        return std::nullopt;
    // Two HTTP actions URLs name one server; the host's case does not matter.
    if (planServer.compare(*newServer, Qt::CaseInsensitive) == 0)
        return std::nullopt;
    return PlanReplace{planServer, *newServer};
}

std::optional<PlanReplace> check(const QString &planServer, const QString &address, qint64 tasks, qint64 pending)
{
    return tasks == 0 && pending == 0 ? std::nullopt : otherServer(planServer, address);
}

} // namespace dayhand::PlanSwitch
