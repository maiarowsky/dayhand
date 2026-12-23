package dev.helm.planner.ui.connect

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.compose.viewModel
import dev.helm.planner.R
import dev.helm.planner.data.TaskRepository
import dev.helm.planner.ui.common.LocalPlanChoice
import dev.helm.planner.ui.components.ButtonTone
import dev.helm.planner.ui.components.HelmDialog
import dev.helm.planner.ui.components.TextAction
import dev.helm.planner.ui.theme.helmType
import dev.helm.planner.ui.theme.palette
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

object UnknownPlanTags {
    const val SEND = "unknown-plan-send"
    const val REMOVE = "unknown-plan-remove"
    const val REMOVE_CONFIRM = "unknown-plan-remove-confirm"
}

/** Where the owner's answer to [TaskRepository.planQuestion] is. */
enum class PlanAnswer { OPEN, WORKING, FAILED }

class UnknownPlanViewModel(private val repository: TaskRepository, private val onAnswered: () -> Unit) : ViewModel() {
    private val _answer = MutableStateFlow(PlanAnswer.OPEN)
    val answer: StateFlow<PlanAnswer> = _answer.asStateFlow()

    fun send() = give { repository.sendUnknown() }
    fun remove() = give { repository.removeUnknown() }

    private fun give(answer: suspend () -> Unit) {
        if (_answer.value == PlanAnswer.WORKING) return
        _answer.value = PlanAnswer.WORKING
        viewModelScope.launch {
            _answer.value = try {
                answer()
                onAnswered()
                PlanAnswer.OPEN
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                PlanAnswer.FAILED
            }
        }
    }
}

/**
 * Asks over any screen what to do with the tasks when the server knows none of them. "Decide later" closes the
 * question until the status line's button ([LocalPlanChoice]) opens it again; until an answer the phone takes nothing
 * from that server.
 */
@Composable
fun UnknownPlanHost(repository: TaskRepository, onAnswered: () -> Unit, content: @Composable () -> Unit) {
    val model = viewModel(key = "unknown-plan") { UnknownPlanViewModel(repository, onAnswered) }
    val question by repository.planQuestion.collectAsStateWithLifecycle()
    val answer by model.answer.collectAsStateWithLifecycle()
    var later by rememberSaveable { mutableStateOf(false) }
    CompositionLocalProvider(LocalPlanChoice provides { later = false }) {
        content()
        question?.takeUnless { later }?.let {
            UnknownPlanDialog(it.count, answer, onSend = model::send, onRemove = model::remove, onLater = { later = true })
        }
    }
}

/** Removing asks once more: the phone may hold the only copy. */
@Composable
internal fun UnknownPlanDialog(tasks: Int, answer: PlanAnswer, onSend: () -> Unit, onRemove: () -> Unit, onLater: () -> Unit) {
    var removing by rememberSaveable { mutableStateOf(false) }
    if (removing) {
        HelmDialog(
            title = stringResource(R.string.unknown_plan_remove_title),
            onDismiss = { removing = false },
            confirm = stringResource(R.string.unknown_plan_remove),
            onConfirm = onRemove,
            dismiss = stringResource(R.string.cancel),
            destructive = true,
            confirmTag = UnknownPlanTags.REMOVE_CONFIRM,
        ) {
            Text(stringResource(R.string.unknown_plan_remove_text), style = helmType.body)
        }
        return
    }
    HelmDialog(
        title = stringResource(R.string.unknown_plan_title),
        onDismiss = onLater,
        confirm = stringResource(R.string.unknown_plan_send),
        onConfirm = onSend,
        dismiss = stringResource(R.string.unknown_plan_later),
        confirmEnabled = answer != PlanAnswer.WORKING,
        confirmTag = UnknownPlanTags.SEND,
    ) {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(stringResource(R.string.unknown_plan_text, tasks), style = helmType.body)
            Text(stringResource(R.string.unknown_plan_hint), style = helmType.body)
            if (answer == PlanAnswer.FAILED) Text(stringResource(R.string.unknown_plan_failed), style = helmType.body, color = palette.danger)
            TextAction(
                stringResource(R.string.unknown_plan_remove),
                onClick = { removing = true },
                modifier = Modifier.testTag(UnknownPlanTags.REMOVE),
                enabled = answer != PlanAnswer.WORKING,
                tone = ButtonTone.Danger,
            )
        }
    }
}
