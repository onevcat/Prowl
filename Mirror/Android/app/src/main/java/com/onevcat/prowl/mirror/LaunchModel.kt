package com.onevcat.prowl.mirror

import com.google.gson.JsonObject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

data class LaunchState(
    val worktrees: List<JsonObject> = emptyList(),
    val profiles: List<JsonObject> = emptyList(),
    val worktree: String = "",
    val profile: String = "",
    val prompt: String = "",
    val loading: Boolean = false,
    val creating: Boolean = false,
    val uncertain: Boolean = false,
    val error: String? = null,
    /**
     * The last load did not get the lists. An empty list after such a load says nothing about
     * the Host, so the screen offers Retry and not "no items".
     */
    val loadFailed: Boolean = false,
    /**
     * The Profile that the person just saved from this device (docs-ai 099). While it is in the
     * list it is the selection, also after a reload and also when it cannot start yet: the screen
     * then says why.
     */
    val pinnedProfile: String? = null,
    /**
     * The worktree of the project that the person just added from this device. While it is in
     * the list it is the selection, also after a reload, and before the project the person
     * started from.
     */
    val pinnedWorktree: String? = null,
    /**
     * The root of a project that the person just added, while no worktree of it is known. A load
     * that lists the project pins its worktree; a load that does not selects nothing, so that
     * the next session does not start in the project the person started from.
     */
    val pinnedRoot: String? = null,
    val created: String? = null,
) {
    val canCreate
        get() =
            !loading &&
                !creating &&
                !uncertain &&
                worktrees.any { it.string("id") == worktree } &&
                profiles.any { it.string("id") == profile && it.canLaunchProfile() } &&
                prompt.toByteArray().size <= Wire.MAX_INPUT
}

