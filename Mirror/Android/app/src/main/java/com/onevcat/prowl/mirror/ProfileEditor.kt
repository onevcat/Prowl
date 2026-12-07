package com.onevcat.prowl.mirror

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.clickable
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Sync
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.google.gson.JsonObject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch

/** What the Profile editor opens on (docs-ai 099). */
internal sealed interface ProfileEditorStart {
    /** A new Profile. [duplicating] is the ID of the first choice of source, when the Mac has Profiles. */
    data class New(val duplicating: String? = null) : ProfileEditorStart

    data class Edit(val profileID: String) : ProfileEditorStart
}

/** The state of a read from the Mac that a setup screen shows. */
internal sealed interface SetupLoad {
    data object Loading : SetupLoad
    data class Failed(val reason: String) : SetupLoad
    data object Loaded : SetupLoad
}

/** One runtime of `profiles runtimes`: what a Profile of it can set. */
internal data class ProfileRuntime(
    val runtime: String,
    val name: String,
    val status: String,
    val reason: String?,
    val supportsModel: Boolean,
    val supportsReasoningEffort: Boolean,
    val executionModes: List<String>,
    val models: List<Model>,
    val reasoningEfforts: List<String>,
) {
    data class Model(val id: String, val reasoningEfforts: List<String>?)

    val installed get() = status == "available"

    /** The efforts to suggest for a model: its own list when the agent's catalog has one. */
    fun reasoningEfforts(model: String) = models.firstOrNull { it.id == model }?.reasoningEfforts ?: reasoningEfforts

    companion object {
        private fun JsonObject.strings(key: String) =
            get(key)?.takeIf { it.isJsonArray }?.asJsonArray?.map { it.asString }

        fun parse(o: JsonObject) = ProfileRuntime(
            o.string("runtime"), o.string("name"), o.record("availability").string("status"),
            o.record("availability").optionalString("reason"),
            o.optionalFlag("supports_model") == true, o.optionalFlag("supports_reasoning_effort") == true,
            o.strings("execution_modes").orEmpty(),
            o.get("models")?.takeIf { it.isJsonArray }?.asJsonArray?.map {
                val model = it.asJsonObject
                Model(model.string("id"), model.strings("reasoning_efforts"))
            }.orEmpty(),
            o.strings("reasoning_efforts").orEmpty(),
        )
    }
}

/** The Mac refused to store a Profile that runs unrestricted until the person confirms it. */
internal data class UnrestrictedConfirmation(
    /** True when the mode comes from the settings that the Profile keeps on the Mac, not from the mode on this screen. */
    val fromMacSettings: Boolean,
)

/** The fields of an edit that differ from the stored Profile. Null is "not changed"; an empty model or effort clears it. */
internal data class ProfileChanges(
    val name: String? = null,
    val model: String? = null,
    val effort: String? = null,
    val mode: String? = null,
) {
    val isEmpty get() = name == null && model == null && effort == null && mode == null
}

internal data class ProfileEditorState(
    /** False for a new Profile until the Mac has stored it. */
    val editing: Boolean,
    /** The Profiles that a new Profile can copy. */
    val sources: List<JsonObject>,
    /** The Profile to copy, for a new Profile. Null starts from an empty Profile. */
    val source: JsonObject? = null,
    /** The stored Profile that an edit starts from, as the person last saw it. */
    val base: JsonObject? = null,
    val runtimeID: String = "",
    val name: String = "",
    val model: String = "",
    val effort: String = "",
    val mode: String = ProfileEditorModel.STANDARD,
    val load: SetupLoad = SetupLoad.Loading,
    val runtimes: List<ProfileRuntime> = emptyList(),
    val saving: Boolean = false,
    /** Why the last save did not finish. The draft stays as the person left it. */
    val error: String? = null,
    /** What the person must know before the next save, such as a change made on the Mac. */
    val notice: String? = null,
    /**
     * The values that the Mac has now for fields that the person also edited, after a change on
     * the Mac. The draft keeps the person's values; a Save replaces these.
     */
    val macValues: List<String> = emptyList(),
    val confirmation: UnrestrictedConfirmation? = null,
    /** The stored Profile, once the Mac confirmed the save. */
    val saved: JsonObject? = null,
) {
    val runtime get() = runtimes.firstOrNull { it.runtime == runtimeID }

    /** Installed runtimes first, each group in the order of the Mac. */
    val runtimeChoices get() = runtimes.filter { it.installed } + runtimes.filterNot { it.installed }

    /**
     * The agent can change only for a new Profile that copies nothing: a copy keeps the settings
     * of its source, and the Mac resets most fields on a runtime change.
     */
    val canChooseRuntime get() = !editing && source == null

    val modelSuggestions get() = runtime?.models?.map { it.id }.orEmpty()
    val effortSuggestions get() = runtime?.reasoningEfforts(model.trim()).orEmpty()
    val executionModes get() = runtime?.executionModes.orEmpty()

    /** The stored Profile has settings that only the Mac shows and edits. */
    val hasMacOnlySettings get() = (base ?: source)?.optionalFlag("has_advanced") == true

    val changes: ProfileChanges
        get() {
            val base = base ?: return ProfileChanges()
            fun changed(draft: String, stored: String) = draft.takeIf { it != stored }
            return ProfileChanges(
                changed(name.trim(), base.profileName),
                changed(model.trim(), base.profileModel.orEmpty()),
                changed(effort.trim(), base.profileEffort.orEmpty()),
                changed(mode, base.profileMode),
            )
        }

    val canSave
        get() = load == SetupLoad.Loaded && !saving && runtime != null && name.isNotBlank() && (!editing || !changes.isEmpty)
}

