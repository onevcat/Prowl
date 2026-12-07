package com.onevcat.prowl.mirror

import com.google.gson.JsonParser
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Test

/** The projects of one Mac for the management page and the first steps (docs-ai 099 D3). */
@OptIn(ExperimentalCoroutinesApi::class)
class HostProjectsTest {
    private fun listing(json: String) = JsonParser.parseString(json).asJsonObject

    @Test
    fun theListHasOneRowForEachProjectRoot() = runTest {
        // An older Host sends `items` only. Two worktrees of one repository are one project, a
        // worktree with two panes counts once, and a remote (SSH) project at the path of a project
        // on the Mac is another project. Two host profiles with one label are two hosts.
        val json = listing(
            """
            {"ok":true,"data":{"items":[
              {"pane":{"id":"A1"},"worktree":{"id":"/p/Prowl/","name":"main","path":"/p/Prowl/","root_path":"/p/Prowl/"}},
              {"pane":{"id":"A2"},"worktree":{"id":"/p/Prowl/","name":"main","path":"/p/Prowl/","root_path":"/p/Prowl/"}},
              {"pane":{"id":"A3"},"worktree":{"id":"/p/Prowl-m/","name":"mirror","path":"/p/Prowl-m/","root_path":"/p/Prowl/"}},
              {"pane":{"id":"A4"},"worktree":{"id":"/q/Notes","name":"Notes","path":"/q/Notes","root_path":"/q/Notes"}},
              {"pane":{"id":"A5"},"worktree":{"id":"ssh1:/p/Prowl","name":"main","path":"/p/Prowl","root_path":"/p/Prowl",
                "host":{"profile_id":"h1","label":"build-box"}}},
              {"pane":{"id":"A6"},"worktree":{"id":"ssh1:/p/Prowl-m","name":"m","path":"/p/Prowl-m","root_path":"/p/Prowl",
                "host":{"profile_id":"h1","label":"build-box"}}},
              {"pane":{"id":"A7"},"worktree":{"id":"ssh2:/p/Prowl","name":"main","path":"/p/Prowl","root_path":"/p/Prowl",
                "host":{"profile_id":"h2","label":"build-box"}}}
            ]}}
            """
        )
        val model = HostProjectsModel(SetupChannel({ _, _, _ -> json }, { true }))
        assertEquals(HostProjectsModel.LoadState.Loading, model.state.value.load)
        assertFalse(model.state.value.hasNoProject)

        model.load()

        assertEquals(HostProjectsModel.LoadState.Loaded, model.state.value.load)
        assertEquals(
            listOf(
                HostProjectsModel.Project("/p/Prowl", "Prowl", null, 2),
                HostProjectsModel.Project("/q/Notes", "Notes", null, 1),
                HostProjectsModel.Project("/p/Prowl", "Prowl", HostProjectsModel.Host("h1", "build-box"), 2),
                HostProjectsModel.Project("/p/Prowl", "Prowl", HostProjectsModel.Host("h2", "build-box"), 1),
            ),
            model.state.value.projects,
        )
        assertEquals(4, model.state.value.projects.map { it.id }.toSet().size)
        // Add Project browses the Mac: the remote project is not a start point.
        assertEquals(listOf("/p/Prowl", "/q/Notes"), model.state.value.rootsOnTheMac)
    }

    @Test
    fun aMacWithoutAProjectSaysSoOnlyAfterALoad() = runTest {
        val mac = FakeProjectMac()
        mac.store = DemoProjectStore("/Users/me", emptyList(), emptyList())
        val model = HostProjectsModel(mac.channel)
        assertFalse(model.state.value.hasNoProject)

        model.load()

        assertTrue(model.state.value.hasNoProject)
    }

    @Test
    fun aFailedLoadIsNotAMacWithoutProjects() = runTest {
        val mac = FakeProjectMac()
        mac.store = DemoProjectStore("/Users/me", emptyList(), emptyList())
        mac.dropRequests = 1
        val model = HostProjectsModel(mac.channel)

        model.load()

        assertTrue(model.state.value.load is HostProjectsModel.LoadState.Failed)
        assertFalse(model.state.value.hasNoProject)

        model.load()
        assertTrue(model.state.value.hasNoProject)
    }

    @Test
    fun aProjectFromAddProjectIsInTheListAfterTheSheetCloses() = runTest {
        val mac = FakeProjectMac()
        val model = HostProjectsModel(mac.channel)
        model.load()
        assertEquals(listOf("Prowl"), model.state.value.projects.map { it.name })
        val sheet = AddProjectModel(model.state.value.rootsOnTheMac, model.channel, backgroundScope)
        sheet.resolve("/Projects/Kingfisher")
        sheet.add()
        runCurrent()

        model.finish(sheet.state.value.added!!)

        assertEquals(listOf("Prowl", "Kingfisher"), model.state.value.projects.map { it.name })
        assertNull(model.state.value.problem)
    }

    /** The Mac stored the project and could not open it, so `list` does not have it. The screen keeps the reason. */
    @Test
    fun aProjectThatTheMacCouldNotOpenLeavesItsReasonOnScreen() = runTest {
        val mac = FakeProjectMac()
        mac.store = DemoProjectStore("/Users/me", emptyList(), emptyList())
        val model = HostProjectsModel(mac.channel)
        model.load()

        model.finish(AddedProject(null, "/Projects/Broken", "Broken", "No access."))

        assertTrue(model.state.value.hasNoProject)
        assertEquals("Prowl on the Mac added “Broken”, but could not open it: No access.", model.state.value.problem)

        // A later add that the Mac opened removes the message.
        model.finish(AddedProject(null, "/Projects/Broken", "Broken"))
        assertNull(model.state.value.problem)
    }

    /** The person solved the problem on the Mac and reads the list again. A remote project at the same path is not it. */
    @Test
    fun theReasonGoesWhenALaterListHasTheProjectOnTheMac() = runTest {
        var worktrees = ""
        val model = HostProjectsModel(SetupChannel({ _, _, _ -> listing("""{"ok":true,"data":{"items":[],"worktrees":[$worktrees]}}""") }, { true }))
        model.finish(AddedProject(null, "/Projects/Broken/", "Broken", "No access."))
        assertNotNull(model.state.value.problem)

        worktrees = """{"id":"ssh:/Projects/Broken","name":"main","path":"/Projects/Broken","root_path":"/Projects/Broken",
            "host":{"profile_id":"h1","label":"build-box"}}"""
        model.load()
        assertEquals(1, model.state.value.projects.size)
        assertNotNull(model.state.value.problem)

        worktrees = """{"id":"/Projects/Broken","name":"main","path":"/Projects/Broken","root_path":"/Projects/Broken"}"""
        model.load()
        assertEquals(listOf("Broken"), model.state.value.projects.map { it.name })
        assertNull(model.state.value.problem)
    }
}
