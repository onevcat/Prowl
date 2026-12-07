package com.onevcat.prowl.mirror

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.google.gson.JsonObject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/** Where Add Project is open. It decides what Confirm offers for a project that the Mac already has. */
internal enum class AddProjectUse {
    /** New Session: the project becomes its selection. */
    NewSession,

    /** The management page and the first steps after pairing: nothing is selected. */
    Manage,
}

/** A project that the Mac has now. */
internal data class AddedProject(
    /** The worktree for a new session. Null when the Mac has the project and `list` has no worktree of it yet. */
    val worktreeID: String?,
    val root: String,
    val name: String,
    /** Why the project cannot start a session yet: the Mac stored it, and its load failed. */
    val problem: String? = null,
)

internal data class AddProjectState(
    /** Null until the suggestions are asked for, and again after a read that was cancelled. */
    val suggestions: AddProjectModel.Load<List<AddProjectModel.Suggestion>>? = null,
    /** The listings by folder; the key null is the home folder. */
    val folders: Map<String?, AddProjectModel.Load<AddProjectModel.Folder>> = emptyMap(),
    /** The folder that the Mac opens now, before the screen goes there. */
    val openingPath: String? = null,
    /** Why a folder did not open, for the alert on the screen that asked. */
    val openFailure: AddProjectModel.OpenFailure? = null,
    /** The folder that Confirm is about. */
    val confirmedPath: String? = null,
    val confirmation: AddProjectModel.Confirmation? = null,
    val adding: Boolean = false,
    /** Why the last add did not finish. Confirm stays on screen. */
    val error: String? = null,
    /** What the person must know before the next add, such as a root that changed on the Mac. */
    val notice: String? = null,
    /** Set once: the Mac has the project, and the sheet closes with it. */
    val added: AddedProject? = null,
) {
    /** The home folder of the Mac, from the first listing. */
    val home: String?
        get() = (folders[null] as? AddProjectModel.Load.Loaded)?.value?.home
            ?: folders.values.firstNotNullOfOrNull { (it as? AddProjectModel.Load.Loaded)?.value?.home }

    val canAdd: Boolean
        get() = confirmation is AddProjectModel.Confirmation.Resolved && !adding
}

/**
 * Adds a folder on the Mac as a project (docs-ai 099).
 *
 * The person finds the folder in the suggestions, by browsing, or by a pasted path. The Mac then
 * says which project the folder makes, and the add sends that root back as `expected_root`, so
 * the Mac adds only the project that the person confirmed.
 *
 * The reads of a screen ([loadSuggestions], [loadFolder], [resolve]) suspend, so that the screen
 * cancels them when the person leaves it. The actions ([open], [openPasted], [add]) run in [scope].
 */
internal class AddProjectModel(knownRoots: List<String>, private val channel: SetupChannel, private val scope: CoroutineScope) {
    sealed interface Load<out T> {
        data object Loading : Load<Nothing>

        data class Failed(val reason: String) : Load<Nothing>

        data class Loaded<T>(val value: T) : Load<T>
    }

    /** A Git repository next to a project of the Mac (`projects suggest`). */
    data class Suggestion(val path: String, val name: String, val parentPath: String)

    /** One level of folders on the Mac (`folders list`). */
    data class Folder(val path: String, val home: String, val parentPath: String?, val entries: List<Entry>, val omittedCount: Int)

    data class Entry(
        val name: String,
        val path: String,
        val isRepository: Boolean,
        val isAccessible: Boolean,
        val isHidden: Boolean,
        val alreadyAdded: Boolean,
        /** macOS protects the folder, and the listing did not look inside it. The Mac tries it when the person opens it. */
        val needsMac: Boolean,
    )

    /** The project that a folder makes (`projects resolve`, `projects add`). */
    data class Project(
        val requestedPath: String,
        /** The repository root for a folder in a Git repository, else the folder itself. */
        val root: String,
        val name: String,
        /** `git` or `plain`. */
        val kind: String,
        val alreadyAdded: Boolean,
        /** `projects add` only. */
        val worktreeID: String? = null,
    ) {
        val isRepository get() = kind == "git"
    }

    sealed interface Confirmation {
        data object Resolving : Confirmation

        data class Failed(val reason: String) : Confirmation

        /** The folder, or its repository, is in a location that macOS protects, and the Mac could not read it. */
        data class NeedsMac(val protected: Protected) : Confirmation

        data class Resolved(val project: Project) : Confirmation
    }

    /** A folder that macOS protects and that the Mac could not read (`FOLDER_NEEDS_MAC`). */
    data class Protected(val path: String, val reason: Reason = Reason.NotTried) {
        enum class Reason {
            /** macOS refused the read: Prowl is not allowed this folder. */
            Denied,

