package dev.helm.planner.ui.connect

import android.app.Application
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import dev.helm.planner.auth.PlanReplace
import dev.helm.planner.auth.PlanSwitch
import dev.helm.planner.backup.BackupTask
import dev.helm.planner.data.FakeBackend
import dev.helm.planner.data.TaskRepository
import dev.helm.planner.data.local.HelmDatabase
import dev.helm.planner.sync.OutboxProcessor
import dev.helm.planner.sync.RoomOutboxStore
import dev.helm.planner.ui.theme.HelmTheme
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** What the question before replacing a plan promises, by what the plan's server still has of it. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class, qualifiers = "en-w400dp-h860dp")
class ReplacePlanDialogTest {
    @get:Rule val compose = createComposeRule()

    private val db = Room.inMemoryDatabaseBuilder(ApplicationProvider.getApplicationContext(), HelmDatabase::class.java).build()
    private var server = FakeBackend()
    private val repository = TaskRepository(db, clock = { 600_000 }, projectRemote = { server.remote }, taskQueries = { server.remote })
    private var replace by mutableStateOf<PlanReplace?>(null)

    @After fun close() = db.close()

    @Before fun showTheQuestion() = compose.setContent {
        HelmTheme { replace?.let { ReplacePlanDialog(it, onDismiss = {}, onConfirm = {}) } }
    }

    private suspend fun receive() = repository.applySnapshot(server.snapshot())
    private suspend fun send() = OutboxProcessor(RoomOutboxStore(db), server.remote).drain()

    private suspend fun ask() {
        val plan = repository.planMark()
        replace = PlanSwitch.check(OLD, NEW, plan.size.tasks, plan.size.pending, plan.size.projects, plan.onlyCopies)
        compose.waitForIdle()
    }

    private fun assertWarns(tasks: String) {
        compose.onNodeWithText("$HOLDS removes $tasks from this phone.").assertExists()
        compose.onNodeWithText(ONLY_COPIES).assertExists()
        compose.onNodeWithText("To keep them, save a backup first (Settings → Data → Backup).").assertExists()
        compose.onNodeWithText("stays there", substring = true).assertDoesNotExist()
        compose.onNodeWithText("connect to old-one.convex.site again", substring = true).assertDoesNotExist()
    }

    private fun assertPromises(tasks: String) {
        compose.onNodeWithText("$HOLDS removes $tasks from this phone. What reached old-one.convex.site stays there.").assertExists()
        compose.onNodeWithText("To keep them, save a backup first (Settings → Data → Backup) or connect to old-one.convex.site again.")
            .assertExists()
        compose.onNodeWithText(ONLY_COPIES).assertDoesNotExist()
    }

    @Test fun aServerThatDoesNotKnowThePlanKeepsNothingAlsoOnceDisconnected() = runBlocking {
        server.make("First")
        server.make("Second")
        receive()
        ask()
        assertPromises("2 tasks")

        val first = server
        server = FakeBackend("b")
        receive()
        ask()
        assertWarns("2 tasks")
        repository.dropPlanQuestion() // Disconnected.
        ask()
        assertWarns("2 tasks")

        server = first
        receive()
        ask()
        assertPromises("2 tasks")
    }

    @Test fun aLostTaskWarnsUntilTheServerHasItAgain() = runBlocking {
        server.make("Before backup")
        val lost = server.make("After backup")
        receive()
        server.purge(lost)
        receive()
        ask()
        assertWarns("2 tasks")
        compose.onNodeWithText("1 change not sent to old-one.convex.site yet will be lost.").assertExists()

        send()
        receive()
        ask()
        assertPromises("2 tasks")
    }

    @Test fun newAndRestoredTasksThatWaitAreNotLost() = runBlocking {
        server.make("On the server")
        receive()
        repository.add("Made here", null, null, null)
        repository.restore(listOf(BackupTask(id = "a99", title = "From a backup")))
        ask()
        compose.onNodeWithText("2 changes not sent to old-one.convex.site yet will be lost.").assertExists()
        assertPromises("3 tasks")
    }

    private companion object {
        const val OLD = "https://old-one.convex.site"
        const val NEW = "https://new-one.convex.site"
        const val HOLDS = "This phone holds the plan of old-one.convex.site. Connecting to new-one.convex.site replaces it with the plan there and"
        const val ONLY_COPIES = "This server no longer has some of these tasks. The only copy is on this phone, and connecting to another server deletes it."
    }
}
