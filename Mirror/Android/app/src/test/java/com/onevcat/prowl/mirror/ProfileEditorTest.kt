package com.onevcat.prowl.mirror

import com.google.gson.JsonObject
import java.io.IOException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Test

/** Profile setup from the phone (docs-ai 099): the repeat rules of a write, and the editor. */
@OptIn(ExperimentalCoroutinesApi::class)
class ProfileEditorTest {
    // Repeat rules

    @Test
    fun aLostResponseOnTheSameHostRunRepeatsTheWriteWithItsRequestID() = runTest {
        val mac = FakeMac()
        mac.loseResponses = 1
        val requestID = uuid()

        val outcome = mac.channel.write(SetupCommands.profilesAdd(uuid(), "Deep", "claude"), requestID)

        assertTrue((outcome as WriteOutcome.Answered).response.flag("ok"))
        // The repeat carries the same ID, so the Mac answers with its first result: one Profile.
        assertEquals(listOf(requestID, requestID), mac.sent.map { it.requestID })
        assertEquals(1, mac.reconnects)
        assertEquals(listOf("Codex", "Deep"), mac.names())
    }

    @Test
    fun aLostResponseAfterAHostRestartIsNotRepeated() = runTest {
        val mac = FakeMac()
        mac.loseResponses = 1
        mac.restartsOnReconnect = true

        val outcome = mac.channel.write(SetupCommands.profilesAdd(uuid(), "Deep", "claude"), uuid())

        assertEquals(WriteOutcome.HostRestarted, outcome)
        assertEquals(1, mac.sent.size)
    }

    @Test
    fun aMacThatCannotBeReachedEndsTheWriteWithoutARepeat() = runTest {
        val mac = FakeMac()
        mac.loseResponses = 1
        mac.reachable = false

        val outcome = mac.channel.write(SetupCommands.profilesAdd(uuid()), uuid())

        assertEquals(WriteOutcome.Unreachable, outcome)
        assertEquals(1, mac.sent.size)
    }

    // New Profile

    @Test
    fun aNewProfileFromFieldsNamesItselfUntilThePersonTypesAName() = runTest {
        val mac = FakeMac()
        val editor = ProfileEditorModel(ProfileEditorStart.New(), emptyList(), mac.channel, backgroundScope)
        assertEquals(SetupLoad.Loading, editor.state.value.load)
        assertFalse(editor.state.value.canSave)

        editor.load()
        runCurrent()

        val state = { editor.state.value }
        assertEquals(SetupLoad.Loaded, state().load)
        assertTrue(state().canChooseRuntime)
        assertEquals("claude", state().runtimeID)
        assertEquals("Claude Code", state().name)
        editor.setModel("claude-opus-5-5")
        assertEquals("Claude Code · claude-opus-5-5", state().name)
        editor.chooseRuntime("codex")
        assertEquals("", state().model)
        assertEquals("Codex", state().name)

        editor.setName("Night Shift")
        editor.setModel("gpt-6-luna")
        assertEquals("Night Shift", state().name)
        editor.setEffort("high")

        val saved = save(editor)!!

        assertEquals("Night Shift", saved.string("name"))
        assertEquals("codex", saved.string("runtime"))
        assertEquals("gpt-6-luna", saved.string("model"))
        assertEquals(
            SetupCommands.profilesAdd(saved.string("id"), "Night Shift", "codex", "gpt-6-luna", "high", "standard"),
            mac.sent.last().command,
        )
        assertEquals(2, mac.store.profiles.size)
    }

