package com.onevcat.prowl.mirror

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

internal data class HostProjectsState(
    val load: HostProjectsModel.LoadState = HostProjectsModel.LoadState.Loading,
    /** In the order of the Mac. */
    val projects: List<HostProjectsModel.Project> = emptyList(),
    /**
     * The Mac stored a project that this device added, and could not open it. Such a project is
     * not in [projects], so the screen says what happened.
     */
    val problem: String? = null,
) {
    /** The Mac has no project that a session can start in. */
    val hasNoProject get() = load == HostProjectsModel.LoadState.Loaded && projects.isEmpty()

    /** The roots of the projects on the Mac, for Add Project. It browses the Mac, so remote projects are left out. */
    val rootsOnTheMac get() = projects.filter { it.isOnTheMac }.map { it.root }
}

/** The projects of one Mac, for the management page and the first steps after pairing (docs-ai 099 D3). */
internal class HostProjectsModel(val channel: SetupChannel) {
    sealed interface LoadState {
        data object Loading : LoadState

        data class Failed(val reason: String) : LoadState

        data object Loaded : LoadState
    }

    /** A project of the Mac, with the number of its worktrees. */
    data class Project(
        val root: String,
        val name: String,
        /**
         * The host of a remote folder (SSH); null for a folder on the Mac. A remote project at the
         * path of a project on the Mac is another project, and so are the projects of two hosts at
         * one path.
         */
        val host: Host? = null,
        val worktreeCount: Int,
    ) {
        val id get() = "${host?.id.orEmpty()}\n$root"
        val isOnTheMac get() = host == null
    }

    /**
     * [id] is the ID of the host profile on the Mac. Two profiles can have the same label, so the
     * label is only what the row shows. An older Host sends no ID; the label is then the ID.
     */
    data class Host(val id: String, val label: String)

    private val mutableState = MutableStateFlow(HostProjectsState())
    val state: StateFlow<HostProjectsState> = mutableState.asStateFlow()

    /** The root of the project that `problem` is about. A list that has it on the Mac ends the message. */
    private var problemRoot: String? = null

    suspend fun load() {
        if (state.value.projects.isEmpty()) mutableState.update { it.copy(load = LoadState.Loading) }
        try {
            val worktrees = listedWorktrees(channel.read(Commands.list())).distinctBy { it.string("id") }
            val projects = mutableListOf<Project>()
            for (worktree in worktrees) {
                val root = MacPath.trimmed(worktree.string("root_path"))
                val host = worktree.get("host")?.takeIf { it.isJsonObject }?.asJsonObject?.let {
                    val label = it.string("label")
                    Host(it.optionalString("profile_id") ?: label, label)
                }
                val index = projects.indexOfFirst { it.root == root && it.host?.id == host?.id }
                if (index >= 0) projects[index] = projects[index].copy(worktreeCount = projects[index].worktreeCount + 1)
                else projects += Project(root, MacPath.name(root), host, 1)
            }
            val solved = problemRoot?.let { root -> projects.any { it.isOnTheMac && it.root == root } } == true
            if (solved) problemRoot = null
            mutableState.update {
                it.copy(load = LoadState.Loaded, projects = projects, problem = if (solved) null else it.problem)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            mutableState.update { it.copy(load = LoadState.Failed(e.message ?: "The Mac did not answer.")) }
        }
    }

    /** Add Project closed with a project that the Mac has now: the list is read again. */
    suspend fun finish(added: AddedProject) {
        val problem = added.problem?.let { "Prowl on the Mac added “${added.name}”, but could not open it: $it" }
        problemRoot = if (problem == null) null else MacPath.trimmed(added.root)
        mutableState.update { it.copy(problem = problem) }
        load()
    }
}

/** The projects of one Mac (docs-ai 099 D3): the list, and the same Add Project sheet as New Session. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun HostProjectsPage(channel: SetupChannel, hostName: String, close: () -> Unit) {
    val model = remember(channel) { HostProjectsModel(channel) }
    val state by model.state.collectAsState()
    val scope = rememberCoroutineScope()
    var addsProject by remember { mutableStateOf(false) }
    LaunchedEffect(model) { model.load() }
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        BackHandler(onBack = close)
        Scaffold(
            topBar = {
                TopAppBar(
                    title = { Text(hostName, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    navigationIcon = { IconButton(onClick = close) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") } },
                    actions = {
                        IconButton(onClick = { scope.launch { model.load() } }) {
                            Icon(Icons.Default.Refresh, "Load the projects of the Mac again")
                        }
                    },
                )
            },
        ) { padding ->
            Box(Modifier.padding(padding).fillMaxSize(), contentAlignment = Alignment.TopCenter) {
                LazyColumn(Modifier.widthIn(max = 720.dp).fillMaxSize()) {
                    when (val load = state.load) {
                        HostProjectsModel.LoadState.Loading -> item { SetupProgress("Loading projects…") }
                        is HostProjectsModel.LoadState.Failed -> item { SetupFailure(load.reason) { scope.launch { model.load() } } }
                        HostProjectsModel.LoadState.Loaded -> {
                            if (state.projects.isEmpty()) item {
                                Text(
                                    "This Mac has no project.", Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                            // The rows do nothing on a tap: remove, rename and worktrees stay on the Mac.
                            items(state.projects, key = { it.id }) { project -> ProjectRow(project) }
                            item { SetupSectionFooter("Remove a project, and manage its worktrees, in Prowl on the Mac.") }
                            item {
                                HorizontalDivider(Modifier.padding(vertical = 8.dp))
                                ListItem(
                                    headlineContent = { Text("Add Project…", color = MaterialTheme.colorScheme.primary) },
                                    leadingContent = { Icon(Icons.Default.Add, null, tint = MaterialTheme.colorScheme.primary) },
                                    modifier = Modifier.clickable(onClickLabel = "Add a folder on the Mac as a project") {
                                        addsProject = true
                                    },
                                )
                            }
                            state.problem?.let { problem -> item { SetupFailureLabel(problem) } }
                        }
                    }
                }
            }
        }
        if (addsProject) AddProjectSheet(model.channel, state.rootsOnTheMac, AddProjectUse.Manage) { added ->
            addsProject = false
            if (added != null) scope.launch { model.finish(added) }
        }
    }
}

@Composable
private fun ProjectRow(project: HostProjectsModel.Project) {
    ListItem(
        headlineContent = { Text(project.name) },
        // Two projects can have the same name in different folders.
        supportingContent = {
            Text(
                project.host?.let { "${it.label} · ${project.root}" } ?: project.root,
                maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
        },
        leadingContent = { Icon(Icons.Default.Folder, null) },
        trailingContent = {
            if (project.worktreeCount > 1) Text("${project.worktreeCount} worktrees", style = MaterialTheme.typography.labelMedium)
        },
    )
}
