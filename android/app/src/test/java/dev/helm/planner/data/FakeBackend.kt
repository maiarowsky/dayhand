package dev.helm.planner.data

import dev.helm.planner.data.local.Mutations
import dev.helm.planner.data.remote.HttpResponse
import dev.helm.planner.data.remote.HttpTaskRemote
import dev.helm.planner.data.remote.HttpTransport
import dev.helm.planner.data.remote.RemoteEvent
import dev.helm.planner.data.remote.RemoteJson
import kotlinx.coroutines.flow.first
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

/**
 * The backend's app API as far as the phone's sync uses it, held in memory and answering like the Convex HTTP API:
 * `add` is idempotent by `clientId`, a repeating task that is done gets its next occurrence, a task it does not have is
 * refused with a code, and arguments it does not know are an error without one. Another [deployment] does not take this
 * one's ids for task ids.
 */
class FakeBackend(private val deployment: String = "a") : HttpTransport {
    private val stored = linkedMapOf<String, JsonObject>()
    private val storedProjects = linkedMapOf<String, JsonObject>()
    private var ids = 0
    private var time = 1_000L

    /** Answers instead of the function while the server has a problem; null lets the function run. */
    var trouble: (path: String, args: JsonObject) -> HttpResponse? = { _, _ -> null }

    var timezone = "Europe/London"

    /** Every function called, in order. */
    val called = mutableListOf<String>()

    val remote = HttpTaskRemote("http://server", "token", transport = this)
    val titles: List<String> get() = stored.values.map { it.getValue("title").jsonPrimitive.content }
    val projectNames: List<String> get() = storedProjects.values.map { it.getValue("name").jsonPrimitive.content }

    suspend fun snapshot() = remote.events().first() as RemoteEvent.Snapshot

    fun task(title: String): JsonObject = stored.values.single { it["title"] == JsonPrimitive(title) }

    fun idOf(title: String): String = task(title).getValue("id").jsonPrimitive.content

    fun projectOf(title: String): String? =
        task(title)["projectId"]?.let { storedProjects.getValue(it.jsonPrimitive.content) }?.getValue("name")?.jsonPrimitive?.content

    /** A task made by an agent or on another device; by default without a `clientId`. */
    fun make(title: String, fields: JsonObject = JsonObject(emptyMap())): String =
        insert(JsonObject(fields + ("title" to JsonPrimitive(title)))).getValue("id").jsonPrimitive.content

    fun makeProject(name: String, archived: Boolean = false): String = insertProject(buildJsonObject {
        put("name", name)
        if (archived) put("archivedAt", 5)
    }).getValue("id").jsonPrimitive.content

    /** A change made on another device; a null value clears the field. */
    fun change(id: String, vararg fields: Pair<String, JsonElement>) {
        patch(id, fields.toMap())
    }

    /** Gone for good, as after 30 days in the trash. */
    fun purge(id: String) {
        stored.remove(id)
    }

    override suspend fun postJson(url: String, token: String, body: String): HttpResponse {
        val request = Json.parseToJsonElement(body).jsonObject
        val path = request.getValue("path").jsonPrimitive.content
        val args = request.getValue("args").jsonArray.single().jsonObject
        called += path
        trouble(path, args)?.let { return it }
        return try {
            HttpResponse(200, buildJsonObject { put("status", "success"); put("value", run(path, args)) }.toString())
        } catch (e: Refusal) {
            refused(e.code, e.message.orEmpty())
        }
    }

    private fun run(path: String, args: JsonObject): JsonElement = when (path) {
        RemoteJson.QUERY_TASKS -> JsonArray(stored.values.filter { "deletedAt" !in it })
        RemoteJson.QUERY_TRASH -> JsonArray(stored.values.filter { "deletedAt" in it })
        RemoteJson.QUERY_PROJECTS -> JsonArray(storedProjects.values.toList())
        RemoteJson.QUERY_SETTINGS -> buildJsonObject { put("timezone", timezone) }
        RemoteJson.QUERY_TASK -> buildJsonObject { put("task", load(args)); put("history", JsonArray(emptyList())) }
        Mutations.ADD -> add(args)
        Mutations.UPDATE -> {
            (args["projectId"] as? JsonPrimitive)?.takeIf { it.isString }?.let { id ->
                val project = storedProjects[id.content] ?: throw Refusal("not_found", "Project \"${id.content}\" not found")
                if ("archivedAt" in project && load(args)["projectId"] != id) throw Refusal("invalid_argument", "Project is archived")
            }
            patch(idIn(args), args - "taskId" - "clientId")
        }
        Mutations.COMPLETE -> buildJsonObject { put("task", complete(load(args))) }
        Mutations.SET_STATUS -> patch(idIn(args), mapOf("status" to args.getValue("status"), "completedAt" to JsonNull))
        Mutations.ARCHIVE -> patch(idIn(args), mapOf("archivedAt" to JsonPrimitive(time)))
        Mutations.SOFT_DELETE -> patch(idIn(args), mapOf("deletedAt" to JsonPrimitive(time)))
        Mutations.RESTORE -> patch(idIn(args), mapOf("deletedAt" to JsonNull))
        Mutations.SET_NOW -> setNow(args)
        "app:addProject" -> buildJsonObject {
            put("project", storedProjects.values.firstOrNull { it["clientId"] == args["clientId"] } ?: insertProject(args))
        }
        "app:updateProject" -> updateProject(args)
        else -> throw IllegalStateException("not in this fake: $path")
    }

