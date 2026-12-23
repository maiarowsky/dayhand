package dev.helm.planner.ui.connect

import android.app.Application
import androidx.annotation.StringRes
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import dev.helm.planner.R
import dev.helm.planner.data.FakeBackend
import dev.helm.planner.data.TaskRepository
import dev.helm.planner.data.local.HelmDatabase
import dev.helm.planner.data.local.Mutations
import dev.helm.planner.ui.common.StatusBanner
import dev.helm.planner.ui.theme.HelmTheme
import dev.helm.planner.ui.today.ConnectionStatus
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The question over any screen when the server knows none of the tasks, and the status line that asks it again. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class, qualifiers = "en-w400dp-h860dp")
class UnknownPlanHostTest {
    @get:Rule val compose = createComposeRule()

    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val db = Room.inMemoryDatabaseBuilder(context, HelmDatabase::class.java).build()
    private var server = FakeBackend()
    private val repository = TaskRepository(db, clock = { 600_000 }, projectRemote = { server.remote }, taskQueries = { server.remote })
    private var answered = 0
    @After fun close() = db.close()

    private fun text(@StringRes id: Int, vararg args: Any) = context.getString(id, *args)
    private fun titles() = runBlocking { db.tasks().all().map { it.title } }
    private fun waiting() = runBlocking { db.outbox().all().map { it.mutation } }
    private fun click(tag: String) = compose.onNodeWithTag(tag).performScrollTo().performClick()

    /** An answer goes to the database and back; the main thread takes it from there only while the test looks at the screen. */
    private fun waitUntilGone(tag: String) =
        compose.waitUntil(TIMEOUT_MS) { compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isEmpty() }

    @Before fun aServerThatDoesNotKnowTheTask() {
        runBlocking {
            server.make("Water the plants", buildJsonObject { put("projectId", server.makeProject("Garden")) })
            repository.applySnapshot(server.snapshot())
            server = FakeBackend("b")
            repository.applySnapshot(server.snapshot())
        }
        compose.setContent {
            HelmTheme {
                UnknownPlanHost(repository, onAnswered = { answered++ }) {
                    StatusBanner(ConnectionStatus.UNKNOWN_PLAN, pending = 0, openSettings = {})
                }
            }
        }
    }

    @Test fun itSaysHowManyTasksItIsAboutAndSendsThem() {
        compose.onNodeWithText(text(R.string.unknown_plan_text, 1)).assertIsDisplayed()
        compose.onNodeWithTag(UnknownPlanTags.SEND).performClick()
        waitUntilGone(UnknownPlanTags.SEND)
        assertEquals(1, answered)
        assertEquals(listOf("Water the plants"), titles())
        assertEquals(listOf(Mutations.ADD), waiting())
        assertEquals(listOf("Garden"), server.projectNames)
    }

    @Test fun removingAsksOnceMoreAndCanBeCalledOff() {
        click(UnknownPlanTags.REMOVE)
        compose.onNodeWithText(text(R.string.unknown_plan_remove_text)).assertIsDisplayed()
        compose.onNodeWithText(text(R.string.cancel)).performClick()
        assertEquals(listOf("Water the plants"), titles())

        click(UnknownPlanTags.REMOVE)
        compose.onNodeWithTag(UnknownPlanTags.REMOVE_CONFIRM).performClick()
        waitUntilGone(UnknownPlanTags.REMOVE_CONFIRM)
        assertEquals(1, answered)
        assertTrue(titles().isEmpty())
    }

    @Test fun decidedLaterItIsAskedAgainFromTheStatusLine() {
        compose.onNodeWithText(text(R.string.unknown_plan_later)).performClick()
        compose.onNodeWithTag(UnknownPlanTags.SEND).assertDoesNotExist()
        assertNotNull(repository.planQuestion.value)
        assertEquals(listOf("Water the plants"), titles())

        compose.onNodeWithText(text(R.string.unknown_plan_choose)).performClick()
        compose.onNodeWithTag(UnknownPlanTags.SEND).assertIsDisplayed()
        assertEquals(0, answered)
    }

    @Test fun anAnswerThatFailsSaysSoAndCanBeGivenAgain() {
        server.trouble = { _, _ -> FakeBackend.SERVER_ERROR }
        compose.onNodeWithTag(UnknownPlanTags.SEND).performClick()
        val failed = text(R.string.unknown_plan_failed)
        compose.waitUntil(TIMEOUT_MS) { compose.onAllNodesWithText(failed).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(UnknownPlanTags.SEND).assertIsEnabled()
        assertEquals(listOf("Water the plants"), titles())
        assertTrue(waiting().isEmpty())
        assertEquals(0, answered)
    }

    private companion object {
        const val TIMEOUT_MS = 10_000L
    }
}