/**
 * Creates an Agent Profile on the Mac, or changes the basic fields of one (docs-ai 099).
 *
 * The Mac stores the Profile. This model keeps the person's draft, sends only what changed, and
 * keeps the draft on screen until the Mac confirms the save.
 */
internal class ProfileEditorModel(
    start: ProfileEditorStart,
    profiles: List<JsonObject>,
    private val channel: SetupChannel,
    private val scope: CoroutineScope,
) {
    private val mutableState: MutableStateFlow<ProfileEditorState>
    val state: StateFlow<ProfileEditorState>

    private var s: ProfileEditorState
        get() = mutableState.value
        set(value) {
            mutableState.value = value
        }

    /** The name follows the agent and the model until the person types one. */
    private var nameIsAutomatic = start is ProfileEditorStart.New

    /**
     * The ID of a new Profile. It stays the same for the sends of one draft origin (an agent and
     * a source), so the Mac stores one Profile however often the request is repeated.
     */
    private var newProfileID = uuid()

    /**
     * The agent and the source of the first add with [newProfileID] whose result is not known:
     * its answer was lost. A Profile that the Mac has under that ID came from this origin. An add
     * that the Mac refused stored nothing and leaves no record.
     */
    private var unconfirmedAdd: AddOrigin? = null

    /** The request that the Mac refused until the person confirms the unrestricted mode. */
    private var refusedWrite: Write? = null
    private var loading: Job? = null

    private data class AddOrigin(val runtime: String, val sourceID: String?)

    private data class Write(val command: JsonObject, val expected: Expectation, val addOrigin: AddOrigin? = null) {
        /** The same request with the confirmation of the unrestricted mode. */
        fun confirmed() = copy(
            command = command.deepCopy().apply {
                record(keySet().single()).record("_0").addProperty("confirm_unrestricted", true)
            },
        )
    }

    /** What a read of `profiles` must show for the save to be done. */
    private sealed interface Expectation {
        data class Added(val id: String) : Expectation
        data class Updated(val id: String, val changes: ProfileChanges) : Expectation
    }

    init {
        // A Profile without a revision comes from a Host that cannot change it.
        val sources = profiles.filter { it.profileRevision != null }
        val initial = when (start) {
            is ProfileEditorStart.Edit -> {
                val base = profiles.firstOrNull { it.profileID == start.profileID }
                ProfileEditorState(
                    editing = true, sources = sources, base = base, runtimeID = base?.profileRuntime.orEmpty(),
                    name = base?.profileName.orEmpty(), model = base?.profileModel.orEmpty(),
                    effort = base?.profileEffort.orEmpty(), mode = base?.profileMode ?: STANDARD,
                    error = if (base == null) GONE else null,
                )
            }
            is ProfileEditorStart.New -> {
                val source = start.duplicating?.let { id -> sources.firstOrNull { it.profileID == id } }
                ProfileEditorState(
                    editing = false, sources = sources, source = source, runtimeID = source?.profileRuntime.orEmpty(),
                    name = source?.let(::copyName).orEmpty(), model = source?.profileModel.orEmpty(),
                    effort = source?.profileEffort.orEmpty(), mode = source?.profileMode ?: STANDARD,
                )
            }
        }
        mutableState = MutableStateFlow(initial)
        state = mutableState
    }

    // Draft. The form is locked while a save waits: the answer, and a confirmation that follows
    // it, are about the draft that was sent.

    fun chooseSource(id: String?) {
        if (!s.saving) applySource(s.sources.firstOrNull { it.profileID == id })
    }

    fun chooseRuntime(id: String) {
        if (!s.saving) applyRuntime(id)
    }

    /** The first step of a new Profile: start from an agent of the Mac, not from a copy. */
    fun startWithRuntime(id: String) {
        if (s.saving) return
        applySource(null)
        applyRuntime(id)
    }

    fun setName(text: String) {
        if (!s.saving) applyName(text)
    }

    fun setModel(text: String) {
        if (!s.saving) applyModel(text)
    }

    fun setEffort(text: String) {
        if (!s.saving) s = s.copy(effort = text)
    }

    fun setMode(mode: String) {
        if (!s.saving) s = s.copy(mode = mode)
    }

    fun dismissConfirmation() {
        s = s.copy(confirmation = null)
    }

    // Load

    fun load() {
        loading?.cancel()
        s = s.copy(load = SetupLoad.Loading)
        loading = scope.launch {
            try {
                val runtimes = channel.read(SetupCommands.profilesRuntimes()).array("runtimes")
                    .map { ProfileRuntime.parse(it.asJsonObject) }
                s = s.copy(runtimes = runtimes)
                if (s.runtime == null && s.canChooseRuntime) applyRuntime(s.runtimeChoices.firstOrNull()?.runtime.orEmpty())
                s = s.copy(load = SetupLoad.Loaded)
                fillAutomaticName()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                s = s.copy(load = SetupLoad.Failed(e.message ?: "The Mac did not answer."))
            }
        }
    }

    // Save

    /**
     * Saves the draft on the Mac. [ProfileEditorState.saved] is the stored Profile when it is
     * done; otherwise the draft stays open and `error`, `notice` or `confirmation` says why.
     */
    fun save() {
        if (!s.canSave) return
        send((if (s.editing) updateCommand() else addCommand()) ?: return)
    }

    /**
     * The person confirmed the unrestricted mode. Sends the request that the Mac refused again,
     * with the confirmation and nothing else changed, so the confirmation is for the version
     * that the person saw.
     */
    fun confirmUnrestricted() {
        val write = refusedWrite ?: return
        if (!s.saving) send(write.confirmed())
    }

    private fun send(write: Write) {
        s = s.copy(saving = true, error = null, notice = null, macValues = emptyList(), confirmation = null, saved = null)
        refusedWrite = null
        scope.launch {
            try {
                // A request ID belongs to one request body. Each save has a new one; a repeat after
                // a lost response keeps it (`SetupChannel.write`).
                val saved = when (val outcome = channel.write(write.command, uuid())) {
                    is WriteOutcome.Answered -> finish(outcome.response, write)
                    WriteOutcome.HostRestarted, WriteOutcome.Unreachable -> {
                        // The add may be stored. Only the first such add counts: a later one with
                        // the same ID cannot replace what the Mac has.
                        if (unconfirmedAdd == null) unconfirmedAdd = write.addOrigin
                        reconcile(write.expected)
                    }
                }
                if (saved != null) s = s.copy(saved = saved)
            } catch (e: CancellationException) {
                if (unconfirmedAdd == null) unconfirmedAdd = write.addOrigin
                throw e
            } catch (e: Exception) {
                s = s.copy(error = e.message ?: "The Mac returned a result that this app cannot read.")
            } finally {
                s = s.copy(saving = false)
            }
        }
    }

    private fun updateCommand(): Write? {
        val base = s.base ?: return null
        val revision = base.profileRevision ?: return null
        val changes = s.changes
        return Write(
            SetupCommands.profilesUpdate(
                base.profileID, revision, changes.name, changes.model, changes.effort, changes.mode,
            ),
            Expectation.Updated(base.profileID, changes),
        )
    }

    private fun addCommand(): Write? {
        val runtime = s.runtime ?: return null
        val id = newProfileID
        val name = s.name.trim()
        val model = if (runtime.supportsModel) s.model.trim() else ""
        val effort = if (runtime.supportsReasoningEffort) s.effort.trim() else ""
        val mode = s.mode.takeIf { it in runtime.executionModes }
        val source = s.source
        val command = if (source != null) {
            // A copy sends only what differs from its source; the Mac copies the rest.
            SetupCommands.profilesAdd(
                id, name,
                model = model.takeIf { it != source.profileModel.orEmpty() },
                reasoningEffort = effort.takeIf { it != source.profileEffort.orEmpty() },
                executionMode = mode.takeIf { it != source.profileMode },
                duplicateOf = source.profileID, sourceRevision = source.profileRevision,
            )
        } else {
            SetupCommands.profilesAdd(
                id, name, runtime.runtime, model.ifEmpty { null }, effort.ifEmpty { null }, mode,
            )
        }
        return Write(command, Expectation.Added(id), AddOrigin(runtime.runtime, source?.profileID))
    }

    private suspend fun finish(response: JsonObject, write: Write): JsonObject? {
        when (val answer = SetupAnswer.parse(response)) {
            is SetupAnswer.Success -> {
                val stored = answer.data.record("profile")
                // `created` false: the Mac had this Profile from an earlier save of this sheet
                // whose answer never arrived, and it stored nothing now.
                return if (answer.data.optionalFlag("created") == false) adopt(stored) else stored
            }
            is SetupAnswer.Rejected -> when (answer.code) {
                "UNRESTRICTED_NEEDS_CONFIRMATION" -> {
                    refusedWrite = write
                    s = s.copy(confirmation = UnrestrictedConfirmation(answer.detail("cause") == "extra_arguments"))
                }
                "PROFILE_CONFLICT" -> takeChangesFromTheMac()
                else -> s = s.copy(error = answer.message)
            }
        }
        return null
    }

    /**
     * The response was lost and the write cannot be repeated. The save is done only when a read
     * shows the result of this request; a list that merely loads is not proof.
     */
    private suspend fun reconcile(expected: Expectation): JsonObject? {
        val profiles = readProfiles() ?: run {
            s = s.copy(error = UNCONFIRMED)
            return null
        }
        when (expected) {
            is Expectation.Added -> {
                // The ID proves that an add of this sheet arrived. It can be an earlier one, sent
                // before the person changed the draft, so the stored Profile is compared too.
                profiles.firstOrNull { it.profileID.equals(expected.id, ignoreCase = true) }?.let { return adopt(it) }
                // The read follows a Host restart or a lost connection, so no add of this sheet is
                // still on its way: the next add is the first one that can store the ID.
                unconfirmedAdd = null
                s = s.copy(error = UNCONFIRMED)
            }
            is Expectation.Updated -> {
                val stored = profiles.firstOrNull { it.profileID == expected.id } ?: run {
                    s = s.copy(error = GONE)
                    return null
                }
                // The Mac trims text and stores an empty model or effort as "not set".
                val changes = expected.changes
                val matches = (changes.name == null || changes.name == stored.profileName) &&
                    (changes.model == null || changes.model == stored.profileModel.orEmpty()) &&
                    (changes.effort == null || changes.effort == stored.profileEffort.orEmpty()) &&
                    (changes.mode == null || changes.mode == stored.profileMode)
                if (matches) return stored
                val agentChanged = stored.profileRuntime != s.base?.profileRuntime
                rebase(stored)
                if (agentChanged) s = s.copy(notice = agentChangedNotice(stored))
                s = s.copy(error = UNCONFIRMED)
            }
        }
        return null
    }

    /**
     * Another writer changed the Profile after the person opened it. The draft keeps what the
     * person edited and takes the new values of the Mac for the rest.
     */
    private suspend fun takeChangesFromTheMac() {
        val profiles = readProfiles() ?: run {
            s = s.copy(error = "This Profile changed on the Mac, and the new version could not be read. Try again.")
            return
        }
        val source = s.source
        if (s.editing) {
            val base = s.base
            val stored = base?.let { old -> profiles.firstOrNull { it.profileID == old.profileID } }
            if (base == null || stored == null) {
                s = s.copy(error = GONE)
                return
            }
            val agentChanged = stored.profileRuntime != base.profileRuntime
            rebase(stored)
            s = s.copy(
                notice = if (agentChanged) agentChangedNotice(stored)
                else "This Profile changed on the Mac. Check the values, then save again.",
            )
        } else if (source != null) {
            val stored = profiles.firstOrNull { it.profileID == source.profileID }?.takeIf { it.profileRevision != null }
            if (stored == null) {
                s = s.copy(error = "The Profile to copy is no longer on the Mac.")
                return
            }
            // The same Profile with a new revision. The draft keeps what the person set and
            // follows the source for the rest; the name of a copy is the person's or automatic.
            merge(source, stored, includingName = false)
            s = s.copy(sources = profiles.filter { it.profileRevision != null })
            applySource(stored)
            fillAutomaticName()
            s = s.copy(
                notice = if (stored.profileRuntime != source.profileRuntime) agentChangedNotice(stored)
                else "The Profile to copy changed on the Mac. Check the values, then save again.",
            )
        }
    }

    private fun agentChangedNotice(stored: JsonObject) =
        "The agent of “${stored.profileName}” changed on the Mac to ${agentDisplayName(stored.profileRuntime)}. " +
            "Model, effort and mode now show the values of the Mac. Check them, then save again."

    private fun rebase(stored: JsonObject) {
        val old = s.base ?: return
        merge(old, stored, includingName = true)
        s = s.copy(base = stored)
    }

    /**
     * Moves the draft from one version of a stored Profile to a newer one. A field that the
     * person did not edit takes the new value. A field that the person edited stays, and when the
     * Mac changed it too, `macValues` names the value that a Save would replace.
     *
     * When the Mac changed the agent of the Profile, model, effort and mode of the draft belonged
     * to the other agent: the draft shows the agent and these values of the Mac, and keeps only
     * the name that the person typed.
     */
    private fun merge(old: JsonObject, new: JsonObject, includingName: Boolean) {
        if (new.profileRuntime != old.profileRuntime) {
            if (includingName && s.name.trim() == old.profileName) applyName(new.profileName)
            applyRuntime(new.profileRuntime)
            applyModel(new.profileModel.orEmpty())
            s = s.copy(effort = new.profileEffort.orEmpty(), mode = new.profileMode, macValues = emptyList())
            return
        }
        val replaced = mutableListOf<String>()
        fun move(draft: String, oldValue: String, newValue: String, label: String, empty: String): String {
            if (draft.trim() == oldValue) return newValue
            if (newValue != oldValue && draft.trim() != newValue) replaced += "$label: ${newValue.ifEmpty { empty }}"
            return draft
        }
        if (includingName) applyName(move(s.name, old.profileName, new.profileName, "Name", ""))
        applyModel(move(s.model, old.profileModel.orEmpty(), new.profileModel.orEmpty(), "Model", AGENT_DEFAULT))
        s = s.copy(
            effort = move(s.effort, old.profileEffort.orEmpty(), new.profileEffort.orEmpty(), "Reasoning Effort", AGENT_DEFAULT),
        )
        s = s.copy(mode = move(s.mode, old.profileMode, new.profileMode, "Mode", ""), macValues = replaced)
    }

    /**
     * The Mac has a Profile under the ID of this sheet's new Profile. The save is done only when
     * that Profile is what the draft says now. Otherwise the draft stays:
     * - same agent and same source as the add that made it: the sheet goes on as an edit of that
     *   Profile, and the next Save sends the differences with its revision;
     * - another agent or another source: an update cannot make that Profile what the draft says,
     *   so the draft gets a new ID and the next Save adds it as another Profile.
     *
     * The origin of the stored Profile is the one of the first add whose answer was lost.
     */
    private fun adopt(stored: JsonObject): JsonObject? {
        // Without a record the Profile is from the request that was just answered or read.
        val made = unconfirmedAdd ?: AddOrigin(stored.profileRuntime, s.source?.profileID)
        val sameOrigin = stored.profileRuntime == s.runtimeID && made.sourceID == s.source?.profileID
        if (sameOrigin && draftMatches(stored)) return stored
        if (sameOrigin) {
            // The sheet goes on as an edit of that Profile, so the next Save sends the differences.
            s = s.copy(
                editing = true, base = stored, source = null,
                notice = "The Mac already saved this Profile from your earlier try. Save again to apply your latest changes.",
            )
        } else {
            newProfileID = uuid()
            unconfirmedAdd = null
            s = s.copy(
                notice = "The Mac already saved “${stored.profileName}” from your earlier try, and it stays as it is. " +
                    "Save again to add this draft as another Profile.",
            )
        }
        return null
    }

    /** The stored Profile is what the draft says, in the stored form of each field. */
    private fun draftMatches(stored: JsonObject) =
        s.name.trim() == stored.profileName &&
            (s.runtime?.supportsModel != true || s.model.trim() == stored.profileModel.orEmpty()) &&
            (s.runtime?.supportsReasoningEffort != true || s.effort.trim() == stored.profileEffort.orEmpty()) &&
            (s.executionModes.isEmpty() || s.mode == stored.profileMode)

    private suspend fun readProfiles(): List<JsonObject>? =
        try {
            channel.read(Commands.profiles()).array("profiles").map { it.asJsonObject }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            null
        }

    // Draft rules

    private fun applySource(source: JsonObject?) {
        val old = s.source
        s = s.copy(source = source)
        // A new version of the same Profile is not another choice: the draft stays.
        if (source?.profileID == old?.profileID || s.editing) return
        if (source != null) {
            applyRuntime(source.profileRuntime)
            applyModel(source.profileModel.orEmpty())
            s = s.copy(effort = source.profileEffort.orEmpty(), mode = source.profileMode)
        } else {
            s = s.copy(mode = STANDARD)
        }
        fillAutomaticName()
    }

    private fun applyRuntime(id: String) {
        if (id == s.runtimeID) return
        s = s.copy(runtimeID = id)
        if (!s.canChooseRuntime) return
        // Model, effort and mode belong to the agent that was selected.
        s = s.copy(model = "", effort = "", mode = STANDARD)
        fillAutomaticName()
    }

    private fun applyName(text: String) {
        s = s.copy(name = text)
        if (text != automaticName) nameIsAutomatic = false
    }

    private fun applyModel(text: String) {
        if (text == s.model) return
        s = s.copy(model = text)
        fillAutomaticName()
    }

    private val automaticName: String
        get() {
            s.source?.let { return copyName(it) }
            val runtime = s.runtime ?: return ""
            val model = s.model.trim()
            return if (model.isEmpty()) runtime.name else "${runtime.name} · $model"
        }

    private fun fillAutomaticName() {
        if (s.editing || !nameIsAutomatic) return
        s = s.copy(name = automaticName)
    }

    private fun copyName(source: JsonObject) = "${source.profileName} Copy"

    companion object {
        const val STANDARD = "standard"
        const val UNRESTRICTED = "unrestricted"
        private const val AGENT_DEFAULT = "Agent default"
        private const val UNCONFIRMED = "The Mac did not confirm the save. Check the connection, then save again."
        private const val GONE = "This Profile is no longer on the Mac."
    }
}

