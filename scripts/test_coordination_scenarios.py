import copy
import unittest

from acceptance import run
from prowl_instance import ProwlInstance


class ScenarioTests(unittest.TestCase):
    def test_shared_launcher(self):
        self.assertTrue(issubclass(run.Instance, ProwlInstance))

    def test_every_write_has_a_quit_point(self):
        for name, writes in [("delivery-states", 2), ("two-workers", 4)]:
            scenario = run.load_scenario(name)
            self.assertEqual(len(scenario["events"]), writes)
            self.assertEqual(list(run.variants(scenario)), [None, *range(1, writes+1)])

    def test_bad_script_or_receipt_fails_before_launch(self):
        fixture = run.load_scenario("two-workers")
        for change in ("unknown", "order", "duplicate", "summary"):
            case = copy.deepcopy(fixture)
            if change == "unknown":
                case["scripts"]["lead"]["start"][0][0] = "unknown"
            elif change == "order":
                case["events"].reverse()
            elif change == "duplicate":
                case["events"].append(case["events"][0])
            else:
                case["receipts"]["one"] = case["receipts"]["two"]
            with self.subTest(change=change), self.assertRaises(AssertionError):
                run.validate(case)


class LauncherTests(unittest.TestCase):
    def test_environment_and_pid_belong_to_the_private_copy(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import patch

        with tempfile.TemporaryDirectory(dir="/tmp") as temp:
            root = Path(temp)
            app = ProwlInstance(root / "Prowl Debug.app", root, "ja",
                                ["PROWL_TEST_SETTING=on", "PROWL_CLI_SOCKET=/unrelated"])
            with patch("prowl_instance.subprocess.Popen") as spawn:
                process = spawn.return_value
                process.poll.side_effect = lambda: app.socket.touch()
                process.pid = 101
                self.assertEqual(app.launch(), 101)
                args, kwargs = spawn.call_args
                self.assertEqual(args[0][-1], "(ja)")
                env = kwargs["env"]
                self.assertEqual(env["PROWL_TEST_SETTING"], "on")
                self.assertEqual(env["HOME"], env["CFFIXED_USER_HOME"])
                self.assertEqual(env["PROWL_CLI_SOCKET"], str(root / "cli.sock"))
                self.assertEqual(env["PROWL_DEBUG_DATA_DIRECTORY"], str(root / "data"))
                app.terminate()
                process.terminate.assert_called_once()
                with self.assertRaises(RuntimeError):
                    app.launch()
                spawn.assert_called_once()