    @Test
    fun aCopySendsItsSourceTheRevisionAndOnlyWhatDiffers() = runTest {
        val mac = FakeMac()
        val source = mac.profile("fixture-profile")
        val editor = loaded(mac, ProfileEditorStart.New("fixture-profile"), listOf(source))

        assertEquals(source, editor.state.value.source)
        assertFalse(editor.state.value.canChooseRuntime)
        assertEquals("codex", editor.state.value.runtimeID)
        assertEquals("Codex Copy", editor.state.value.name)
        editor.setEffort("xhigh")

        val saved = save(editor)!!

        assertEquals("Codex Copy", saved.string("name"))
        assertEquals(
            SetupCommands.profilesAdd(
                saved.string("id"), "Codex Copy", reasoningEffort = "xhigh", duplicateOf = "fixture-profile",
                sourceRevision = "demo-1",
            ),
            mac.sent.last().command,
        )

        // "Empty Profile" gives the agent choice back.
        val empty = loaded(mac, ProfileEditorStart.New("fixture-profile"), listOf(source))
        empty.chooseSource(null)
        assertTrue(empty.state.value.canChooseRuntime)
        assertEquals("Codex", empty.state.value.name)
    }

    @Test
    fun aProfileFromAHostWithoutTheCapabilityIsNoSource() = runTest {
        val old = obj(
            "id" to "old", "name" to "Old", "enabled" to true, "runtime" to "codex",
            "availability" to obj("status" to "available"),
        )
        val editor = ProfileEditorModel(ProfileEditorStart.New("old"), listOf(old), FakeMac().channel, backgroundScope)
        assertTrue(editor.state.value.sources.isEmpty())
        assertNull(editor.state.value.source)
    }

    // Edit

    @Test
    fun anEditSendsOnlyTheChangedFieldsAndAnEmptyValueClears() = runTest {
        val mac = FakeMac()
        mac.store = DemoProfileStore(listOf(reviewer()))
        val editor = loaded(mac, ProfileEditorStart.Edit("p"), listOf(mac.profile("p")))
        assertTrue(editor.state.value.editing)
        assertFalse(editor.state.value.canChooseRuntime)
        // Nothing changed yet.
        assertFalse(editor.state.value.canSave)

        editor.setModel("")
        assertTrue(editor.state.value.canSave)
        // The name of an existing Profile never follows the model.
        assertEquals("Reviewer", editor.state.value.name)

        val saved = save(editor)!!

        assertNull(saved.optionalString("model"))
        assertEquals("high", saved.optionalString("reasoning_effort"))
        assertEquals(SetupCommands.profilesUpdate("p", "demo-1", model = ""), mac.sent.last().command)
    }

    @Test
    fun aProfileWithSettingsOnlyOnTheMacSaysSo() = runTest {
        val mac = FakeMac()
        val advanced = mac.profile("fixture-profile").deepCopy().apply { addProperty("has_advanced", true) }

        val edit = ProfileEditorModel(ProfileEditorStart.Edit("fixture-profile"), listOf(advanced), mac.channel, backgroundScope)
        val copy = ProfileEditorModel(ProfileEditorStart.New("fixture-profile"), listOf(advanced), mac.channel, backgroundScope)
        val plain = ProfileEditorModel(ProfileEditorStart.New(), listOf(advanced), mac.channel, backgroundScope)

        assertTrue(edit.state.value.hasMacOnlySettings)
        assertTrue(copy.state.value.hasMacOnlySettings)
        assertFalse(plain.state.value.hasMacOnlySettings)
    }

    @Test
    fun unrestrictedIsSavedOnlyAfterThePersonConfirms() = runTest {
        val mac = FakeMac()
        val editor = loaded(mac, ProfileEditorStart.Edit("fixture-profile"), listOf(mac.profile("fixture-profile")))
        editor.setMode(ProfileEditorModel.UNRESTRICTED)

        assertNull(save(editor))

        assertEquals(UnrestrictedConfirmation(fromMacSettings = false), editor.state.value.confirmation)
        assertNull(editor.state.value.error)
        assertEquals("standard", mac.profile("fixture-profile").string("execution_mode"))
        val first = mac.sent.last()

        // The confirmation sends the refused request again with the flag only, whatever the form
        // says now.
        editor.setName("Changed after the refusal")
        editor.confirmUnrestricted()
        runCurrent()
        val saved = editor.state.value.saved!!
        assertEquals("Codex", saved.string("name"))
        assertEquals("unrestricted", saved.string("execution_mode"))
        assertNull(editor.state.value.confirmation)
        val second = mac.sent.last()
        // The confirmed request has another body, so another request ID, and the same revision.
        assertNotEquals(first.requestID, second.requestID)
        assertEquals(
            SetupCommands.profilesUpdate(
                "fixture-profile", "demo-1", executionMode = "unrestricted", confirmUnrestricted = true,
            ),
            second.command,
        )
    }

