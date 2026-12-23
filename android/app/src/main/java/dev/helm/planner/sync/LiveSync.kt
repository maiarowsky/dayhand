package dev.helm.planner.sync

import dev.helm.planner.data.TaskRepository
import dev.helm.planner.data.remote.RemoteEvent
import dev.helm.planner.data.remote.TaskFeed
import dev.helm.planner.settings.BackendConfig
import dev.helm.planner.settings.SettingsStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update

/** What the server connection is doing, for the status line on the Today screen. */
enum class FeedState { NOT_CONFIGURED, CONNECTING, SYNCED, UNAUTHORIZED, ERROR }

/**
 * While the app is in the foreground, keeps one feed per backend configuration open and writes
 * every snapshot to Room. The Convex client reconnects by itself after a network loss, so the
 * feed is not restarted when the network comes and goes.
 */
class LiveSync(
    private val settings: SettingsStore,
    private val repository: TaskRepository,
    private val feedFor: (BackendConfig, CoroutineScope) -> TaskFeed,
) {
    private val _state = MutableStateFlow(FeedState.CONNECTING)
    val state: StateFlow<FeedState> = _state.asStateFlow()
    private val restarts = MutableStateFlow(0)

    /** Opens the feed again for a fresh snapshot, e.g. once the owner answered [TaskRepository.planQuestion]. */
    fun restart() = restarts.update { it + 1 }

    suspend fun run() {
        combine(settings.settings.map { it.backend }.distinctUntilChanged(), restarts) { backend, _ -> backend }
            .collectLatest { backend ->
                // The question is about one connection's snapshot; the next one asks again if it has to.
                repository.dropPlanQuestion()
                if (backend == null) _state.value = FeedState.NOT_CONFIGURED else follow(backend)
            }
    }

    private suspend fun follow(backend: BackendConfig) = coroutineScope {
        _state.value = FeedState.CONNECTING
        val cleared = repository.plansCleared
        feedFor(backend, this).events().collect { event ->
            when (event) {
                is RemoteEvent.Snapshot -> if (repository.applySnapshot(event, cleared)) {
                    settings.applyServer(event, keepLocalChanges = repository.hasPendingSettingsChange())
                    _state.value = FeedState.SYNCED
                } else if (repository.planQuestion.value != null) {
                    _state.value = FeedState.SYNCED
                } else {
                    // The server did not say whether it knows the tasks on the phone: ask it again. (Or the phone was just
                    // emptied for another server, whose feed takes over.)
                    _state.value = FeedState.ERROR
                    delay(RECHECK_MS)
                    restart()
                }
                RemoteEvent.Unauthorized -> _state.value = FeedState.UNAUTHORIZED
                is RemoteEvent.Failed -> _state.value = FeedState.ERROR
            }
        }
    }

    private companion object {
        const val RECHECK_MS = 30_000L
    }
}
