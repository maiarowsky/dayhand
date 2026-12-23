package dev.helm.planner.data.local

import androidx.room.Entity
import androidx.room.Index
import androidx.room.PrimaryKey

/**
 * One local change waiting for the server. Rows are sent in [seq] order and deleted only after
 * the server answered, so they survive the app being killed and the phone rebooting. A [stuck]
 * change lets the other tasks' changes go first; no change overtakes an earlier one of its own task.
 *
 * [argsJson] holds the mutation arguments without `taskId`: the task is named by [taskLocalId]
 * and its server id is filled in at send time, because a task created offline has none yet.
 * [clientId] is also inside [argsJson]; the backend applies an operation with a known
 * `clientId` only once, so resending after a lost answer is safe.
 */
@Entity(
    tableName = "outbox",
    indices = [Index(value = ["opId"], unique = true), Index(value = ["taskLocalId"])],
)
data class OutboxOp(
    @PrimaryKey(autoGenerate = true) val seq: Long = 0,
    val opId: String,
    /** Convex function name, e.g. `app:add`. */
    val mutation: String,
    val argsJson: String,
    val taskLocalId: String?,
    val clientId: String,
    val createdAt: Long,
    val attempts: Int = 0,
    val lastError: String? = null,
) {
    companion object {
        /** After so many failed tries a change is stuck: it is still tried, but no longer holds up the other tasks' changes. */
        const val STUCK_AFTER = 3
    }
}

/** Mutations of the app layer (`backend/convex/app.ts`) that the outbox sends. */
object Mutations {
    const val ADD = "app:add"
    const val COMPLETE = "app:complete"
    const val SET_STATUS = "app:setStatus"
    const val RESCHEDULE = "app:reschedule"
    const val ARCHIVE = "app:archive"
    const val SET_NOW = "app:setNow"
    const val UPDATE = "app:update"
    const val SOFT_DELETE = "app:softDelete"
    const val RESTORE = "app:restore"
    /** The owner takes a task over from an agent: its claim ends at once. */
    const val RELEASE = "app:release"
    const val UPDATE_SETTINGS = "app:updateSettings"
}
