package com.onevcat.prowl.mirror

import com.google.gson.JsonObject
import org.junit.Assert.*
import org.junit.Test

/** The in-memory Profiles of the demo Mac answer as the Mac's `prowl` command does (docs-ai 099). */
class DemoProfileStoreTest {
    private val store = DemoProfileStore()

    @Test
    fun theDemoMacListsItsProfilesWithRevisionsAndItsRuntimes() {
        val profiles = data(store.handle("profiles", obj())).array("profiles").map { it.asJsonObject }
        assertEquals(listOf("Claude Code", "Codex"), profiles.map { it.string("name") })
        assertEquals(listOf("claude", "codex"), profiles.map { it.string("runtime") })
        profiles.forEach {
            assertEquals("demo-1", it.string("revision"))
            assertEquals("standard", it.string("execution_mode"))
            assertEquals("standard", it.string("effective_execution_mode"))
            assertFalse(it.flag("has_advanced"))
            assertTrue(it.canLaunchProfile())
        }

        val runtimes = data(store.handle("profilesRuntimes", obj())).array("runtimes").map { ProfileRuntime.parse(it.asJsonObject) }
        assertEquals(listOf("claude", "codex"), runtimes.map { it.runtime })
        assertTrue(runtimes.all { it.installed && it.supportsModel && it.supportsReasoningEffort })
        assertEquals(listOf("standard", "unrestricted"), runtimes.first().executionModes)
        assertEquals(listOf("claude-opus-5-5", "claude-sonnet-5-5"), runtimes.first().models.map { it.id })
    }

    @Test
    fun anAddWithAKnownIDReturnsTheStoredProfileAndStoresNothing() {
        val add = args(SetupCommands.profilesAdd("n", " Deep ", "claude", model = "claude-opus-5-5", reasoningEffort = ""))
        val first = data(store.handle("profilesAdd", add))
        assertTrue(first.flag("created"))
        assertEquals("Deep", first.record("profile").string("name"))
        assertNull(first.record("profile").optionalString("reasoning_effort"))

        val repeat = data(store.handle("profilesAdd", args(SetupCommands.profilesAdd("n", "Other", "codex"))))
        assertFalse(repeat.flag("created"))
        assertEquals("Deep", repeat.record("profile").string("name"))
        assertEquals(3, store.profiles.size)
    }

    @Test
    fun anAddNeedsARuntimeOfTheMacAndAName() {
        assertEquals("INVALID_ARGUMENT", code(store.handle("profilesAdd", args(SetupCommands.profilesAdd("n", "X", "gemini")))))
        assertEquals("INVALID_ARGUMENT", code(store.handle("profilesAdd", args(SetupCommands.profilesAdd("n", " ", "claude")))))
        assertEquals(2, store.profiles.size)
    }

    @Test
    fun aCopyTestsTheRevisionOfItsSource() {
        val stale = SetupCommands.profilesAdd("n", "Fast", duplicateOf = "codex", sourceRevision = "demo-0")
        assertEquals("PROFILE_CONFLICT", code(store.handle("profilesAdd", args(stale))))
        val missing = SetupCommands.profilesAdd("n", "Fast", duplicateOf = "nope", sourceRevision = "demo-1")
        assertEquals("PROFILE_NOT_FOUND", code(store.handle("profilesAdd", args(missing))))

        val copy = SetupCommands.profilesAdd("n", "Fast", model = "gpt-6-luna", duplicateOf = "codex", sourceRevision = "demo-1")
        val stored = data(store.handle("profilesAdd", args(copy))).record("profile")
        assertEquals("Fast", stored.string("name"))
        assertEquals("codex", stored.string("runtime"))
        assertEquals("gpt-6-luna", stored.string("model"))
        assertEquals("demo-1", stored.string("revision"))
    }

    @Test
    fun anUpdateTestsTheRevisionAndChangesOnlyTheGivenFields() {
        val first = SetupCommands.profilesUpdate("codex", "demo-1", model = "gpt-6-luna", reasoningEffort = "high")
        assertEquals("demo-2", data(store.handle("profilesUpdate", args(first))).record("profile").string("revision"))
        assertEquals("PROFILE_CONFLICT", code(store.handle("profilesUpdate", args(first))))
        assertEquals("PROFILE_NOT_FOUND", code(store.handle("profilesUpdate", args(SetupCommands.profilesUpdate("nope", "demo-1")))))

        // An empty model clears it; a field that is absent stays.
        val clear = SetupCommands.profilesUpdate("codex", "demo-2", model = "")
        val stored = data(store.handle("profilesUpdate", args(clear))).record("profile")
        assertNull(stored.optionalString("model"))
        assertEquals("high", stored.string("reasoning_effort"))
        assertEquals("Codex", stored.string("name"))
        assertEquals(stored, store.profile("codex"))
    }

    @Test
    fun anUnrestrictedProfileIsStoredOnlyWithTheConfirmation() {
        val update = SetupCommands.profilesUpdate("codex", "demo-1", executionMode = "unrestricted")
        val refusal = store.handle("profilesUpdate", args(update))!!
        assertEquals("UNRESTRICTED_NEEDS_CONFIRMATION", code(refusal))
        assertEquals("execution_mode", refusal.record("error").record("details").string("cause"))
        assertEquals("demo-1", store.profile("codex")!!.string("revision"))

        val confirmed = SetupCommands.profilesUpdate("codex", "demo-1", executionMode = "unrestricted", confirmUnrestricted = true)
        val stored = data(store.handle("profilesUpdate", args(confirmed))).record("profile")
        assertEquals("unrestricted", stored.string("effective_execution_mode"))

        // A later change of an unrestricted Profile needs the confirmation too.
        val rename = SetupCommands.profilesUpdate("codex", "demo-2", name = "Night")
        assertEquals("UNRESTRICTED_NEEDS_CONFIRMATION", code(store.handle("profilesUpdate", args(rename))))
        val add = SetupCommands.profilesAdd("n", "Wild", "claude", executionMode = "unrestricted")
        assertEquals("UNRESTRICTED_NEEDS_CONFIRMATION", code(store.handle("profilesAdd", args(add))))
        assertNull(store.profile("n"))
    }

    @Test
    fun anotherCommandIsNotAnsweredHere() {
        assertNull(store.handle("list", obj()))
    }

    private fun args(command: JsonObject): JsonObject {
        val kind = command.keySet().single()
        return command.record(kind).record("_0")
    }

    private fun data(response: JsonObject?): JsonObject {
        assertTrue("$response", response!!.flag("ok"))
        return response.record("data")
    }

    private fun code(response: JsonObject?): String? {
        assertFalse("$response", response!!.flag("ok"))
        return response.record("error").optionalString("code")
    }
}
