package com.onevcat.prowl.mirror

import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.*
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.google.gson.JsonObject
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** A Mac in memory for the setup screens (docs-ai 099): the demo stores answer every command. */
private class SetupMac(
    val profiles: DemoProfileStore = DemoProfileStore(),
    val projects: DemoProjectStore = DemoProjectStore.standard(),
) {
    val channel = SetupChannel(
        send = { command, _, _ ->
            val kind = command.keySet().single()
            val args = command.record(kind).get("_0")?.takeIf { it.isJsonObject }?.asJsonObject ?: JsonObject()
            profiles.handle(kind, args) ?: projects.handle(kind, args) ?: when (kind) {
                "list" -> obj("ok" to true, "command" to "list", "data" to obj(
                    "worktrees" to projects.projects.map { obj("id" to it, "name" to "main", "path" to it, "root_path" to it) },
                    "items" to emptyList<Any>(),
                ))
                else -> obj("ok" to false, "error" to obj("code" to "UNAVAILABLE", "message" to "Not in this test"))
            }
        },
        reconnect = { true },
    )
}

@RunWith(AndroidJUnit4::class)
class NewSessionSetupTest {
    @get:Rule val rule = createAndroidComposeRule<MainActivity>()

    @Test
    fun addedProjectAndNewProfileAreSelectedAndKeepTheMessage() {
        rule.onNodeWithText("Try the Demo").performScrollTo().performClick()
        rule.onNodeWithContentDescription("New Session").performClick()
        rule.onNodeWithText("What would you like to work on?").performTextInput("Keep this message")
        rule.onNodeWithText("Kingfisher · main").performClick()
        rule.onNodeWithTag("launch-add-project").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Rainbow").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Rainbow").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Confirm Project").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Add").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Rainbow · main").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Claude Code").performClick()
        rule.onNodeWithTag("launch-add-profile").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Copy a Profile").fetchSemanticsNodes().isNotEmpty() }
        rule.onAllNodesWithText("Codex")[0].performClick()
        rule.onNodeWithText("Save").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("New Session").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Rainbow · main").assertIsDisplayed()
        rule.onNodeWithText("Codex").assertIsDisplayed()
        rule.onNodeWithText("Keep this message").assertIsDisplayed()
    }
}

@RunWith(AndroidJUnit4::class)
class HostSetupTest {
    @get:Rule val rule = createComposeRule()

    @Test
    fun aNewMacOffersTheFirstProjectAndTheFirstProfile() {
        val mac = SetupMac(DemoProfileStore(emptyList()), DemoProjectStore.standard(projects = emptyList()))
        // Like the Agents screen: the steps sit in the roster, the models and sheets above it.
        var rosterShown by mutableStateOf(true)
        val projects = HostProjectsModel(mac.channel)
        val profiles = HostProfilesModel(mac.channel, kotlinx.coroutines.MainScope())
        rule.setContent {
            var addsProject by remember { mutableStateOf(false) }
            var addsProfile by remember { mutableStateOf(false) }
            if (rosterShown) Column {
                MissingProjectStep(projects) { addsProject = true }
                MissingProfileStep(profiles) { addsProfile = true }
            }
            FirstStepSheets(mac.channel, projects, profiles, addsProject, addsProfile, { addsProject = false }, { addsProfile = false })
        }
        rule.onNodeWithTag("missing-project-step").assertIsDisplayed()
        rule.onNodeWithTag("missing-profile-step").assertIsDisplayed()
        rule.onNodeWithTag("missing-project-add").performClick()
        // A reconnection hides the roster; the sheet stays.
        rosterShown = false
        rule.onNodeWithText("Browse Folders on the Mac").performClick()
        rule.onNodeWithText("/Users/me/Projects/app").performTextInput("/Users/demo/Projects/Rainbow")
        rule.onNodeWithText("Open").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Confirm Project").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Add").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Confirm Project").fetchSemanticsNodes().isEmpty() }
        rosterShown = true
        rule.waitUntil(5_000) { rule.onAllNodesWithTag("missing-profile-step").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithTag("missing-project-step").assertDoesNotExist()
        rule.onNodeWithTag("missing-profile-add").performClick()
        rule.onAllNodesWithText("Claude Code")[0].performClick()
        rule.onNodeWithText("Save").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithTag("missing-profile-step").fetchSemanticsNodes().isEmpty() }
    }

    @Test
    fun theProfilesPageListsTheProfilesOfAMacAndAddsOne() {
        val mac = SetupMac()
        rule.setContent { HostProfilesPage(mac.channel, "Studio") {} }
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Codex").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Add Profile…").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Copy a Profile").fetchSemanticsNodes().isNotEmpty() }
        // The page lists "Claude Code" too: the agent row of the sheet is the second.
        rule.onAllNodesWithText("Claude Code")[1].performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Start From").fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasText("Name") and hasSetTextAction()).performTextReplacement("Review")
        rule.onNodeWithText("Save").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Review").fetchSemanticsNodes().isNotEmpty() }
    }

    @Test
    fun theProjectsPageSaysDoneForAProjectThatTheMacHas() {
        val mac = SetupMac()
        rule.setContent { HostProjectsPage(mac.channel, "Studio") {} }
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Kingfisher").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Add Project…").performClick()
        rule.onNodeWithText("Browse Folders on the Mac").performClick()
        rule.onNodeWithText("/Users/me/Projects/app").performTextInput("/Users/demo/Projects/Kingfisher")
        rule.onNodeWithText("Open").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("The Mac already has this project.").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Done").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithText("Confirm Project").fetchSemanticsNodes().isEmpty() }
    }
}