/** Session-owned so UI recreation never resets an in-flight or uncertain creation. */
class LaunchModel(
    private val scope: CoroutineScope,
    private val execute: suspend (JsonObject) -> JsonObject,
    private val loadProfile: () -> String? = { null },
    private val saveProfile: (String) -> Unit = {},
    private val choose: (Pane, String?) -> Unit,
) {
    val state = MutableStateFlow(LaunchState())

    fun selectWorktree(id: String) {
        // A choice of the person replaces the project that was just added.
        state.update { it.copy(worktree = id, pinnedWorktree = null, pinnedRoot = null) }
    }

    /** Selects a Profile that the person saved on the Mac from this device. */
    fun pinProfile(id: String) {
        // The selection is the saved Profile at once: a reload that fails cannot start the
        // session with the Profile that was selected before.
        state.update { it.copy(pinnedProfile = id, profile = id) }
    }

    /** Selects a project that the person added on the Mac from this device. */
    fun pinProject(worktree: String?, root: String) {
        // Until a load lists the project, no worktree is selected and no session can start.
        state.update {
            it.copy(pinnedWorktree = worktree, pinnedRoot = root.takeIf { worktree == null }, worktree = worktree.orEmpty())
        }
    }

    /**
     * Ends the pins of a closed New Session. The model lives as long as the Host connection, and
     * the next New Session starts from the usual choice, as on iOS.
     */
    fun clearPins() {
        profileChosen = false
        state.update { it.copy(pinnedProfile = null, pinnedWorktree = null, pinnedRoot = null) }
    }

    /** The person chose the Profile in this New Session; a reload keeps it before the last one started. */
    private var profileChosen = false

    fun selectProfile(id: String) {
        if (state.value.profiles.none { it.string("id") == id && it.canLaunchProfile() }) return
        // A choice of the person replaces the Profile that was just saved.
        profileChosen = true
        state.update { it.copy(profile = id, pinnedProfile = null) }
    }

    fun setPrompt(text: String) {
        state.update { it.copy(prompt = text) }
    }

    fun acknowledgeUnknown() {
        state.update { it.copy(uncertain = false, error = null) }
    }

    fun open(projectPanes: Set<String>? = null) {
        if (state.value.creating || state.value.loading || state.value.uncertain) return
        state.update { it.copy(loading = true, created = null, error = null, loadFailed = false) }
        scope.launch {
            try {
                val listing = execute(Commands.list())
                require(listing.flag("ok")) { "Could not list workspaces" }
                val data = listing.record("data")
                val items = data.array("items").map { it.asJsonObject }
                val worktrees = (data.get("worktrees")?.takeUnless { it.isJsonNull }?.asJsonArray?.map { it.asJsonObject }
                    ?: items.map { it.record("worktree") }).distinctBy { it.string("id") }
                val projectDefault = projectPanes?.let { ids ->
                    val treeIDs = items.filter { item ->
                        item.get("pane")?.takeUnless { it.isJsonNull }?.asJsonObject?.optionalString("id")?.uppercase() in ids
                    }.mapTo(mutableSetOf()) { it.record("worktree").string("id") }
                    val matches = worktrees.filter { it.string("id") in treeIDs }
                    matches.firstOrNull { it.string("path").trimEnd('/') == it.string("root_path").trimEnd('/') }
                        ?: matches.firstOrNull()
                }
                val catalog = execute(Commands.profiles())
                require(catalog.flag("ok")) { "Could not load profiles" }
                val profiles =
                    catalog
                        .record("data")
                        .array("profiles")
                        .map { it.asJsonObject }
                val availableProfiles = profiles.filter { it.canLaunchProfile() }.map { it.string("id") }
                state.update {
                    val added = it.pinnedRoot?.let { root -> worktrees.onTheMac(root)?.string("id") }
                    val pinnedWorktree = added ?: it.pinnedWorktree
                    val pinnedRoot = it.pinnedRoot.takeIf { added == null }
                    it.copy(
                        worktrees = worktrees,
                        profiles = profiles,
                        pinnedWorktree = pinnedWorktree,
                        pinnedRoot = pinnedRoot,
                        worktree = when {
                            pinnedWorktree != null && worktrees.any { w -> w.string("id") == pinnedWorktree } -> pinnedWorktree
                            pinnedRoot != null -> ""
                            projectPanes != null -> projectDefault?.string("id").orEmpty()
                            else -> it.worktree.takeIf { id -> worktrees.any { w -> w.string("id") == id } }
                                ?: worktrees.firstOrNull()?.string("id").orEmpty()
                        },
                        profile =
                            it.pinnedProfile?.takeIf { id -> profiles.any { p -> p.string("id") == id } }
                                ?: it.profile.takeIf { id -> profileChosen && id in availableProfiles }
                                ?: loadProfile()?.takeIf { id -> id in availableProfiles }
                                ?: it.profile.takeIf { id -> id in availableProfiles }
                                ?: availableProfiles.firstOrNull().orEmpty(),
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                state.update { it.copy(error = e.message ?: "Could not load projects and Agent Profiles", loadFailed = true) }
            } finally {
                state.update { it.copy(loading = false) }
            }
        }
    }

    fun create() {
        val snapshot = state.value
        if (!snapshot.canCreate) return
        state.update { it.copy(creating = true, error = null) }
        scope.launch {
            try {
                val response =
                    execute(Commands.create(snapshot.worktree, snapshot.profile, snapshot.prompt))
                if (!response.flag("ok")) {
                    val failure = response.record("error")
                    state.update {
                        it.copy(
                            uncertain =
                                failure.optionalString("code") == "REMOTE_COMMAND_UNCONFIRMED",
                            error = failure.string("message"),
                        )
                    }
                } else {
                    val target = response.record("data").record("target")
                    val pane = target.record("pane")
                    val tree = target.record("worktree")
                    val descriptor =
                        Pane(
                            canonical(pane.string("id")),
                            pane.string("title"),
                            tree.string("path"),
                            false,
                            tree.string("root_path").substringAfterLast('/'),
                            tree.string("name"),
                            agent = pane.optionalString("agent") ?: snapshot.profiles
                                .firstOrNull { it.string("id") == snapshot.profile }?.optionalString("runtime"),
                            worktreeName = tree.string("name"),
                        )
                    saveProfile(snapshot.profile)
                    // An agent with Chat opens in Chat; an empty kickoff waits for the agent, not a transcript.
                    val kickoff = if (descriptor.agent in setOf("codex", "claude")) snapshot.prompt.takeIf { it.isNotBlank() } ?: "" else null
                    choose(descriptor, kickoff)
                    state.update { it.copy(created = descriptor.id, prompt = "") }
                }
            } catch (e: Exception) {
                state.update {
                    it.copy(
                        uncertain = true,
                        error = "Creation unconfirmed. Review Host panes before creating another.",
                    )
                }
            } finally {
                state.update { it.copy(creating = false) }
            }
        }
    }
}

internal fun JsonObject.canLaunchProfile() =
    flag("enabled") && record("availability").string("status") == "available"
