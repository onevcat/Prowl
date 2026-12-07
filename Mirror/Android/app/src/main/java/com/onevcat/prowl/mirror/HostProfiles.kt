package com.onevcat.prowl.mirror

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.google.gson.JsonObject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

internal data class HostProfilesState(
    val load: SetupLoad = SetupLoad.Loading,
    val profiles: List<JsonObject> = emptyList(),
) {
    /** No Profile of this Mac can start a session. */
    val hasNoUsableProfile get() = load == SetupLoad.Loaded && profiles.none { it.canLaunchProfile() }
}

/**
 * The Agent Profiles of one Mac (docs-ai 099). It reads `profiles` only: the editor asks for the
 * agents when it opens, because `profiles runtimes` makes the Mac look for every agent.
 */
internal class HostProfilesModel(private val channel: SetupChannel, private val scope: CoroutineScope) {
    private val mutableState = MutableStateFlow(HostProfilesState())
    val state: StateFlow<HostProfilesState> = mutableState
    private var loading: Job? = null

    fun load() {
        loading?.cancel()
        mutableState.update { if (it.profiles.isEmpty()) it.copy(load = SetupLoad.Loading) else it }
        loading = scope.launch {
            try {
                val profiles = channel.read(Commands.profiles()).array("profiles").map { it.asJsonObject }
                mutableState.value = HostProfilesState(SetupLoad.Loaded, profiles)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                mutableState.update { it.copy(load = SetupLoad.Failed(e.message ?: "The Mac did not answer.")) }
            }
        }
    }
}

/**
 * The Agent Profiles of one Mac as a full-screen page: the list, and the same editor as New
 * Session for a new Profile and an edit.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun HostProfilesPage(channel: SetupChannel, hostName: String, close: () -> Unit) {
    val scope = rememberCoroutineScope()
    val model = remember(channel) { HostProfilesModel(channel, scope) }
    val state by model.state.collectAsState()
    var editor by remember { mutableStateOf<ProfileEditorStart?>(null) }
    LaunchedEffect(model) { model.load() }
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Scaffold(
            topBar = {
                TopAppBar(
                    title = { Text(hostName, maxLines = 1) },
                    navigationIcon = { IconButton(onClick = close) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") } },
                    actions = {
                        IconButton(onClick = model::load, enabled = state.load != SetupLoad.Loading) {
                            Icon(Icons.Default.Refresh, "Load the Agent Profiles of the Mac again")
                        }
                    },
                )
            },
        ) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
                LazyColumn(Modifier.widthIn(max = 720.dp).fillMaxWidth(), contentPadding = PaddingValues(bottom = 24.dp)) {
                    when (val load = state.load) {
                        SetupLoad.Loading -> item {
                            Row(Modifier.padding(horizontal = 20.dp), verticalAlignment = Alignment.CenterVertically) {
                                CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                                Spacer(Modifier.width(12.dp))
                                Text("Loading Agent Profiles…", color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                        is SetupLoad.Failed -> item {
                            Column(Modifier.padding(horizontal = 20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                                Text(load.reason, color = MaterialTheme.colorScheme.error)
                                OutlinedButton(onClick = model::load) { Text("Try Again") }
                            }
                        }
                        SetupLoad.Loaded -> {
                            if (state.profiles.isEmpty()) item {
                                Text(
                                    "This Mac has no Agent Profile.", Modifier.padding(horizontal = 20.dp, vertical = 12.dp),
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                            items(state.profiles, key = { it.string("id") }) { profile ->
                                // A Profile without a revision comes from a Mac that cannot change it.
                                val editable = profile.optionalString("revision") != null
                                ListItem(
                                    headlineContent = { Text(profile.string("name")) },
                                    supportingContent = { Text(profile.profileDetail()) },
                                    leadingContent = { AgentMark(profile.string("runtime")) },
                                    modifier = Modifier.clickable(enabled = editable) {
                                        editor = ProfileEditorStart.Edit(profile.string("id"))
                                    },
                                )
                            }
                            item {
                                SetupFootnote(
                                    "Delete, reorder and the other settings of a Profile are in Prowl on the Mac.",
                                    Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                                )
                                HorizontalDivider(Modifier.padding(vertical = 8.dp))
                                ListItem(
                                    headlineContent = { Text("Add Profile…", color = MaterialTheme.colorScheme.primary) },
                                    leadingContent = { Icon(Icons.Default.Add, null, tint = MaterialTheme.colorScheme.primary) },
                                    modifier = Modifier.clickable { editor = ProfileEditorStart.New() },
                                )
                            }
                        }
                    }
                }
            }
        }
        editor?.let { start ->
            ProfileEditorSheet(channel, start, state.profiles) { saved ->
                editor = null
                if (saved != null) model.load()
            }
        }
    }
}

private fun JsonObject.profileDetail(): String {
    if (!canLaunchProfile()) {
        return if (flag("enabled")) record("availability").optionalString("reason") ?: "Unavailable" else "Disabled"
    }
    return listOfNotNull(agentDisplayName(string("runtime")), optionalString("model"), optionalString("reasoning_effort"))
        .joinToString(" · ")
}

/**
 * The step after pairing that a Mac without a usable Agent Profile needs (docs-ai 099 D3). It
 * shows nothing while the Mac has a Profile that can start a session. The Agents screen owns
 * [model] and the editor that [add] opens, so a reconnection that hides this step keeps a save.
 */
@Composable
internal fun MissingProfileStep(model: HostProfilesModel, add: () -> Unit) {
    val state by model.state.collectAsState()
    LaunchedEffect(model) { model.load() }
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
        when (val load = state.load) {
            is SetupLoad.Failed -> SetupFailure(load.reason, model::load)
            else -> if (state.hasNoUsableProfile) {
                SetupFootnote("This Mac has no Agent Profile that can start a session.", Modifier.testTag("missing-profile-step"))
                OutlinedButton(onClick = add, modifier = Modifier.testTag("missing-profile-add")) {
                    Icon(Icons.Default.Add, null, Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text("Add Profile…")
                }
            }
        }
    }
}

/**
 * The sheets of the first steps, owned by the Agents screen: they stay while the roster
 * reconnects, and the step models read the Mac again after a save.
 */
@Composable
internal fun FirstStepSheets(
    channel: SetupChannel,
    projects: HostProjectsModel,
    profiles: HostProfilesModel,
    addsProject: Boolean,
    addsProfile: Boolean,
    closeProject: () -> Unit,
    closeProfile: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    if (addsProject) AddProjectSheet(channel, projects.state.collectAsState().value.rootsOnTheMac, AddProjectUse.Manage) { added ->
        closeProject()
        if (added != null) scope.launch { projects.finish(added) }
    }
    if (addsProfile) ProfileEditorSheet(channel, ProfileEditorStart.New(), profiles.state.collectAsState().value.profiles) { saved ->
        closeProfile()
        if (saved != null) profiles.load()
    }
}
