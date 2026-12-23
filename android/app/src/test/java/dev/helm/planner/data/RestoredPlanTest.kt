package dev.helm.planner.data

import android.app.Application
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import dev.helm.planner.backup.BackupRead
import dev.helm.planner.backup.BackupSettings
import dev.helm.planner.backup.PlanBackup
import dev.helm.planner.data.local.HelmDatabase
import dev.helm.planner.data.local.TaskStatus
import dev.helm.planner.sync.OutboxProcessor
import dev.helm.planner.sync.RoomOutboxStore
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** A backup restored on this phone only, and then the phone meets the server the backup came from. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class RestoredPlanTest {
    private val db = Room.inMemoryDatabaseBuilder(ApplicationProvider.getApplicationContext(), HelmDatabase::class.java).build()
    private val server = FakeBackend()
    private var ids = 0
    private val repository = TaskRepository(db, clock = { 600_000 }, newId = { "local-${++ids}" }, taskQueries = { server.remote })
    @After fun close() = db.close()

    private suspend fun send() = OutboxProcessor(RoomOutboxStore(db), server.remote).drain()
    private suspend fun receive() = repository.applySnapshot(server.snapshot())
    private suspend fun titles() = db.tasks().all().map { it.title }.sorted()

    private suspend fun backUp(): String {
        val plan = repository.backupSnapshot()
        return PlanBackup.write(plan.tasks, BackupSettings("Europe/Warsaw", "08:00", listOf(0)), at = 1, projects = plan.projects)
    }

    /** The phone emptied, and the file restored without a server. */
    private suspend fun wipeAndRestore(file: String) {
        repository.clearAll()
        val read = PlanBackup.read(file, newId = { "item-${++ids}" }) as BackupRead.Plan
        repository.restore(read.tasks, read.projects)
    }

    private suspend fun backUpWipeAndRestore() = wipeAndRestore(backUp())

    @Test fun aTaskMadeOnThePhoneIsNotDoubled() = runBlocking {
        repository.add("Buy milk", null, null, null)
        send()
        receive()
        backUpWipeAndRestore()
        send()
        receive()
        assertEquals(listOf("Buy milk"), server.titles)
        assertEquals(listOf("Buy milk"), titles())
    }

    @Test fun aTaskMadeByAnAgentIsNotDoubled() = runBlocking {
        server.make("Review the draft")
        receive()
        backUpWipeAndRestore()
        send()
        receive()
        assertEquals(listOf("Review the draft"), server.titles)
        assertEquals(listOf("Review the draft"), titles())
    }

    @Test fun aSnapshotThatComesBeforeTheRestoredTasksAreSentDoesNotDoubleThem() = runBlocking {
        repository.add("Buy milk", null, null, null)
        send()
        server.make("Review the draft")
        receive()
        backUpWipeAndRestore()
        receive()
        assertEquals(listOf("Buy milk", "Review the draft"), titles())
        send()
        receive()
        assertEquals(listOf("Buy milk", "Review the draft"), server.titles)
        assertEquals(listOf("Buy milk", "Review the draft"), titles())
    }

    @Test fun anOldBackupDoesNotUndoWhatHappenedOnTheServerSince() = runBlocking {
        val id = server.make("Water the plants")
        server.change(id, "status" to JsonPrimitive("done"), "completedAt" to JsonPrimitive(5))
        receive()
        backUpWipeAndRestore()
        server.change(id, "status" to JsonPrimitive("todo"), "completedAt" to JsonNull)
        send()
        assertEquals(JsonPrimitive("todo"), server.task("Water the plants")["status"])
        assertEquals("the phone shows the server's copy at once", TaskStatus.TODO, db.tasks().all().single().status)
    }

    @Test fun aNewerVersionOnTheServerWinsOverABackupMadeBeforeTheTaskWasSent() = runBlocking {
        repository.add("Buy milk", null, null, null)
        val file = backUp()
        send()
        server.change(server.idOf("Buy milk"), "title" to JsonPrimitive("Buy oat milk"))
        wipeAndRestore(file)
        receive()
        send()
        receive()
        assertEquals(listOf("Buy oat milk"), server.titles)
        assertEquals(listOf("Buy oat milk"), titles())
    }

    @Test fun aChangeMadeAfterTheRestoreIsKept() = runBlocking {
        server.make("Review the draft")
        receive()
        backUpWipeAndRestore()
        repository.rename(db.tasks().all().single().localId, "Review the final draft")
        send()
        receive()
        assertEquals(listOf("Review the final draft"), server.titles)
        assertEquals(listOf("Review the final draft"), titles())
    }

    @Test fun aRestoredTaskTheServerNoLongerHasIsAddedAgain() = runBlocking {
        val id = server.make("Review the draft")
        receive()
        backUpWipeAndRestore()
        server.purge(id)
        send()
        receive()
        assertEquals(listOf("Review the draft"), server.titles)
        assertEquals(listOf("Review the draft"), titles())
    }
}