    @Test
    fun theFormIsLockedWhileASaveWaits() = runTest {
        val mac = FakeMac()
        val editor = loaded(mac, ProfileEditorStart.Edit("fixture-profile"), listOf(mac.profile("fixture-profile")))
        editor.setName("Night Shift")

        editor.save()
        assertTrue(editor.state.value.saving)
        editor.setName("Typed while saving")
        editor.chooseRuntime("claude")
        assertEquals("Night Shift", editor.state.value.name)
        assertEquals("codex", editor.state.value.runtimeID)

        runCurrent()
        assertFalse(editor.state.value.saving)
        assertEquals("Night Shift", editor.state.value.saved?.string("name"))
    }

    // Conflicts

    @Test
    fun aChangeOnTheMacKeepsThePersonsEditAndShowsTheNewValues() = runTest {
        val mac = FakeMac()
        val editor = loaded(mac, ProfileEditorStart.Edit("fixture-profile"), listOf(mac.profile("fixture-profile")))
        editor.setName("Night Shift")
        // The Mac changes the model while the sheet is open.
        mac.update("fixture-profile", "demo-1", "model" to "gpt-6-luna")

        assertNull(save(editor))

        assertEquals("This Profile changed on the Mac. Check the values, then save again.", editor.state.value.notice)
        assertEquals("Night Shift", editor.state.value.name)
        assertEquals("gpt-6-luna", editor.state.value.model)
        assertEquals("Codex", mac.profile("fixture-profile").string("name"))

        val saved = save(editor)!!

        assertEquals("Night Shift", saved.string("name"))
        assertEquals("gpt-6-luna", saved.string("model"))
        assertNull(editor.state.value.notice)
    }

    @Test
    fun aChangedSourceKeepsWhatThePersonSetForTheCopy() = runTest {
        val mac = FakeMac()
        val editor = loaded(mac, ProfileEditorStart.New("fixture-profile"), listOf(mac.profile("fixture-profile")))
        editor.setModel("gpt-6-luna")
        editor.setMode(ProfileEditorModel.STANDARD)
        // The Mac changes the effort of the source while the sheet is open.
        mac.update("fixture-profile", "demo-1", "reasoning_effort" to "high")

        assertNull(save(editor))

        val state = editor.state.value
        assertEquals("The Profile to copy changed on the Mac. Check the values, then save again.", state.notice)
        // The person's model stays; the field that the person did not touch follows the source.
        assertEquals("gpt-6-luna", state.model)
        assertEquals("high", state.effort)
        assertEquals("demo-2", state.source?.string("revision"))
        assertEquals("demo-2", state.sources.first().string("revision"))
        assertEquals("Codex Copy", state.name)

        val saved = save(editor)!!
        assertEquals("gpt-6-luna", saved.string("model"))
        assertEquals("high", saved.string("reasoning_effort"))
    }

    @Test
    fun aFieldThatBothSidesChangedKeepsTheDraftAndShowsTheValueOfTheMac() = runTest {
        val mac = FakeMac()
        val editor = loaded(mac, ProfileEditorStart.Edit("fixture-profile"), listOf(mac.profile("fixture-profile")))
        editor.setModel("gpt-6-luna")
        mac.update("fixture-profile", "demo-1", "model" to "gpt-5.6-sol")

        assertNull(save(editor))

        assertEquals("gpt-6-luna", editor.state.value.model)
        assertEquals(listOf("Model: gpt-5.6-sol"), editor.state.value.macValues)
        assertEquals("gpt-5.6-sol", mac.profile("fixture-profile").string("model"))

        // The person saw the value of the Mac and saves: the draft replaces it.
        val saved = save(editor)!!
        assertEquals("gpt-6-luna", saved.string("model"))
        assertTrue(editor.state.value.macValues.isEmpty())
    }

