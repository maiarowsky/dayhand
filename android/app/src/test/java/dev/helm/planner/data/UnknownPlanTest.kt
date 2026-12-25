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
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** A server that knows none of the tasks on the phone: a new, emptied or restored one behind the same address. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class UnknownPlanTest {
    private val db = Room.inMemoryDatabaseBuilder(ApplicationProvider.getApplicationContext(), HelmDatabase::class.java).build()
    private var server = FakeBackend()
    private var connected = true
    private var ids = 0
    private val repository = TaskRepository(db, clock = { 600_000 }, newId = { "local-${++ids}" },
        projectRemote = { server.remote }, taskQueries = { server.remote.takeIf { connected } })
    @After fun close() = db.close()

    private suspend fun send() = OutboxProcessor(RoomOutboxStore(db), server.remote).drain()
    private suspend fun receive() = repository.applySnapshot(server.snapshot())
    private suspend fun sync() {
        send()
        receive()
    }

    private suspend fun titles() = db.tasks().all().map { it.title }.sorted()
    private suspend fun idOf(title: String) = db.tasks().all().single { it.title == title }.localId
    private val asked get() = repository.planQuestion.value?.count

    /** The phone has the plan of its server when another one answers at the same address. */
    private suspend fun meetAnotherServer(vararg titles: String) {
        titles.forEach { server.make(it) }
        receive()
        server = FakeBackend("b")
        receive()
    }

    /** Two repeating tasks that differ only in their time of day. */
    private suspend fun makeMorningAndEvening() {
        for (time in listOf("08:00", "20:00")) server.make("Water the plants", buildJsonObject {
            put("dueDate", "2026-10-22")
            put("dueTime", time)
            put("repeat", buildJsonObject { put("every", "day"); put("interval", 1); put("count", 5) })
        })
        receive()
    }

    private suspend fun evening() = db.tasks().all().single { it.dueTime == "20:00" }.localId
    private suspend fun openTimes() = db.tasks().all().filter { it.status == TaskStatus.TODO }.mapNotNull { it.dueTime }.sorted()

    @Test fun aServerThatKnowsNoneOfTheTasksRemovesNothingAndAsks() = runBlocking {
        repository.add("Made here", null, null, null)
        send()
        server.make("Made by an agent")
        receive()
        assertEquals(listOf("Made by an agent", "Made here"), titles())

        server = FakeBackend("b")
        receive()
        assertEquals(listOf("Made by an agent", "Made here"), titles())
        assertEquals(2, asked)
    }

    @Test fun aTaskPurgedElsewhereGoesWhileTheServerKnowsAnother() = runBlocking {
        val gone = server.make("Gone", buildJsonObject { put("deletedAt", 5) })
        server.make("Kept")
        receive()
        server.purge(gone)
        receive()
        assertEquals(listOf("Kept"), titles())
        assertNull(asked)
    }

    @Test fun aPurgedTaskTakesTheChangesWaitingForItAlong() = runBlocking {
        val gone = server.make("Gone", buildJsonObject { put("deletedAt", 5) })
        server.make("Kept")
        receive()
        server.purge(gone)
        repository.restore(gone)
        repository.moveToTrash(gone)
        sync()
        assertEquals(listOf("Kept"), titles())
        assertTrue(db.outbox().all().isEmpty())
    }

    @Test fun anEmptyPhoneTakesTheServersPlan() = runBlocking {
        server.make("On the server")
        receive()
        assertEquals(listOf("On the server"), titles())
        assertNull(asked)
    }

    @Test fun anEmptyPhoneAndAnEmptyServerStayEmpty() = runBlocking {
        receive()
        assertTrue(titles().isEmpty())
        assertNull(asked)
    }

    @Test fun tasksThatNeverReachedAServerJoinItsPlan() = runBlocking {
        repository.add("Made here", null, null, null)
        server.make("On the server")
        receive()
        assertEquals(listOf("Made here", "On the server"), titles())
        sync()
        assertEquals(listOf("Made here", "On the server"), titles())
        assertEquals(listOf("On the server", "Made here"), server.titles)
        assertNull(asked)
    }

    @Test fun theTrashAloneRaisesNoQuestion() = runBlocking {
        server.make("Thrown away", buildJsonObject { put("deletedAt", 5) })
        receive()
        assertEquals(listOf("Thrown away"), titles())
        server = FakeBackend("b")
        receive()
        assertTrue(titles().isEmpty())
        assertNull(asked)
    }

    /** The feed reads the two lists apart, so the first snapshot after a change can hold the old trash. */
    @Test fun theOldTrashDoesNotSpeakForAnEmptiedServer() = runBlocking {
        server.make("Water the plants")
        server.make("Pay the rent")
        server.make("Thrown away", buildJsonObject { put("deletedAt", 5) })
        receive()
        val oldTrash = server.snapshot().tasks.filter { it.deletedAt != null }
        repository.rename(idOf("Pay the rent"), "Pay the rent today")

        server = FakeBackend("b")
        repository.applySnapshot(server.snapshot().copy(tasks = oldTrash))
        assertEquals(listOf("Pay the rent today", "Thrown away", "Water the plants"), titles())
        assertEquals(listOf(Mutations.UPDATE), db.outbox().all().map { it.mutation })
        assertEquals(2, asked)

        receive()
        repository.sendUnknown()
        repeat(2) { sync() }
        assertEquals("the trash goes along", listOf("Pay the rent today", "Thrown away", "Water the plants"), server.titles.sorted())
    }

    /** The other way round: the first snapshot after a change can hold the old active tasks and the new, empty trash. */
    @Test fun theOldActiveTasksDoNotSpeakForAnEmptiedServer() = runBlocking {
        server.make("Water the plants")
        server.make("Pay the rent")
        server.make("Thrown away", buildJsonObject { put("deletedAt", 5) })
        receive()
        val oldActive = server.snapshot().tasks.filter { it.deletedAt == null }

        server = FakeBackend("b")
        repository.applySnapshot(server.snapshot().copy(tasks = oldActive))
        assertEquals(listOf("Pay the rent", "Thrown away", "Water the plants"), titles())

        receive()
        assertEquals(listOf("Pay the rent", "Thrown away", "Water the plants"), titles())
        assertEquals(2, asked)
        repository.sendUnknown()
        repeat(2) { sync() }
        assertEquals("the trash goes along", listOf("Pay the rent", "Thrown away", "Water the plants"), server.titles.sorted())
    }

    @Test fun aTaskTheServerStillHasInTheTrashIsEnoughForTheSamePlan() = runBlocking {
        val gone = server.make("Gone", buildJsonObject { put("deletedAt", 5) })
        server.make("Thrown away", buildJsonObject { put("deletedAt", 5) })
        receive()
        server.purge(gone)
        receive()
        assertEquals(listOf("Thrown away"), titles())
        assertNull(asked)
    }

    @Test fun aServerThatDoesNotSayWhatItKnowsRemovesNothingAndAsksLater() = runBlocking {
        server.make("Water the plants")
        receive()
        server = FakeBackend("b")
        server.make("On the other server")
        server.trouble = { path, _ -> FakeBackend.SERVER_ERROR.takeIf { path == RemoteJson.QUERY_TASK } }
        receive()
        assertEquals("nothing is mixed in either", listOf("Water the plants"), titles())
        assertNull(asked)

        server.trouble = { _, _ -> null }
        receive()
        assertEquals(listOf("Water the plants"), titles())
        assertEquals(1, asked)
    }

    @Test fun aSnapshotThatArrivesAsThePhoneIsDisconnectedRemovesNothing() = runBlocking {
        server.make("Water the plants")
        receive()
        server = FakeBackend("b")
        connected = false
        receive()
        assertEquals(listOf("Water the plants"), titles())
    }

    @Test fun aNewTaskOnTheOtherServerIsNoReasonToRemoveTheRest() = runBlocking {
        meetAnotherServer("Water the plants")
        repository.add("Buy milk", null, null, null)
        send()
        repository.dropPlanQuestion() // The app was away and is back.
        receive()
        assertEquals(listOf("Buy milk", "Water the plants"), titles())
        assertEquals(1, asked)
    }

    @Test fun aChangeMadeMeanwhileWaitsForTheRightServer() = runBlocking {
        val right = server
        meetAnotherServer("Water the plants")
        repository.complete(idOf("Water the plants"))
        send()
        server = right
        sync()
        assertEquals(JsonPrimitive("done"), right.task("Water the plants")["status"])
        assertEquals(TaskStatus.DONE, db.tasks().all().single().status)
        assertNull("the question goes when the server knows the tasks", asked)
    }

    @Test fun aProjectChosenMeanwhileWaitsForTheRightServer() = runBlocking {
        val right = server
        val garden = right.makeProject("Garden")
        meetAnotherServer("Water the plants")
        repository.setProject(idOf("Water the plants"), garden)
        send()
        assertEquals("the task stays in the project on the phone", garden, db.tasks().all().single().projectId)
        assertEquals("the change waits", listOf(Mutations.UPDATE), db.outbox().all().map { it.mutation })

        server = right
        sync()
        assertEquals("Garden", right.projectOf("Water the plants"))
        assertEquals(garden, db.tasks().all().single().projectId)
    }

    @Test fun aTaskTheOtherServerTookGoesToTheRightOneToo() = runBlocking {
        val right = server
        meetAnotherServer("Water the plants")
        repository.add("Buy milk", null, null, null)
        send()
        assertEquals(listOf("Buy milk"), server.titles)
        repository.rename(idOf("Buy milk"), "Buy oat milk")

        server = right
        repeat(3) { sync() }
        assertEquals(listOf("Buy oat milk", "Water the plants"), titles())
        assertEquals(listOf("Buy oat milk", "Water the plants"), right.titles.sorted())
        assertTrue(db.outbox().all().isEmpty())
        assertNull(asked)
    }

    @Test fun tasksSentToAnotherServerAreFoundAgainOnTheFirstOne() = runBlocking {
        val first = server
        first.make("Made by an agent")
        first.make("Made on a phone", buildJsonObject { put("clientId", "phone-1") })
        receive()
        server = FakeBackend("b")
        receive()
        repository.sendUnknown()
        sync()
        assertEquals(listOf("Made by an agent", "Made on a phone"), server.titles.sorted())
        repository.rename(idOf("Made by an agent"), "Renamed meanwhile")

        server = first
        repeat(3) { sync() }
        assertEquals(listOf("Made on a phone", "Renamed meanwhile"), titles())
        assertEquals(listOf("Made on a phone", "Renamed meanwhile"), first.titles.sorted())
        assertTrue(db.outbox().all().isEmpty())
        assertNull(asked)
    }

    /** A second server took one of the first one's two tasks and a new one, but keeps refusing the other; then the first is back. */
    private suspend fun returnFromAServerThatRefusedATask() {
        val first = server
        meetAnotherServer("Water the plants", "Pay the rent")
        server.trouble = { path, args ->
            FakeBackend.refused("invalid_argument", "Not this one")
                .takeIf { path == Mutations.ADD && args["title"] == JsonPrimitive("Pay the rent") }
        }
        repository.sendUnknown()
        repository.add("Buy milk", null, null, null)
        sync()
        assertEquals(listOf("Buy milk", "Water the plants"), server.titles.sorted())
        server = first
    }

    private suspend fun assertAsksAboutTheNewTaskAndSendsItOnce() {
        val all = listOf("Buy milk", "Pay the rent", "Water the plants")
        assertEquals(all, titles())
        assertEquals(1, asked)
        repository.sendUnknown()
        repeat(2) { sync() }
        assertEquals(all, titles())
        assertEquals(all, server.titles.sorted())
        assertTrue(db.outbox().all().isEmpty())
        assertNull(asked)
    }

    @Test fun aTaskFoundByTheQueueIsNoReasonToRemoveOneOnlyAnotherServerHas() = runBlocking {
        returnFromAServerThatRefusedATask()
        send()
        receive()
        assertAsksAboutTheNewTaskAndSendsItOnce()
    }

    @Test fun aTaskFoundWhileTheQuestionIsOpenIsNoReasonToRemoveItsTasksLater() = runBlocking {
        returnFromAServerThatRefusedATask()
        receive()
        assertEquals(1, asked)
        send()
        repository.dropPlanQuestion() // The app was away and is back.
        receive()
        assertAsksAboutTheNewTaskAndSendsItOnce()
    }

    @Test fun aProjectChosenMeanwhileGoesWithTheTasksSentThere() = runBlocking {
        val garden = server.makeProject("Garden")
        meetAnotherServer("Water the plants")
        repository.setProject(idOf("Water the plants"), garden)
        send()
        repository.sendUnknown()
        sync()
        assertEquals("Garden", server.projectOf("Water the plants"))
    }

    @Test fun sendingPutsTheWholePlanOnTheServerOnce() = runBlocking {
        val garden = server.makeProject("Garden")
        val attic = server.makeProject("Attic", archived = true)
        server.make("Water the plants", buildJsonObject { put("projectId", garden); put("note", "Every other day") })
        server.make("Sort the boxes", buildJsonObject { put("projectId", attic) })
        server.make("Pay the rent", buildJsonObject { put("status", "done"); put("completedAt", 5) })
        server.make("Old idea", buildJsonObject { put("archivedAt", 5) })
        server.make("Thrown away", buildJsonObject { put("deletedAt", 5) })
        receive()
        server = FakeBackend("b")
        server.makeProject("Garden")
        receive()
        repository.rename(idOf("Water the plants"), "Water the tomatoes")

        repository.sendUnknown()
        assertNull(asked)
        repeat(2) { sync() }

        val all = listOf("Old idea", "Pay the rent", "Sort the boxes", "Thrown away", "Water the tomatoes")
        assertEquals(all, server.titles.sorted())
        assertEquals(all, titles())
        assertEquals(listOf("Garden", "Attic"), server.projectNames)
        assertEquals("Garden", server.projectOf("Water the tomatoes"))
        assertNull("an archived project takes no new tasks", server.projectOf("Sort the boxes"))
        assertEquals(JsonPrimitive("Every other day"), server.task("Water the tomatoes")["note"])
        assertEquals(JsonPrimitive("done"), server.task("Pay the rent")["status"])
        assertTrue("archivedAt" in server.task("Old idea"))
        assertTrue("deletedAt" in server.task("Thrown away"))
        assertNull("the server knows the plan now", asked)
    }

    @Test fun anotherPhoneFindsTheTasksTheFirstOneSent() = runBlocking {
        server.make("Made by an agent")
        server.make("Made on a phone", buildJsonObject { put("clientId", "phone-1") })
        receive()
        val before = db.tasks().all()
        server = FakeBackend("b")
        for (task in before) server.make(task.title, buildJsonObject { put("clientId", task.clientId ?: task.serverId) })
        receive()
        assertNull(asked)
        assertEquals(before.map { it.localId }.sorted(), db.tasks().all().map { it.localId }.sorted())

        repository.complete(idOf("Made by an agent"))
        send()
        assertEquals(JsonPrimitive("done"), server.task("Made by an agent")["status"])
    }

    @Test fun removingLeavesNewTasksAndTakesTheServersPlan() = runBlocking {
        meetAnotherServer("Water the plants")
        server.make("On the new server")
        repository.add("Buy milk", null, null, null)
        repository.archive(idOf("Water the plants"))

        repository.removeUnknown()
        assertNull(asked)
        assertEquals(listOf("Buy milk"), titles())
        assertEquals(listOf("app:add"), db.outbox().all().map { it.mutation })
        receive()
        assertEquals(listOf("Buy milk", "On the new server"), titles())
    }

    @Test fun aRepeatingTaskTickedOffMeanwhileGetsItsNextDateOnTheNewServer() = runBlocking {
        server.make("Water the plants", DAILY)
        receive()
        server = FakeBackend("b")
        receive()
        repository.complete(idOf("Water the plants"))
        repository.sendUnknown()
        sync()
        assertEquals(listOf(TaskStatus.TODO, TaskStatus.DONE), db.tasks().all().map { it.status }.sorted())
    }

    @Test fun aRepeatingTaskDoneBeforeIsNotRepeatedAgain() = runBlocking {
        val id = server.make("Water the plants", DAILY)
        receive()
        repository.complete(id)
        sync()
        assertEquals("the old server made the next one", listOf(TaskStatus.TODO, TaskStatus.DONE), db.tasks().all().map { it.status }.sorted())
        server = FakeBackend("b")
        receive()
        repository.sendUnknown()
        repeat(2) { sync() }
        assertEquals(2, server.titles.size)
        assertEquals(listOf(TaskStatus.TODO, TaskStatus.DONE), db.tasks().all().map { it.status }.sorted())
    }

    @Test fun repeatingTasksOfTheSameNameAllGoOnOnTheNewServer() = runBlocking {
        makeMorningAndEvening()
        server = FakeBackend("b")
        receive()
        repository.complete(evening())
        repository.sendUnknown()
        sync()
        assertEquals(listOf("08:00", "20:00"), openTimes())
    }

    @Test fun aCompletionTheOldServerStillTookIsNotTakenForTheOtherTaskOfThatName() = runBlocking {
        makeMorningAndEvening()
        repository.complete(evening())
        send() // It was done there, but the next date never came back.
        server = FakeBackend("b")
        receive()
        repository.sendUnknown()
        sync()
        assertEquals(listOf("08:00", "20:00"), openTimes())
    }

    @Test fun aNextDateThatCameBeforeTheAnswerIsNotMadeAgain() = runBlocking {
        makeMorningAndEvening()
        repository.complete(evening())
        // The feed is often faster than the answer to the change itself.
        OutboxProcessor(RoomOutboxStore(db), { change, args -> server.remote.send(change, args).also { receive() } }).drain()
        assertEquals(listOf("08:00", "20:00"), openTimes())
        server = FakeBackend("b")
        receive()
        repository.sendUnknown()
        sync()
        assertEquals(listOf("08:00", "20:00"), openTimes())
    }

    @Test fun anAnswerThatFailsChangesNothingAndCanBeGivenAgain() = runBlocking {
        server.make("Water the plants", buildJsonObject { put("projectId", server.makeProject("Garden")) })
        receive()
        server = FakeBackend("b")
        receive()
        val before = db.tasks().all()
        server.trouble = { path, _ -> FakeBackend.SERVER_ERROR.takeIf { path == "app:addProject" } }
        try {
            repository.sendUnknown()
            fail("the project was not made")
        } catch (_: ProjectConnectionRequired) {
        }
        assertEquals(before, db.tasks().all())
        assertTrue(db.outbox().all().isEmpty())
        assertEquals(1, asked)

        server.trouble = { _, _ -> null }
        repository.sendUnknown()
        sync()
        assertEquals("Garden", server.projectOf("Water the plants"))
    }

    private companion object {
        val DAILY: JsonObject = buildJsonObject {
            put("dueDate", "2026-10-22")
            put("repeat", buildJsonObject { put("every", "day"); put("interval", 1) })
        }
    }
}
