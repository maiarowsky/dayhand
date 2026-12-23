package dev.helm.planner.ui.today

import dev.helm.planner.data.PlanQuestion
import dev.helm.planner.data.local.Task
import dev.helm.planner.domain.AgentWork
import dev.helm.planner.domain.HelmDates
import dev.helm.planner.domain.TodaySections
import dev.helm.planner.settings.AppSettings
import dev.helm.planner.sync.FeedState
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.combine

/**
 * The connection line at the top of Today and in Settings; [LOCAL] is "on this phone only", without a server. [STUCK] is
 * connected, with changes the server keeps failing to take; [UNKNOWN_PLAN] is connected to a server that knows none of
 * the tasks on the phone, which waits for the owner's choice.
 */
enum class ConnectionStatus { SYNCED, STUCK, CONNECTING, OFFLINE, LOCAL, UNAUTHORIZED, UNKNOWN_PLAN, ERROR }

/** What the user should know about the server connection, most important first. */
fun connectionStatus(
    settings: Flow<AppSettings>,
    online: Flow<Boolean>,
    feed: Flow<FeedState>,
    hasStuckChanges: Flow<Boolean>,
    planQuestion: Flow<PlanQuestion?>,
): Flow<ConnectionStatus> = combine(settings, online, feed, hasStuckChanges, planQuestion) { s, isOnline, state, stuck, question ->
    when {
        // A phone the server signed out says so until it is paired again.
        s.backend == null -> if (s.pairingLost) ConnectionStatus.UNAUTHORIZED else ConnectionStatus.LOCAL
        !isOnline -> ConnectionStatus.OFFLINE
        state == FeedState.UNAUTHORIZED -> ConnectionStatus.UNAUTHORIZED
        state == FeedState.ERROR -> ConnectionStatus.ERROR
        question != null -> ConnectionStatus.UNKNOWN_PLAN
        state == FeedState.SYNCED -> if (stuck) ConnectionStatus.STUCK else ConnectionStatus.SYNCED
        else -> ConnectionStatus.CONNECTING
    }
}

data class TodayUiState(
    val sections: TodaySections,
    val connection: ConnectionStatus,
    val pendingChanges: Int,
    /** The sample plan is on the phone: a line says so, with a button that removes it. */
    val sample: Boolean = false,
    /** The zone quick add reads a date phrase in: the server's, or the phone's on this phone only. */
    val timezone: String = HelmDates.DEFAULT_TIMEZONE,
    /** Tasks that cannot go on (a blocked reason or a dependency not done), by local id. */
    val blocked: Map<String, AgentWork.Blocked> = emptyMap(),
    /** The day shown, in days from today: 0 is today, -1 yesterday, 1 tomorrow. */
    val dayOffset: Int = 0,
    /** Every task on the phone, for search. */
    val tasks: List<Task> = emptyList(),
) {
    /** Today, whichever day is shown. */
    val today: String get() = java.time.LocalDate.parse(sections.date).minusDays(dayOffset.toLong()).toString()
}

/** What the user can do on Today; every call changes Room first and queues the server change. */
interface TodayActions {
    fun complete(localId: String) {}
    fun reopen(localId: String) {}
    fun moveTo(localId: String, date: String) {}
    fun archive(localId: String) {}
    fun setNow(localId: String) {}
    fun clearNow() {}
    fun saveResumeNote(localId: String, note: String) {}
    fun add(title: String, dueDate: String?, dueTime: String?, note: String?, projectId: String? = null) {}
    fun openSettings() {}
    fun openTask(localId: String) {}
    fun removeSample() {}

    /** Shows the day [offset] days from today (the arrows in the header; 0 goes back to today). */
    fun showDay(offset: Int) {}
}
