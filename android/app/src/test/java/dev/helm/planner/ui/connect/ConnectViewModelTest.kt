package dev.helm.planner.ui.connect

import android.app.Application
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.WorkManager
import dev.helm.planner.AppContainer
import dev.helm.planner.auth.ConnectError
import dev.helm.planner.auth.PairReply
import dev.helm.planner.auth.PairingApi
import dev.helm.planner.auth.PlanReplace
import dev.helm.planner.data.FakeBackend
import dev.helm.planner.data.local.Mutations
import dev.helm.planner.sample.SamplePlan
import dev.helm.planner.settings.BackendConfig
import dev.helm.planner.settings.Credential
import dev.helm.planner.sync.OutboxProcessor
import java.time.LocalDate
import java.time.ZoneId
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowNetworkCapabilities

/** What happens to the plan of one server while the phone connects to another, and to what is added in between. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class ConnectViewModelTest {
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val container = AppContainer(context)
    private val repository = container.repository
    private val oldServer = FakeBackend()

    /** What the user does while the new server checks the code. */
    private var meanwhile: suspend () -> Unit = {}
    private val pairingApi = PairingApi { url, _ ->
        meanwhile()
        val server = url.removeSuffix("/auth/pair")
        PairReply(200, """{"deviceId":"new","deviceName":"Phone","deviceToken":"helmdev_c.d","convexUrl":"$server"}""")
    }
    private val viewModel by lazy { ConnectViewModel(container, "Phone", pairingApi = pairingApi) }

    @Before
    fun pairWithTheOldServer() = runBlocking {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        // Takes every request to send in the background and runs none.
        if (!WorkManager.isInitialized()) WorkManager.initialize(context, Configuration.Builder().setExecutor {}.setTaskExecutor {}.build())
        val connectivity = context.getSystemService(ConnectivityManager::class.java)
        val internet = ShadowNetworkCapabilities.newInstance()
        shadowOf(internet).addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        shadowOf(connectivity).setNetworkCapabilities(connectivity.activeNetwork, internet)
        container.settings.saveDevice(OLD, OLD_DEVICE)
    }

    @After
    fun close() = runBlocking {
        container.settings.forgetDevice(revoked = false)
        container.database.close()
        Dispatchers.resetMain()
    }

    private suspend fun add(title: String) = repository.add(title, null, null, null).localId
    private suspend fun titles() = container.database.tasks().all().map { it.title }.sorted()
    private suspend fun waiting() = container.database.outbox().all().map { it.mutation }

    /** The background sender, which goes on with the old server meanwhile. */
    private suspend fun send() = OutboxProcessor(container.outboxStore, oldServer.remote).drain()

    /** Where connecting stands once it stops working on it. */
    private suspend fun result() = withTimeout(10_000) { viewModel.state.first { it != ConnectPhase.Working } }

    private suspend fun connectAndAgree(): ConnectPhase {
        viewModel.connect(NEW, CODE)
        assertTrue(result() is ConnectPhase.ConfirmReplace)
        viewModel.confirmReplace()
        return result()
    }

    /** The background sender and the live feed take their server from the settings, so nothing reaches the new one. */
    private suspend fun assertStoppedWithTheOldServer(phase: ConnectPhase) {
        assertEquals(ConnectPhase.Failed(ConnectError.PLAN_CHANGED), phase)
        assertEquals(BackendConfig(OLD, OLD_DEVICE), container.settings.current().backend)
    }

    @Test fun thePlanIsReplacedAsAgreed() = runBlocking {
        add("Water the plants")
        assertEquals(ConnectPhase.Connected, connectAndAgree())
        assertEquals(NEW, container.settings.current().backend?.url)
        assertTrue(titles().isEmpty())
        assertTrue(waiting().isEmpty())
    }

    @Test fun theQuestionSaysWhenTheOldServerDoesNotKnowThePlanAndTheNewOneStartsAfresh() = runBlocking {
        add("Water the plants")
        container.settings.setPlanUnknown(true)
        viewModel.connect(NEW, CODE)
        assertEquals(ConnectPhase.ConfirmReplace(PlanReplace(OLD, NEW, tasks = 1, pending = 1, onlyCopies = true)), result())
        viewModel.confirmReplace()
        assertEquals(ConnectPhase.Connected, result())
        add("Buy bread")
        assertEquals(false, repository.planMark().onlyCopies)
    }

    @Test fun aTaskAddedAfterAgreeingStopsTheConnection() = runBlocking {
        add("Water the plants")
        meanwhile = { add("Buy bread") }
        assertStoppedWithTheOldServer(connectAndAgree())
        assertEquals(listOf("Buy bread", "Water the plants"), titles())
        assertEquals(listOf(Mutations.ADD, Mutations.ADD), waiting())
    }

    @Test fun aTaskChangedAfterAgreeingStopsTheConnection() = runBlocking {
        val id = add("Water the plants")
        meanwhile = { repository.rename(id, "Water the plants twice") }
        assertStoppedWithTheOldServer(connectAndAgree())
        assertEquals(listOf("Water the plants twice"), titles())
        assertEquals(listOf(Mutations.ADD, Mutations.UPDATE), waiting())
    }

    @Test fun aChangeTheOldServerAlreadyTookStopsTheConnectionToo() = runBlocking {
        val id = add("Water the plants")
        send()
        meanwhile = {
            repository.rename(id, "Water the plants twice")
            send()
        }
        assertStoppedWithTheOldServer(connectAndAgree())
        assertEquals(listOf("Water the plants twice"), titles())
        assertTrue(waiting().isEmpty())
    }

    @Test fun aTaskAddedWhileTheQuestionIsOpenIsNotPartOfTheAnswer() = runBlocking {
        add("Water the plants")
        viewModel.connect(NEW, CODE)
        assertTrue(result() is ConnectPhase.ConfirmReplace)
        add("Buy bread")
        viewModel.confirmReplace()
        assertStoppedWithTheOldServer(result())
        assertEquals(listOf("Buy bread", "Water the plants"), titles())
    }

    @Test fun aTaskAddedToAnEmptyPlanMeanwhileDoesNotGoToAnotherServer() = runBlocking {
        meanwhile = { add("Buy bread") }
        viewModel.connect(NEW, CODE)
        assertStoppedWithTheOldServer(result())
        assertEquals(listOf("Buy bread"), titles())
        assertEquals(listOf(Mutations.ADD), waiting())
    }

    @Test fun theSamplePlanRaisesNoQuestionAndStaysWhenTheConnectionStops() = runBlocking {
        val sample = SamplePlan.tasks(LocalDate.parse("2026-10-22"), 600_000, ZoneId.of("Europe/London")) { it.name }
        repository.loadSample(sample, SamplePlan.projects(600_000) { it.name })
        meanwhile = { add("Buy bread") }
        viewModel.connect(NEW, CODE)
        assertStoppedWithTheOldServer(result())
        assertEquals(sample.size + 1, titles().size)
    }

    @Test fun aTaskAddedWhileConnectingToTheSameServerIsKept() = runBlocking {
        add("Water the plants")
        meanwhile = { add("Buy bread") }
        viewModel.connect(OLD, CODE)
        assertEquals(ConnectPhase.Connected, result())
        assertEquals(listOf("Buy bread", "Water the plants"), titles())
        assertEquals(listOf(Mutations.ADD, Mutations.ADD), waiting())
    }

    private companion object {
        const val OLD = "https://old-one.example"
        const val NEW = "https://new-one.example"
        const val CODE = "E6M8-FE02-XSNT"
        val OLD_DEVICE = Credential.Device(OLD, "old", "Phone", "helmdev_a.b")
    }
}