private val JsonObject.profileID get() = string("id")
private val JsonObject.profileName get() = string("name")
private val JsonObject.profileRuntime get() = string("runtime")
private val JsonObject.profileModel get() = optionalString("model")
private val JsonObject.profileEffort get() = optionalString("reasoning_effort")
private val JsonObject.profileMode get() = optionalString("execution_mode") ?: ProfileEditorModel.STANDARD
private val JsonObject.profileRevision get() = optionalString("revision")

/** The name of an agent runtime, for a runtime that `profiles runtimes` has not named. */
internal fun agentDisplayName(runtime: String) = when (runtime) {
    "claude" -> "Claude Code"
    "codex" -> "Codex"
    "cursor-agent" -> "Cursor"
    "copilot" -> "GitHub Copilot"
    "opencode" -> "OpenCode"
    "qodercli" -> "Qoder"
    "omp" -> "Oh My Pi"
    else -> runtime.replaceFirstChar { it.uppercase() }
}

private const val COPY_FOOTER = "A copy keeps the other settings of its Profile on the Mac, except a Dedicated Home."

/** The full-screen dialog that creates or edits an Agent Profile on the Mac (docs-ai 099). */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ProfileEditorSheet(
    channel: SetupChannel,
    start: ProfileEditorStart,
    profiles: List<JsonObject>,
    dismiss: (savedProfileID: String?) -> Unit,
) {
    // The scope ends with the sheet, which cancels a save that still waits.
    val scope = rememberCoroutineScope()
    val model = remember(channel, start) { ProfileEditorModel(start, profiles, channel, scope) }
    val state by model.state.collectAsState()
    // A new Profile first asks what it starts from: an agent, or a Profile to copy. The form
    // follows, and the Mac stores nothing before Save.
    var choosesStart by remember(model) { mutableStateOf(!state.editing && state.source == null) }
    LaunchedEffect(model) { model.load() }
    LaunchedEffect(state.saved) { state.saved?.let { dismiss(it.string("id")) } }
    Dialog(onDismissRequest = { dismiss(null) }, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Scaffold(
            topBar = {
                TopAppBar(
                    title = { Text(if (state.editing) "Edit Profile" else "Add Profile") },
                    navigationIcon = {
                        IconButton(onClick = { dismiss(null) }) { Icon(Icons.Default.Close, "Close without saving") }
                    },
                    actions = {
                        if (state.saving) {
                            CircularProgressIndicator(Modifier.padding(horizontal = 16.dp).size(20.dp), strokeWidth = 2.dp)
                        } else if (!choosesStart && state.load == SetupLoad.Loaded) {
                            TextButton(onClick = model::save, enabled = state.canSave) { Text("Save") }
                        }
                    },
                )
            },
        ) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
                Column(
                    Modifier.widthIn(max = 720.dp).fillMaxWidth().verticalScroll(rememberScrollState())
                        .padding(start = 20.dp, end = 20.dp, bottom = 24.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    when (val load = state.load) {
                        SetupLoad.Loading -> Row(verticalAlignment = Alignment.CenterVertically) {
                            CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                            Spacer(Modifier.width(12.dp))
                            Text("Asking the Mac what each agent can set…", color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        is SetupLoad.Failed -> {
                            Text(load.reason, color = MaterialTheme.colorScheme.error)
                            OutlinedButton(onClick = model::load) { Text("Try Again") }
                        }
                        SetupLoad.Loaded ->
                            if (choosesStart) StartChoices(state, model) { choosesStart = false }
                            else ProfileFields(state, model)
                    }
                }
            }
        }
        state.confirmation?.let { confirmation ->
            AlertDialog(
                onDismissRequest = model::dismissConfirmation,
                title = { Text("Let this Profile run unrestricted?") },
                text = {
                    Text(
                        if (confirmation.fromMacSettings) {
                            "The settings that this Profile keeps on the Mac make the agent run unrestricted: " +
                                "it may run commands and change files on the Mac without asking."
                        } else "The agent may run commands and change files on the Mac without asking.",
                    )
                },
                confirmButton = {
                    TextButton(
                        onClick = model::confirmUnrestricted,
                        colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                    ) { Text("Save as Unrestricted") }
                },
                dismissButton = { TextButton(onClick = model::dismissConfirmation) { Text("Cancel") } },
            )
        }
    }
}

/** The first step of a new Profile: the agents of the Mac, and the Profiles to copy. */
@Composable
private fun StartChoices(state: ProfileEditorState, model: ProfileEditorModel, chosen: () -> Unit) {
    Column {
        SetupSectionHeader("Agent")
        if (state.runtimeChoices.isEmpty()) {
            Text("The Mac reports no agent.", Modifier.padding(16.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        state.runtimeChoices.forEach { runtime ->
            ListItem(
                headlineContent = { Text(runtime.name) },
                supportingContent = if (runtime.installed) null else ({ Text("Not installed") }),
                leadingContent = { AgentMark(runtime.runtime) },
                modifier = Modifier.clickable { model.startWithRuntime(runtime.runtime); chosen() },
            )
        }
        if (state.sources.isNotEmpty()) {
            Spacer(Modifier.height(12.dp))
            SetupSectionHeader("Copy a Profile")
            state.sources.forEach { profile ->
                ListItem(
                    headlineContent = { Text(profile.profileName) },
                    leadingContent = { AgentMark(profile.profileRuntime) },
                    modifier = Modifier.clickable { model.chooseSource(profile.profileID); chosen() },
                )
            }
            SetupFootnote(COPY_FOOTER, Modifier.padding(horizontal = 16.dp))
        }
    }
}

@Composable
private fun ProfileFields(state: ProfileEditorState, model: ProfileEditorModel) {
    val enabled = !state.saving
    if (!state.editing && state.sources.isNotEmpty()) {
        ChoiceField(
            "Start From", state.source?.let { "Copy of ${it.profileName}" } ?: "Empty Profile",
            state.sources.map { it.profileID to "Copy of ${it.profileName}" } + (null to "Empty Profile"),
            enabled, supporting = COPY_FOOTER.takeIf { state.source != null },
        ) { model.chooseSource(it) }
    }
    val runtime = state.runtime
    val agentNote = runtime?.takeUnless { it.installed }?.let { it.reason ?: "This agent is not installed on the Mac." }
    if (state.canChooseRuntime) {
        ChoiceField(
            "Agent", runtime?.name ?: agentDisplayName(state.runtimeID),
            state.runtimeChoices.map { it.runtime to if (it.installed) it.name else "${it.name} (not installed)" },
            enabled, icon = state.runtimeID, supporting = agentNote, icons = true,
        ) { id -> id?.let(model::chooseRuntime) }
    } else {
        OutlinedTextField(
            runtime?.name ?: agentDisplayName(state.runtimeID), {}, Modifier.fillMaxWidth(), readOnly = true,
            enabled = enabled, label = { Text("Agent") }, leadingIcon = { AgentMark(state.runtimeID) },
            supportingText = agentNote?.let { { Text(it) } }, singleLine = true,
        )
    }
    OutlinedTextField(
        state.name, model::setName, Modifier.fillMaxWidth(), enabled = enabled, label = { Text("Name") }, singleLine = true,
        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Words, imeAction = ImeAction.Next),
    )
    if (runtime != null) {
        if (runtime.supportsModel) {
            SuggestedField("Model", state.model, state.modelSuggestions, enabled, model::setModel)
        }
        if (runtime.supportsReasoningEffort) {
            SuggestedField("Reasoning Effort", state.effort, state.effortSuggestions, enabled, model::setEffort)
        }
        if (state.executionModes.isNotEmpty()) {
            ChoiceField(
                "Mode", modeName(state.mode), state.executionModes.map { it to modeName(it) }, enabled,
                supporting = "Unrestricted: the agent may run commands and change files on the Mac without asking."
                    .takeIf { state.mode == ProfileEditorModel.UNRESTRICTED },
            ) { mode -> mode?.let(model::setMode) }
        }
    }
    state.notice?.let { notice ->
        Row(verticalAlignment = Alignment.Top) {
            Icon(Icons.Default.Sync, null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.tertiary)
            Spacer(Modifier.width(8.dp))
            Text(notice, color = MaterialTheme.colorScheme.tertiary, style = MaterialTheme.typography.bodyMedium)
        }
    }
    if (state.macValues.isNotEmpty()) {
        // The person edited these fields and the Mac changed them too. Shown after a conflict and
        // after a save that the Mac did not confirm.
        Column {
            Text(
                "On the Mac now", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            state.macValues.forEach {
                Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Spacer(Modifier.height(4.dp))
            SetupFootnote("Save replaces these values with yours.")
        }
    }
    state.error?.let { error ->
        SelectionContainer { Text(error, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyMedium) }
    }
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        SetupFootnote(
            if (state.editing) "The change is saved on the Mac and applies to sessions that start later."
            else "The Profile is saved on the Mac.",
        )
        if (state.hasMacOnlySettings) SetupFootnote("This Profile has more settings on the Mac.")
    }
}

private fun modeName(mode: String) = if (mode == ProfileEditorModel.UNRESTRICTED) "Unrestricted" else "Standard"

@Composable
internal fun SetupSectionHeader(text: String) {
    Text(
        text, Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
        color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.titleSmall,
    )
}

@Composable
internal fun SetupFootnote(text: String, modifier: Modifier = Modifier) {
    Text(text, modifier, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
}

/** A closed menu of values. [icons] shows the agent mark of each value. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ChoiceField(
    label: String,
    value: String,
    choices: List<Pair<String?, String>>,
    enabled: Boolean,
    icon: String? = null,
    supporting: String? = null,
    icons: Boolean = false,
    choose: (String?) -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    ExposedDropdownMenuBox(expanded, { expanded = enabled && it }) {
        OutlinedTextField(
            value, {}, Modifier.menuAnchor().fillMaxWidth(), readOnly = true, enabled = enabled,
            label = { Text(label) }, singleLine = true,
            leadingIcon = icon?.let { { AgentMark(it) } },
            trailingIcon = { ExposedDropdownMenuDefaults.TrailingIcon(expanded) },
            supportingText = supporting?.let { { Text(it) } },
        )
        ExposedDropdownMenu(expanded, { expanded = false }) {
            choices.forEach { (id, title) ->
                DropdownMenuItem(
                    text = { Text(title) },
                    leadingIcon = if (icons && id != null) ({ AgentMark(id) }) else null,
                    onClick = { choose(id); expanded = false },
                )
            }
        }
    }
}

/**
 * A text field with the Mac's suggestions in a menu. The person can also type a value that is
 * not in the list; an empty field means the default of the agent.
 */
@Composable
private fun SuggestedField(label: String, value: String, suggestions: List<String>, enabled: Boolean, change: (String) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    OutlinedTextField(
        value, change, Modifier.fillMaxWidth(), enabled = enabled, singleLine = true,
        label = { Text(label) }, placeholder = { Text("Agent default") },
        keyboardOptions = KeyboardOptions(
            capitalization = KeyboardCapitalization.None, autoCorrect = false, imeAction = ImeAction.Next,
        ),
        trailingIcon = if (suggestions.isEmpty()) null else ({
            Box {
                IconButton(onClick = { expanded = true }, enabled = enabled) {
                    Icon(Icons.Default.ArrowDropDown, "Suggestions")
                }
                DropdownMenu(expanded, { expanded = false }) {
                    DropdownMenuItem(text = { Text("Agent default") }, onClick = { change(""); expanded = false })
                    suggestions.forEach { suggestion ->
                        DropdownMenuItem(text = { Text(suggestion) }, onClick = { change(suggestion); expanded = false })
                    }
                }
            }
        }),
    )
}
