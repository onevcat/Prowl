package com.onevcat.prowl.mirror

import com.google.gson.JsonObject
import org.junit.Assert.*
import org.junit.Test

/** Add Project works in the demo as against a Mac (docs-ai 099), in memory only. */
class DemoProjectStoreTest {
    private val projects = "${DemoProjectStore.HOME}/Projects"

    private fun DemoProjectStore.run(kind: String, vararg args: Pair<String, Any?>) = handle(kind, obj(*args))!!

    private val JsonObject.data get() = record("data")
    private val JsonObject.code get() = record("error").string("code")

    @Test
    fun theDemoMacHasTheProjectsOfTheDemoContent() {
        assertEquals(
            listOf("$projects/Prowl", "$projects/Kingfisher", "$projects/FengNiao").sorted(),
            DemoProjectStore.standard().projects.sorted(),
        )
    }

    @Test
    fun aProjectAddedInTheDemoIsListedOnce() {
        val store = DemoProjectStore.standard()
        assertNull(store.handle("list", obj()))
        val suggestions = store.run("projectsSuggest").data.array("suggestions").map { it.asJsonObject.string("name") }
        assertEquals(listOf("Rainbow", "APNGKit"), suggestions)

        val home = store.run("foldersList").data
        assertEquals(DemoProjectStore.HOME, home.string("path"))
        val entries = home.array("entries").map { it.asJsonObject }
        val documents = entries.first { it.string("name") == "Documents" }
        assertTrue(documents.flag("needs_mac"))
        assertTrue(entries.first { it.string("name") == ".config" }.flag("is_hidden"))
        // The demo Mac allows its protected folders, as most Macs do: naming one opens it.
        assertTrue(store.run("foldersList", "path" to "${DemoProjectStore.HOME}/Documents").flag("ok"))

        val listed = store.run("foldersList", "path" to projects).data.array("entries").map { it.asJsonObject }
        assertTrue(listed.first { it.string("name") == "Prowl" }.flag("already_added"))
        assertTrue(listed.first { it.string("name") == "Rainbow" }.flag("is_repository"))
        assertFalse(listed.first { it.string("name") == "Scratch" }.flag("is_repository"))

        val resolved = store.run("projectsResolve", "path" to "$projects/Rainbow/Sources").data
        assertEquals("$projects/Rainbow", resolved.string("root"))
        assertEquals("git", resolved.string("kind"))
        assertEquals("plain", store.run("projectsResolve", "path" to "$projects/Scratch").data.string("kind"))
        assertTrue(store.run("projectsResolve", "path" to "$projects/Prowl").data.flag("already_added"))
        assertEquals("PATH_NOT_FOUND", store.run("projectsResolve", "path" to "$projects/Gone").code)

        val changed = store.run("projectsAdd", "path" to "$projects/Rainbow/Sources", "expected_root" to "$projects/Rainbow/Sources")
        assertEquals("PROJECT_TARGET_CHANGED", changed.code)
        assertEquals("$projects/Rainbow", changed.record("error").record("details").string("root"))
        assertTrue(store.addedWorktrees().isEmpty())

        val added = store.run("projectsAdd", "path" to "$projects/Rainbow/Sources", "expected_root" to "$projects/Rainbow").data
        assertFalse(added.flag("already_added"))
        val worktreeID = added.string("worktree_id")
        // Idempotent by root.
        val again = store.run("projectsAdd", "path" to "$projects/Rainbow", "expected_root" to "$projects/Rainbow").data
        assertTrue(again.flag("already_added"))

        assertEquals(
            listOf(obj("id" to worktreeID, "name" to "main", "path" to "$projects/Rainbow", "root_path" to "$projects/Rainbow")),
            store.addedWorktrees(),
        )
        assertEquals(listOf("APNGKit"), store.run("projectsSuggest").data.array("suggestions").map { it.asJsonObject.string("name") })
    }

    @Test
    fun aProtectedFolderThatMacOSDeniesNeedsTheMac() {
        val store = DemoProjectStore(
            "/Users/me",
            listOf(
                DemoProjectStore.Folder("/Users/me/Documents", needsMac = true),
                DemoProjectStore.Folder("/Users/me/Documents/App", isRepository = true),
                DemoProjectStore.Folder("/Users/me/Documents/Known", isRepository = true),
            ),
            listOf("/Users/me/Documents/Known"),
        )
        val refused = store.run("foldersList", "path" to "/Users/me/Documents")
        assertEquals("FOLDER_NEEDS_MAC", refused.code)
        assertEquals(
            obj("path" to "/Users/me/Documents", "reason" to "denied"),
            refused.record("error").record("details"),
        )
        assertEquals("FOLDER_NEEDS_MAC", store.run("projectsAdd", "path" to "/Users/me/Documents/App", "expected_root" to "/Users/me/Documents/App").code)
        // A project that the Mac has opens the way into its folder.
        assertTrue(store.run("projectsResolve", "path" to "/Users/me/Documents/Known").flag("ok"))
        assertEquals("INVALID_ARGUMENT", store.run("projectsResolve", "path" to "Documents").code)
        assertEquals("INVALID_ARGUMENT", store.run("projectsResolve").code)
    }
}
