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

    def test_docs_still_get_the_unconditional_checks_job(self):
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
            Path(tmp, "docs").mkdir()
            git("mv", "Shared.swift", "docs/a\nb.md")
            git("-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-qm", "Move")
            paths = scope.changed_paths(base, tmp)
            self.assertCountEqual(paths, ["Shared.swift", "docs/a\nb.md"])
            self.assertEqual(scope.jobs(paths), (True, True))
            for missing in ["", "0" * 40, "HEAD", git("rev-parse", "HEAD")]:
                self.assertEqual(scope.jobs(scope.changed_paths(missing, tmp)), (True, True))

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
                # The first app slice supplies the Debug product and runs acceptance.
                self.assertTrue(scope.jobs(paths)[0])
        self.assertTrue(scope.acceptance([]))
        self.assertFalse(scope.acceptance(["docs/test.md", "App/Sources/Features/Settings/Views/X.swift"]))
        self.assertFalse(scope.acceptance(["App/Sources/Clients/Github/X.swift", "App/Sources/App/X.swift"]))
