import importlib.util
import json
import os
from pathlib import Path
import tempfile
import subprocess
import unittest

spec = importlib.util.spec_from_file_location(
    "ci_source_mtimes", Path(__file__).with_name("ci-source-mtimes.py")
)
module = importlib.util.module_from_spec(spec)


class SourceMtimeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec.loader.exec_module(module)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.source = self.root / "Source.swift"
        self.source.write_text("let value = 1\n")
        os.utime(self.source, ns=(1000000000, 1000000000))
        self.manifest = self.root / "manifest.json"

    def save(self):
        module.save(self.root, ["Source.swift"], self.manifest)

    def test_app_scope_includes_shared_build_inputs_but_not_cli_sources(self):
        files = ["CLI/Package.swift", "Shared/Sources/ProwlCLIShared/Model.swift",
                 "Mirror/Relay/Sources/MirrorRelayProtocol/Packet.swift", "Mirror/Relay/Tests/Sample.swift",
                 "Mirror/iOS/Config/Project-Debug.xcconfig", "Mirror/iOS/ProwlMirror-iOS/Screen.swift",
                 "App/Sources/Support/Model.swift", "App/Tests/ModelTests.swift"]
        for name in files:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("source")
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        subprocess.run(["git", "-C", str(self.root), "add", "--", *files], check=True)
        app = set(module.tracked_inputs(self.root, "app"))
        cli = set(module.tracked_inputs(self.root, "cli"))
        self.assertEqual(app & cli, {"Shared/Sources/ProwlCLIShared/Model.swift",
                                     "Mirror/Relay/Sources/MirrorRelayProtocol/Packet.swift"})
        self.assertEqual(app - cli, {"App/Sources/Support/Model.swift", "App/Tests/ModelTests.swift",
                                     "Mirror/iOS/Config/Project-Debug.xcconfig"})
        self.assertNotIn("Mirror/iOS/ProwlMirror-iOS/Screen.swift", app | cli)

    def test_restores_only_identical_content(self):
        self.save()
        os.utime(self.source, ns=(2000000000, 2000000000))
        self.assertEqual(module.restore(self.root, ["Source.swift"], self.manifest), 1)
        self.assertEqual(self.source.stat().st_mtime_ns, 1000000000)

    def catalog(self):
        catalog = self.root / "App/Sources/Assets.xcassets"
        group = catalog / "Icon.imageset"
        group.mkdir(parents=True)
        icon = group / "icon.png"
        icon.write_bytes(b"one")
        for path in [catalog, group, icon]:
            os.utime(path, ns=(1000000000, 1000000000))
        names = [icon.relative_to(self.root).as_posix()]
        module.save(self.root, names, self.manifest)
        return catalog, group, icon, names

    def test_restores_catalog_and_group_times_only_for_the_same_tree(self):
        catalog, group, icon, names = self.catalog()
        for path in [catalog, group, icon]:
            os.utime(path, ns=(2000000000, 2000000000))
        module.restore(self.root, names, self.manifest)
        for path in [catalog, group, icon]:
            self.assertEqual(path.stat().st_mtime_ns, 1000000000)

        icon.write_bytes(b"two")
        for path in [catalog, group]:
            os.utime(path, ns=(2000000000, 2000000000))
        module.restore(self.root, names, self.manifest)
        for path in [catalog, group]:
            self.assertEqual(path.stat().st_mtime_ns, 2000000000)

    def test_catalog_with_an_extra_file_directory_or_link_keeps_its_new_time(self):
        catalog, group, icon, names = self.catalog()
        extra = group / "extra"
        for kind in ("file", "folder", "link"):
            with self.subTest(kind=kind):
                if kind == "file":
                    extra.write_bytes(b"two")
                elif kind == "folder":
                    extra.mkdir()
                else:
                    extra.symlink_to(icon)
                os.utime(catalog, ns=(2000000000, 2000000000))
                module.restore(self.root, names, self.manifest)
                self.assertEqual(catalog.stat().st_mtime_ns, 2000000000)
                if kind == "folder":
                    extra.rmdir()
                else:
                    extra.unlink()

    def test_removing_a_tracked_asset_invalidates_the_catalog(self):
        catalog, group, _, names = self.catalog()
        extra = group / "alternate.png"
        extra.write_bytes(b"two")
        module.save(self.root, names + [extra.relative_to(self.root).as_posix()], self.manifest)
        extra.unlink()
        os.utime(catalog, ns=(2000000000, 2000000000))
        module.restore(self.root, names, self.manifest)
        self.assertEqual(catalog.stat().st_mtime_ns, 2000000000)

    def test_changed_content_keeps_new_time_even_with_same_size(self):
        self.save()
        self.source.write_text("let value = 2\n")
        os.utime(self.source, ns=(2000000000, 2000000000))
        self.assertEqual(module.restore(self.root, ["Source.swift"], self.manifest), 0)
        self.assertEqual(self.source.stat().st_mtime_ns, 2000000000)

    def test_new_and_deleted_files_are_not_restored(self):
        self.save()
        self.source.unlink()
        (self.root / "New.swift").write_text("new")
        self.assertEqual(module.restore(self.root, ["New.swift"], self.manifest), 0)

    def test_missing_or_invalid_manifest_is_a_cache_miss(self):
        self.assertEqual(module.restore(self.root, ["Source.swift"], self.manifest), 0)
        self.manifest.write_text("invalid")
        self.assertEqual(module.restore(self.root, ["Source.swift"], self.manifest), 0)

    def test_unlisted_paths_and_symlinks_are_not_restored(self):
        self.save()
        os.utime(self.source, ns=(2000000000, 2000000000))
        self.assertEqual(module.restore(self.root, [], self.manifest), 0)
        (self.root / "Link.swift").symlink_to(self.source)
        self.assertEqual(module.restore(self.root, ["Link.swift", "../Source.swift"], self.manifest), 0)
        self.assertEqual(self.source.stat().st_mtime_ns, 2000000000)

    def test_wrong_workspace_does_not_restore(self):
        self.save()
        data = json.loads(self.manifest.read_text())
        data["root"] = "/different/workspace"
        self.manifest.write_text(json.dumps(data))
        self.assertEqual(module.restore(self.root, ["Source.swift"], self.manifest), 0)


if __name__ == "__main__":
    unittest.main()
