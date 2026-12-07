package com.onevcat.prowl.mirror

import com.google.gson.JsonObject
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Test

/** Add Project from the phone (docs-ai 099 D2): suggestions, browse, confirm, and the add with the repeat rules of a setup write. */
@OptIn(ExperimentalCoroutinesApi::class)
class AddProjectTest {
    private val AddProjectModel.resolved get() = (state.value.confirmation as? AddProjectModel.Confirmation.Resolved)?.project

    private fun AddProjectModel.home() = (state.value.folders[null] as? AddProjectModel.Load.Loaded)?.value

    // Suggested and Browse

    @Test
    fun suggestionsAreTheRepositoriesNextToTheProjects() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(listOf("/Projects/Prowl"), mac.channel, backgroundScope)
        assertNull(model.state.value.suggestions)

        model.loadSuggestions()

        val suggestions = (model.state.value.suggestions as AddProjectModel.Load.Loaded).value
        assertEquals(listOf("Kingfisher"), suggestions.map { it.name })
        assertEquals("/Projects", suggestions.first().parentPath)
    }

    @Test
    fun aFailedReadOffersRetryAndALeftReadAsksAgainLater() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        mac.reachable = false
        model.loadSuggestions()
        assertTrue(model.state.value.suggestions is AddProjectModel.Load.Failed)

        // The person left the screen while the read waited: no failure, the next visit reads.
        mac.reachable = true
        mac.cancelsReads = true
        model.loadFolder(null)
        assertFalse(model.state.value.folders.containsKey(null))
    }

    @Test
    fun aReadThatTheScreenCancelsLeavesNoState() = runTest {
        val mac = FakeProjectMac()
        mac.holdLists = true
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        val screen = launch { model.loadFolder(null) }
        runCurrent()
        assertEquals(AddProjectModel.Load.Loading, model.state.value.folders[null])

        screen.cancel()
        runCurrent()

        assertFalse(model.state.value.folders.containsKey(null))
    }

    @Test
    fun browseStartsAtHomeAndMarksEachFolder() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(listOf("/Projects/Prowl/", "/Projects/Other", "/Work/App"), mac.channel, backgroundScope)
        assertEquals(listOf("/Projects", "/Work"), model.quickLinks)

        model.loadFolder(null)

        val home = model.home()!!
        assertEquals("/Users/me", home.path)
        assertEquals("/Users", home.parentPath)
        val documents = home.entries.first { it.name == "Documents" }
        assertTrue(documents.needsMac)
        assertFalse(documents.isAccessible)
        assertFalse(mac.sent.last().command.record("foldersList").record("_0").has("path"))

        model.loadFolder("/Projects")
        val projects = (model.state.value.folders["/Projects"] as AddProjectModel.Load.Loaded).value
        val prowl = projects.entries.first { it.name == "Prowl" }
        assertTrue(prowl.isRepository && prowl.alreadyAdded)
        val notes = projects.entries.first { it.name == "Notes" }
        assertFalse(notes.isRepository || notes.alreadyAdded || notes.needsMac)

        // A pasted path: `~` is the home folder of the Mac; a relative path is refused.
        assertEquals("/Users/me/Code", model.pastedPath("  ~/Code/ "))
        assertEquals("/Projects/Notes", model.pastedPath("/Projects/Notes/"))
        assertNull(model.pastedPath("Projects/Notes"))
    }

    // Protected folders

    /** A listing does not look inside a protected folder. Opening it makes the Mac try it. */
    @Test
    fun aProtectedFolderThatTheMacCanReadOpens() = runTest {
        val mac = FakeProjectMac()
        mac.store = FakeProjectMac.store(desktop = null)
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.loadFolder(null)
        assertTrue(model.home()!!.entries.first { it.name == "Desktop" }.needsMac)

        var listed = false
        model.open("/Users/me/Desktop") { listed = true }
        assertEquals("/Users/me/Desktop", model.state.value.openingPath)
        runCurrent()

        assertTrue(listed)
        assertNull(model.state.value.openingPath)
        assertNull(model.state.value.openFailure)
        val desktop = (model.state.value.folders["/Users/me/Desktop"] as AddProjectModel.Load.Loaded).value
        val sketches = desktop.entries.first()
        assertTrue(sketches.name == "Sketches" && sketches.isRepository && !sketches.needsMac)
    }

    /** macOS denies the folder, or still asks on the Mac: it does not open, and the reason is ready for the alert. */
    @Test
    fun aProtectedFolderThatTheMacCannotReadSaysWhy() = runTest {
        for ((reason, title) in listOf("denied" to "macOS Does Not Allow This Folder", "no_answer" to "The Mac Did Not Answer")) {
            val mac = FakeProjectMac()
            mac.store = FakeProjectMac.store(desktop = reason)
            val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)

            var listed = false
            model.open("/Users/me/Desktop") { listed = true }
            runCurrent()

            assertFalse(listed)
            val failure = model.state.value.openFailure!!
            assertEquals(title, failure.title)
            assertTrue(failure.message.contains("/Users/me/Desktop"))
            assertFalse(model.state.value.folders.containsKey("/Users/me/Desktop"))
            assertNull(model.state.value.openingPath)
            model.dismissOpenFailure()
            assertNull(model.state.value.openFailure)
        }
    }

    /** A Mac before the tries refuses every protected folder and gives no reason. */
    @Test
    fun aRefusalWithoutAReasonSaysToAddTheFolderOnTheMac() = runTest {
        val refusal = obj(
            "ok" to false,
            "error" to obj(
                "code" to "FOLDER_NEEDS_MAC", "message" to "protected",
                "details" to obj("path" to "/Users/me/Documents"),
            ),
        )
        val model = AddProjectModel(emptyList(), SetupChannel({ _, _, _ -> refusal }, { true }), backgroundScope)

        model.open("/Users/me/Documents") { fail("Should not open") }
        runCurrent()

        assertEquals("Add This Folder on the Mac", model.state.value.openFailure?.title)
    }

    @Test
    fun aFolderThatDoesNotOpenForAnotherReasonShowsTheMessageOfTheMac() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)

        model.open("/Users/me/Gone") { fail("Should not open") }
        runCurrent()

        assertEquals(
            AddProjectModel.OpenFailure("The Folder Did Not Open", "No folder is at this path."),
            model.state.value.openFailure,
        )
    }

    /** Only a pasted path that makes a project goes on to Confirm. Every failure stays where the person typed the path. */
    @Test
    fun aPastedPathInADeniedFolderFailsBeforeConfirm() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)

        model.openPasted("/Users/me/Documents/App") { fail("Should not confirm") }
        runCurrent()
        assertEquals("macOS Does Not Allow This Folder", model.state.value.openFailure?.title)
        assertNull(model.state.value.openingPath)

        var confirmed = false
        model.openPasted("/Projects/Kingfisher/Sources") { confirmed = true }
        runCurrent()
        assertTrue(confirmed)
        assertNull(model.state.value.openFailure)
        assertEquals("/Projects/Kingfisher", model.resolved?.root)

        model.openPasted("/Projects/Gone") { fail("Should not confirm") }
        runCurrent()
        assertEquals(
            AddProjectModel.OpenFailure("The Folder Did Not Open", "No folder is at this path."),
            model.state.value.openFailure,
        )
    }

    /** The person left the screen while the Mac still answered: the answer is dropped, also when it arrives. */
    @Test
    fun anOpenThatThePersonLeftHasNoResult() = runTest {
        val mac = FakeProjectMac()
        mac.hold("/Projects/Notes")
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)

        model.openPasted("/Projects/Notes") { fail("Should not confirm") }
        runCurrent()
        assertTrue(mac.isHolding("/Projects/Notes"))
        assertEquals("/Projects/Notes", model.state.value.openingPath)
        model.abandonOpen()
        assertNull(model.state.value.openingPath)
        mac.release("/Projects/Notes")
        runCurrent()

        assertNull(model.state.value.openingPath)
        assertNull(model.state.value.openFailure)
    }

    // Confirm

    @Test
    fun aSubfolderOfARepositoryConfirmsTheRepositoryRoot() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(listOf("/Projects/Prowl"), mac.channel, backgroundScope)

        model.resolve("/Projects/Kingfisher/Sources")

        val project = model.resolved!!
        assertEquals("/Projects/Kingfisher", project.root)
        assertTrue(project.isRepository)
        assertEquals("Kingfisher", project.name)
        assertFalse(project.alreadyAdded)
        assertNull(model.parentPathIfTheNameIsTaken(project))
        assertTrue(model.state.value.canAdd)
    }

    @Test
    fun aNameThatTheCallerListsShowsTheFolderOfTheProject() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(listOf("/Work/kingfisher/"), mac.channel, backgroundScope)

        model.resolve("/Projects/Kingfisher")

        assertEquals("/Projects", model.parentPathIfTheNameIsTaken(model.resolved!!))
    }

    @Test
    fun aProtectedFolderMustBeAddedOnTheMac() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)

        model.resolve("/Users/me/Documents/App")

        assertEquals(
            AddProjectModel.Confirmation.NeedsMac(
                AddProjectModel.Protected("/Users/me/Documents", AddProjectModel.Protected.Reason.Denied)
            ),
            model.state.value.confirmation,
        )
        assertFalse(model.state.value.canAdd)
        model.add()
        runCurrent()
        assertNull(model.state.value.added)
        assertTrue(mac.sent.none { it.name == "add" })
    }

    /** The person goes back from Confirm and picks another folder. The late answer for the first one, or its cancellation, changes nothing. */
    @Test
    fun aLateAnswerForAnEarlierFolderDoesNotChangeConfirm() = runTest {
        for (cancels in listOf(false, true)) {
            val mac = FakeProjectMac()
            val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
            mac.hold("/Projects/Notes")
            mac.cancelsHeld = cancels
            val first = launch { model.resolve("/Projects/Notes") }
            runCurrent()
            assertTrue(mac.isHolding("/Projects/Notes"))

            model.resolve("/Projects/Kingfisher")
            assertEquals("/Projects/Kingfisher", model.resolved?.root)

            mac.release("/Projects/Notes")
            first.join()
            assertEquals("/Projects/Kingfisher", model.state.value.confirmedPath)
            assertEquals("/Projects/Kingfisher", model.resolved?.root)
            assertTrue(model.state.value.canAdd)
        }
    }

    // Add

    @Test
    fun addSendsTheConfirmedRootAndReturnsTheWorktree() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(listOf("/Projects/Prowl"), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher/Sources")

        model.add()
        assertTrue(model.state.value.adding)
        assertFalse(model.state.value.canAdd)
        runCurrent()

        assertFalse(model.state.value.adding)
        assertEquals(
            AddedProject("/Projects/Kingfisher", "/Projects/Kingfisher", "Kingfisher", null),
            model.state.value.added,
        )
        assertEquals(
            SetupCommands.projectsAdd("/Projects/Kingfisher/Sources", "/Projects/Kingfisher"),
            mac.sent.last().command,
        )
        assertEquals(listOf("/Projects/Prowl", "/Projects/Kingfisher"), mac.store.projects)
    }

    @Test
    fun aRootThatChangedOnTheMacIsConfirmedAgainWithANewRequest() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(listOf("/Projects/Prowl"), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher/Sources")
        // The folder became a repository of its own after the person saw Confirm.
        mac.store = FakeProjectMac.store(sourcesIsARepository = true)

        model.add()
        runCurrent()

        assertNull(model.state.value.added)
        assertEquals("/Projects/Kingfisher/Sources", model.resolved?.root)
        assertNotNull(model.state.value.notice)
        assertEquals(listOf("/Projects/Prowl"), mac.store.projects)
        val refused = mac.sent.last { it.name == "add" }

        model.add()
        runCurrent()

        assertEquals("/Projects/Kingfisher/Sources", model.state.value.added?.root)
        val sent = mac.sent.last()
        assertNotEquals(refused.requestID, sent.requestID)
        assertEquals(SetupCommands.projectsAdd("/Projects/Kingfisher/Sources", "/Projects/Kingfisher/Sources"), sent.command)
    }

    @Test
    fun aFolderThatIsProtectedNowSaysToAddItOnTheMac() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.resolve("/Projects/Notes")
        mac.store = FakeProjectMac.store(protects = "/Projects/Notes")

        model.add()
        runCurrent()

        assertNull(model.state.value.added)
        assertEquals(
            AddProjectModel.Confirmation.NeedsMac(
                AddProjectModel.Protected("/Projects/Notes", AddProjectModel.Protected.Reason.Denied)
            ),
            model.state.value.confirmation,
        )
        assertEquals(listOf("/Projects/Prowl"), mac.store.projects)
    }

    @Test
    fun aProjectThatTheMacStoredAndCouldNotLoadIsAddedWithItsProblem() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher")
        mac.addAnswer = obj(
            "ok" to false, "command" to "projects.add",
            "error" to obj(
                "code" to "PROJECTS_FAILED", "message" to "The project failed to load.",
                "details" to obj("root" to "/Projects/Kingfisher/", "name" to "Kingfisher", "added" to true),
            ),
        )

        model.add()
        runCurrent()

        // The sheet closes: another add would change nothing on the Mac.
        assertEquals(
            AddedProject(null, "/Projects/Kingfisher/", "Kingfisher", "The project failed to load."),
            model.state.value.added,
        )
        assertNull(model.state.value.error)
    }

    @Test
    fun aProjectThatTheMacCouldNotAddKeepsConfirmOpen() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher")
        mac.addAnswer = obj(
            "ok" to false, "command" to "projects.add",
            "error" to obj("code" to "PROJECTS_FAILED", "message" to "The folder cannot be read."),
        )

        model.add()
        runCurrent()

        assertNull(model.state.value.added)
        assertEquals("The folder cannot be read.", model.state.value.error)
        assertTrue(model.state.value.canAdd)
    }

    @Test
    fun aLostResponseOnTheSameHostRunRepeatsTheAddWithItsRequestID() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher")
        mac.loseResponses = 1

        model.add()
        runCurrent()

        assertEquals("/Projects/Kingfisher", model.state.value.added?.worktreeID)
        val adds = mac.sent.filter { it.name == "add" }
        assertEquals(2, adds.size)
        assertEquals(1, adds.map { it.requestID }.toSet().size)
        assertEquals(listOf("/Projects/Prowl", "/Projects/Kingfisher"), mac.store.projects)
    }

    @Test
    fun afterAHostRestartTheAddIsDoneOnlyWhenTheMacReportsTheRoot() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher/Sources")
        mac.loseResponses = 1
        mac.restartsOnReconnect = true

        model.add()
        runCurrent()

        // No second add: the Mac reported the root as a project, and `list` gave its worktree.
        assertEquals(
            AddedProject("/Projects/Kingfisher", "/Projects/Kingfisher", "Kingfisher", null),
            model.state.value.added,
        )
        assertEquals(listOf("resolve", "add", "resolve", "list"), mac.sent.map { it.name })
    }

    /** An SSH project can have the path of the project on the Mac. The read-back takes only the worktree on the Mac. */
    @Test
    fun theReadBackTakesTheWorktreeOnTheMacAndNotAnSSHProjectAtTheSamePath() = runTest {
        val mac = FakeProjectMac()
        mac.remoteWorktrees = listOf(FakeProjectMac.sshWorktree("/Projects/Kingfisher"))
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher")
        mac.loseResponses = 1
        mac.restartsOnReconnect = true

        model.add()
        runCurrent()

        assertEquals("/Projects/Kingfisher", model.state.value.added?.worktreeID)
    }

    @Test
    fun theReadBackFindsNoWorktreeWhenOnlyAnSSHProjectHasThePath() = runTest {
        val mac = FakeProjectMac()
        mac.remoteWorktrees = listOf(FakeProjectMac.sshWorktree("/Projects/Kingfisher"))
        mac.listsTheStore = false
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher")
        mac.loseResponses = 1
        mac.restartsOnReconnect = true

        model.add()
        runCurrent()

        // The caller finds the worktree by the root on its next load.
        assertEquals(AddedProject(null, "/Projects/Kingfisher", "Kingfisher", null), model.state.value.added)
    }

    @Test
    fun afterAHostRestartAnAddThatDidNotArriveStaysOnScreen() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher")
        mac.dropRequests = 1
        mac.restartsOnReconnect = true

        model.add()
        runCurrent()

        assertNull(model.state.value.added)
        assertNotNull(model.state.value.error)
        assertEquals("/Projects/Kingfisher", model.resolved?.root)
        assertTrue(model.state.value.canAdd)
        assertEquals(listOf("resolve", "add", "resolve"), mac.sent.map { it.name })
        assertEquals(listOf("/Projects/Prowl"), mac.store.projects)
    }

    @Test
    fun aMacThatCannotBeReachedKeepsConfirmOpen() = runTest {
        val mac = FakeProjectMac()
        val model = AddProjectModel(emptyList(), mac.channel, backgroundScope)
        model.resolve("/Projects/Kingfisher")
        mac.reachable = false

        model.add()
        runCurrent()

        assertNull(model.state.value.added)
        assertNotNull(model.state.value.error)
        assertTrue(model.state.value.canAdd)
    }

    @Test
    fun macPathsCompareWithoutATrailingSlash() {
        assertEquals("/", MacPath.trimmed("/"))
        assertEquals("/a", MacPath.trimmed("/a//"))
        assertEquals("/", MacPath.parent("/a"))
        assertEquals("/a", MacPath.parent("/a/b/"))
        assertEquals("b", MacPath.name("/a/b/"))
        assertTrue(MacPath.same("/a/b/", "/a/b"))
        assertTrue(MacPath.isInside("/a/b", "/a"))
        assertFalse(MacPath.isInside("/ab", "/a"))
    }
}