    // A Profile that the Mac already has under the new ID

    @Test
    fun aRepeatedAddThatFindsAnOlderDraftKeepsTheNewDraftOpen() = runTest {
        val mac = FakeMac()
        val editor = loaded(mac, ProfileEditorStart.New(), emptyList())
        editor.setName("Deep")
        // The Mac stores the Profile, and no answer and no read reaches the phone.
        mac.loseResponses = 1
        mac.goesOfflineAfterALostResponse = true
        assertNull(save(editor))
        assertNotNull(editor.state.value.error)
        assertFalse(editor.state.value.editing)
        assertEquals("Deep", mac.names().last())

        // The person changes the draft and saves again. The Mac answers with the Profile of the
        // first try and `created` false: that is not the draft.
        mac.reachable = true
        editor.setModel("claude-opus-5-5")
        assertNull(save(editor))

        assertTrue(editor.state.value.editing)
        assertEquals("claude-opus-5-5", editor.state.value.model)
        assertTrue(editor.state.value.notice!!.contains("already saved this Profile"))
        assertNull(mac.store.profiles.last().optionalString("model"))

        // The next Save is an update of that Profile with its revision.
        val saved = save(editor)!!
        assertEquals("Deep", saved.string("name"))
        assertEquals("claude-opus-5-5", saved.string("model"))
        assertEquals(
            SetupCommands.profilesUpdate(saved.string("id"), "demo-1", model = "claude-opus-5-5"),
            mac.sent.last().command,
        )
        assertEquals(1, mac.names().count { it == "Deep" })
    }

    @Test
    fun aSecondLostAnswerDoesNotPassAnOlderDraftOffAsSaved() = runTest {
        val mac = FakeMac()
        val editor = loaded(mac, ProfileEditorStart.New(), emptyList())
        editor.setName("Deep")
        // The first add is stored; its answer and the read after it are lost.
        mac.loseResponses = 1
        mac.goesOfflineAfterALostResponse = true
        assertNull(save(editor))

        // The person renames the draft. The answer is lost again, and the Host started again, so
        // the app reads: the Profile ID is there, with the old name.
        mac.reachable = true
        mac.goesOfflineAfterALostResponse = false
        editor.setName("Deeper")
        mac.loseResponses = 1
        mac.restartsOnReconnect = true
        assertNull(save(editor))

        assertEquals("Deeper", editor.state.value.name)
        assertTrue(editor.state.value.editing)
        assertEquals("Deep", mac.names().last())

        val saved = save(editor)!!
        assertEquals("Deeper", saved.string("name"))
        assertEquals(listOf("Codex", "Deeper"), mac.names())
    }

    @Test
    fun aDraftForAnotherAgentIsNotWrittenIntoTheProfileOfTheEarlierTry() = runTest {
        val mac = FakeMac()
        val editor = loaded(mac, ProfileEditorStart.New(), emptyList())
        assertEquals("claude", editor.state.value.runtimeID)
        editor.setName("Deep")
        mac.loseResponses = 1
        mac.goesOfflineAfterALostResponse = true
        assertNull(save(editor))

        // The person switches the agent and saves. The Mac answers with the Claude Profile of the
        // first try (`created` false). An update cannot turn it into a Codex Profile.
        mac.reachable = true
        editor.chooseRuntime("codex")
        editor.setName("Deep")
        assertNull(save(editor))

        assertFalse(editor.state.value.editing)
        assertEquals("codex", editor.state.value.runtimeID)
        assertTrue(editor.state.value.notice!!.contains("stays as it is"))

        // The next Save adds the draft as another Profile, with another ID.
        val saved = save(editor)!!
        assertEquals("codex", saved.string("runtime"))
        assertEquals(listOf("codex", "claude", "codex"), mac.store.profiles.map { it.string("runtime") })
        assertEquals(3, mac.store.profiles.map { it.string("id") }.toSet().size)
    }

