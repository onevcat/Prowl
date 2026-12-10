package com.onevcat.prowl.mirror

import com.google.gson.JsonObject
import java.io.IOException
import kotlinx.coroutines.CancellationException

/**
 * Binds the sends of one request to one run of the Host (docs-ai 099). The first send records
 * the run of the connection it goes out on. A repeat goes out only on a connection of that
 * run: the Host keeps the first result of a request ID for one run, so on another run the same
 * ID would be a second write.
 */
class CommandRun {
    var id: String? = null
}

/** The connection belongs to another run of the Host than the one the command is bound to. */
class HostRestartedException : IOException("Prowl on the Mac started again before it confirmed the command.")

/** What Profile and project setup need from the roster connection to one Mac (docs-ai 099). */
class SetupChannel(
    /**
     * Sends one command with this request ID and returns the CLI JSON of the Host. With a
     * `run`, the command goes out only on a connection of the Host run that the first send with
     * that `run` went to; on another run it throws [HostRestartedException] and sends nothing.
     */
    val send: suspend (command: JsonObject, requestID: String, run: CommandRun?) -> JsonObject,
    /** Opens the connection again when it is not ready. True when it is ready after that. */
    val reconnect: suspend () -> Boolean,
)

/** The state of a setup list that is read from the Mac. */
internal sealed interface SetupLoad {
    data object Loading : SetupLoad
    data class Failed(val reason: String) : SetupLoad
    data object Loaded : SetupLoad
}

/** How a setup write ended. A cancelled write throws [CancellationException]. */
sealed interface WriteOutcome {
    /** The Host answered, with a result or a refusal. */
    data class Answered(val response: JsonObject) : WriteOutcome

    /**
     * The response was lost and the Host started again since. The same request ID gives no
     * first result there, so the write is not repeated: the caller reads and compares.
     */
    data object HostRestarted : WriteOutcome

    /** The response was lost and the Host is not reachable now. */
    data object Unreachable : WriteOutcome
}

/**
 * Sends a setup write and repeats it by the rules of docs-ai 099: a repeat goes out only when
 * the new connection belongs to the Host run that got the request, so the same ID gives the
 * first result and no second write.
 */
suspend fun SetupChannel.write(command: JsonObject, requestID: String): WriteOutcome {
    // The connection tests the run at the moment of each send. A test here would be too early:
    // a send can open a new connection first, for example after a timeout.
    val run = CommandRun()
    // The first send, and two repeats after lost responses.
    repeat(3) {
        try {
            return WriteOutcome.Answered(send(command, requestID, run))
        } catch (e: CancellationException) {
            throw e
        } catch (e: HostRestartedException) {
            return WriteOutcome.HostRestarted
        } catch (e: Exception) {
            if (!reconnect()) return WriteOutcome.Unreachable
        }
    }
    return WriteOutcome.Unreachable
}

/** A read. It has a new request ID each time and is never repeated by itself. */
suspend fun SetupChannel.read(command: JsonObject): JsonObject =
    when (val answer = SetupAnswer.parse(send(command, uuid(), null))) {
        is SetupAnswer.Success -> answer.data
        is SetupAnswer.Rejected -> throw IOException(answer.message)
    }

/** The answer of the Host to one setup command. */
sealed interface SetupAnswer {
    data class Success(val data: JsonObject) : SetupAnswer

    /**
     * A refusal. [details] can carry `cause` (`UNRESTRICTED_NEEDS_CONFIRMATION`), `path` and
     * `reason` (`FOLDER_NEEDS_MAC`: `denied`, `no_answer` or `not_tried`; an older Mac sends no
     * reason), `expected_root` and `root` (`PROJECT_TARGET_CHANGED`), `added` and `name`
     * (`PROJECTS_FAILED` of `projects add`: the Mac stored the project and its load failed).
     */
    data class Rejected(val code: String?, val message: String, val details: JsonObject = JsonObject()) : SetupAnswer {
        fun detail(key: String) = details.optionalString(key)
    }

    companion object {
        fun parse(response: JsonObject): SetupAnswer {
            val data = response.get("data")?.takeIf { it.isJsonObject }?.asJsonObject
            val error = response.get("error")?.takeIf { it.isJsonObject }?.asJsonObject
            return when {
                response.optionalFlag("ok") == true && data != null -> Success(data)
                error != null -> Rejected(
                    error.optionalString("code"),
                    error.optionalString("message") ?: "The Mac refused the request.",
                    error.get("details")?.takeIf { it.isJsonObject }?.asJsonObject ?: JsonObject(),
                )
                else -> throw IOException("The Mac returned a result that this app cannot read.")
            }
        }
    }
}

/** The setup commands of docs-ai 099. Their bodies accept only the keys they name. */
object SetupCommands {
    /** Capabilities that gate the setup screens. */
    const val PROFILE_EDIT = "profile-edit-v1"
    const val PROJECT_ADD = "project-add-v1"

    fun profilesRuntimes() = obj("profilesRuntimes" to obj("_0" to obj()))

    fun profilesAdd(
        id: String,
        name: String? = null,
        runtime: String? = null,
        model: String? = null,
        reasoningEffort: String? = null,
        executionMode: String? = null,
        duplicateOf: String? = null,
        sourceRevision: String? = null,
        confirmUnrestricted: Boolean? = null,
    ) = obj(
        "profilesAdd" to obj(
            "_0" to obj(
                "id" to id, "name" to name, "runtime" to runtime, "model" to model,
                "reasoning_effort" to reasoningEffort, "execution_mode" to executionMode,
                "duplicate_of" to duplicateOf, "source_revision" to sourceRevision,
                "confirm_unrestricted" to confirmUnrestricted,
            )
        )
    )

    /** Only the fields that are present change. An empty model or effort clears the field. */
    fun profilesUpdate(
        id: String,
        baseRevision: String,
        name: String? = null,
        model: String? = null,
        reasoningEffort: String? = null,
        executionMode: String? = null,
        confirmUnrestricted: Boolean? = null,
    ) = obj(
        "profilesUpdate" to obj(
            "_0" to obj(
                "id" to id, "base_revision" to baseRevision, "name" to name, "model" to model,
                "reasoning_effort" to reasoningEffort, "execution_mode" to executionMode,
                "confirm_unrestricted" to confirmUnrestricted,
            )
        )
    )

    fun projectsSuggest() = obj("projectsSuggest" to obj("_0" to obj()))

    /** Without a path, the home folder of the Mac. */
    fun foldersList(path: String? = null) = obj("foldersList" to obj("_0" to obj("path" to path)))

    fun projectsResolve(path: String) = obj("projectsResolve" to obj("_0" to obj("path" to path)))

    fun projectsAdd(path: String, expectedRoot: String) =
        obj("projectsAdd" to obj("_0" to obj("path" to path, "expected_root" to expectedRoot)))
}
