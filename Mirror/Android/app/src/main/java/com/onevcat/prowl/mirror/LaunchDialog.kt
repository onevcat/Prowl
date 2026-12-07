package com.onevcat.prowl.mirror

import androidx.compose.foundation.*
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.*
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.google.gson.JsonObject

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun LaunchDialog(session: Session, projectPanes: Set<String>? = null, dismiss: () -> Unit) {
    val model = session.launch
    val state by model.state.collectAsState()
    var worktrees by remember { mutableStateOf(false) }
    var profiles by remember { mutableStateOf(false) }
    val worktree = state.worktrees.firstOrNull { it.string("id") == state.worktree }
    val profile = state.profiles.firstOrNull { it.string("id") == state.profile }
    val capabilities = session.state.collectAsState().value.capabilities
    // Nil when the Host cannot change Profiles or projects for this device (docs-ai 099).
    val profileEdit = SetupCommands.PROFILE_EDIT in capabilities
    val projectAdd = SetupCommands.PROJECT_ADD in capabilities
    var profileEditor by remember { mutableStateOf<ProfileEditorStart?>(null) }
    var addsProject by remember { mutableStateOf(false) }
    // The project that this device added last, and why the Mac could not open it.
    var addedProjectName by remember { mutableStateOf<String?>(null) }
    var addedProjectProblem by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(model, projectPanes) { model.open(projectPanes) }
    LaunchedEffect(state.created) { if (state.created != null) dismiss() }
    DisposableEffect(model) { onDispose { model.clearPins() } }
    ModalBottomSheet(onDismissRequest = { if (!state.creating) dismiss() }) {
        // The sheet is a window of its own, with its own focus.
        val focus = LocalFocusManager.current
        Column(
            Modifier.align(Alignment.CenterHorizontally).widthIn(max = 720.dp).fillMaxWidth()
                .verticalScroll(rememberScrollState()).padding(start = 20.dp, end = 20.dp, bottom = 24.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("New Session", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                IconButton(onClick = { model.open(projectPanes) }, enabled = !state.creating && !state.loading && !state.uncertain) {
                    Icon(Icons.Default.Refresh, "Refresh projects and Agent Profiles")
                }
            }
            if (state.loading) Row(
                Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                Text("Loading projects and Profiles…", style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Spacer(Modifier.height(12.dp))
            OutlinedTextField(
                state.prompt, model::setPrompt, placeholder = { Text("What would you like to work on?") },
                modifier = Modifier.fillMaxWidth(), maxLines = 6, enabled = !state.creating,
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { focus.clearFocus() }),
                shape = androidx.compose.foundation.shape.RoundedCornerShape(20.dp),
            )
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.Center) {
                Box {
                    AssistChip(
                        onClick = { worktrees = true }, leadingIcon = { Icon(Icons.Default.Folder, null) },
                        label = {
                            val label = worktree?.let {
                                val project = it.string("root_path").trimEnd('/').substringAfterLast('/').ifBlank { "/" }
                                "$project · ${it.string("name")}"
                            }
                            Text(label ?: "Choose a project", maxLines = 1, overflow = TextOverflow.Ellipsis)
                        },
                        enabled = (state.worktrees.isNotEmpty() || projectAdd) && !state.creating,
                    )
                    DropdownMenu(worktrees, { worktrees = false }) {
                        state.worktrees.groupBy { it.string("root_path") }.forEach { (root, trees) ->
                            ListItem(headlineContent = { Text(root.substringAfterLast('/')) },
                                supportingContent = { Text(root) })
                            trees.forEach { tree ->
                                DropdownMenuItem(
                                    text = {
                                        Column {
                                            Text(tree.string("name"))
                                            Text(tree.string("path"), style = MaterialTheme.typography.bodySmall)
                                        }
                                    },
                                    leadingIcon = {
                                        if (tree.string("id") == state.worktree) Icon(Icons.Default.Check, "Selected")
                                    },
                                    onClick = { model.selectWorktree(tree.string("id")); worktrees = false },
                                )
                            }
                        }
                        if (projectAdd) {
                            if (state.worktrees.isNotEmpty()) HorizontalDivider()
                            DropdownMenuItem(
                                text = { Text("Add Project…") },
                                leadingIcon = { Icon(Icons.Default.Add, null) },
                                onClick = { worktrees = false; focus.clearFocus(); addsProject = true },
                                modifier = Modifier.testTag("launch-add-project"),
                            )
                        }
                    }
                }
                Box {
                    AssistChip(
                        onClick = { profiles = true },
                        leadingIcon = { profile?.optionalString("runtime")?.let { AgentMark(it) } },
                        label = { Text(profile?.string("name") ?: "Agent Profile") },
                        enabled = (state.profiles.isNotEmpty() || profileEdit) && !state.creating,
                    )
                    DropdownMenu(profiles, { profiles = false }) {
                        state.profiles.forEach { entry ->
                            DropdownMenuItem(
                                text = {
                                    Column {
                                        Text(entry.string("name"))
                                        val detail = listOfNotNull(entry.optionalString("model"), entry.optionalString("reasoning_effort")).joinToString(" · ")
                                        if (detail.isNotEmpty()) Text(detail, style = MaterialTheme.typography.bodySmall)
                                        if (!entry.canLaunchProfile()) Text(
                                            if (!entry.flag("enabled")) "Disabled"
                                            else entry.record("availability").optionalString("reason") ?: "Unavailable",
                                            style = MaterialTheme.typography.bodySmall,
                                        )
                                    }
                                },
                                leadingIcon = { entry.optionalString("runtime")?.let { AgentMark(it) } },
                                enabled = entry.canLaunchProfile(),
                                onClick = { model.selectProfile(entry.string("id")); profiles = false },
                            )
                        }
                        if (profileEdit) {
                            if (state.profiles.isNotEmpty()) HorizontalDivider()
                            DropdownMenuItem(
                                text = { Text("Add Profile…") },
                                leadingIcon = { Icon(Icons.Default.Add, null) },
                                onClick = { profiles = false; focus.clearFocus(); profileEditor = ProfileEditorStart.New(duplicating = null) },
                                modifier = Modifier.testTag("launch-add-profile"),
                            )
                            if (profile != null && profile.optionalString("revision") != null) DropdownMenuItem(
                                text = { Text("Edit “${profile.string("name")}”…") },
                                leadingIcon = { Icon(Icons.Default.Edit, null) },
                                onClick = { profiles = false; focus.clearFocus(); profileEditor = ProfileEditorStart.Edit(profile.string("id")) },
                                modifier = Modifier.testTag("launch-edit-profile"),
                            )
                        }
                    }
                }
            }
            val tooLong = state.prompt.toByteArray().size > Wire.MAX_INPUT
            Text(
                state.error ?: if (tooLong) "The message is too long."
                else "Uses the Host Profile’s model, permissions and launch settings.",
                color = if (state.error != null || tooLong) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
                style = MaterialTheme.typography.bodySmall,
            )
            if (state.loadFailed) TextButton(onClick = { model.open(projectPanes) }, modifier = Modifier.testTag("launch-retry")) {
                Icon(Icons.Default.Refresh, null, Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text("Try Again")
            }
            // The note ends when a load finds the added project or the person chooses one.
            if (state.pinnedRoot != null && !state.loading) {
                val note = addedProjectProblem ?: addedProjectName?.takeUnless { state.loadFailed }?.let {
                    "Prowl on the Mac added “$it”, but it is not in the list yet. Refresh, or choose a project."
                }
                if (note != null) Text(note, Modifier.testTag("launch-added-project-problem"),
                    color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
            }
            if (!state.loading && !state.loadFailed) {
                if (state.worktrees.isEmpty()) {
                    if (projectAdd) TextButton(onClick = { focus.clearFocus(); addsProject = true }, modifier = Modifier.testTag("launch-add-first-project")) {
                        Icon(Icons.Default.CreateNewFolder, null, Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("This Mac has no project. Add one…")
                    } else Text(
                        "Open a project in Prowl on the Mac, then refresh. To add one from this device, update Prowl on the Mac.",
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
                if (state.profiles.isEmpty()) {
                    if (profileEdit) TextButton(
                        onClick = { focus.clearFocus(); profileEditor = ProfileEditorStart.New(duplicating = null) },
                        modifier = Modifier.testTag("launch-add-first-profile"),
                    ) {
                        Icon(Icons.Default.PersonAdd, null, Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("This Mac has no Agent Profile. Add one…")
                    } else Text(
                        "Configure an Agent Profile in Prowl on the Mac, then refresh. To add one from this device, update Prowl on the Mac.",
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
                if (state.worktrees.isNotEmpty() && state.profiles.isNotEmpty()) profileCannotStart(profile, state.profiles)?.let {
                    Text(it, Modifier.testTag("launch-no-profile-can-start"), style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            if (state.uncertain) {
                TextButton(onClick = { session.refreshPanes(); dismiss() }) { Text("Review Host panes") }
                TextButton(onClick = model::acknowledgeUnknown) { Text("I checked Host; allow another creation") }
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                TextButton(onClick = dismiss, enabled = !state.creating) { Text("Cancel") }
                Button(onClick = model::create, enabled = state.canCreate) {
                    if (state.creating || state.loading) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                    else Icon(Icons.Default.ArrowUpward, "Create session")
                }
            }
        }
    }
    profileEditor?.let { start ->
        ProfileEditorSheet(session.setup, start, state.profiles) { saved ->
            profileEditor = null
            if (saved != null) {
                // The saved Profile is the selection, before the last one started from this
                // device and the default choice; the typed message stays in the model.
                model.pinProfile(saved)
                model.open(projectPanes)
            }
        }
    }
    if (addsProject) {
        val knownRoots = state.worktrees.filterNot { it.isRemote }.map { it.string("root_path") }.distinct()
        AddProjectSheet(session.setup, knownRoots, AddProjectUse.NewSession) { added ->
            addsProject = false
            if (added != null) {
                // The new project is the selection, before the project the person started from.
                // Without its worktree, the next load finds it by the root, or selects nothing.
                model.pinProject(added.worktreeID, added.root)
                addedProjectName = added.name
                addedProjectProblem = added.problem?.let { "Prowl on the Mac added “${added.name}”, but could not open it: $it" }
                model.open(projectPanes)
            }
        }
    }
}

/**
 * Why no session can start although the Mac has Profiles: the selected one is not available (a
 * Profile that was just saved stays selected), or none of them is.
 */
internal fun profileCannotStart(selected: JsonObject?, profiles: List<JsonObject>): String? {
    fun detail(profile: JsonObject) =
        if (!profile.flag("enabled")) "Disabled" else profile.record("availability").optionalString("reason") ?: "Unavailable"
    if (selected != null && !selected.canLaunchProfile())
        return "“${selected.string("name")}” cannot start a session: ${detail(selected)}"
    if (profiles.isEmpty() || profiles.any { it.canLaunchProfile() }) return null
    val reasons = profiles.map(::detail).toSet()
    val reason = reasons.singleOrNull() ?: "its agent is not installed on the Mac, or it is disabled"
    return "No Agent Profile can start a session: $reason"
}
