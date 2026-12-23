package dev.helm.planner.sync

import dev.helm.planner.data.local.Task
import dev.helm.planner.data.remote.QueryRunner
import dev.helm.planner.data.remote.RemoteTask
import dev.helm.planner.data.remote.SendResult

/**
 * A known task that both lists of a snapshot miss was purged, or it moved between the trash and the active list while
 * the two lists were read (`app:listAll` and `app:listTrash` are separate queries). `app:getTask` tells them apart.
 * A proposal out of the trash goes too: `app:listAll` leaves proposals out.
 *
 * A server that knows none of the tasks the phone has from a server was replaced, emptied or restored from something
 * else. Its snapshot must not remove them: the owner decides.
 */
object MissingTasks {
    /** Whether the server has the plan on the phone; [UNSURE] when it did not answer about every task. */
    enum class Plan { SAME, UNKNOWN, UNSURE }

    /**
     * [found]: tasks the server still has, to merge with the snapshot. [keep]: local ids of tasks not checked now.
     * [unknown]: server ids of tasks this server does not have. [onlySent]: those of them that no snapshot ever showed,
     * so another server took them.
     */
    data class Check(
        val found: List<RemoteTask> = emptyList(),
        val keep: Set<String> = emptySet(),
        val unknown: Set<String> = emptySet(),
        val onlySent: Set<String> = emptySet(),
        val plan: Plan = Plan.SAME,
    )

    /**
     * The tasks with a server id that a snapshot lists neither by it nor by a client id, which may be the id the task
     * has there ([SnapshotMerger] matches them all).
     */
    fun of(local: List<Task>, remote: List<RemoteTask>): List<Task> {
        val listed = remote.flatMapTo(HashSet()) { listOfNotNull(it.id, it.clientId) }
        return local.filter { it.serverId != null && it.serverId !in listed && it.clientId !in listed }
    }

    /**
     * Every missing task the server answers "not found" for, or whose id it does not take for a task id (an id of
     * another deployment), is gone. One with no answer (offline, a server hiccup) stays until a later snapshot.
     * The trash of a snapshot may be older than its active list, so it is no proof of the plan: when active tasks are
     * missing and no listed active one proves it, the server is asked about the tasks in the trash too.
     * The active list may be the older one as well: before a task goes, the server has to confirm a listed active task.
     * If it does not, the lists prove nothing and it is asked about every task.
     * Without [queries] (the phone was disconnected meanwhile) nobody can answer, so tasks go only when all on the phone
     * are in the trash.
     */
    suspend fun check(local: List<Task>, remote: List<RemoteTask>, queries: suspend () -> QueryRunner?): Check {
        val active = remote.filter { it.deletedAt == null }
        val ids = active.mapTo(HashSet()) { it.id }
        var samePlan = local.any { it.serverId in ids && cameFromServer(it) }
        val unlisted = of(local, remote)
        if (unlisted.isEmpty()) return Check()
        val missing = if (samePlan || unlisted.all { it.inTrash }) unlisted else of(local, active)
        val runner = queries()
        val found = mutableListOf<RemoteTask>()
        val keep = mutableSetOf<String>()
        val unknown = mutableSetOf<String>()
        for (task in missing) {
            val id = requireNotNull(task.serverId)
            val answer = runner?.lookUp(id)
                ?: if (task.inTrash) TaskLookup.Unknown else TaskLookup.NoAnswer(SendResult.Failed("no server"))
            when (answer) {
                is TaskLookup.Found -> {
                    if (cameFromServer(task)) samePlan = true
                    if (!answer.proposal || answer.task.deletedAt != null) found += answer.task
                }
                TaskLookup.Unknown -> unknown += id
                is TaskLookup.NoAnswer -> keep += task.localId
            }
        }
        val listed = active.firstOrNull()?.id
        if (unknown.isNotEmpty() && listed != null && runner?.lookUp(listed) !is TaskLookup.Found) return check(local, emptyList(), queries)
        // The trash empties itself on the server, so tasks in it say nothing about the plan.
        val atRisk = missing.any { !it.inTrash && (it.serverId in unknown || it.localId in keep) }
        val onlySent = missing.filter { it.serverId in unknown && !cameFromServer(it) }.mapNotNullTo(HashSet()) { it.serverId }
        return Check(found, keep, unknown, onlySent, if (samePlan || !atRisk) Plan.SAME else if (keep.isEmpty()) Plan.UNKNOWN else Plan.UNSURE)
    }

    /** Proof of the same plan, unlike a task the phone only sent: any server takes a new one. */
    private fun cameFromServer(task: Task) = task.serverUpdatedAt != null || task.ref != null
}