/** A Mac with projects in memory, whose answers can be lost or whose run can change. */
internal class FakeProjectMac {
    data class Sent(val command: JsonObject, val requestID: String) {
        val name
            get() = when (command.keySet().single()) {
                "projectsSuggest" -> "suggest"
                "foldersList" -> "folders"
                "projectsResolve" -> "resolve"
                "projectsAdd" -> "add"
                "list" -> "list"
                else -> "other"
            }
    }

    class Lost : IOException("The response was lost.")

    companion object {
        /** [desktop] is why the Mac cannot read the Desktop folder; null when macOS allows it. */
        fun store(sourcesIsARepository: Boolean = false, protects: String? = null, desktop: String? = "denied") =
            DemoProjectStore(
                "/Users/me",
                listOf(
                    DemoProjectStore.Folder("/Users/me/Documents", needsMac = true),
                    DemoProjectStore.Folder("/Users/me/Desktop", needsMac = true, refusal = desktop),
                    DemoProjectStore.Folder("/Users/me/Desktop/Sketches", isRepository = true),
                    DemoProjectStore.Folder("/Projects/Prowl", isRepository = true),
                    DemoProjectStore.Folder("/Projects/Kingfisher", isRepository = true),
                    DemoProjectStore.Folder("/Projects/Kingfisher/Sources", isRepository = sourcesIsARepository),
                    DemoProjectStore.Folder("/Projects/Notes", needsMac = protects == "/Projects/Notes"),
                ),
                listOf("/Projects/Prowl"),
            )

        fun sshWorktree(root: String) = obj(
            "id" to "ssh:$root", "name" to "main", "path" to root, "root_path" to root,
            "host" to obj("profile_id" to "b1", "label" to "server"),
        )
    }