            /** The read did not return in time: macOS is probably asking on the Mac. */
            NoAnswer,

            /** The Mac did not try the folder. A Mac before the tries answers this for every protected folder. */
            NotTried,
        }

        val title: String
            get() = when (reason) {
                Reason.Denied -> "macOS Does Not Allow This Folder"
                Reason.NoAnswer -> "The Mac Did Not Answer"
                Reason.NotTried -> "Add This Folder on the Mac"
            }

        val message: String
            get() = when (reason) {
                Reason.Denied ->
                    "Prowl on the Mac may not read “$path”. Allow Prowl in System Settings › Privacy & Security on the " +
                        "Mac: Files and Folders, or Full Disk Access for a folder of another app."
                Reason.NoAnswer ->
                    "macOS is probably asking on the Mac whether Prowl may read “$path”, or another folder before it. " +
                        "Answer there, then try again."
                Reason.NotTried ->
                    "“$path” is in a location that macOS protects, such as Documents or Desktop. Add the folder in " +
                        "Prowl on the Mac once."
            }

        companion object {
            fun of(rejection: SetupAnswer.Rejected, requested: String) = Protected(
                rejection.detail("path") ?: requested,
                when (rejection.detail("reason")) {
                    "denied" -> Reason.Denied
                    "no_answer" -> Reason.NoAnswer
                    else -> Reason.NotTried
                },
            )
        }
    }

    /** Why a folder did not open. The screen that asked stays and shows this. */
    data class OpenFailure(val title: String, val message: String) {
        constructor(protected: Protected) : this(protected.title, protected.message)
    }

    private sealed interface Opening {
        /** The Mac answered: the screen can go on. */
        data object Listed : Opening

        data class Failed(val failure: OpenFailure) : Opening

        /** The person left the screen that asked, or another open replaced this one. */
        data object Abandoned : Opening
    }

    private val mutableState = MutableStateFlow(AddProjectState())
    val state: StateFlow<AddProjectState> = mutableState.asStateFlow()

    /**
     * The roots of the projects on the Mac that the caller lists. Remote (SSH) projects are not
     * start points: browsing lists the folders of the Mac.
     */
    val knownRoots: List<String> = knownRoots.map(MacPath::trimmed).distinct()

    /** Counts the confirmations. Only the newest one writes `confirmation`. */
    private var confirmationCount = 0

    /** Counts the opens. Only the newest one that was not abandoned has a result. */
    private var openCount = 0
    private var openJob: Job? = null

    // Derived

    /** The folders that hold the projects of the Mac, as start points for browsing. */
    val quickLinks: List<String>
        get() = knownRoots.map(MacPath::parent).filter { it != "/" }.distinct()

    /** The folder that holds the project, when the caller lists another project with the same name. */
    fun parentPathIfTheNameIsTaken(project: Project): String? {
        val taken = knownRoots.any { root ->
            !MacPath.same(root, project.root) && MacPath.name(root).equals(project.name, ignoreCase = true)
        }
        return if (taken) MacPath.parent(project.root) else null
    }

    /** The absolute path in a pasted text, or null. `~` is the home folder of the Mac when it is known. */
    fun pastedPath(text: String): String? {
        var path = text.trim()
        val home = state.value.home
        if ((path == "~" || path.startsWith("~/")) && home != null) path = home + path.drop(1)
        return if (path.startsWith("/")) MacPath.trimmed(path) else null
    }

    // Reads

    suspend fun loadSuggestions() {
        mutableState.update { it.copy(suggestions = Load.Loading) }
        val result = try {
            Load.Loaded(channel.read(SetupCommands.projectsSuggest()).array("suggestions").map { suggestion(it.asJsonObject) })
        } catch (e: Exception) {
            // A read that the person left is not a failure: the next visit asks again.
            if (cancelled(e)) null else Load.Failed(reason(e))
        }
        mutableState.update { it.copy(suggestions = result) }
    }

    /** Lists one folder; null is the home folder. */
    suspend fun loadFolder(path: String?) {
        mutableState.update { it.copy(folders = it.folders + (path to Load.Loading)) }
        val result = try {
            Load.Loaded(folder(channel.read(SetupCommands.foldersList(path))))
        } catch (e: Exception) {
            if (cancelled(e)) null else Load.Failed(reason(e))
        }
        mutableState.update { it.copy(folders = if (result == null) it.folders - path else it.folders + (path to result)) }
    }

