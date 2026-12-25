package dev.helm.planner.data

import dev.helm.planner.data.local.Project
import dev.helm.planner.data.local.Task

/** Related rows read under one Room transaction, never two separately observed versions. */
data class PlanSnapshot(val tasks: List<Task>, val projects: List<Project>)
data class PlanSize(val tasks: Int, val pending: Int, val projects: Int)

/**
 * Tells whether the plan is still the same: equal only while no task or project came or went, the phone queued no change,
 * not even one already sent ([lastChange]), and none of those waiting was sent. An edit that is only on the server does
 * not count: it stays there. With [onlyCopies] the server lacks some of the tasks it had.
 */
data class PlanMark(
    val tasks: Set<String>,
    val projects: Set<String>,
    val pending: Int,
    val lastChange: Long?,
    val onlyCopies: Boolean,
) {
    val size get() = PlanSize(tasks.size, pending, projects.size)
}
class RestoreCapacityExceeded : Exception("project capacity exceeded")
