package dev.helm.planner.sync

import dev.helm.planner.data.remote.QueryRunner
import dev.helm.planner.data.remote.RemoteJson
import dev.helm.planner.data.remote.RemoteTask
import dev.helm.planner.data.remote.SendResult
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.put

/** What the server says about one task id (`app:getTask`). */
sealed interface TaskLookup {
    data class Found(val task: RemoteTask, val proposal: Boolean) : TaskLookup

    /** No such task, or not a task id there (an id of another deployment). */
    data object Unknown : TaskLookup

    /** The server did not say (offline, a server problem, signed out); [result] is what came instead. */
    data class NoAnswer(val result: SendResult) : TaskLookup
}

/** The codes a function refuses an id with when it has no such task. */
internal val UNKNOWN_TASK = setOf("not_found", "invalid_argument")

suspend fun QueryRunner.lookUp(serverId: String): TaskLookup =
    when (val result = query(RemoteJson.QUERY_TASK, buildJsonObject { put("taskId", serverId) })) {
        is SendResult.Applied -> {
            val json = (result.value as? JsonObject)?.get("task") as? JsonObject
            val task = json?.let(RemoteJson::task)
            if (task?.id == serverId) {
                TaskLookup.Found(task, proposal = (json["proposedAt"] as? JsonPrimitive)?.doubleOrNull != null)
            } else {
                TaskLookup.NoAnswer(SendResult.Failed("unexpected answer"))
            }
        }
        is SendResult.Rejected -> if (result.code in UNKNOWN_TASK) TaskLookup.Unknown else TaskLookup.NoAnswer(result)
        SendResult.Unauthorized, is SendResult.Failed -> TaskLookup.NoAnswer(result)
    }