    /**
     * Opens a folder before the screen goes there: the Mac lists it, and tries it when macOS
     * protects it. [onListed] runs when the listing is in `folders`; a failure goes to
     * `openFailure`.
     */
    fun open(path: String, onListed: () -> Unit) = opening(path, onListed) {
        try {
            when (val answer = ask(SetupCommands.foldersList(path))) {
                is SetupAnswer.Success -> {
                    val folder = folder(answer.data)
                    mutableState.update { it.copy(folders = it.folders + (path to Load.Loaded(folder))) }
                    Opening.Listed
                }
                is SetupAnswer.Rejected ->
                    if (answer.code == FOLDER_NEEDS_MAC) Opening.Failed(OpenFailure(Protected.of(answer, path)))
                    else Opening.Failed(OpenFailure(DID_NOT_OPEN, answer.message))
            }
        } catch (e: Exception) {
            if (cancelled(e)) Opening.Abandoned else Opening.Failed(OpenFailure(DID_NOT_OPEN, reason(e)))
        }
    }

    /**
     * Resolves a pasted path before the screen goes to Confirm. Only a project goes on: a
     * protected folder that the Mac could not read, a path that is not a folder and a timeout
     * are failures here, so the person stays where they typed the path.
     */
    fun openPasted(path: String, onResolved: () -> Unit) = opening(path, onResolved) {
        resolve(path)
        val now = state.value
        if (now.confirmedPath != path) return@opening Opening.Abandoned
        when (val confirmation = now.confirmation) {
            is Confirmation.Resolved -> Opening.Listed
            is Confirmation.NeedsMac -> Opening.Failed(OpenFailure(confirmation.protected))
            is Confirmation.Failed -> Opening.Failed(OpenFailure(DID_NOT_OPEN, confirmation.reason))
            Confirmation.Resolving, null -> Opening.Abandoned
        }
    }

    /** The person left the screen that asked: the answer of the open in progress is dropped. */
    fun abandonOpen() {
        openCount += 1
        openJob?.cancel()
        openJob = null
        mutableState.update { it.copy(openingPath = null, openFailure = null) }
    }

    fun dismissOpenFailure() {
        mutableState.update { it.copy(openFailure = null) }
    }

    private fun opening(path: String, onListed: () -> Unit, request: suspend () -> Opening) {
        openJob?.cancel()
        openCount += 1
        val count = openCount
        mutableState.update { it.copy(openingPath = path, openFailure = null) }
        openJob = scope.launch {
            var result: Opening = Opening.Abandoned
            try {
                result = request()
            } finally {
                if (count == openCount) {
                    openJob = null
                    mutableState.update {
                        it.copy(openingPath = null, openFailure = (result as? Opening.Failed)?.failure)
                    }
                }
            }
            if (count == openCount && result == Opening.Listed) onListed()
        }
    }

    /** Asks the Mac which project [path] makes. It changes nothing on the Mac. */
    suspend fun resolve(path: String) {
        confirmationCount += 1
        val count = confirmationCount
        mutableState.update {
            it.copy(confirmedPath = path, confirmation = Confirmation.Resolving, error = null, notice = null)
        }
        val answer: Confirmation? = try {
            when (val answer = ask(SetupCommands.projectsResolve(path))) {
                is SetupAnswer.Success -> Confirmation.Resolved(project(answer.data))
                is SetupAnswer.Rejected ->
                    if (answer.code == FOLDER_NEEDS_MAC) Confirmation.NeedsMac(Protected.of(answer, path))
                    else Confirmation.Failed(answer.message)
            }
        } catch (e: Exception) {
            if (cancelled(e)) null else Confirmation.Failed(reason(e))
        }
        // The person can go back and pick another folder while the Mac still answers for this one.
        if (count == confirmationCount) mutableState.update { it.copy(confirmation = answer) }
    }

    // Add

    /**
     * Adds the confirmed project. `added` is set when the Mac has it; else Confirm stays open, and
     * `error`, `notice` or `confirmation` says why.
     */
    fun add() {
        val now = state.value
        val project = (now.confirmation as? Confirmation.Resolved)?.project ?: return
        val path = now.confirmedPath ?: return
        if (!now.canAdd) return
        mutableState.update { it.copy(adding = true, error = null, notice = null) }
        scope.launch {
            var added: AddedProject? = null
            try {
                // Each add has a new request ID; a repeat after a lost response keeps it (`write`).
                // The Mac adds a root once, so a new add is safe.
                added = when (val outcome = channel.write(SetupCommands.projectsAdd(path, project.root), uuid())) {
                    is WriteOutcome.Answered -> finish(outcome.response, path, project)
                    WriteOutcome.HostRestarted, WriteOutcome.Unreachable -> readBack(path, project)
                }
            } finally {
                mutableState.update { it.copy(adding = false, added = added ?: it.added) }
            }
        }
    }

