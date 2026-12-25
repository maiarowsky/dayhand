package dev.helm.planner.data

import android.app.Application
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import dev.helm.planner.data.local.HelmDatabase
import dev.helm.planner.data.local.Mutations
import dev.helm.planner.data.local.TaskStatus
import dev.helm.planner.data.remote.RemoteJson
import dev.helm.planner.sync.OutboxProcessor
import dev.helm.planner.sync.RoomOutboxStore
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * A server rolled back to an older backup must not remove tasks added after that backup, while truly trashed and
 * purged tasks must never come back; edits queued around a failed "Send to the server" must survive when the first
 * server returns.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class ServerRollbackTest {
    private val db = Room.inMemoryDatabaseBuilder(ApplicationProvider.getApplicationContext(), HelmDatabase::class.java).build()
    private var server = FakeBackend()
    private var now = 600_000L
    private var ids = 0
    private val repository = TaskRepository(
        db,
        clock = { now },
        newId = { "local-${++ids}" },
        projectRemote = { server.remote },
        taskQueries = { server.remote },
    )
    @After fun close() = db.close()

    private suspend fun send() = OutboxProcessor(RoomOutboxStore(db), server.remote).drain()
    private suspend fun receive() = repository.applySnapshot(server.snapshot())
    private suspend fun sync() {
        send()
        receive()
    }

    private suspend fun titles() = db.tasks().all().map { it.title }.sorted()
    private suspend fun idOf(title: String) = db.tasks().all().single { it.title == title }.localId

    @Test fun aTaskAddedAfterTheBackupSurvivesARollbackAndReturnsToTheServer() = runBlocking {
        server.make("Before backup")
        val added = server.make("After backup")
        receive()
        assertEquals(listOf("After backup", "Before backup"), titles())

        now += 60 * 60 * 1000L
        server.purge(added)
        repeat(2) { sync() }

        assertEquals(listOf("After backup", "Before backup"), titles())
        assertEquals(listOf("After backup", "Before backup"), server.titles.sorted())
        assertTrue(db.outbox().all().isEmpty())
        assertNull(repository.planQuestion.value)
    }

    @Test fun aPendingEditToATaskMissingAfterRollbackSurvivesAndReachesTheServer() = runBlocking {
        server.make("Before backup")
        val added = server.make("After backup")
        receive()

        repository.rename(idOf("After backup"), "After backup, edited offline")
        now += 60 * 60 * 1000L
        server.purge(added)
        repeat(2) { sync() }

        assertEquals(listOf("After backup, edited offline", "Before backup"), titles())
        assertEquals(listOf("After backup, edited offline", "Before backup"), server.titles.sorted())
        assertTrue(db.outbox().all().isEmpty())
    }

    @Test fun aTaskTrashedAndThenPurgedDoesNotComeBack() = runBlocking {
        server.make("Kept")
        val trashed = server.make("Deleted on purpose", buildJsonObject { put("deletedAt", 5) })
        receive()
        assertTrue(db.tasks().byLocalId(trashed)!!.inTrash)

        now += 31L * DAY_MS
        server.purge(trashed)
        repeat(2) { sync() }

        assertEquals(listOf("Kept"), titles())
        assertEquals(listOf("Kept"), server.titles.sorted())
        assertNull(repository.planQuestion.value)
    }

    @Test fun aTaskPurgedWhileThePhoneWasOfflineMoreThan30DaysDoesNotComeBack() = runBlocking {
        server.make("Kept")
        val gone = server.make("Trashed and purged while away")
        receive()

        now += 31L * DAY_MS
        server.purge(gone)
        repeat(2) { sync() }

        assertEquals(listOf("Kept"), titles())
        assertEquals(listOf("Kept"), server.titles.sorted())
        assertNull(repository.planQuestion.value)
    }

    @Test fun aPurgedTaskStaysGoneWhenTheServerFirstDidNotSayWhetherItHasIt() = runBlocking {
        server.make("Kept")
        val gone = server.make("Trashed and purged while away")
        receive()

        now += 40L * DAY_MS
        server.purge(gone)
        server.trouble = { path, args ->
            FakeBackend.SERVER_ERROR.takeIf { path == RemoteJson.QUERY_TASK && args["taskId"] == JsonPrimitive(gone) }
        }
        receive()
        assertEquals(listOf("Kept", "Trashed and purged while away"), titles())

        server.trouble = { _, _ -> null }
        repeat(2) { sync() }
        assertEquals(listOf("Kept"), titles())
        assertEquals(listOf("Kept"), server.titles)
    }

    @Test fun tasksHeldForMoreThan30DaysStayWhenTheServerKnowsOneOfThemAgain() = runBlocking {
        val first = server
        first.make("First")
        val second = first.make("Second")
        receive()

        // Another server answers at the same address, and the owner decides later.
        server = FakeBackend("b")
        receive()
        repository.rename(idOf("Second"), "Second, edited")
        now += 31L * DAY_MS
        receive()
        assertEquals(2, repository.planQuestion.value?.count)

        first.purge(second)
        server = first
        repeat(2) { sync() }

        assertNull(repository.planQuestion.value)
        assertEquals(listOf("First", "Second, edited"), titles())
        assertEquals(listOf("First", "Second, edited"), first.titles.sorted())
        assertTrue(db.outbox().all().isEmpty())
    }

    @Test fun tasksStayWhenTheAppWasClosedForMoreThan30DaysWithTheQuestionOpen() = runBlocking {
        val first = server
        first.make("First")
        val second = first.make("Second")
        receive()

        // Another server answers at the same address; the owner decides later and closes the app.
        server = FakeBackend("b")
        receive()
        assertEquals(2, repository.planQuestion.value?.count)
        repository.rename(idOf("Second"), "Second, edited")
        repository.dropPlanQuestion()
        now += 31L * DAY_MS

        first.purge(second)
        server = first
        receive()
        assertEquals(listOf("First", "Second, edited"), titles())
        assertEquals(listOf(Mutations.ADD, Mutations.UPDATE), db.outbox().all().map { it.mutation })

        repeat(2) { sync() }
        assertEquals(listOf("First", "Second, edited"), titles())
        assertEquals(listOf("First", "Second, edited"), first.titles.sorted())
        assertTrue(db.outbox().all().isEmpty())
    }

    @Test fun theLastNowStaysWhenAnOlderNowTaskIsSentAgain() = runBlocking {
        server.make("Last now")
        val older = server.make("Older now")
        receive()

        repository.setNow(idOf("Older now"))
        repository.setNow(idOf("Last now"))
        server.purge(older)
        // The snapshot comes before the outbox was sent.
        receive()
        repeat(2) { sync() }

        assertEquals(JsonPrimitive(true), server.task("Last now")["isNow"])
        assertEquals(JsonPrimitive(false), server.task("Older now")["isNow"])
        assertEquals(JsonPrimitive("doing"), server.task("Older now")["status"])
        assertTrue(db.outbox().all().isEmpty())
    }

    @Test fun noTaskIsNowAfterAnOlderNowTaskIsSentAgain() = runBlocking {
        server.make("Before backup")
        val older = server.make("Older now")
        receive()

        repository.setNow(idOf("Older now"))
        repository.clearNow()
        server.purge(older)
        receive()
        repeat(2) { sync() }

        assertEquals(JsonPrimitive(false), server.task("Older now")["isNow"])
        assertEquals(JsonPrimitive("doing"), server.task("Older now")["status"])
        assertTrue(db.outbox().all().isEmpty())
    }

    @Test fun anEditMadeBeforeSendUnknownSurvivesAFailedSendAndTheFirstServersReturn() = runBlocking {
        val first = server
        first.make("Water the plants")
        receive()

        // Another server answers at the same address; the owner edits the task and chooses "Send to the server".
        server = FakeBackend("b")
        receive()
        repository.rename(idOf("Water the plants"), "Water the tomatoes")
        repository.sendUnknown()
        assertEquals(listOf(Mutations.ADD, Mutations.UPDATE), db.outbox().all().map { it.mutation })

        // Sending to the other server fails, and the first server comes back.
        server.trouble = { _, _ -> FakeBackend.SERVER_ERROR }
        send()
        server = first
        repeat(2) { sync() }

        assertEquals(listOf("Water the tomatoes"), titles())
        assertEquals(listOf("Water the tomatoes"), first.titles)
        assertTrue(db.outbox().all().isEmpty())
    }

    @Test fun anEditMadeAfterSendUnknownAndFailedSendSurvivesTheFirstServersReturn() = runBlocking {
        val first = server
        first.make("Water the plants")
        receive()

        server = FakeBackend("b")
        receive()
        repository.sendUnknown()
        server.trouble = { _, _ -> FakeBackend.SERVER_ERROR }
        send()
        repository.rename(idOf("Water the plants"), "Water the tomatoes")
        assertEquals(listOf(Mutations.ADD, Mutations.UPDATE), db.outbox().all().map { it.mutation })

        server = first
        repeat(2) { sync() }

        assertEquals(listOf("Water the tomatoes"), titles())
        assertEquals(listOf("Water the tomatoes"), first.titles)
        assertTrue(db.outbox().all().isEmpty())
    }

    @Test fun aCompletedAndEditedTaskSentToAnotherServerThenReturningKeepsTheEdit() = runBlocking {
        val first = server
        first.make("Pay the rent", buildJsonObject { put("status", "done"); put("completedAt", 5) })
        receive()

        server = FakeBackend("b")
        receive()
        repository.rename(idOf("Pay the rent"), "Pay the rent (receipt saved)")
        repository.sendUnknown()
        server.trouble = { _, _ -> FakeBackend.SERVER_ERROR }
        send()

        server = first
        repeat(2) { sync() }

        assertEquals(listOf("Pay the rent (receipt saved)"), titles())
        assertEquals(listOf("Pay the rent (receipt saved)"), first.titles)
        assertEquals(JsonPrimitive("done"), first.task("Pay the rent (receipt saved)")["status"])
        assertEquals(TaskStatus.DONE, db.tasks().all().single().status)
        assertTrue(db.outbox().all().isEmpty())
    }

    @Test fun aProjectChosenBeforeSendUnknownSurvivesAFailedSendAndTheFirstServersReturn() = runBlocking {
        val first = server
        val garden = first.makeProject("Garden")
        first.make("Water the plants")
        receive()

        server = FakeBackend("b")
        receive()
        repository.setProject(idOf("Water the plants"), garden)
        repository.sendUnknown()
        server.trouble = { _, _ -> FakeBackend.SERVER_ERROR }
        send()

        server = first
        repeat(2) { sync() }

        assertEquals("Garden", first.projectOf("Water the plants"))
        assertEquals(garden, db.tasks().all().single().projectId)
        assertTrue(db.outbox().all().isEmpty())
    }

    private companion object {
        const val DAY_MS = 24L * 60 * 60 * 1000
    }
}
