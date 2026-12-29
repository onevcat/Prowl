from pathlib import Path
import subprocess
import tempfile
import unittest

import ci_test_scope as scope


class TestScope(unittest.TestCase):
    def test_app_changes_keep_every_app_bundle(self):
        self.assertEqual(scope.jobs(["App/Sources/X.swift", "App/Tests/X.swift", "docs/intro.md"]), (True, False))

    def test_only_package_tests_need_no_app_build(self):
        self.assertEqual(scope.jobs(["CLI/Tests/A.swift", "Mirror/Relay/Tests/B.swift"]), (False, True))

    def test_paths_previously_ignored_by_the_workflow_skip_only_the_mac_jobs(self):
        paths = ["Mirror/iOS/App.swift", "Mirror/Android/app.gradle", ".github/workflows/mirror-ios.yml",
                 "docs-ai/016/index.html", "CHANGELOG.md"]
        for group in [[path] for path in paths] + [paths]:
            with self.subTest(group=group):
                self.assertEqual(scope.select_jobs(group),
                                 dict(checks=False, app=False, cli=False, acceptance=False))

    def test_mixed_changes_and_unknown_diffs_keep_the_existing_scope(self):
        all_jobs = dict(checks=True, app=True, cli=True, acceptance=True)
        for paths in [[], ["Mirror/iOS/X.swift", "Makefile"], [".github/workflows/mirror-x/nested.yml"]]:
            self.assertEqual(scope.select_jobs(paths), all_jobs)
        self.assertEqual(scope.select_jobs(["docs-ai/plan.md", "App/Sources/Domain/CoordinationMachine.swift"]),
                         dict(checks=True, app=True, cli=False, acceptance=True))
        self.assertEqual(scope.select_jobs(["README.md", "docs/components/test.md"]),
                         dict(checks=True, app=False, cli=False, acceptance=False))
        self.assertEqual(scope.select_jobs(["App/Sources/Views/X.swift"]),
                         dict(checks=True, app=True, cli=False, acceptance=False))

    def test_docs_still_get_the_checks_job(self):
        self.assertEqual(scope.jobs(["README.md", "docs/components/test.md", "docs-ai/016/design.md"]), (False, False))

    def test_unknown_inputs_and_shared_resources_run_everything(self):
        for path in [
            "CLI/Sources/Foo.swift", "Mirror/Relay/Sources/Foo.swift", "Shared/Package.swift", "App/Project.swift",
            "App/Resources/workflows/template.yaml", "Makefile", "docs/data.json", ".github/workflows/test.yml",
            "App/SourcesExtra/Test.swift", "scripts/test-slices.py", "Unrecognized",
        ]:
            with self.subTest(path=path):
                self.assertEqual(scope.jobs(["README.md", path]), (True, True))
        self.assertEqual(scope.jobs([]), (True, True))
        self.assertEqual(scope.jobs(["App/Tests/X.swift", "CLI/Tests/Y.swift"]), (True, True))

    def test_diff_includes_both_sides_of_a_move_and_preserves_newlines(self):
        with tempfile.TemporaryDirectory() as tmp:
            def git(*args):
                return subprocess.check_output(["git", "-C", tmp, *args], text=True).strip()

            git("init", "-q")
            Path(tmp, "Shared.swift").write_text("let value = 42")
            git("add", "Shared.swift")
            git("-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-qm", "Base")
            base = git("rev-parse", "HEAD")
            Path(tmp, "docs-ai").mkdir()
            git("mv", "Shared.swift", "docs-ai/a\nb.md")
            git("-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-qm", "Move")
            paths = scope.changed_paths(base, tmp)
            self.assertCountEqual(paths, ["Shared.swift", "docs-ai/a\nb.md"])
            self.assertTrue(all(scope.select_jobs(paths).values()))
            for missing in ["", "0" * 40, "HEAD", git("rev-parse", "HEAD")]:
                self.assertEqual(scope.jobs(scope.changed_paths(missing, tmp)), (True, True))

    def test_a_draft_defers_only_a_required_pack(self):
        needed = dict(checks=True, app=True, cli=False, acceptance=True)
        self.assertEqual(scope.defer_acceptance(needed, True), dict(needed, acceptance="draft"))
        self.assertEqual(scope.defer_acceptance(needed, False), needed)
        unneeded = dict(needed, acceptance=False)
        self.assertEqual(scope.defer_acceptance(unneeded, True), unneeded)

    def test_acceptance_covers_coordination_and_its_boundaries(self):
        for path in [
            "App/Sources/Features/App/Reducer/AppFeature.swift",
            "App/Sources/Features/App/Models/LaunchRestoreMode.swift",
            "App/Sources/Features/Repositories/Reducer/RepositoriesFeature+CoreReducer.swift",
            "App/Sources/Features/Repositories/Reducer/RepositoriesFeature+RepositoryManagement.swift",
            "App/Sources/Features/Settings/BusinessLogic/UserGlobalSettingsStore.swift",
            "App/Sources/Features/Settings/Models/UserGlobalSettings.swift",
            "App/Sources/Domain/Workflow/WorkflowRunMachine.swift",
            "App/Sources/Features/Terminal/BusinessLogic/AgentDispatchStore.swift",
            "App/Sources/CLIService/CLICommandContext.swift",
            "App/Sources/Domain/Coordination/Store.swift",
            "App/Sources/Domain/AgentDetection/DetectedAgent.swift",
            "App/Sources/Features/Settings/BusinessLogic/SettingsFilePersistence.swift",
            "App/Sources/Clients/Git/GitClient.swift", "App/Sources/App/WindowSurfacing.swift",
            "Shared/Sources/ProwlCLIShared/InputModels.swift", "CLI/Sources/prowl/Commands/AgentsHookCommand.swift",
            "scripts/acceptance/stub.swift", "Makefile", ".github/workflows/test.yml",
        ]:
            with self.subTest(path=path):
                paths = ["README.md", path]
                self.assertTrue(scope.acceptance(paths))
                # The first app slice supplies the Debug product for acceptance.
                self.assertTrue(scope.jobs(paths)[0])
        self.assertTrue(scope.acceptance([]))
        self.assertFalse(scope.acceptance(["docs/test.md", "App/Sources/Features/Settings/Views/X.swift"]))
        self.assertFalse(scope.acceptance(["App/Sources/Clients/Github/X.swift", "App/Sources/App/X.swift"]))
