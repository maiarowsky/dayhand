package dev.helm.planner.sync

import android.app.Application
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import dev.helm.planner.data.FakeBackend
import dev.helm.planner.data.TaskRepository
import dev.helm.planner.data.local.HelmDatabase
import dev.helm.planner.data.remote.RemoteEvent
import dev.helm.planner.data.remote.RemoteJson
import dev.helm.planner.data.remote.TaskFeed
import dev.helm.planner.settings.Credential
import dev.helm.planner.settings.SettingsStore
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** What the open feed takes from a server that may not have the plan on the phone. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class LiveSyncTest {
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val db = Room.inMemoryDatabaseBuilder(context, HelmDatabase::class.java).build()
    private var server = FakeBackend().apply { timezone = "Europe/Warsaw" }
    private val settings = SettingsStore(context)
    private val repository = TaskRepository(db, clock = { 600_000 }, projectRemote = { server.remote }, taskQueries = { server.remote })
    private val live = LiveSync(settings, repository) { _, _ -> OneSnapshot() }
    @After fun close() = db.close()

    /** Snapshots the open feed still brings, each with what to complete once it was taken. */
    private val later = Channel<Pair<RemoteEvent, CompletableDeferred<Unit>>>()

    /** Like the subscription of the app: silent after the first snapshot while nothing changes on the server. */
    private inner class OneSnapshot : TaskFeed {
        override fun events(): Flow<RemoteEvent> = flow {
            emit(server.snapshot())
            for ((event, taken) in later) {
                emit(event)
                taken.complete(Unit)
            }
        }
    }

    private suspend fun titles() = db.tasks().all().map { it.title }

    /** Paired and in step with a server that has one task. */
    private fun connected(test: suspend TestScope.() -> Unit) = runTest {
        settings.saveDevice("http://server", Credential.Device("http://server", "device", "Phone", "token"))
        try {
            server.make("Water the plants")
            backgroundScope.launch { live.run() }
            live.state.first { it == FeedState.SYNCED }
            assertEquals("Europe/Warsaw", settings.current().serverTimezone)
            test()
        } finally {
            settings.forgetDevice(revoked = false)
        }
    }

    @Test fun nothingIsTakenFromAServerWithAnotherPlanUntilTheAnswer() = connected {
        server = FakeBackend("b").apply {
            timezone = "Asia/Tokyo"
            make("On the new server")
        }
        live.restart()
        repository.planQuestion.first { it != null }
        live.state.first { it == FeedState.SYNCED }
        assertEquals("Europe/Warsaw", settings.current().serverTimezone)
        assertEquals(listOf("Water the plants"), titles())

        repository.removeUnknown()
        live.restart()
        settings.settings.first { it.serverTimezone == "Asia/Tokyo" }
        assertEquals(listOf("On the new server"), titles())
    }

    @Test fun aLateSnapshotOfTheOldServerDoesNotBringItsPlanBack() = connected {
        val late = server.snapshot()
        server = FakeBackend("b").apply { make("On the new server") }
        // Between the two servers: the phone is empty, and the new sign-in is not stored yet.
        repository.clearAll()
        val taken = CompletableDeferred<Unit>()
        later.send(late to taken)
        withContext(Dispatchers.Default) { withTimeoutOrNull(1_000) { taken.await() } } // Real time, enough to write it.
        settings.saveDevice("http://new-server", Credential.Device("http://new-server", "device", "Phone", "token"))
        combine(db.tasks().observeAll(), repository.planQuestion) { tasks, question ->
            question != null || tasks.any { it.title == "On the new server" }
        }.first { it }
        assertNull(repository.planQuestion.value)
        assertEquals(listOf("On the new server"), titles())
    }

    @Test fun aServerThatDoesNotSayWhatItKnowsIsAskedAgain() = connected {
        server = FakeBackend("b").apply { trouble = { path, _ -> FakeBackend.SERVER_ERROR.takeIf { path == RemoteJson.QUERY_TASK } } }
        live.restart()
        live.state.first { it == FeedState.ERROR }
        assertEquals(listOf("Water the plants"), titles())
        assertNull(repository.planQuestion.value)

        server.trouble = { _, _ -> null }
        repository.planQuestion.first { it != null }
        assertEquals(listOf("Water the plants"), titles())
    }
}
