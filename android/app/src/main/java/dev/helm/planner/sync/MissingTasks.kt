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
     * [unknown]: server ids of tasks this server does not have.
     */
    data class Check(
        val found: List<RemoteTask> = emptyList(),
        val keep: Set<String> = emptySet(),
        val unknown: Set<String> = emptySet(),
        val plan: Plan = Plan.SAME,
    )

    /** The tasks with a server id that a snapshot lists neither by it nor by a client id ([SnapshotMerger] matches both). */
    fun of(local: List<Task>, remote: List<RemoteTask>): List<Task> {
        val ids = remote.mapTo(HashSet()) { it.id }
        val clientIds = remote.mapNotNullTo(HashSet()) { it.clientId }
        return local.filter { it.serverId != null && it.serverId !in ids && it.serverId !in clientIds && it.clientId !in clientIds }
    }

    /**
     * Every missing task the server answers "not found" for, or whose id it does not take for a task id (an id of
     * another deployment), is gone. One with no answer (offline, a server hiccup) stays until a later snapshot.
     * Without [queries] (the phone was disconnected meanwhile) nobody can answer, so only tasks in the trash go.
     */
    suspend fun check(local: List<Task>, remote: List<RemoteTask>, queries: suspend () -> QueryRunner?): Check {
        val missing = of(local, remote)
        if (missing.isEmpty()) return Check()
        val runner = queries()
        val found = mutableListOf<RemoteTask>()
        val keep = mutableSetOf<String>()
        val unknown = mutableSetOf<String>()
        val ids = remote.mapTo(HashSet()) { it.id }
        var samePlan = local.any { it.serverId in ids && cameFromServer(it) }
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
        // The trash empties itself on the server, so tasks in it say nothing about the plan.
        val atRisk = missing.any { !it.inTrash && (it.serverId in unknown || it.localId in keep) }
        return Check(found, keep, unknown, if (samePlan || !atRisk) Plan.SAME else if (keep.isEmpty()) Plan.UNKNOWN else Plan.UNSURE)
    }

    /** Proof of the same plan, unlike a task the phone only sent: any server takes a new one. */
    private fun cameFromServer(task: Task) = task.serverUpdatedAt != null || task.ref != null
}
