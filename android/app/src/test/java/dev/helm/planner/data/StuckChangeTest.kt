package dev.helm.planner.data

import android.app.Application
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import dev.helm.planner.data.local.HelmDatabase
import dev.helm.planner.data.local.TaskStatus
import dev.helm.planner.data.remote.HttpResponse
import dev.helm.planner.sync.OutboxProcessor
import dev.helm.planner.sync.RoomOutboxStore
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** What happens to the changes on the phone while the server cannot take one of them, or any. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class StuckChangeTest {
    private val db = Room.inMemoryDatabaseBuilder(ApplicationProvider.getApplicationContext(), HelmDatabase::class.java).build()
    private val server = FakeBackend()
    private var ids = 0
    private val repository = TaskRepository(db, clock = { 600_000 }, newId = { "local-${++ids}" },
        projectRemote = { server.remote }, taskQueries = { server.remote })
    @After fun close() = db.close()

    private suspend fun send(times: Int = 1) = repeat(times) { OutboxProcessor(RoomOutboxStore(db), server.remote).drain() }
    private suspend fun receive() = repository.applySnapshot(server.snapshot())
    private suspend fun waiting() = db.outbox().all().map { it.mutation }

    private fun troubleWith(title: String, answer: HttpResponse) {
        server.trouble = { _, args: JsonObject -> answer.takeIf { args["title"] == JsonPrimitive(title) } }
    }

    @Test fun aNewTaskOutlivesAServerErrorAndIsSentWhenTheServerIsBack() = runBlocking {
        server.trouble = { _, _ -> FakeBackend.SERVER_ERROR }
        val task = repository.add("Buy milk", "2026-10-22", null, null)
        repository.complete(task.localId)
        send(times = 10)
        assertNotNull(db.tasks().byLocalId(task.localId))
        assertEquals(listOf("app:add", "app:complete"), waiting())

        server.trouble = { _, _ -> null }
        send()
        assertEquals(JsonPrimitive("done"), server.task("Buy milk")["status"])
        assertTrue(waiting().isEmpty())
    }

    @Test fun anErrorCodeThePhoneDoesNotKnowIsNotFinal() = runBlocking {
        server.trouble = { _, _ -> FakeBackend.refused("deployment_moved", "Try again") }
        val task = repository.add("Buy milk", null, null, null)
        send()
        assertNotNull(db.tasks().byLocalId(task.localId))
        assertEquals(listOf("app:add"), waiting())
    }

    @Test fun anEditOutlivesAServerErrorAndTheServersOldCopy() = runBlocking {
        server.make("Buy milk")
        receive()
        val task = db.tasks().all().single()
        repository.rename(task.localId, "Buy oat milk")
        troubleWith("Buy oat milk", FakeBackend.SERVER_ERROR)
        send()
        server.change(task.serverId!!, "note" to JsonPrimitive("two bottles"))
        receive()
        assertEquals("Buy oat milk", db.tasks().byLocalId(task.localId)!!.title)

        server.trouble = { _, _ -> null }
        send()
        assertEquals(listOf("Buy oat milk"), server.titles)
    }

    @Test fun aChangeTheServerCannotTakeDoesNotHoldUpOtherTasks() = runBlocking {
        troubleWith("Stuck", HttpResponse(500, ""))
        val stuck = repository.add("Stuck", null, null, null)
        repository.add("Before lunch", null, null, null)
        send(times = 5)
        repository.add("After lunch", null, null, null)
        send()
        assertEquals(listOf("Before lunch", "After lunch"), server.titles)
        assertNotNull(db.tasks().byLocalId(stuck.localId))
        assertEquals(listOf("app:add"), waiting())
    }

    @Test fun laterChangesToTheStuckTaskWaitForItInOrder() = runBlocking {
        val id = server.make("Buy milk")
        receive()
        troubleWith("Stuck", FakeBackend.SERVER_ERROR)
        repository.rename(id, "Stuck")
        repository.rename(id, "Buy oat milk")
        send(times = 5)
        assertEquals("the newer title must not be overtaken later", listOf("Buy milk"), server.titles)

        server.trouble = { _, _ -> null }
        send()
        assertEquals(listOf("Buy oat milk"), server.titles)
    }

    @Test fun anOlderNowThatWasStuckDoesNotTakeTheFlagBack() = runBlocking {
        val first = server.make("First")
        val second = server.make("Second")
        receive()
        server.trouble = { path, args ->
            FakeBackend.SERVER_ERROR.takeIf { path == "app:setNow" && args["taskId"] == JsonPrimitive(first) }
        }
        repository.setNow(first)
        send(times = 3)
        repository.setNow(second)
        send()
        server.trouble = { _, _ -> null }
        send()
        assertEquals(JsonPrimitive(true), server.task("Second")["isNow"])
        assertEquals(JsonPrimitive(false), server.task("First")["isNow"])
        assertEquals("it was started all the same", JsonPrimitive("doing"), server.task("First")["status"])
        assertTrue(waiting().isEmpty())
    }

    @Test fun projectsCanBeManagedWhileAChangeIsStuck() = runBlocking {
        troubleWith("Stuck", FakeBackend.SERVER_ERROR)
        repository.add("Stuck", null, null, null)
        send(times = 3)
        repository.projectStore.add("Garden")
        assertEquals(listOf("Garden"), server.projectNames)
        assertEquals(listOf("app:add"), waiting())
    }

    @Test fun aNewTaskTheServerRefusesStaysOnThePhoneAndTheOthersGoOn() = runBlocking {
        troubleWith("Refused", FakeBackend.refused("invalid_argument", "title is not allowed"))
        val refused = repository.add("Refused", null, null, null)
        repository.archive(refused.localId)
        repository.add("Fine", null, null, null)
        send()
        assertNotNull(db.tasks().byLocalId(refused.localId))
        assertEquals(listOf("app:add", "app:archive"), waiting())
        assertEquals(listOf("Fine"), server.titles)
        receive()
        assertNotNull("a snapshot does not remove it either", db.tasks().byLocalId(refused.localId))
    }

    @Test fun aRefusedChangeToATaskTheServerHasIsStillFinal() = runBlocking {
        val id = server.make("Buy milk")
        receive()
        server.trouble = { path, _ -> FakeBackend.refused("conflict", "claimed by an agent").takeIf { path == "app:complete" } }
        repository.complete(id)
        send()
        assertTrue(waiting().isEmpty())
        receive()
        assertEquals("the server's copy is back", TaskStatus.TODO, db.tasks().byLocalId(id)!!.status)
    }
}