    var store = store()

    /** Worktrees on other hosts that `list` reports before the projects of the store. */
    var remoteWorktrees = listOf<JsonObject>()

    /** `list` reports the projects of the store. */
    var listsTheStore = true

    /** `projects resolve` for these paths waits until the test releases it. */
    private val holds = mutableMapOf<String, CompletableDeferred<Unit>>()
    private val holding = mutableSetOf<String>()

    /** A released hold ends as if the person left the screen. */
    var cancelsHeld = false

    /** `folders list` waits until the read is cancelled. */
    var holdLists = false

    val sent = mutableListOf<Sent>()

    /** The next sends reach the Mac, and their answers do not arrive. */
    var loseResponses = 0

    /** The next sends do not reach the Mac. */
    var dropRequests = 0
    var reachable = true

    /** The answer to the next `projects add`, in place of the store's. */
    var addAnswer: JsonObject? = null

    /** Reads end as if the person left the screen. */
    var cancelsReads = false

    /** The next reconnect finds a Host that started again: a new run, and no retained results. */
    var restartsOnReconnect = false
    private var runID = uuid()
    private val results = mutableMapOf<String, JsonObject>()

    fun hold(path: String) {
        holds[path] = CompletableDeferred()
    }

    fun isHolding(path: String) = path in holding

