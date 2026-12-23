package dev.helm.planner.ui.today

import dev.helm.planner.data.PlanQuestion
import dev.helm.planner.settings.AppSettings
import dev.helm.planner.settings.BackendConfig
import dev.helm.planner.settings.Credential
import dev.helm.planner.sync.FeedState
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test

class ConnectionStatusTest {
    private val paired = AppSettings(BackendConfig("http://server", Credential.AppToken("token")), timezone = "UTC")
    private val question = PlanQuestion(setOf("a1"), 1)

    private fun status(
        settings: AppSettings = paired,
        online: Boolean = true,
        feed: FeedState = FeedState.SYNCED,
        stuck: Boolean = false,
        question: PlanQuestion? = null,
    ) = runBlocking { connectionStatus(flowOf(settings), flowOf(online), flowOf(feed), flowOf(stuck), flowOf(question)).first() }

    @Test
    fun `a stuck change shows once the server is there and not before`() {
        assertEquals(ConnectionStatus.SYNCED, status())
        assertEquals(ConnectionStatus.STUCK, status(stuck = true))
        assertEquals(ConnectionStatus.CONNECTING, status(stuck = true, feed = FeedState.CONNECTING))
        assertEquals(ConnectionStatus.ERROR, status(stuck = true, feed = FeedState.ERROR))
        assertEquals(ConnectionStatus.OFFLINE, status(stuck = true, online = false))
        assertEquals(ConnectionStatus.LOCAL, status(settings = paired.copy(backend = null), stuck = true))
    }

    @Test
    fun `an unknown plan is said before a stuck change, but not without a connection`() {
        assertEquals(ConnectionStatus.UNKNOWN_PLAN, status(question = question, stuck = true))
        assertEquals(ConnectionStatus.OFFLINE, status(question = question, online = false))
        assertEquals(ConnectionStatus.UNAUTHORIZED, status(question = question, feed = FeedState.UNAUTHORIZED))
        assertEquals(ConnectionStatus.LOCAL, status(settings = paired.copy(backend = null), question = question))
    }
}
