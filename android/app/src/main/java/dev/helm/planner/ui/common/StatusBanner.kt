package dev.helm.planner.ui.common

import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import dev.helm.planner.R
import dev.helm.planner.ui.components.BannerTone
import dev.helm.planner.ui.components.StatusBanner as ToneBanner
import dev.helm.planner.ui.today.ConnectionStatus

/** Asks again what to do with the tasks the server does not know, after "Decide later" (`UnknownPlanHost`). */
val LocalPlanChoice = staticCompositionLocalOf<() -> Unit> { {} }

/**
 * The connection line at the top of Today and the board when it needs a word: offline, changes waiting or stuck,
 * refused token, a server that does not know the plan; a warning or danger tone by how serious it is. On this phone
 * only ([ConnectionStatus.LOCAL]) is a way of using Dayhand, not a problem, so it has no line.
 */
@Composable
fun StatusBanner(status: ConnectionStatus, pending: Int, openSettings: () -> Unit, modifier: Modifier = Modifier) {
    val text = when (status) {
        ConnectionStatus.OFFLINE -> pluralStringResource(R.plurals.status_offline, pending, pending)
        ConnectionStatus.UNAUTHORIZED -> stringResource(R.string.status_unauthorized)
        ConnectionStatus.ERROR -> stringResource(R.string.status_error)
        ConnectionStatus.UNKNOWN_PLAN -> stringResource(R.string.status_unknown_plan)
        ConnectionStatus.STUCK -> pluralStringResource(R.plurals.status_stuck, pending, pending)
        ConnectionStatus.LOCAL -> return
        ConnectionStatus.SYNCED, ConnectionStatus.CONNECTING ->
            if (pending > 0) pluralStringResource(R.plurals.status_sending, pending, pending) else return
    }
    val tone = when (status) {
        ConnectionStatus.UNAUTHORIZED, ConnectionStatus.ERROR -> BannerTone.Danger
        ConnectionStatus.OFFLINE, ConnectionStatus.UNKNOWN_PLAN, ConnectionStatus.STUCK -> BannerTone.Warning
        ConnectionStatus.SYNCED, ConnectionStatus.CONNECTING, ConnectionStatus.LOCAL -> BannerTone.Info
    }
    ToneBanner(
        text = text,
        tone = tone,
        action = when (status) {
            ConnectionStatus.UNAUTHORIZED -> stringResource(R.string.open_settings)
            ConnectionStatus.UNKNOWN_PLAN -> stringResource(R.string.unknown_plan_choose)
            else -> null
        },
        onAction = if (status == ConnectionStatus.UNKNOWN_PLAN) LocalPlanChoice.current else openSettings,
        modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp).then(modifier),
    )
}

/** Says that the tasks on screen are the sample plan, with the one button that removes them all. */
@Composable
fun SampleBanner(onRemove: () -> Unit, modifier: Modifier = Modifier) {
    ToneBanner(
        text = stringResource(R.string.sample_banner),
        tone = BannerTone.Info,
        action = stringResource(R.string.sample_remove),
        onAction = onRemove,
        modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp).then(modifier),
    )
}