    /** An add that the Mac refused stored nothing, so it says nothing about a later stored copy. */
    @Test
    fun aRefusedAddDoesNotMarkALaterStoredCopyAsAnEarlierOne() = runTest {
        val mac = FakeMac()
        mac.store = DemoProfileStore(listOf(profile("a", "Alpha", "codex"), profile("b", "Beta", "codex")))
        val editor = loaded(mac, ProfileEditorStart.New("a"), listOf(mac.profile("a"), mac.profile("b")))
        editor.setMode(ProfileEditorModel.UNRESTRICTED)
        assertNull(save(editor))
        assertNotNull(editor.state.value.confirmation)

        // The person does not confirm, and copies the other Profile instead. The Mac stores that
        // copy; the answer is lost and the Host started again.
        editor.dismissConfirmation()
        editor.chooseSource("b")
        mac.loseResponses = 1
        mac.restartsOnReconnect = true
        val saved = save(editor)!!

        assertEquals("Beta Copy", saved.string("name"))
        assertEquals(listOf("Alpha", "Beta", "Beta Copy"), mac.names())
        assertNull(editor.state.value.notice)
    }

    /** A read that shows no Profile under the ID ends the doubt about the add that was lost. */
    @Test
    fun aReadThatFindsNoProfileClearsTheOriginOfTheLostAdd() = runTest {
        val mac = FakeMac()
        mac.store = DemoProfileStore(listOf(profile("a", "Alpha", "codex"), profile("b", "Beta", "codex")))
        val editor = loaded(mac, ProfileEditorStart.New("a"), listOf(mac.profile("a"), mac.profile("b")))
        // The copy of Alpha does not reach the Mac, which started again. The read works and shows
        // no Profile with the new ID.
        mac.dropRequests = 1
        mac.restartsOnReconnect = true
        assertNull(save(editor))
        assertNotNull(editor.state.value.error)
        assertEquals(2, mac.store.profiles.size)

        // The person copies Beta instead. The Mac stores it; the answer is lost and the Host
        // started again, so the app reads and finds the Profile that this request stored.
        editor.chooseSource("b")
        mac.loseResponses = 1
        mac.restartsOnReconnect = true
        val saved = save(editor)!!

        assertEquals("Beta Copy", saved.string("name"))
        assertNull(editor.state.value.notice)
        assertEquals(listOf("Alpha", "Beta", "Beta Copy"), mac.names())
    }

    // An agent change on the Mac

    @Test
    fun anAgentChangeOnTheMacShowsTheAgentAndItsValuesAndKeepsTheName() = runTest {
        val mac = FakeMac()
        mac.store = DemoProfileStore(listOf(reviewer()))
        val editor = loaded(mac, ProfileEditorStart.Edit("p"), listOf(mac.profile("p")))
        editor.setName("Night Shift")
        editor.setModel("claude-sonnet-5-5")
        // On the Mac the person changes the agent of this Profile, which resets its fields.
        mac.store = DemoProfileStore(listOf(reviewerOnCodex()))

        assertNull(save(editor))

        val state = editor.state.value
        assertEquals("codex", state.runtimeID)
        assertEquals("Codex", state.runtime?.name)
        // The model of the draft was a Claude model: the draft shows the values of the Mac.
        assertEquals("gpt-6-luna", state.model)
        assertEquals("", state.effort)
        assertEquals("Night Shift", state.name)
        assertTrue(state.notice!!.contains("changed on the Mac to Codex"))
        assertEquals("Reviewer", mac.profile("p").string("name"))

        val saved = save(editor)!!
        assertEquals("Night Shift", saved.string("name"))
        assertEquals("codex", saved.string("runtime"))
        assertEquals("gpt-6-luna", saved.string("model"))
    }