    private suspend fun finish(response: JsonObject, path: String, expected: Project): AddedProject? {
        try {
            when (val answer = SetupAnswer.parse(response)) {
                is SetupAnswer.Success -> {
                    val added = project(answer.data)
                    return AddedProject(added.worktreeID, added.root, added.name)
                }
                is SetupAnswer.Rejected -> when {
                    answer.code == FOLDER_NEEDS_MAC ->
                        mutableState.update { it.copy(confirmation = Confirmation.NeedsMac(Protected.of(answer, path))) }
                    // The Mac stored the project and could not load it. The add is done: another add
                    // would change nothing, so the sheet closes and the caller shows the message.
                    answer.code == "PROJECTS_FAILED" && answer.details.lenientFlag("added") ->
                        return AddedProject(
                            null, answer.detail("root") ?: expected.root, answer.detail("name") ?: expected.name,
                            answer.message,
                        )
                    // The folder makes another project now. The person confirms that one; the next add
                    // carries its root.
                    answer.code == "PROJECT_TARGET_CHANGED" -> {
                        resolve(path)
                        if (state.value.confirmation is Confirmation.Resolved) mutableState.update { it.copy(notice = TARGET_CHANGED) }
                    }
                    else -> mutableState.update { it.copy(error = answer.message) }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            mutableState.update { it.copy(error = reason(e)) }
        }
        return null
    }

    /**
     * The response was lost and the add cannot be repeated. The add is done only when the Mac
     * reports the confirmed root as a project; a list that merely loads is not proof.
     */
    private suspend fun readBack(path: String, expected: Project): AddedProject? {
        val now = try {
            (ask(SetupCommands.projectsResolve(path)) as? SetupAnswer.Success)?.let { project(it.data) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            null
        }
        if (now != null && now.alreadyAdded && now.root == expected.root) {
            // When `list` fails here, the caller finds the worktree by the root on its next load.
            return AddedProject(worktreeID(now.root), now.root, now.name)
        }
        mutableState.update {
            if (now != null && now.root != expected.root)
                it.copy(confirmation = Confirmation.Resolved(now), notice = TARGET_CHANGED, error = UNCONFIRMED)
            else it.copy(error = UNCONFIRMED)
        }
        return null
    }

    /** The worktree of the project at [root] on the Mac in `list`. */
    private suspend fun worktreeID(root: String): String? = try {
        listedWorktrees(channel.read(Commands.list())).onTheMac(root)?.optionalString("id")
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        null
    }

    // Helpers

    private suspend fun ask(command: JsonObject): SetupAnswer = SetupAnswer.parse(channel.send(command, uuid(), null))

    private suspend fun cancelled(e: Exception) = e is CancellationException || !currentCoroutineContext().isActive

    private fun reason(e: Exception) = e.message ?: "The Mac did not answer."

    private fun suggestion(o: JsonObject) = Suggestion(o.string("path"), o.string("name"), o.string("parent_path"))

    private fun folder(o: JsonObject) = Folder(
        o.string("path"),
        o.string("home"),
        o.optionalString("parent_path"),
        o.array("entries").map { it.asJsonObject }.map {
            Entry(
                it.string("name"), it.string("path"), it.flag("is_repository"), it.flag("is_accessible"),
                it.flag("is_hidden"), it.flag("already_added"), it.optionalFlag("needs_mac") == true,
            )
        },
        o.optionalInteger("omitted_count") ?: 0,
    )

    private fun project(o: JsonObject) = Project(
        o.string("requested_path"), o.string("root"), o.string("name"), o.string("kind"), o.flag("already_added"),
        o.optionalString("worktree_id"),
    )

    private companion object {
        const val FOLDER_NEEDS_MAC = "FOLDER_NEEDS_MAC"
        const val DID_NOT_OPEN = "The Folder Did Not Open"
        const val TARGET_CHANGED = "This folder belongs to another project on the Mac now. Check the project, then add again."
        const val UNCONFIRMED = "The Mac did not confirm the add. Check the connection, then add again."
    }
}

private fun JsonObject.lenientFlag(key: String) =
    get(key)?.takeIf { it.isJsonPrimitive && it.asJsonPrimitive.isBoolean }?.asBoolean == true

/** Paths on the Mac, compared without a trailing slash. */
internal object MacPath {
    /** A path without a trailing slash; `/` stays. */
    fun trimmed(path: String) = path.trimEnd('/').ifEmpty { if (path.isEmpty()) path else "/" }

    fun same(first: String, second: String) = trimmed(first) == trimmed(second)

    fun name(path: String) = trimmed(path).let { if (it == "/") it else it.substringAfterLast('/') }

    fun parent(path: String): String {
        val trimmed = trimmed(path)
        val slash = trimmed.lastIndexOf('/')
        return if (slash <= 0) "/" else trimmed.substring(0, slash)
    }

    fun isInside(path: String, folder: String) = path == folder || path.startsWith("$folder/")
}

/** The worktrees of a `list` result: `worktrees` (also of projects without a pane), else those of `items` from an older Host. */
internal fun listedWorktrees(data: JsonObject): List<JsonObject> =
    data.get("worktrees")?.takeIf { it.isJsonArray }?.asJsonArray?.map { it.asJsonObject }
        ?: data.array("items").map { it.asJsonObject.record("worktree") }

/** A worktree of a folder on another machine (SSH). Its paths are paths on that host. */
internal val JsonObject.isRemote: Boolean
    get() = get("host")?.isJsonObject == true

/**
 * The worktree of the project at [root] on the Mac: the main worktree, else the first. An SSH
 * project at the same path is another project.
 */
internal fun List<JsonObject>.onTheMac(root: String): JsonObject? {
    val matches = filter { !it.isRemote && MacPath.same(it.string("root_path"), root) }
    return matches.firstOrNull { MacPath.same(it.string("path"), it.string("root_path")) } ?: matches.firstOrNull()
}

private sealed interface AddProjectRoute {
    val key: String

    /** A folder listing; null is the home folder. */
    data class Folder(val path: String?) : AddProjectRoute {
        override val key get() = "folder:${path.orEmpty()}"
    }

    data class Confirm(val path: String) : AddProjectRoute {
        override val key get() = "confirm:$path"
    }
}

/**
 * Adds a folder on the Mac as a project (docs-ai 099): Suggested first, then Browse (one folder
 * level for each screen, or a pasted path), then Confirm. [dismiss] gets the project when the Mac
 * has it, or null when the person closed the sheet.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AddProjectSheet(
    channel: SetupChannel,
    knownRoots: List<String>,
    use: AddProjectUse,
    dismiss: (AddedProject?) -> Unit,
) {
    val scope = rememberCoroutineScope()
    val model = remember(channel) { AddProjectModel(knownRoots, channel, scope) }
    val state by model.state.collectAsState()
    var route by remember { mutableStateOf(listOf<AddProjectRoute>()) }
    val screens = rememberSaveableStateHolder()
    val currentDismiss by rememberUpdatedState(dismiss)
    // An open belongs to the screen that asked: after the person went elsewhere, its answer
    // neither moves the stack nor shows an alert.
    // A folder can be on the stack twice (Enclosing Folder, then down again), so the depth is part of the key.
    fun screenKey(stack: List<AddProjectRoute>) = "${stack.size}:${stack.lastOrNull()?.key ?: "suggested"}"
    fun go(next: List<AddProjectRoute>) {
        model.abandonOpen()
        // A screen that leaves the stack starts fresh when the person comes back to it.
        for (depth in next.size + 1..route.size) screens.removeState(screenKey(route.take(depth)))
        route = next
    }
    fun back() {
        // An add that waits for the Mac finishes or fails on this screen.
        if (state.adding) return
        if (route.isEmpty()) currentDismiss(null) else go(route.dropLast(1))
    }
    /** Asks the Mac first and goes to [destination] when it answered, if the person is still on the screen that asked. */
    fun openThen(destination: AddProjectRoute, start: (() -> Unit) -> Unit) {
        val origin = route
        start { if (route == origin) go(origin + destination) }
    }
    LaunchedEffect(state.added) { state.added?.let(currentDismiss) }
    Dialog(onDismissRequest = ::back, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        BackHandler(onBack = ::back)
        val top = route.lastOrNull()
        Scaffold(
            topBar = {
                TopAppBar(
                    title = {
                        Text(
                            when (top) {
                                null -> "Add Project"
                                is AddProjectRoute.Folder -> top.path?.let(MacPath::name) ?: "Home"
                                is AddProjectRoute.Confirm -> "Confirm Project"
                            },
                            maxLines = 1, overflow = TextOverflow.Ellipsis,
                        )
                    },
                    navigationIcon = {
                        IconButton(onClick = ::back, enabled = !state.adding) {
                            if (top == null) Icon(Icons.Default.Close, "Close without adding a project")
                            else Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back")
                        }
                    },
                    actions = {
                        when (top) {
                            null -> IconButton(onClick = { scope.launch { model.loadSuggestions() } }) {
                                Icon(Icons.Default.Refresh, "Look for repositories again")
                            }
                            is AddProjectRoute.Folder -> {
                                IconButton(onClick = { scope.launch { model.loadFolder(top.path) } }) {
                                    Icon(Icons.Default.Refresh, "Read the folder again")
                                }
                                val folder = (state.folders[top.path] as? AddProjectModel.Load.Loaded)?.value
                                if (folder != null) TextButton(onClick = { go(route + AddProjectRoute.Confirm(folder.path)) }) {
                                    Text("Use Folder")
                                }
                            }
                            is AddProjectRoute.Confirm -> ConfirmAction(model, state, top.path, use) { currentDismiss(null) }
                        }
                    },
                )
            },
        ) { padding ->
            Box(Modifier.padding(padding).fillMaxSize(), contentAlignment = Alignment.TopCenter) {
                Box(Modifier.widthIn(max = 720.dp).fillMaxWidth()) {
                    screens.SaveableStateProvider(screenKey(route)) {
                        when (top) {
                            null -> SuggestedScreen(model, state, scope, confirm = { go(route + AddProjectRoute.Confirm(it)) }) {
                                go(route + AddProjectRoute.Folder(null))
                            }
                            is AddProjectRoute.Folder -> FolderScreen(
                                model, state, scope, top.path,
                                push = { go(route + it) },
                                openThen = ::openThen,
                            )
                            is AddProjectRoute.Confirm -> ConfirmScreen(model, state, scope, top.path, use)
                        }
                    }
                }
            }
        }
        // A folder that the Mac could not read: the person stays where they are.
        state.openFailure?.let { failure ->
            AlertDialog(
                onDismissRequest = model::dismissOpenFailure,
                title = { Text(failure.title) },
                text = { Text(failure.message) },
                confirmButton = { TextButton(onClick = model::dismissOpenFailure) { Text("OK") } },
            )
        }
    }
}

@Composable
private fun SuggestedScreen(
    model: AddProjectModel,
    state: AddProjectState,
    scope: CoroutineScope,
    confirm: (String) -> Unit,
    browse: () -> Unit,
) {
    LaunchedEffect(model) { if (model.state.value.suggestions == null) model.loadSuggestions() }
    LazyColumn(Modifier.fillMaxSize()) {
        item { SetupSectionHeader("Suggested") }
        when (val suggestions = state.suggestions) {
            null, AddProjectModel.Load.Loading -> item { SetupProgress("Looking for repositories next to your projects…") }
            is AddProjectModel.Load.Failed -> item { SetupFailure(suggestions.reason) { scope.launch { model.loadSuggestions() } } }
            is AddProjectModel.Load.Loaded ->
                if (suggestions.value.isEmpty()) item {
                    Note("No other Git repositories are in the folders of your projects. Browse the Mac, or paste a path.")
                } else items(suggestions.value, key = { it.path }) { suggestion ->
                    ListItem(
                        headlineContent = { Text(suggestion.name) },
                        supportingContent = { Text(suggestion.parentPath, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                        leadingContent = { Icon(Icons.Default.Source, null) },
                        trailingContent = { Chevron() },
                        modifier = Modifier.clickable { confirm(suggestion.path) },
                    )
                }
        }
        item { SetupSectionFooter("Git repositories in the folders that hold the projects of this Mac.") }
        item {
            HorizontalDivider(Modifier.padding(vertical = 8.dp))
            ListItem(
                headlineContent = { Text("Browse Folders on the Mac") },
                leadingContent = { Icon(Icons.Default.Folder, null) },
                trailingContent = { Chevron() },
                modifier = Modifier.clickable(onClick = browse),
            )
        }
    }
}

@Composable
private fun FolderScreen(
    model: AddProjectModel,
    state: AddProjectState,
    scope: CoroutineScope,
    path: String?,
    push: (AddProjectRoute) -> Unit,
    openThen: (AddProjectRoute, (() -> Unit) -> Unit) -> Unit,
) {
    // Saved with the screen, so the path is still there when the person comes back.
    var pastedText by rememberSaveable { mutableStateOf("") }
    var pasteRefused by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(path) { if (model.state.value.folders[path] == null) model.loadFolder(path) }
    fun openPastedPath() {
        val pasted = model.pastedPath(pastedText)
        pasteRefused = pasted == null
        // A protected folder that the Mac cannot read says so here, not on Confirm.
        if (pasted != null) openThen(AddProjectRoute.Confirm(pasted)) { model.openPasted(pasted, it) }
    }
    /** A row for a folder that the Mac may not be able to read: the next screen opens only when the listing arrived. */
    fun LazyListScope.openingRow(title: String, icon: ImageVector, folder: String) = item(key = "open:$title:$folder") {
        ListItem(
            headlineContent = { Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            leadingContent = { Icon(icon, null) },
            trailingContent = {
                if (state.openingPath == folder) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                else Chevron()
            },
            modifier = Modifier.clickable(enabled = state.openingPath == null, onClickLabel = "Ask the Mac to open this folder") {
                openThen(AddProjectRoute.Folder(folder)) { model.open(folder, it) }
            },
        )
    }
    LazyColumn(Modifier.fillMaxSize()) {
        if (path == null) {
            item { SetupSectionHeader("Path on the Mac") }
            item {
                val refusal: (@Composable () -> Unit)? =
                    if (pasteRefused) { { Text("Enter a full path that starts with / or ~/.") } } else null
                OutlinedTextField(
                    pastedText, { pastedText = it; pasteRefused = false },
                    Modifier.fillMaxWidth().padding(horizontal = 16.dp),
                    placeholder = { Text("/Users/me/Projects/app") },
                    singleLine = true,
                    isError = pasteRefused,
                    supportingText = refusal,
                    trailingIcon = {
                        val pending = state.openingPath != null && state.openingPath == model.pastedPath(pastedText)
                        if (pending) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                        else TextButton(
                            onClick = ::openPastedPath,
                            enabled = pastedText.isNotBlank() && state.openingPath == null,
                        ) { Text("Open") }
                    },
                    keyboardOptions = KeyboardOptions(autoCorrect = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go),
                    keyboardActions = KeyboardActions(onGo = { if (state.openingPath == null) openPastedPath() }),
                )
            }
            if (model.quickLinks.isNotEmpty()) {
                item { SetupSectionHeader("Near Your Projects") }
                // The folder of a project can be a protected one (`~/Documents`).
                model.quickLinks.forEach { link -> openingRow(link, Icons.Default.Folder, link) }
            }
        }
        when (val listing = state.folders[path]) {
            null, AddProjectModel.Load.Loading -> item { SetupProgress("Reading the folder on the Mac…") }
            is AddProjectModel.Load.Failed -> item { SetupFailure(listing.reason) { scope.launch { model.loadFolder(path) } } }
            is AddProjectModel.Load.Loaded -> {
                val folder = listing.value
                // The folder above a project in a protected location is protected too.
                folder.parentPath?.let { parent ->
                    item { HorizontalDivider(Modifier.padding(vertical = 8.dp)) }
                    openingRow("Enclosing Folder", Icons.Default.DriveFolderUpload, parent)
                }
                item { SetupSectionHeader(folder.path) }
                // Hidden folders are rarely projects; a pasted path still opens one.
                val entries = folder.entries.filterNot { it.isHidden }
                if (entries.isEmpty()) item { Note("No subfolders.") }
                entries.forEach { entry ->
                    when {
                        // macOS protects the folder, and the listing did not look inside. The Mac
                        // tries it now: the next screen opens only when the Mac could list it.
                        entry.needsMac -> openingRow(entry.name, Icons.Default.Folder, entry.path)
                        !entry.isAccessible -> item(key = entry.path) {
                            ListItem(
                                headlineContent = { Text(entry.name) },
                                leadingContent = { Icon(Icons.Default.FolderOff, null) },
                                trailingContent = { Text("No access", style = MaterialTheme.typography.labelMedium) },
                                colors = ListItemDefaults.colors(
                                    headlineColor = MaterialTheme.colorScheme.onSurfaceVariant,
                                    leadingIconColor = MaterialTheme.colorScheme.outline,
                                ),
                            )
                        }
                        // A subfolder of a repository makes the same project, so a repository opens Confirm.
                        entry.isRepository || entry.alreadyAdded -> item(key = entry.path) {
                            ListItem(
                                headlineContent = { Text(entry.name) },
                                leadingContent = { Icon(if (entry.isRepository) Icons.Default.Source else Icons.Default.Folder, null) },
                                trailingContent = {
                                    Row(verticalAlignment = Alignment.CenterVertically) {
                                        if (entry.alreadyAdded) Text("Added", style = MaterialTheme.typography.labelMedium)
                                        Chevron()
                                    }
                                },
                                modifier = Modifier.clickable { push(AddProjectRoute.Confirm(entry.path)) },
                            )
                        }
                        else -> item(key = entry.path) {
                            ListItem(
                                headlineContent = { Text(entry.name) },
                                leadingContent = { Icon(Icons.Default.Folder, null) },
                                trailingContent = { Chevron() },
                                modifier = Modifier.clickable { push(AddProjectRoute.Folder(entry.path)) },
                            )
                        }
                    }
                }
                if (folder.omittedCount > 0) item {
                    SetupSectionFooter("${folder.omittedCount} more folders are not shown. Paste a path to open one.")
                }
            }
        }
    }
}

@Composable
private fun ConfirmAction(model: AddProjectModel, state: AddProjectState, path: String, use: AddProjectUse, done: () -> Unit) {
    val project = (state.confirmation as? AddProjectModel.Confirmation.Resolved)?.project
    val alreadyAdded = project?.alreadyAdded == true
    when {
        state.adding -> CircularProgressIndicator(Modifier.padding(horizontal = 16.dp).size(24.dp), strokeWidth = 2.dp)
        // Nothing to add and nothing to select: the sheet closes, and the Mac is not asked.
        alreadyAdded && use == AddProjectUse.Manage ->
            TextButton(onClick = done, enabled = state.confirmedPath == path) { Text("Done") }
        else -> TextButton(onClick = model::add, enabled = state.canAdd && state.confirmedPath == path) {
            Text(if (alreadyAdded) "Select" else "Add")
        }
    }
}

@Composable
private fun ConfirmScreen(model: AddProjectModel, state: AddProjectState, scope: CoroutineScope, path: String, use: AddProjectUse) {
    LaunchedEffect(path) {
        val now = model.state.value
        if (now.confirmedPath != path || now.confirmation == null) model.resolve(path)
    }
    LazyColumn(Modifier.fillMaxSize()) {
        when (val confirmation = if (state.confirmedPath == path) state.confirmation else null) {
            null, AddProjectModel.Confirmation.Resolving -> item { SetupProgress("Asking the Mac about this folder…") }
            is AddProjectModel.Confirmation.Failed -> item { SetupFailure(confirmation.reason) { scope.launch { model.resolve(path) } } }
            is AddProjectModel.Confirmation.NeedsMac -> {
                val protected = confirmation.protected
                item {
                    ListItem(
                        headlineContent = { Text(protected.title) },
                        leadingContent = { Icon(Icons.Default.Lock, null) },
                    )
                }
                item { SetupSectionFooter(protected.message) }
                if (protected.reason != AddProjectModel.Protected.Reason.NotTried) item {
                    TextButton(onClick = { scope.launch { model.resolve(path) } }, Modifier.padding(horizontal = 8.dp)) {
                        Text("Try Again")
                    }
                }
            }
            is AddProjectModel.Confirmation.Resolved -> {
                val project = confirmation.project
                item { Field("Name", project.name) }
                item { Field("Kind", if (project.isRepository) "Git repository" else "Folder") }
                // The caller already lists a project with this name.
                model.parentPathIfTheNameIsTaken(project)?.let { parent -> item { Field("In Folder", parent) } }
                item { Field("Location", project.root, monospace = true) }
                if (project.isRepository && !MacPath.same(path, project.root)) item {
                    SetupSectionFooter("This folder is in a Git repository. Prowl adds the whole repository.")
                }
                item {
                    SetupSectionFooter(
                        when {
                            !project.alreadyAdded ->
                                "Prowl on the Mac adds the project in the background and shows that this device added it."
                            use == AddProjectUse.NewSession -> "The Mac already has this project. Select it to start a session there."
                            else -> "The Mac already has this project."
                        }
                    )
                }
            }
        }
        state.notice?.let { notice ->
            item {
                ListItem(
                    headlineContent = { Text(notice) },
                    leadingContent = { Icon(Icons.Default.Sync, null) },
                    colors = ListItemDefaults.colors(headlineColor = NOTICE, leadingIconColor = NOTICE),
                )
            }
        }
        state.error?.let { error -> item { SetupFailureLabel(error, selectable = true) } }
    }
}

private val NOTICE = Color(0xFFC25C12)

@Composable
private fun Field(label: String, value: String, monospace: Boolean = false) {
    ListItem(
        headlineContent = { Text(label) },
        supportingContent = {
            SelectionContainer {
                Text(value, fontFamily = if (monospace) FontFamily.Monospace else null)
            }
        },
    )
}

@Composable
internal fun SetupSectionHeader(text: String) {
    Text(
        text, Modifier.padding(start = 16.dp, end = 16.dp, top = 16.dp, bottom = 4.dp),
        color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.titleSmall,
        maxLines = 1, overflow = TextOverflow.Ellipsis,
    )
}

@Composable
internal fun SetupSectionFooter(text: String) {
    Text(
        text, Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
        color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall,
    )
}

@Composable
private fun Note(text: String) {
    Text(text, Modifier.padding(horizontal = 16.dp, vertical = 12.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
}

@Composable
internal fun SetupProgress(text: String) {
    Row(
        Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
        Text(text, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
internal fun SetupFailureLabel(text: String, selectable: Boolean = false) {
    Row(Modifier.padding(horizontal = 16.dp, vertical = 8.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Icon(Icons.Default.ErrorOutline, null, tint = MaterialTheme.colorScheme.error)
        if (selectable) SelectionContainer { Text(text, color = MaterialTheme.colorScheme.error) }
        else Text(text, color = MaterialTheme.colorScheme.error)
    }
}

/** A failed read, with a way to ask the Mac again. */
@Composable
internal fun SetupFailure(reason: String, retry: () -> Unit) {
    Column {
        SetupFailureLabel(reason)
        TextButton(onClick = retry, Modifier.padding(horizontal = 8.dp)) { Text("Try Again") }
    }
}

@Composable
private fun Chevron() {
    Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, tint = MaterialTheme.colorScheme.outline)
}
