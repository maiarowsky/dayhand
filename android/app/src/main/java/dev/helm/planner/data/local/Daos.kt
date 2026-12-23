package dev.helm.planner.data.local

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.Query
import androidx.room.Transaction
import androidx.room.Update
import androidx.room.Upsert
import kotlinx.coroutines.flow.Flow

@Dao
interface TaskDao {
    @Query("SELECT * FROM tasks")
    fun observeAll(): Flow<List<Task>>

    @Query("SELECT * FROM tasks WHERE localId = :localId")
    fun observe(localId: String): Flow<Task?>

    @Query("SELECT * FROM tasks")
    suspend fun all(): List<Task>

    @Query("SELECT * FROM tasks WHERE localId = :localId")
    suspend fun byLocalId(localId: String): Task?

    @Query("SELECT * FROM tasks WHERE isNow = 1")
    suspend fun nowTasks(): List<Task>

    @Upsert
    suspend fun upsert(tasks: List<Task>)

    @Query("DELETE FROM tasks WHERE localId IN (:localIds)")
    suspend fun delete(localIds: List<String>)

    @Query("UPDATE tasks SET serverId = :serverId WHERE localId = :localId")
    suspend fun setServerId(localId: String, serverId: String)

    @Query("SELECT COUNT(*) FROM tasks WHERE localId LIKE :pattern")
    fun observeSampleCount(pattern: String): Flow<Int>

    @Query("DELETE FROM tasks WHERE localId LIKE :pattern")
    suspend fun deleteLike(pattern: String)

    @Query("DELETE FROM tasks")
    suspend fun deleteAll()
}

@Dao
interface ProjectDao {
    @Query("SELECT * FROM projects ORDER BY position, createdAt")
    fun observeAll(): Flow<List<Project>>

    @Query("SELECT * FROM projects ORDER BY position, createdAt")
    suspend fun all(): List<Project>

    @Query("SELECT * FROM projects WHERE localId = :localId")
    suspend fun byLocalId(localId: String): Project?

    @Upsert
    suspend fun upsert(projects: List<Project>)

    @Query("DELETE FROM projects WHERE localId IN (:ids)")
    suspend fun delete(ids: List<String>)

    @Query("DELETE FROM projects WHERE localId LIKE :pattern")
    suspend fun deleteLike(pattern: String)

    @Query("DELETE FROM projects")
    suspend fun deleteAll()
}

@Dao
interface OutboxDao {
    @Insert
    suspend fun insert(op: OutboxOp): Long

    @Upsert
    suspend fun upsert(op: OutboxOp)

    /** Unlike [upsert], leaves out a change that is no longer queued. */
    @Update
    suspend fun update(op: OutboxOp)

    /**
     * The change to send next, leaving out [skip]: the oldest one, and stuck ones after all others, the least tried
     * first. A change waits for every earlier one of its task, or of its kind when it belongs to no task (settings).
     */
    @Query(
        """
        SELECT * FROM outbox AS op
        WHERE seq NOT IN (:skip) AND NOT EXISTS (
            SELECT 1 FROM outbox AS earlier
            WHERE earlier.taskLocalId IS op.taskLocalId AND earlier.seq < op.seq
                AND (op.taskLocalId IS NOT NULL OR earlier.mutation = op.mutation)
        )
        ORDER BY CASE WHEN attempts < ${OutboxOp.STUCK_AFTER} THEN 0 ELSE attempts END, seq
        LIMIT 1
        """,
    )
    suspend fun next(skip: Set<Long>): OutboxOp?

    @Query("SELECT * FROM outbox ORDER BY seq")
    suspend fun all(): List<OutboxOp>

    @Query("SELECT COUNT(*) FROM outbox")
    fun observeCount(): Flow<Int>

    @Query("SELECT COUNT(*) FROM outbox WHERE taskLocalId = :taskLocalId")
    fun observeCountFor(taskLocalId: String): Flow<Int>

    @Query("SELECT EXISTS(SELECT 1 FROM outbox WHERE attempts >= ${OutboxOp.STUCK_AFTER})")
    fun observeStuck(): Flow<Boolean>

    @Query("SELECT COUNT(*) FROM outbox")
    suspend fun count(): Int

    /** Number of the last change ever queued, also one that was sent since; null before the first. */
    @Query("SELECT seq FROM sqlite_sequence WHERE name = 'outbox'")
    suspend fun lastSeq(): Long?

    @Query("SELECT COUNT(*) FROM outbox WHERE mutation = :mutation")
    suspend fun countFor(mutation: String): Int

    @Query("DELETE FROM outbox WHERE seq = :seq")
    suspend fun delete(seq: Long)

    @Query("DELETE FROM outbox WHERE taskLocalId = :taskLocalId")
    suspend fun deleteForTask(taskLocalId: String)

    @Query("DELETE FROM outbox WHERE taskLocalId LIKE :pattern")
    suspend fun deleteForTasksLike(pattern: String)

    @Query("DELETE FROM outbox")
    suspend fun deleteAll()

    @Query("UPDATE outbox SET attempts = :attempts, lastError = :error WHERE seq = :seq")
    suspend fun recordFailure(seq: Long, attempts: Int, error: String)
}

@Dao
interface TaskEventDao {
    @Query("SELECT * FROM task_events WHERE taskServerId = :taskServerId ORDER BY at DESC, id DESC")
    fun observe(taskServerId: String): Flow<List<TaskEvent>>

    @Query("DELETE FROM task_events WHERE taskServerId = :taskServerId")
    suspend fun deleteFor(taskServerId: String)

    @Insert
    suspend fun insert(events: List<TaskEvent>)

    /** The server's history is the whole truth: the cached copy is replaced, never merged. */
    @Transaction
    suspend fun replace(taskServerId: String, events: List<TaskEvent>) {
        deleteFor(taskServerId)
        insert(events)
    }

    @Query("DELETE FROM task_events")
    suspend fun deleteAll()

    /** History of tasks that no longer exist on the phone. */
    @Query("DELETE FROM task_events WHERE taskServerId NOT IN (SELECT serverId FROM tasks WHERE serverId IS NOT NULL)")
    suspend fun deleteOrphans()
}