    fun release(path: String) {
        holding -= path
        holds.remove(path)?.complete(Unit)
    }

    val channel = SetupChannel(
        send = { command, requestID, run ->
            if (cancelsReads && run == null) throw CancellationException("The person left the screen.")
            val kind = command.keySet().single()
            val args = command.record(kind).record("_0")
            if (kind == "projectsResolve") holds[args.string("path")]?.let { held ->
                holding += args.string("path")
                held.await()
                if (cancelsHeld) throw CancellationException("The person left the screen.")
            }
            if (kind == "foldersList" && holdLists) CompletableDeferred<Unit>().await()
            if (run != null) {
                val bound = run.id
                if (bound == null) run.id = runID else if (bound != runID) throw HostRestartedException()
            }
            sent += Sent(command, requestID)
            if (!reachable) throw Lost()
            if (dropRequests > 0) {
                dropRequests -= 1
                throw Lost()
            }
            val result = results[requestID] ?: answer(kind, args)
            results[requestID] = result
            if (loseResponses > 0) {
                loseResponses -= 1
                throw Lost()
            }
            result
        },
        reconnect = {
            if (reachable && restartsOnReconnect) {
                restartsOnReconnect = false
                runID = uuid()
                results.clear()
            }
            reachable
        },
    )

    private fun answer(kind: String, args: JsonObject): JsonObject {
        addAnswer?.takeIf { kind == "projectsAdd" }?.let {
            addAnswer = null
            return it
        }
        if (kind == "list") {
            val worktrees = remoteWorktrees + if (listsTheStore) store.projects.map {
                obj("id" to it, "name" to "main", "path" to it, "root_path" to it)
            } else emptyList()
            return obj("ok" to true, "data" to obj("items" to emptyList<JsonObject>(), "worktrees" to worktrees))
        }
        return store.handle(kind, args) ?: error("Not a project command: $kind")
    }
}
