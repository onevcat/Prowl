package com.onevcat.prowl.mirror

import com.google.gson.JsonObject

/**
 * The Agent Profiles of a Mac that exists only in memory, for the demo Host (docs-ai 099). It
 * answers the Profile commands in the JSON shape of the Mac's `prowl` command, with the rules a
 * client must handle: the revision test and the confirmation of an unrestricted Profile.
 */
internal class DemoProfileStore(initial: List<JsonObject> = DemoContent.profiles.map { it.json }) {
    private data class Entry(
        val id: String,
        val name: String,
        val runtime: String,
        val model: String? = null,
        val effort: String? = null,
        val mode: String = STANDARD,
        /** Counts the changes; the `revision` token of the demo Mac. */
        val version: Int = 1,
    ) {
        val revision get() = "demo-$version"
        val json
            get() = obj(
                "id" to id, "name" to name, "enabled" to true, "runtime" to runtime,
                "availability" to obj("status" to "available"), "model" to model, "reasoning_effort" to effort,
                "revision" to revision, "execution_mode" to mode, "effective_execution_mode" to mode,
                "has_advanced" to false,
            )
    }

    private val entries = initial.map {
        Entry(
            it.string("id"), it.string("name"), it.string("runtime"), it.optionalString("model"),
            it.optionalString("reasoning_effort"), it.optionalString("execution_mode") ?: STANDARD,
            it.optionalString("revision")?.removePrefix("demo-")?.toIntOrNull() ?: 1,
        )
    }.toMutableList()

    /** The stored Profiles, as `profiles` lists them. */
    val profiles: List<JsonObject> get() = entries.map { it.json }

    fun profile(id: String): JsonObject? = entries.firstOrNull { it.id == id }?.json

    /**
     * Answers one command: [kind] is the command key, such as `profilesAdd`, and [args] its `_0`
     * object. Null when [kind] is not a Profile command.
     */
    fun handle(kind: String, args: JsonObject): JsonObject? = when (kind) {
        "profiles" -> ok("profiles", obj("profiles" to profiles))
        "profilesRuntimes" -> ok("profiles.runtimes", obj("count" to runtimes.size, "runtimes" to runtimes))
        "profilesAdd" -> add(args)
        "profilesUpdate" -> update(args)
        else -> null
    }

    private fun add(args: JsonObject): JsonObject {
        val command = "profiles.add"
        val id = args.optionalString("id") ?: return failure(command, "INVALID_ARGUMENT", "id is required.")
        entries.firstOrNull { it.id == id }?.let { return ok(command, obj("profile" to it.json, "created" to false)) }
        var profile = when (val sourceID = args.optionalString("duplicate_of")) {
            null -> {
                val runtime = args.optionalString("runtime")?.takeIf { it in runtimeNames }
                    ?: return failure(command, "INVALID_ARGUMENT", "runtime must be one of the runtimes of this Mac.")
                Entry(id, "", runtime)
            }
            else -> {
                val source = entries.firstOrNull { it.id == sourceID }
                    ?: return failure(command, "PROFILE_NOT_FOUND", "No Agent Profile has the ID of duplicate_of.")
                if (source.revision != args.optionalString("source_revision")) return conflict(command)
                source.copy(id = id, name = "${source.name} Copy", version = 1)
            }
        }
        profile = apply(args, profile)
        if (profile.name.isEmpty()) return failure(command, "INVALID_ARGUMENT", "name is required.")
        confirmation(command, profile, args)?.let { return it }
        entries += profile
        return ok(command, obj("profile" to profile.json, "created" to true))
    }

    private fun update(args: JsonObject): JsonObject {
        val command = "profiles.update"
        val index = entries.indexOfFirst { it.id == args.optionalString("id") }
        if (index < 0) return failure(command, "PROFILE_NOT_FOUND", "No Agent Profile has this ID.")
        if (entries[index].revision != args.optionalString("base_revision")) return conflict(command)
        val profile = apply(args, entries[index])
        if (profile.name.isEmpty()) return failure(command, "INVALID_ARGUMENT", "name must not be blank.")
        confirmation(command, profile, args)?.let { return it }
        entries[index] = profile.copy(version = profile.version + 1)
        return ok(command, obj("profile" to entries[index].json))
    }

    private companion object {
        const val STANDARD = "standard"
        const val UNRESTRICTED = "unrestricted"

        val runtimeNames = mapOf("claude" to "Claude Code", "codex" to "Codex")

        val runtimes = listOf(
            runtime("claude", listOf("claude-opus-5-5", "claude-sonnet-5-5"), listOf("low", "medium", "high", "xhigh", "max")),
            runtime("codex", listOf("gpt-6-luna", "gpt-5.6-sol"), listOf("low", "medium", "high", "xhigh")),
        )

        fun runtime(id: String, models: List<String>, efforts: List<String>) = obj(
            "runtime" to id, "name" to runtimeNames[id], "availability" to obj("status" to "available"),
            "supports_model" to true, "supports_reasoning_effort" to true,
            "execution_modes" to listOf(STANDARD, UNRESTRICTED),
            "models" to models.map { obj("id" to it) }, "reasoning_efforts" to efforts,
        )

        /** The Mac trims text and stores an empty model or effort as "not set". */
        fun apply(args: JsonObject, profile: Entry): Entry {
            fun optional(key: String, old: String?) =
                if (args.has(key)) args.optionalString(key)?.trim()?.ifEmpty { null } else old
            return profile.copy(
                name = args.optionalString("name")?.trim() ?: profile.name,
                model = optional("model", profile.model),
                effort = optional("reasoning_effort", profile.effort),
                mode = args.optionalString("execution_mode") ?: profile.mode,
            )
        }

        fun confirmation(command: String, profile: Entry, args: JsonObject): JsonObject? {
            if (profile.mode != UNRESTRICTED || args.optionalFlag("confirm_unrestricted") == true) return null
            return obj(
                "ok" to false, "command" to command,
                "error" to obj(
                    "code" to "UNRESTRICTED_NEEDS_CONFIRMATION",
                    "message" to "This Agent Profile runs unrestricted. Repeat the request with the confirmation.",
                    "details" to obj("effective_execution_mode" to UNRESTRICTED, "cause" to "execution_mode"),
                ),
            )
        }

        fun conflict(command: String) = failure(
            command, "PROFILE_CONFLICT", "The Agent Profile changed after it was read. Read it again, then repeat the change.",
        )

        fun ok(command: String, data: JsonObject) = obj("ok" to true, "command" to command, "data" to data)

        fun failure(command: String, code: String, message: String) =
            obj("ok" to false, "command" to command, "error" to obj("code" to code, "message" to message))
    }
}