    private fun add(args: JsonObject): JsonObject {
        val unknown = args.keys - ADD_ARGS
        check(unknown.isEmpty()) { "arguments the backend does not take: $unknown" }
        stored.values.firstOrNull { it["clientId"] == args["clientId"] }?.let { return it }
        args["projectId"]?.let { if (it.jsonPrimitive.content !in storedProjects) throw Refusal("not_found", "Project not found") }
        return insert(args)
    }

    /** The next occurrence has no `clientId` and one less to `count`; the task that is done keeps its repeat rule. */
    private fun complete(task: JsonObject): JsonObject {
        if (task["status"] == DONE) return task
        task["repeat"]?.jsonObject?.let { rule ->
            val left = rule["count"]?.let { mapOf("count" to JsonPrimitive(it.jsonPrimitive.int - 1)) }.orEmpty()
            insert(task - "clientId" - "status" - "isNow" - "ref" - "createdAt" - "updatedAt" + ("repeat" to JsonObject(rule + left)))
        }
        return patch(task.getValue("id").jsonPrimitive.content, mapOf("status" to DONE, "completedAt" to JsonPrimitive(time)))
    }

    private fun insert(fields: Map<String, JsonElement>): JsonObject {
        val id = "$deployment${++ids}"
        val now = JsonPrimitive(++time)
        val defaults = mapOf("status" to TODO, "isNow" to JsonPrimitive(false), "ref" to JsonPrimitive(ids), "createdAt" to now, "updatedAt" to now)
        return JsonObject(defaults + fields + ("id" to JsonPrimitive(id))).also { stored[id] = it }
    }

    private fun insertProject(fields: JsonObject): JsonObject {
        val id = "$deployment-project-${++ids}"
        val now = JsonPrimitive(++time)
        val defaults = mapOf("position" to JsonPrimitive(ids), "createdAt" to now, "updatedAt" to now)
        return JsonObject(defaults + fields + ("id" to JsonPrimitive(id))).also { storedProjects[id] = it }
    }

    private fun updateProject(args: JsonObject): JsonObject {
        val id = args.getValue("projectId").jsonPrimitive.content
        val project = storedProjects[id] ?: throw Refusal("not_found", "Project not found")
        val archivedAt = mapOf("archivedAt" to JsonPrimitive(++time)).filter { args["archived"] == JsonPrimitive(true) }
        return JsonObject(project + (args - "projectId" - "clientId" - "archived") + archivedAt).also { storedProjects[id] = it }
    }

    private fun patch(id: String, fields: Map<String, JsonElement>): JsonObject {
        val changed = load(id) + fields + ("updatedAt" to JsonPrimitive(++time))
        return JsonObject(changed.filterValues { it != JsonNull }).also { stored[id] = it }
    }

    private fun setNow(args: JsonObject): JsonElement {
        val target = args.getValue("taskId").takeIf { it != JsonNull }?.let { idIn(args) }
        target?.let(::load)
        stored.filterValues { it["isNow"] == JsonPrimitive(true) }.keys.toList().forEach { patch(it, mapOf("isNow" to JsonPrimitive(false))) }
        return target?.let { patch(it, mapOf("isNow" to JsonPrimitive(true), "status" to JsonPrimitive("doing"))) } ?: JsonNull
    }

    private fun idIn(args: JsonObject) = args.getValue("taskId").jsonPrimitive.content

    private fun load(args: JsonObject): JsonObject = load(idIn(args))

    private fun load(id: String): JsonObject {
        if (!id.startsWith(deployment)) throw Refusal("invalid_argument", "taskId must be a task id, got \"$id\"")
        return stored[id] ?: throw Refusal("not_found", "Task $id not found")
    }

    private class Refusal(val code: String, message: String) : Exception(message)

    companion object {
        private val TODO = JsonPrimitive("todo")
        private val DONE = JsonPrimitive("done")
        private val ADD_ARGS = setOf(
            "title", "note", "dueDate", "dueTime", "status", "resumeNote", "repeat", "links", "checklist", "reminders",
            "acceptance", "plan", "blockedReason", "projectId", "clientId",
        )

        /** A function that crashed, ran out of time or belongs to a paused deployment: an error without a code. */
        val SERVER_ERROR = HttpResponse(HttpTaskRemote.UDF_FAILED, """{"status":"error","errorMessage":"[Request ID: 1f2e] Server Error"}""")

        /** A refusal by the backend's own rules. */
        fun refused(code: String, message: String) = HttpResponse(
            HttpTaskRemote.UDF_FAILED,
            buildJsonObject {
                put("status", "error")
                put("errorMessage", message)
                put("errorData", buildJsonObject { put("code", code); put("message", message) })
            }.toString(),
        )
    }
}
