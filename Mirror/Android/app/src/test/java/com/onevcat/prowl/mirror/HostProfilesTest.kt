package com.onevcat.prowl.mirror

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Test

/** The Agent Profiles of one Mac for the management page (docs-ai 099). */
@OptIn(ExperimentalCoroutinesApi::class)
class HostProfilesTest {
    @Test
    fun theListLoadsTheProfilesOfTheMac() = runTest {
        val mac = FakeMac()
        val model = HostProfilesModel(mac.channel, backgroundScope)
        assertEquals(SetupLoad.Loading, model.state.value.load)
        assertFalse(model.state.value.hasNoUsableProfile)

        model.load()
        runCurrent()

        assertEquals(SetupLoad.Loaded, model.state.value.load)
        assertEquals(listOf("Codex"), model.state.value.profiles.map { it.string("name") })
        assertFalse(model.state.value.hasNoUsableProfile)
        // The list asks for the Profiles only: the editor asks for the agents when it opens.
        assertEquals(listOf("profiles"), mac.sent.map { it.kind })
    }

    @Test
    fun aMacWithoutAnyProfileSaysSoOnlyAfterALoad() = runTest {
        val mac = FakeMac()
        mac.store = DemoProfileStore(emptyList())
        val model = HostProfilesModel(mac.channel, backgroundScope)

        model.load()
        runCurrent()

        assertTrue(model.state.value.hasNoUsableProfile)
    }

    @Test
    fun aFailedLoadIsNotAMacWithoutProfiles() = runTest {
        val mac = FakeMac()
        mac.dropRequests = 1
        val model = HostProfilesModel(mac.channel, backgroundScope)

        model.load()
        runCurrent()

        assertTrue(model.state.value.load is SetupLoad.Failed)
        assertFalse(model.state.value.hasNoUsableProfile)

        model.load()
        runCurrent()
        assertEquals(SetupLoad.Loaded, model.state.value.load)
    }

    /** A Profile that the editor saved is in the list after the next load, which the page runs when the editor closes. */
    @Test
    fun aProfileSavedInTheEditorIsListedAfterALoad() = runTest {
        val mac = FakeMac()
        mac.store = DemoProfileStore(emptyList())
        val model = HostProfilesModel(mac.channel, backgroundScope)
        model.load()
        runCurrent()
        val editor = ProfileEditorModel(ProfileEditorStart.New(), model.state.value.profiles, mac.channel, backgroundScope)
        editor.load()
        runCurrent()
        // Nothing is stored while the editor is open: closing it leaves the Mac as it was.
        assertTrue(mac.store.profiles.isEmpty())

        editor.startWithRuntime("claude")
        editor.save()
        runCurrent()
        val saved = editor.state.value.saved!!
        model.load()
        runCurrent()

        assertEquals(listOf(saved.string("id")), model.state.value.profiles.map { it.string("id") })
        assertFalse(model.state.value.hasNoUsableProfile)
    }
}
