package com.onevcat.prowl.mirror

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class LaunchTest {
    @Test
    fun listsUnopenedWorktreesAndRestoresTheLastAvailableProfile() = runTest {
        val unopened = obj("id" to "unopened", "root_path" to "/project")
        val visible = obj("id" to "existing", "root_path" to "/other")
        fun profile(id: String, available: Boolean) =
            obj("id" to id, "enabled" to true, "availability" to obj("status" to if (available) "available" else "missing"))
        val model = LaunchModel(
            backgroundScope,
            { request ->
                if (request.has("list")) obj("ok" to true, "data" to obj(
                    "worktrees" to listOf(unopened, visible), "items" to listOf(obj("worktree" to visible)),
                )) else obj("ok" to true, "data" to obj(
                    "profiles" to listOf(profile("first", true), profile("last", true), profile("missing", false)),
                ))
            },
            loadProfile = { "last" },
        ) { _, _ -> fail("Should not create") }
        model.open()
        runCurrent()
        assertEquals(listOf(unopened, visible), model.state.value.worktrees)
        assertEquals("unopened", model.state.value.worktree)
        assertEquals("last", model.state.value.profile)
        assertEquals(3, model.state.value.profiles.size)
        model.selectProfile("missing")
        assertEquals("last", model.state.value.profile)
        assertTrue(model.state.value.canCreate)
        model.open(setOf("UNLISTED-PANE"))
        runCurrent()
        assertEquals("", model.state.value.worktree)
        assertFalse(model.state.value.canCreate)
    }

    @Test
    fun createUncertaintySurvivesReopeningAndCannotReplay() = runTest {
        val pending = CompletableDeferred<com.google.gson.JsonObject>()
        var creates = 0
        val model =
            LaunchModel(
                backgroundScope,
                { command ->
                    when {
                        command.has("list") ->
                            obj(
                                "ok" to true,
                                "data" to
                                    obj(
                                        "items" to
                                            listOf(
                                                obj(
                                                    "worktree" to
                                                        obj(
                                                            "id" to "w",
                                                            "name" to "main",
                                                            "path" to "/tmp",
                                                            "root_path" to "/tmp",
                                                        )
                                                )
                                            )
                                    ),
                            )
                        command.has("profiles") ->
                            obj(
                                "ok" to true,
                                "data" to
                                    obj(
                                        "profiles" to
                                            listOf(
                                                obj(
                                                    "id" to "p",
                                                    "name" to "Codex",
                                                    "enabled" to true,
                                                    "availability" to obj("status" to "available"),
                                                )
                                            )
                                    ),
                            )
                        else -> {
                            creates++
                            pending.await()
                        }
                    }
                },
                choose = { _, _ -> fail("Should not create") },
            )
        model.open()
        runCurrent()
        assertTrue(model.state.value.canCreate)
        model.create()
        runCurrent()
        model.open()
        assertTrue(model.state.value.creating)
        pending.completeExceptionally(java.io.IOException("lost"))
        runCurrent()
        assertTrue(model.state.value.uncertain)
        model.open()
        runCurrent()
        model.create()
        runCurrent()
        assertEquals(1, creates)
        assertFalse(model.state.value.canCreate)
    }

    private fun worktree(id: String, root: String, path: String = root, host: String? = null) =
        obj("id" to id, "name" to id, "path" to path, "root_path" to root, "host" to host?.let { obj("label" to it) })

    private fun profile(id: String, available: Boolean = true) =
        obj("id" to id, "name" to id, "enabled" to true,
            "availability" to obj("status" to if (available) "available" else "missing"))

    @Test
    fun aSavedProfileStaysSelectedAfterAReloadAlsoWhenItCannotStart() = runTest {
        var profiles = listOf(profile("first"), profile("last"))
        val model = LaunchModel(
            backgroundScope,
            { request ->
                if (request.has("list")) obj("ok" to true, "data" to obj("worktrees" to listOf(worktree("w", "/a")), "items" to listOf<Any>()))
                else obj("ok" to true, "data" to obj("profiles" to profiles))
            },
            loadProfile = { "last" },
        ) { _, _ -> fail("Should not create") }
        model.setPrompt("Keep me")
        model.open()
        runCurrent()
        assertEquals("last", model.state.value.profile)
        profiles = profiles + profile("new", available = false)
        model.pinProfile("new")
        model.open()
        runCurrent()
        assertEquals("new", model.state.value.profile)
        assertFalse(model.state.value.canCreate)
        assertEquals("Keep me", model.state.value.prompt)
    }

    @Test
    fun anAddedProjectIsSelectedBeforeTheProjectThePersonStartedFrom() = runTest {
        var worktrees = listOf(worktree("start", "/start"))
        val model = LaunchModel(
            backgroundScope,
            { request ->
                if (request.has("list")) obj("ok" to true, "data" to obj(
                    "worktrees" to worktrees,
                    "items" to listOf(obj("worktree" to worktrees[0], "pane" to obj("id" to "00000000-0000-0000-0000-000000000001"))),
                ))
                else obj("ok" to true, "data" to obj("profiles" to listOf(profile("p"))))
            },
        ) { _, _ -> fail("Should not create") }
        val panes = setOf("00000000-0000-0000-0000-000000000001")
        model.open(panes)
        runCurrent()
        assertEquals("start", model.state.value.worktree)
        // The add did not say a worktree, and the list does not have the project yet.
        model.pinProject(null, "/added/")
        model.open(panes)
        runCurrent()
        assertEquals("", model.state.value.worktree)
        // A remote project at the same path is another project.
        worktrees = worktrees + worktree("remote", "/added", host = "box") +
            worktree("feature", "/added", "/added-feature") + worktree("main", "/added")
        model.open(panes)
        runCurrent()
        assertEquals("main", model.state.value.worktree)
        assertEquals("main", model.state.value.pinnedWorktree)
        assertNull(model.state.value.pinnedRoot)
        model.selectWorktree("start")
        model.open(panes)
        runCurrent()
        assertEquals("start", model.state.value.worktree)
    }

    @Test
    fun aFailedLoadIsNotAnEmptyMac() = runTest {
        var fail = true
        val model = LaunchModel(
            backgroundScope,
            { request ->
                if (fail) obj("ok" to false, "error" to obj("message" to "nope"))
                else if (request.has("list")) obj("ok" to true, "data" to obj("worktrees" to listOf<Any>(), "items" to listOf<Any>()))
                else obj("ok" to true, "data" to obj("profiles" to listOf<Any>()))
            },
        ) { _, _ -> fail("Should not create") }
        model.open()
        runCurrent()
        assertTrue(model.state.value.loadFailed)
        assertNotNull(model.state.value.error)
        fail = false
        model.open()
        runCurrent()
        assertFalse(model.state.value.loadFailed)
        assertNull(model.state.value.error)
        assertTrue(model.state.value.worktrees.isEmpty())
    }

    @Test
    fun aFailedReloadAfterAnAddStartsNoSessionInTheOldSelection() = runTest {
        var fail = false
        var created = 0
        val model = LaunchModel(
            backgroundScope,
            { request ->
                when {
                    request.has("create") -> { created++; obj("ok" to false, "error" to obj("message" to "no")) }
                    fail -> obj("ok" to false, "error" to obj("message" to "The Mac did not answer"))
                    request.has("list") -> obj("ok" to true, "data" to obj("worktrees" to listOf(worktree("a", "/a")), "items" to listOf<Any>()))
                    else -> obj("ok" to true, "data" to obj("profiles" to listOf(profile("p"), profile("q"))))
                }
            },
        ) { _, _ -> fail("Should not create") }
        model.open()
        runCurrent()
        assertTrue(model.state.value.canCreate)
        fail = true
        model.pinProject(null, "/b")
        model.open()
        runCurrent()
        assertTrue(model.state.value.loadFailed)
        assertFalse(model.state.value.canCreate)
        model.create()
        runCurrent()
        assertEquals(0, created)
        // The same for a saved Profile that the failed reload did not list.
        model.selectWorktree("a")
        model.pinProfile("new")
        model.open()
        runCurrent()
        assertFalse(model.state.value.canCreate)
    }

    @Test
    fun aChoiceOfThePersonReplacesTheSavedProfileAndClosingEndsThePins() = runTest {
        val model = LaunchModel(
            backgroundScope,
            { request ->
                if (request.has("list")) obj("ok" to true, "data" to obj("worktrees" to listOf(worktree("a", "/a")), "items" to listOf<Any>()))
                else obj("ok" to true, "data" to obj("profiles" to listOf(profile("a"), profile("b"))))
            },
        ) { _, _ -> fail("Should not create") }
        model.pinProfile("b")
        model.open()
        runCurrent()
        assertEquals("b", model.state.value.profile)
        model.selectProfile("a")
        model.open()
        runCurrent()
        assertEquals("a", model.state.value.profile)
        model.pinProfile("b")
        model.pinProject("w", "/a")
        model.clearPins()
        assertNull(model.state.value.pinnedProfile)
        assertNull(model.state.value.pinnedWorktree)
    }

    @Test
    fun aChoiceInThisNewSessionStaysBeforeTheLastStartedProfileUntilItCloses() = runTest {
        val model = LaunchModel(
            backgroundScope,
            { request ->
                if (request.has("list")) obj("ok" to true, "data" to obj("worktrees" to listOf(worktree("w", "/w")), "items" to listOf<Any>()))
                else obj("ok" to true, "data" to obj("profiles" to listOf(profile("a"), profile("b"), profile("c"))))
            },
            loadProfile = { "a" },
        ) { _, _ -> fail("Should not create") }
        model.open()
        runCurrent()
        assertEquals("a", model.state.value.profile)
        model.pinProfile("b")
        model.selectProfile("c")
        model.open()
        runCurrent()
        assertEquals("c", model.state.value.profile)
        model.clearPins()
        model.open()
        runCurrent()
        assertEquals("a", model.state.value.profile)
    }
}