    @Test
    fun anAgentChangeFoundAfterALostAnswerIsNamedToo() = runTest {
        val mac = FakeMac()
        mac.store = DemoProfileStore(listOf(reviewer(effort = null)))
        val editor = loaded(mac, ProfileEditorStart.Edit("p"), listOf(mac.profile("p")))
        editor.setModel("claude-sonnet-5-5")
        mac.store = DemoProfileStore(listOf(reviewerOnCodex()))
        mac.dropRequests = 1
        mac.restartsOnReconnect = true

        assertNull(save(editor))

        val state = editor.state.value
        assertEquals(UNCONFIRMED, state.error)
        assertTrue(state.notice!!.contains("changed on the Mac to Codex"))
        assertEquals("codex", state.runtimeID)
        assertEquals("gpt-6-luna", state.model)
    }

    // A lost response and a Host that started again

    @Test
    fun afterAHostRestartAnAddIsDoneOnlyWhenTheMacHasItsID() = runTest {
        val mac = FakeMac()
        val editor = loaded(mac, ProfileEditorStart.New(), emptyList())
        editor.setName("Deep")

        // The Mac stored the Profile and went down before its answer arrived.
        mac.loseResponses = 1
        mac.restartsOnReconnect = true
        val saved = save(editor)!!

        assertEquals("Deep", saved.string("name"))
        assertEquals(1, mac.sent.count { it.kind == "profilesAdd" })

        // The Mac went down before it stored anything: the draft stays, and nothing is repeated.
        val other = loaded(mac, ProfileEditorStart.New(), emptyList())
        other.setName("Lost")
        mac.dropRequests = 1
        mac.restartsOnReconnect = true
        val writes = mac.sent.size

        assertNull(save(other))

        assertEquals(UNCONFIRMED, other.state.value.error)
        assertEquals("Lost", other.state.value.name)
        assertFalse("Lost" in mac.names())
        assertEquals(1, mac.sent.drop(writes).count { it.kind == "profilesAdd" })

        // The person saves again: the same Profile ID, so the Mac stores one Profile.
        val retried = save(other)!!
        assertEquals("Lost", retried.string("name"))
        assertEquals(1, mac.names().count { it == "Lost" })
    }

    @Test
    fun afterAHostRestartAnUpdateIsDoneOnlyWhenEveryRequestedFieldHasItsValue() = runTest {
        val mac = FakeMac()
        mac.store = DemoProfileStore(listOf(reviewer()))

        // Stored, then the answer was lost: the Mac trims the name and stores no model for "".
        val done = loaded(mac, ProfileEditorStart.Edit("p"), listOf(mac.profile("p")))
        done.setName("Reviewer Two ")
        done.setModel("")
        mac.loseResponses = 1
        mac.restartsOnReconnect = true
        val saved = save(done)!!
        assertEquals("Reviewer Two", saved.string("name"))
        assertNull(saved.optionalString("model"))

        // Not stored: the draft stays with the edit, and the unedited field takes the Mac's value.
        val current = mac.profile("p")
        val lost = loaded(mac, ProfileEditorStart.Edit("p"), listOf(current))
        lost.setEffort("low")
        mac.dropRequests = 1
        mac.restartsOnReconnect = true
        mac.update("p", current.string("revision"), "name" to "Renamed")

        assertNull(save(lost))

        assertEquals(UNCONFIRMED, lost.state.value.error)
        assertEquals("low", lost.state.value.effort)
        assertEquals("Renamed", lost.state.value.name)
        assertEquals("high", mac.profile("p").string("reasoning_effort"))

        // The Mac changed a field that the person also edited: its value shows next to the error.
        val both = loaded(mac, ProfileEditorStart.Edit("p"), listOf(mac.profile("p")))
        both.setEffort("low")
        mac.dropRequests = 1
        mac.restartsOnReconnect = true
        mac.update("p", mac.profile("p").string("revision"), "reasoning_effort" to "max")
        assertNull(save(both))
        assertNotNull(both.state.value.error)
        assertEquals("low", both.state.value.effort)
        assertEquals(listOf("Reasoning Effort: max"), both.state.value.macValues)
    }

