package dev.helm.planner.auth

/**
 * Connecting to [newServer] would replace the plan of [oldServer] on the phone: its [tasks] go from the phone and
 * its [pending] changes are never sent. With [onlyCopies] that server lacks some of the tasks, so they may be only here.
 */
data class PlanReplace(
    val oldServer: String,
    val newServer: String,
    val tasks: Int,
    val pending: Int,
    val projects: Int = 0,
    val onlyCopies: Boolean = false,
)

/**
 * The plan on a phone belongs to the server it was last paired with, also after Disconnect (the changes made then
 * wait for that server). Its tasks and waiting changes must not reach another server, which is another owner's
 * plan: pairing with one empties the phone first, after the user agreed. A phone that never had a server takes its
 * plan to the first one it pairs with.
 */
object PlanSwitch {
    /** What pairing with [address] would remove, or null when it removes nothing and needs no question. */
    fun check(
        planServer: String?,
        address: String,
        tasks: Int,
        pending: Int,
        projects: Int = 0,
        onlyCopies: Boolean = false,
    ): PlanReplace? {
        val (old, new) = otherServer(planServer, address) ?: return null
        if (tasks == 0 && pending == 0 && projects == 0) return null
        return PlanReplace(old, new, tasks, pending, projects, onlyCopies)
    }

    /** The plan's server and the one at [address] when these are two; also for an empty plan, which needs no question. */
    fun otherServer(planServer: String?, address: String): Pair<String, String>? {
        val old = planServer ?: return null
        val new = PairingInput.normalizeServerUrl(address) ?: return null
        return (old to new).takeUnless { sameServer(old, new) }
    }

    /** Two HTTP actions URLs name one server; the host's case does not matter. */
    fun sameServer(a: String, b: String): Boolean = a.trimEnd('/').equals(b.trimEnd('/'), ignoreCase = true)
}
