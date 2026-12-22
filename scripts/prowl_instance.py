"""Launch a single Debug process with a private home, data directory and CLI socket."""

import json
import os
from pathlib import Path
import subprocess
import time


class ProwlInstance:
    START_TIMEOUT = 60

    def __init__(self, app: Path, workdir: Path, language="en", app_env=None, *, environment=None):
        self.app = app
        self.workdir = workdir
        self.language = language
        self.home = workdir / "home"
        self.data = workdir / "data"
        self.socket = workdir / "cli.sock"
        if len(os.fsencode(self.socket)) >= 104:
            raise ValueError("Use a shorter path for the instance directory")
        self.cli = app / "Contents/Resources/prowl-cli/prowl"
        self.executable = app / "Contents/MacOS/ProwlApp"
        self.home.mkdir(parents=True, exist_ok=True)
        self.data.mkdir(parents=True, exist_ok=True)
        # The caller may be running under an agent or in CI. Forward only
        # the launch context, plus explicitly requested measurement flags.
        keys = ("USER", "LOGNAME", "PATH", "SHELL", "LANG", "TMPDIR", "__CF_USER_TEXT_ENCODING")
        self.env = ({key: os.environ[key] for key in keys if key in os.environ}
                    if environment is None else dict(environment))
        self.env.update(pair.split("=", 1) for pair in app_env or [])
        self.env.update(HOME=str(self.home), CFFIXED_USER_HOME=str(self.home),
                        PROWL_DEBUG_DATA_DIRECTORY=str(self.data), PROWL_CLI_SOCKET=str(self.socket))
        self.process = None

    @property
    def pid(self):
        return self.process.pid if self.process else None

    def launch(self, log=subprocess.DEVNULL):
        if self.process or self.socket.exists():
            raise RuntimeError("A previous instance or socket is still present")
        # Own the exact child, even when another copy of this executable is already running.
        self.process = subprocess.Popen(
            [self.executable, "-AppleLanguages", f"({self.language})"], env=self.env,
            cwd=self.workdir, stdout=log, stderr=subprocess.STDOUT, start_new_session=True,
        )
        deadline = time.monotonic() + self.START_TIMEOUT
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                raise RuntimeError("Prowl exited during startup")
            if self.socket.exists():
                return self.pid
            time.sleep(0.1)
        raise TimeoutError(f"Prowl did not open its CLI socket within {self.START_TIMEOUT} s")

    def cli_json(self, *args, timeout=60):
        result = subprocess.run([self.cli, *args, "--json"], capture_output=True, text=True,
                                env=self.env, timeout=timeout)
        payload = json.loads(result.stdout)
        if not payload.get("ok", False):
            raise RuntimeError(f"prowl {' '.join(args)} failed: {payload}")
        return payload

    def terminate(self):
        if self.process is None:
            return
        self.process.terminate()
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.process = None
