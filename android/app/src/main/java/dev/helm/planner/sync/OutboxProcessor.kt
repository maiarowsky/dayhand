package dev.helm.planner.sync

import dev.helm.planner.data.local.Mutations
import dev.helm.planner.data.local.OutboxOp
import dev.helm.planner.data.remote.MutationSender
import dev.helm.planner.data.remote.QueryRunner
import dev.helm.planner.data.remote.RemoteJson
import dev.helm.planner.data.remote.RemoteTask
import dev.helm.planner.data.remote.SendResult
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** Durable append-only queue of task changes. Project management never enters it. */
interface OutboxStore {
    /** The change to send next, leaving out [skip]; the order is in [dev.helm.planner.data.local.OutboxDao.next]. */
    suspend fun next(skip: Set<Long> = emptySet()): OutboxOp?
    suspend fun serverIdOf(taskLocalId: String): String?
    suspend fun acknowledge(op: OutboxOp, value: JsonElement)
    /** The server already has [task], which the new task of [op] is a copy of: they become one, as the server has it. */
    suspend fun adopt(op: OutboxOp, task: RemoteTask) {}
    /** Drops a change the server refused for good; the task stays and takes the server's copy again. */
    suspend fun reject(op: OutboxOp, reason: String)
    /** Keep the task and queued edits, removing only the refused assignment and its dependent proof. */
    suspend fun clearProjectAssignment(op: OutboxOp) {}
    /** Keep a local occurrence whose proof the server refused, sending it as an ordinary task. */
    suspend fun dropRepeatProof(op: OutboxOp)
    /** Keeps a change that did not get through, as one tried [attempts] times. */
    suspend fun recordFailure(op: OutboxOp, reason: String, attempts: Int)
}

/** [ONLY_STUCK]: nothing is left but changes the server keeps failing to take, and later ones of the same tasks. */
enum class DrainResult { DONE, ONLY_STUCK, MORE_LEFT, RETRY_LATER, UNAUTHORIZED }

/**
 * One ordered drain, shared by the worker and online commands. Lost replies are safe by clientId.
 *
 * A change that fails ends the run, so nothing overtakes it over a hiccup. After [OutboxOp.STUCK_AFTER] tries it is
 * stuck, and a refused one that is kept is stuck at once: the run goes on with the other tasks and tries each stuck
 * change once at the end, until [MAX_FAILURES] of them fail again.
 */