    @Test
    fun aRuntimeListThatCannotBeReadOffersARetry() = runTest {
        val mac = FakeMac()
        mac.dropRequests = 1
        val editor = ProfileEditorModel(ProfileEditorStart.New(), emptyList(), mac.channel, backgroundScope)

        editor.load()
        runCurrent()
        assertTrue(editor.state.value.load is SetupLoad.Failed)
        assertFalse(editor.state.value.canSave)

        editor.load()
        runCurrent()
        assertEquals(SetupLoad.Loaded, editor.state.value.load)
    }

    private fun TestScope.loaded(mac: FakeMac, start: ProfileEditorStart, profiles: List<JsonObject>) =
        ProfileEditorModel(start, profiles, mac.channel, backgroundScope).also {
            it.load()
            runCurrent()
        }

    /** Saves and returns the stored Profile, or null when the draft stays open. */
    private fun TestScope.save(editor: ProfileEditorModel): JsonObject? {
        editor.save()
        runCurrent()
        return editor.state.value.saved
    }

    private fun reviewer(effort: String? = "high") = obj(
        "id" to "p", "name" to "Reviewer", "runtime" to "claude", "model" to "claude-opus-5-5",
        "reasoning_effort" to effort,
    )

    private fun reviewerOnCodex() =
        obj("id" to "p", "name" to "Reviewer", "runtime" to "codex", "model" to "gpt-6-luna", "revision" to "demo-2")

    private fun profile(id: String, name: String, runtime: String) = obj("id" to id, "name" to name, "runtime" to runtime)

    private companion object {
        const val UNCONFIRMED = "The Mac did not confirm the save. Check the connection, then save again."
    }
}

/**
 * A Mac behind a [SetupChannel]: the in-memory Profile store, the first result for a repeated
 * request ID, and the two ways a response gets lost.
 */
internal class FakeMac {
    data class Sent(val command: JsonObject, val requestID: String) {
        val kind get() = command.keySet().single()
    }

    class Lost : IOException("The connection was lost.")

    var store = DemoProfileStore(listOf(obj("id" to "fixture-profile", "name" to "Codex", "runtime" to "codex")))
    val sent = mutableListOf<Sent>()
    var reconnects = 0
        private set

    /** The next sends reach the Mac, and their answers do not arrive. */
    var loseResponses = 0

    /** The next sends do not reach the Mac. */
    var dropRequests = 0
    var reachable = true
    var goesOfflineAfterALostResponse = false

    /** The next reconnect finds a Host that started again: a new run, and no retained results. */
    var restartsOnReconnect = false
    private var runID = uuid()
    private val results = mutableMapOf<String, JsonObject>()

    val channel = SetupChannel(
        send = { command, requestID, bound ->
            // As the session does: the run is tested when the command is about to go out.
            if (bound != null) {
                val id = bound.id
                if (id == null) bound.id = runID else if (id != runID) throw HostRestartedException()
            }
            sent += Sent(command, requestID)
            if (!reachable) throw Lost()
            if (dropRequests > 0) {
                dropRequests -= 1
                throw Lost()
            }
            val result = results[requestID] ?: answer(command)
            results[requestID] = result
            if (loseResponses > 0) {
                loseResponses -= 1
                if (goesOfflineAfterALostResponse) reachable = false
                throw Lost()
            }
            result
        },
        reconnect = {
            reconnects += 1
            if (reachable && restartsOnReconnect) {
                restartsOnReconnect = false
                runID = uuid()
                results.clear()
            }
            reachable
        },
    )

    private fun answer(command: JsonObject): JsonObject {
        val kind = command.keySet().single()
        return store.handle(kind, command.record(kind).record("_0")) ?: error("Not a Profile command: $kind")
    }

    fun profile(id: String) = store.profile(id) ?: error("No Profile $id")

    fun names() = store.profiles.map { it.string("name") }

    /** A change made on the Mac, not through the channel. */
    fun update(id: String, revision: String, vararg fields: Pair<String, Any?>) {
        val result = store.handle("profilesUpdate", obj("id" to id, "base_revision" to revision, *fields))!!
        check(result.flag("ok")) { "The update failed: $result" }
    }
}
