package dev.helm.planner.sync

import androidx.room.withTransaction
import dev.helm.planner.data.local.HelmDatabase
import dev.helm.planner.data.local.Mutations
import dev.helm.planner.data.local.OutboxOp
import dev.helm.planner.data.local.TaskStatus
import dev.helm.planner.data.remote.RemoteTask
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject

/**
 * Rewrites a queued change without a refused assignment and the proof valid only in that project. An update keeps the
 * server's previous project rather than clearing it, and one left with nothing to change is removed.
 */
suspend fun HelmDatabase.dropAssignment(op: OutboxOp, args: JsonObject) {
    val kept = JsonObject(args - OutboxProcessor.REPEAT_PROOF_KEYS - "projectId")
    if (op.mutation == Mutations.UPDATE && (kept.keys - "clientId").isEmpty()) outbox().delete(op.seq)
    else outbox().upsert(op.copy(argsJson = kept.toString()))
}

/** What remains of a queued `setNow` once a later one has moved "now" on: its task is in progress. */
fun OutboxOp.withoutNow(): OutboxOp {
    val status = "status" to JsonPrimitive(TaskStatus.DOING.wire)
    return copy(mutation = Mutations.SET_STATUS, argsJson = JsonObject(Json.parseToJsonElement(argsJson).jsonObject + status).toString())
}

class RoomOutboxStore(private val db: HelmDatabase) : OutboxStore {
    override suspend fun next(skip: Set<Long>): OutboxOp? = db.outbox().next(skip)
    override suspend fun serverIdOf(taskLocalId: String): String? = db.tasks().byLocalId(taskLocalId)?.serverId

    override suspend fun acknowledge(op: OutboxOp, value: JsonElement) = db.withTransaction {
        db.outbox().delete(op.seq)
        val localId = op.taskLocalId
        val serverId = ((value as? JsonObject)?.get("id") as? JsonPrimitive)?.content
        if (op.mutation == Mutations.ADD && localId != null && serverId != null) db.tasks().setServerId(localId, serverId)
        // The answer may be a task the server had all along (add) or hide a claim (release, complete): read it again.
        if (op.mutation in setOf(Mutations.ADD, Mutations.RELEASE, Mutations.COMPLETE) && localId != null) {
            db.tasks().byLocalId(localId)?.let { db.tasks().upsert(listOf(it.copy(serverUpdatedAt = null))) }
        }
        if (op.mutation == Mutations.SET_NOW) dropEarlierNow(op)
    }

    /** A stuck "now" sent after this newer one would take the flag back: of it only the status is still sent. */
    private suspend fun dropEarlierNow(op: OutboxOp) = db.outbox().all()
        .filter { it.mutation == Mutations.SET_NOW && it.seq < op.seq }
        .forEach { earlier ->
            if (earlier.taskLocalId == null) db.outbox().delete(earlier.seq) else db.outbox().upsert(earlier.withoutNow())
        }

    /** What was queued with the new task (done, archived) goes too; changes made to it since are kept and sent. */
    override suspend fun adopt(op: OutboxOp, task: RemoteTask) = db.withTransaction {
        val queued = db.outbox().all().filter { it.taskLocalId == op.taskLocalId }
        val (withTask, later) = queued.partition { OutboxProcessor.FORMER_ID in Json.parseToJsonElement(it.argsJson).jsonObject }
        withTask.forEach { db.outbox().delete(it.seq) }
        val row = op.taskLocalId?.let { db.tasks().byLocalId(it) } ?: return@withTransaction
        val known = row.copy(serverId = task.id, serverUpdatedAt = null)
        val merged = SnapshotMerger.merge(listOf(known), later, listOf(task), nowMs = row.updatedAt).upserts
        // Only a snapshot shows that the server has the plan, so nothing here may count as proof of it ([MissingTasks]).
        db.tasks().upsert(merged.map { it.copy(serverUpdatedAt = null, ref = null) })
    }

    override suspend fun clearProjectAssignment(op: OutboxOp) = db.withTransaction {
        val localId = op.taskLocalId ?: return@withTransaction
        val refused = Json.parseToJsonElement(op.argsJson).jsonObject["projectId"]
        val waiting = db.outbox().all().map { it to Json.parseToJsonElement(it.argsJson).jsonObject }
        var affected = setOf(localId)
        do {
            val previous = affected
            affected = affected + waiting.filter { (_, args) ->
                args["projectId"] == refused && (args["repeatParentLocalId"] as? JsonPrimitive)?.content in previous
            }.mapNotNull { it.first.taskLocalId }
        } while (affected != previous)
        db.tasks().upsert(db.tasks().all().filter { it.localId in affected && JsonPrimitive(it.projectId) == refused }
            .map { it.copy(projectId = null, serverUpdatedAt = null) })
        waiting.filter { (change, args) -> change.taskLocalId in affected && args["projectId"] == refused }.forEach { (change, args) ->
            db.dropAssignment(change, args)
        }
    }

    /** The phone may have been emptied for another server before this one refused: the change must not come back then. */
    override suspend fun dropRepeatProof(op: OutboxOp) = db.outbox().update(op.copy(
        argsJson = JsonObject(Json.parseToJsonElement(op.argsJson).jsonObject - OutboxProcessor.REPEAT_PROOF_KEYS).toString()))

    override suspend fun reject(op: OutboxOp, reason: String) = db.withTransaction {
        db.outbox().delete(op.seq)
        val row = op.taskLocalId?.let { db.tasks().byLocalId(it) }
        if (row != null) db.tasks().upsert(listOf(row.copy(serverUpdatedAt = null)))
    }

    override suspend fun recordFailure(op: OutboxOp, reason: String, attempts: Int) =
        db.outbox().recordFailure(op.seq, attempts, reason)
}