class OutboxProcessor(
    private val store: OutboxStore,
    private val sender: MutationSender,
    private val maxOpsPerRun: Int = MAX_OPS_PER_RUN,
    private val queries: QueryRunner? = sender as? QueryRunner,
) {
    suspend fun drain(): DrainResult = drainLock.withLock { drainInOrder() }

    private suspend fun drainInOrder(): DrainResult {
        val stuck = mutableSetOf<Long>() // had their turn in this run
        var failures = 0
        fun finished() = if (stuck.isEmpty()) DrainResult.DONE else DrainResult.ONLY_STUCK

        /** Keeps a change that did not go through; returns the result the run ends with, or null when it goes on. */
        suspend fun keep(op: OutboxOp, reason: String, refused: Boolean = false): DrainResult? {
            val attempts = if (refused) maxOf(op.attempts + 1, OutboxOp.STUCK_AFTER) else op.attempts + 1
            store.recordFailure(op, reason, attempts)
            if (attempts < OutboxOp.STUCK_AFTER) return DrainResult.RETRY_LATER
            stuck += op.seq
            // Stuck changes come last, so when one of them fails again every other change has had its turn.
            return if (op.attempts >= OutboxOp.STUCK_AFTER && ++failures >= MAX_FAILURES) DrainResult.ONLY_STUCK else null
        }
        repeat(maxOpsPerRun) {
            val op = store.next(stuck) ?: return finished()
            val args = argsFor(op)
            if (args == null) {
                store.reject(op, "task never reached the server")
                return@repeat
            }
            val copyOf = args[FORMER_ID]?.takeIf { op.mutation == Mutations.ADD }
                ?.let { queries?.lookUp(it.jsonPrimitive.content) }
            if (copyOf is TaskLookup.Found) {
                store.adopt(op, copyOf.task)
                return@repeat
            }
            when (val result = (copyOf as? TaskLookup.NoAnswer)?.result ?: sender.send(op.mutation, JsonObject(args - FORMER_ID))) {
                is SendResult.Applied -> store.acknowledge(op, result.value)
                is SendResult.Rejected -> {
                    // Asked first: a server without the task refuses every change to it, whatever its project.
                    val unknown = taskUnknown(args, result)
                    when (if (unknown) false else assignmentRefused(op, args, result)) {
                        true -> store.clearProjectAssignment(op) // Retry the same seq, not a new/reordered task.
                        null -> keep(op, "project assignment lookup unavailable")?.let { return it }
                        false -> when {
                            "repeatedFrom" in args -> store.dropRepeatProof(op)
                            // A new task is nowhere but on the phone, and a server without the task may be the wrong
                            // one, so not even a refusal drops these. A snapshot tells whether the task was purged.
                            op.mutation == Mutations.ADD || unknown ->
                                keep(op, result.message, refused = true)?.let { return it }
                            else -> store.reject(op, result.message)
                        }
                    }
                }
                SendResult.Unauthorized -> {
                    // Says nothing about the change, so it does not count as one of its tries.
                    store.recordFailure(op, "unauthorized", op.attempts)
                    return DrainResult.UNAUTHORIZED
                }
                is SendResult.Failed -> keep(op, result.message)?.let { return it }
            }
        }
        return if (store.next(stuck) == null) finished() else DrainResult.MORE_LEFT
    }

    /**
     * Only a confirmed deleted/archived target permits stripping an assignment, never an unrelated validation error.
     * Null when the server did not say which it was.
     */
    private suspend fun assignmentRefused(op: OutboxOp, args: JsonObject, result: SendResult.Rejected): Boolean? {
        if (op.mutation !in setOf(Mutations.ADD, Mutations.UPDATE) || result.code !in setOf("invalid_argument", "not_found")) return false
        val id = (args["projectId"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return false
        return when (val projects = queries?.query(RemoteJson.QUERY_PROJECTS, JsonObject(emptyMap()))) {
            is SendResult.Applied -> RemoteJson.projects(projects.value).firstOrNull { it.serverId == id }?.archived != false
            else -> null
        }
    }

    /** Whether the refusal is about the task, which this server does not have, and not about the change itself. */
    private suspend fun taskUnknown(args: JsonObject, result: SendResult.Rejected): Boolean {
        val id = (args["taskId"] as? JsonPrimitive)?.takeIf { it.isString }?.content
        if (id == null || queries == null || result.code !in UNKNOWN_TASK) return false
        return queries.lookUp(id) !is TaskLookup.Found
    }

    private suspend fun argsFor(op: OutboxOp): JsonObject? {
        var args = Json.parseToJsonElement(op.argsJson).jsonObject
        val parent = (args["repeatParentLocalId"] as? JsonPrimitive)?.content
        if (parent != null) {
            val parentId = store.serverIdOf(parent)
            val completedBy = args["repeatCompletedBy"]
            val completedOn = args["repeatCompletedOn"]
            args = JsonObject(args - REPEAT_PROOF_KEYS)
            if (parentId != null && completedBy != null && completedOn != null) args = JsonObject(args + ("repeatedFrom" to buildJsonObject {
                put("taskId", JsonPrimitive(parentId))
                put("completedBy", completedBy)
                put("completedOn", completedOn)
            }))
        }
        val localId = op.taskLocalId
        if (localId == null || op.mutation == Mutations.ADD) return args
        val serverId = store.serverIdOf(localId) ?: return null
        return JsonObject(args + ("taskId" to JsonPrimitive(serverId)))
    }

    companion object {
        const val MAX_OPS_PER_RUN = 200
        const val MAX_FAILURES = 3

        /**
         * Kept on the phone, never sent: the id a new task had on the server it came from (restored from a backup, or
         * sent again after [dev.helm.planner.data.PlanQuestion]). It is added only when the server has no such task.
         */
        internal const val FORMER_ID = "formerId"
        internal val REPEAT_PROOF_KEYS = setOf("repeatParentLocalId", "repeatCompletedBy", "repeatCompletedOn", "repeatedFrom")
        private val drainLock = Mutex()
    }
}
