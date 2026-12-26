#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Offline unit test suite for Corona's native Linux UX layer:
- linux/corona-wake-launch (VM state transitions, seamless launch, host->guest file mapping)
- linux/corona-idle-daemon & linux/corona-idle.service (idle timer, flock respect, logind hooks)
- linux/corona-handoff (bidirectional virtiofs translation, path traversal/symlink defense, URL allowlist)
- linux/corona-sync-apps (--launcher-bin integration)

Runs completely offline; never starts a VM or modifies host systemd state.
"""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
LINUX_DIR = REPO_ROOT / "linux"

WAKE_LAUNCH_BIN = LINUX_DIR / "corona-wake-launch"
IDLE_DAEMON_BIN = LINUX_DIR / "corona-idle-daemon"
IDLE_SERVICE_FILE = LINUX_DIR / "corona-idle.service"
HANDOFF_BIN = LINUX_DIR / "corona-handoff"
SYNC_APPS_BIN = LINUX_DIR / "corona-sync-apps"
COMPOSITOR_SH = LINUX_DIR / "compositor.sh"


def load_script_module(name: str, path: Path) -> Any:
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def make_executable(path: Path, content: str) -> Path:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return path


def create_mock_reims_ctl(
    tmp: Path,
    *,
    initial_state: str = "running",
    resume_rc: int = 0,
    pause_rc: int = 0,
    vm_name: str = "macos",
    list_format: str = "table",
) -> tuple[Path, Path, Path]:
    """Create a mock reims-ctl script with persistent state file and invocation log."""
    state_file = tmp / "reims-state.txt"
    log_file = tmp / "reims-calls.log"
    state_file.write_text(initial_state + "\n", encoding="utf-8")
    log_file.write_text("", encoding="utf-8")

    script = f"""#!/usr/bin/env python3
import json, sys
from pathlib import Path

state_file = Path({str(state_file)!r})
log_file = Path({str(log_file)!r})
vm_name = {vm_name!r}
resume_rc = {resume_rc}
pause_rc = {pause_rc}
list_format = {list_format!r}

args = sys.argv[1:]
with log_file.open("a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\\n")

state = state_file.read_text(encoding="utf-8").strip()

if args == ["list"]:
    if list_format == "json":
        print(json.dumps([{{"name": vm_name, "state": state}}]))
    else:
        print("NAME   STATE")
        print(f"{{vm_name}}  {{state}}")
    sys.exit(0)

if len(args) == 2 and args[0] == "status" and args[1] == vm_name:
    print(state)
    sys.exit(0)

if len(args) == 2 and args[0] == "resume" and args[1] == vm_name:
    if resume_rc != 0:
        print("mock resume failure", file=sys.stderr)
        sys.exit(resume_rc)
    state_file.write_text("running\\n", encoding="utf-8")
    sys.exit(0)

if len(args) == 2 and args[0] == "pause" and args[1] == vm_name:
    if pause_rc != 0:
        print("mock pause failure", file=sys.stderr)
        sys.exit(pause_rc)
    state_file.write_text("paused\\n", encoding="utf-8")
    sys.exit(0)

print(f"unexpected reims-ctl args: {{args}}", file=sys.stderr)
sys.exit(1)
"""
    bin_path = make_executable(tmp / "mock-reims-ctl", script)
    return bin_path, state_file, log_file


def create_mock_corona(tmp: Path, shared_log: Path | None = None) -> tuple[Path, Path]:
    """Create a mock corona binary recording argv and env into a JSONL log."""
    log_file = shared_log or (tmp / "corona-calls.jsonl")
    script = f"""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

log_file = Path({str(log_file)!r})
entry = {{
    "argv": sys.argv[1:],
    "launch_mode": os.environ.get("CORONA_LAUNCH_MODE"),
    "no_focus_steal": os.environ.get("CORONA_NO_FOCUS_STEAL"),
    "stdin_isatty": sys.stdin.isatty(),
}}
with log_file.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps(entry) + "\\n")
print("mock-corona-ok")
"""
    bin_path = make_executable(tmp / "mock-corona", script)
    return bin_path, log_file


class TestStaticHygiene(unittest.TestCase):
    def test_spdx_headers_and_no_hardcoded_user_paths(self) -> None:
        files = [
            WAKE_LAUNCH_BIN,
            IDLE_DAEMON_BIN,
            IDLE_SERVICE_FILE,
            HANDOFF_BIN,
            SYNC_APPS_BIN,
            COMPOSITOR_SH,
        ]
        user_path_re = re.compile(r"(/home/[a-zA-Z0-9_-]+|/Users/[a-zA-Z0-9_-]+)")
        for path in files:
            text = path.read_text(encoding="utf-8")
            self.assertIn(
                "SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later",
                text,
                f"Missing SPDX header in {path}",
            )
            self.assertIsNone(
                user_path_re.search(text),
                f"Hardcoded user path found in {path}",
            )

    def test_executables_have_exec_bit(self) -> None:
        for exe in (WAKE_LAUNCH_BIN, IDLE_DAEMON_BIN, HANDOFF_BIN, SYNC_APPS_BIN):
            self.assertTrue(os.access(exe, os.X_OK), f"Executable bit missing on {exe}")

    def test_systemd_unit_template_valid_and_safe(self) -> None:
        text = IDLE_SERVICE_FILE.read_text(encoding="utf-8")
        self.assertIn("[Unit]", text)
        self.assertIn("[Service]", text)
        self.assertIn("[Install]", text)
        self.assertIn("ExecStart=%h/.local/bin/corona-idle-daemon", text)
        self.assertIn("NoNewPrivileges=yes", text)
        self.assertIn("WantedBy=graphical-session.target", text)


class TestWakeLaunch(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory(prefix="corona-wake-test-")
        self.tmp = Path(self.tmp_obj.name)
        self.host_root = self.tmp / "shared"
        self.outside_root = self.tmp / "outside"
        self.prefix_sibling = self.tmp / "shared2"
        self.state_dir = self.tmp / "state"
        self.guest_root = "/Volumes/Shared"

        (self.host_root / "docs").mkdir(parents=True)
        self.outside_root.mkdir(parents=True)
        self.prefix_sibling.mkdir(parents=True)

        self.sample_file = self.host_root / "docs" / "notes.txt"
        self.sample_file.write_text("hello", encoding="utf-8")
        self.spaced_file = self.host_root / "docs" / "my report.pdf"
        self.spaced_file.write_text("%PDF", encoding="utf-8")
        self.outside_file = self.outside_root / "secret.txt"
        self.outside_file.write_text("secret", encoding="utf-8")
        self.sibling_file = self.prefix_sibling / "other.txt"
        self.sibling_file.write_text("other", encoding="utf-8")

        self.internal_link = self.host_root / "internal.txt"
        self.internal_link.symlink_to(self.sample_file)
        self.escape_link = self.host_root / "escape.txt"
        self.escape_link.symlink_to(self.outside_file)
        self.hop_link = self.host_root / "hop.txt"
        self.hop_link.symlink_to(self.escape_link)
        self.dangling_escape = self.host_root / "dangling.txt"
        self.dangling_escape.symlink_to("/etc/corona-nonexistent-target")

        self.config_path = self.tmp / "config.json"
        self.config_path.write_text(
            json.dumps(
                {
                    "vm_name": "macos",
                    "state_dir": str(self.state_dir),
                    "virtiofs": {
                        "host_root": str(self.host_root),
                        "guest_root": self.guest_root,
                    },
                }
            ),
            encoding="utf-8",
        )

    def tearDown(self) -> None:
        self.tmp_obj.cleanup()

    def _run_wake(
        self,
        args: list[str],
        reims_ctl: Path,
        corona_bin: Path,
    ) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.tmp),
            "XDG_RUNTIME_DIR": str(self.tmp / "run"),
            "DBUS_SESSION_BUS_ADDRESS": f"unix:path={self.tmp}/bus",
            "CORONA_CONFIG": str(self.config_path),
            "REIMS_CTL": str(reims_ctl),
            "CORONA_BIN": str(corona_bin),
        }
        return subprocess.run(
            [str(WAKE_LAUNCH_BIN), *args],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
            env=env,
        )

    def test_paused_vm_resumes_before_opening_app(self) -> None:
        # Use a single ordered transcript to prove resume runs BEFORE corona open.
        order_log = self.tmp / "order.log"
        reims_ctl = make_executable(
            self.tmp / "reims-ordered",
            f"""#!/usr/bin/env python3
import sys
from pathlib import Path
p = Path({str(order_log)!r})
args = sys.argv[1:]
with p.open("a", encoding="utf-8") as fh:
    fh.write("reims:" + " ".join(args) + "\\n")
if args == ["list"]:
    print("macos paused")
""",
        )
        corona_bin = make_executable(
            self.tmp / "corona-ordered",
            f"""#!/usr/bin/env python3
import os, sys
from pathlib import Path
p = Path({str(order_log)!r})
with p.open("a", encoding="utf-8") as fh:
    fh.write("corona:" + " ".join(sys.argv[1:]) + "|mode=" + os.environ.get("CORONA_LAUNCH_MODE", "") + "\\n")
""",
        )
        res = self._run_wake(["--app", "Safari"], reims_ctl, corona_bin)
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = order_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(
            lines,
            [
                "reims:list",
                "reims:resume macos",
                "corona:open Safari|mode=launcher",
            ],
        )
        self.assertTrue((self.state_dir / "last-activity").is_file())

    def test_paused_vm_resume_failure_aborts_before_launch(self) -> None:
        reims_ctl, _st, reims_log = create_mock_reims_ctl(
            self.tmp, initial_state="paused", resume_rc=1
        )
        corona_bin, corona_log = create_mock_corona(self.tmp)

        res = self._run_wake(["Safari"], reims_ctl, corona_bin)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("resume macos", reims_log.read_text(encoding="utf-8"))
        self.assertFalse(corona_log.exists())

    def test_running_vm_skips_resume_and_opens_directly(self) -> None:
        reims_ctl, _st, reims_log = create_mock_reims_ctl(
            self.tmp, initial_state="running", list_format="json"
        )
        corona_bin, corona_log = create_mock_corona(self.tmp)

        res = self._run_wake(["TextEdit"], reims_ctl, corona_bin)
        self.assertEqual(res.returncode, 0, res.stderr)
        reims_calls = reims_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(reims_calls, ["list"])
        launch = json.loads(corona_log.read_text(encoding="utf-8").splitlines()[0])
        self.assertEqual(launch["argv"], ["open", "TextEdit"])
        self.assertEqual(launch["launch_mode"], "launcher")
        self.assertEqual(launch["no_focus_steal"], "1")
        self.assertFalse(launch["stdin_isatty"])

    def test_stopped_vm_delegates_cold_start_without_resume(self) -> None:
        reims_ctl, _st, reims_log = create_mock_reims_ctl(self.tmp, initial_state="stopped")
        corona_bin, corona_log = create_mock_corona(self.tmp)

        res = self._run_wake(["--app", "Safari"], reims_ctl, corona_bin)
        self.assertEqual(res.returncode, 0, res.stderr)
        reims_calls = reims_log.read_text(encoding="utf-8").splitlines()
        self.assertNotIn("resume macos", reims_calls)
        launch = json.loads(corona_log.read_text(encoding="utf-8").splitlines()[0])
        self.assertEqual(launch["argv"], ["open", "Safari"])

    def test_desktop_mode_resumes_paused_vm(self) -> None:
        reims_ctl, state_file, reims_log = create_mock_reims_ctl(self.tmp, initial_state="paused")
        corona_bin, corona_log = create_mock_corona(self.tmp)

        res = self._run_wake(["--desktop"], reims_ctl, corona_bin)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "running")
        self.assertIn("resume macos", reims_log.read_text(encoding="utf-8").splitlines())
        launch = json.loads(corona_log.read_text(encoding="utf-8").splitlines()[0])
        self.assertEqual(launch["argv"], ["desktop"])

    def test_detach_mode_spawns_background_and_logs(self) -> None:
        reims_ctl, _st, _log = create_mock_reims_ctl(self.tmp, initial_state="running")
        corona_bin, corona_log = create_mock_corona(self.tmp)

        res = self._run_wake(["--detach", "--app", "Safari"], reims_ctl, corona_bin)
        self.assertEqual(res.returncode, 0, res.stderr)
        # Wait briefly for detached mock process to finish writing.
        for _ in range(40):
            if corona_log.is_file() and corona_log.stat().st_size > 0:
                break
            time.sleep(0.05)
        self.assertTrue(corona_log.is_file())
        launch = json.loads(corona_log.read_text(encoding="utf-8").splitlines()[0])
        self.assertEqual(launch["argv"], ["open", "Safari"])
        self.assertTrue((self.state_dir / "wake-launch.log").is_file())

    def test_file_path_translation_and_file_uri(self) -> None:
        reims_ctl, _st, _log = create_mock_reims_ctl(self.tmp, initial_state="paused")
        corona_bin, corona_log = create_mock_corona(self.tmp)

        # Direct host file path
        res = self._run_wake(
            ["--app", "TextEdit", str(self.sample_file)], reims_ctl, corona_bin
        )
        self.assertEqual(res.returncode, 0, res.stderr)

        # file:// URI with percent-encoded space
        uri = f"file://{self.host_root}/docs/my%20report.pdf"
        res2 = self._run_wake(["--app", "Preview", "--file", uri], reims_ctl, corona_bin)
        self.assertEqual(res2.returncode, 0, res2.stderr)

        # Contained internal symlink
        res3 = self._run_wake(
            ["--app", "TextEdit", str(self.internal_link)], reims_ctl, corona_bin
        )
        self.assertEqual(res3.returncode, 0, res3.stderr)

        launches = [
            json.loads(line) for line in corona_log.read_text(encoding="utf-8").splitlines()
        ]
        self.assertEqual(
            launches[0]["argv"],
            ["open", "TextEdit", "--file", "/Volumes/Shared/docs/notes.txt"],
        )
        self.assertEqual(
            launches[1]["argv"],
            ["open", "Preview", "--file", "/Volumes/Shared/docs/my report.pdf"],
        )
        self.assertEqual(
            launches[2]["argv"],
            ["open", "TextEdit", "--file", "/Volumes/Shared/docs/notes.txt"],
        )

    def test_dry_run_reports_plan_without_resuming(self) -> None:
        reims_ctl, state_file, reims_log = create_mock_reims_ctl(self.tmp, initial_state="paused")
        corona_bin, corona_log = create_mock_corona(self.tmp)

        res = self._run_wake(
            ["--dry-run", "--app", "Preview", str(self.sample_file)],
            reims_ctl,
            corona_bin,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        plan = json.loads(res.stdout)
        self.assertEqual(plan["state"], "paused")
        self.assertTrue(plan["will_resume"])
        self.assertEqual(plan["translated_file"], "/Volumes/Shared/docs/notes.txt")
        self.assertEqual(
            plan["command"],
            [str(corona_bin), "open", "Preview", "--file", "/Volumes/Shared/docs/notes.txt"],
        )
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "paused")
        self.assertNotIn("resume", reims_log.read_text(encoding="utf-8"))
        self.assertFalse(corona_log.exists())

    def test_rejects_traversal_and_symlink_escapes_before_touching_vm(self) -> None:
        reims_ctl, state_file, reims_log = create_mock_reims_ctl(self.tmp, initial_state="paused")
        corona_bin, corona_log = create_mock_corona(self.tmp)

        bad_paths = [
            f"{self.host_root}/docs/../../outside/secret.txt",
            str(self.outside_file),
            str(self.sibling_file),
            str(self.escape_link),
            str(self.hop_link),
            str(self.dangling_escape),
            "file://evil.example/etc/passwd",
            f"{self.host_root}/docs/notes.txt\n--evil",
        ]
        for bad in bad_paths:
            res = self._run_wake(["--app", "TextEdit", "--file", bad], reims_ctl, corona_bin)
            self.assertEqual(res.returncode, 2, f"Expected rejection for {bad!r}")

        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "paused")
        self.assertEqual(reims_log.read_text(encoding="utf-8"), "")
        self.assertFalse(corona_log.exists())

    def test_sync_apps_launcher_bin_integration(self) -> None:
        xdg_data = self.tmp / "xdg-data"
        catalog = self.tmp / "apps.json"
        catalog.write_text(
            json.dumps([{"name": "Safari", "bundle_id": "com.apple.Safari", "app_arg": "Safari"}]),
            encoding="utf-8",
        )
        env = dict(os.environ, XDG_DATA_HOME=str(xdg_data))
        res = subprocess.run(
            [
                str(SYNC_APPS_BIN),
                "--launcher-bin",
                "/usr/local/bin/corona-wake-launch",
                str(catalog),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
            env=env,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        safari = (xdg_data / "applications" / "corona-safari.desktop").read_text(encoding="utf-8")
        desktop = (xdg_data / "applications" / "corona-desktop.desktop").read_text(encoding="utf-8")
        self.assertIn("Exec=/usr/local/bin/corona-wake-launch --app Safari %f", safari)
        self.assertIn("Exec=/usr/local/bin/corona-wake-launch --desktop", desktop)


class TestIdleDaemon(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.mod = load_script_module("corona_idle_daemon_mod", IDLE_DAEMON_BIN)

    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory(prefix="corona-idle-test-")
        self.tmp = Path(self.tmp_obj.name)
        self.state_dir = self.tmp / "state"
        self.state_dir.mkdir()
        self.lock_file = self.tmp / "corona-test.lock"
        self.win_state = self.state_dir / "windows.json"
        self.win_state.write_text(json.dumps({"window_count": 0}), encoding="utf-8")

    def tearDown(self) -> None:
        self.tmp_obj.cleanup()

    def test_idle_timer_triggers_pause_only_when_zero_windows_and_elapsed(self) -> None:
        reims_ctl, state_file, reims_log = create_mock_reims_ctl(self.tmp, initial_state="running")
        fake_now = [1000.0]

        daemon = self.mod.CoronaIdleDaemon(
            vm_name="macos",
            reims_ctl=str(reims_ctl),
            idle_pause_minutes=15.0,
            poll_seconds=1.0,
            test_lock_path=self.lock_file,
            state_dir=self.state_dir,
            window_state_file=self.win_state,
            now_fn=lambda: fake_now[0],
        )

        # Window open -> active_windows, resets timer.
        self.win_state.write_text(json.dumps({"window_count": 2}), encoding="utf-8")
        fake_now[0] = 1500.0
        self.assertEqual(daemon.tick(), "active_windows")
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "running")

        # Windows closed at t=1500; at t=2399 (14m59s later) still waiting.
        self.win_state.write_text(json.dumps({"window_count": 0}), encoding="utf-8")
        fake_now[0] = 2399.0
        self.assertEqual(daemon.tick(), "waiting")
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "running")

        # At t=2400 (15m00s later) -> pauses VM cleanly.
        fake_now[0] = 2400.0
        self.assertEqual(daemon.tick(), "paused")
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "paused")
        self.assertIn("pause macos", reims_log.read_text(encoding="utf-8").splitlines())

        # Subsequent tick on already-paused VM does NOT call pause again.
        fake_now[0] = 5000.0
        self.assertEqual(daemon.tick(), "vm_paused")
        pause_count = reims_log.read_text(encoding="utf-8").splitlines().count("pause macos")
        self.assertEqual(pause_count, 1)

    def test_idle_pause_zero_disables_idle_pause(self) -> None:
        reims_ctl, state_file, _log = create_mock_reims_ctl(self.tmp, initial_state="running")
        fake_now = [1000.0]

        daemon = self.mod.CoronaIdleDaemon(
            vm_name="macos",
            reims_ctl=str(reims_ctl),
            idle_pause_minutes=0.0,
            poll_seconds=1.0,
            test_lock_path=self.lock_file,
            state_dir=self.state_dir,
            window_state_file=self.win_state,
            now_fn=lambda: fake_now[0],
        )

        fake_now[0] = 99999.0
        self.assertEqual(daemon.tick(), "idle_disabled")
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "running")

    def test_last_activity_file_resets_idle_countdown(self) -> None:
        reims_ctl, state_file, _log = create_mock_reims_ctl(self.tmp, initial_state="running")
        fake_now = [1000.0]

        daemon = self.mod.CoronaIdleDaemon(
            vm_name="macos",
            reims_ctl=str(reims_ctl),
            idle_pause_minutes=10.0,
            poll_seconds=1.0,
            test_lock_path=self.lock_file,
            state_dir=self.state_dir,
            window_state_file=self.win_state,
            now_fn=lambda: fake_now[0],
        )

        # Wake-launch writes fresh activity at t=1550.
        (self.state_dir / "last-activity").write_text("1550.0\n", encoding="utf-8")
        fake_now[0] = 1700.0  # >10m since 1000, but only 150s since 1550
        self.assertEqual(daemon.tick(), "waiting")
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "running")

        fake_now[0] = 2151.0  # >10m since 1550
        self.assertEqual(daemon.tick(), "paused")
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "paused")

    def test_respects_active_flock_test_lock_and_pauses_after_release(self) -> None:
        reims_ctl, state_file, _log = create_mock_reims_ctl(self.tmp, initial_state="running")
        self.lock_file.write_text("", encoding="utf-8")
        fake_now = [1000.0]

        daemon = self.mod.CoronaIdleDaemon(
            vm_name="macos",
            reims_ctl=str(reims_ctl),
            idle_pause_minutes=5.0,
            poll_seconds=1.0,
            test_lock_path=self.lock_file,
            state_dir=self.state_dir,
            window_state_file=self.win_state,
            now_fn=lambda: fake_now[0],
        )

        # Hold a real exclusive flock in a separate process.
        with subprocess.Popen(
            [
                sys.executable,
                "-c",
                (
                    "import fcntl, sys; "
                    "f = open(sys.argv[1], 'r+'); "
                    "fcntl.flock(f.fileno(), fcntl.LOCK_EX); "
                    "print('LOCKED', flush=True); "
                    "sys.stdin.readline()"
                ),
                str(self.lock_file),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
        ) as locker:
            try:
                assert locker.stdout is not None
                self.assertEqual(locker.stdout.readline().strip(), "LOCKED")

                fake_now[0] = 2000.0
                self.assertEqual(daemon.tick(), "test_lock_held")
                self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "running")
            finally:
                assert locker.stdin is not None
                locker.stdin.write("\n")
                locker.stdin.flush()
                locker.stdin.close()
                if locker.stdout is not None:
                    locker.stdout.close()
                locker.wait(timeout=5)

        # Now lock is released -> next tick pauses the VM.
        fake_now[0] = 2001.0
        self.assertEqual(daemon.tick(), "paused")
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "paused")

    def test_logind_event_parser_formats(self) -> None:
        parser = self.mod.LogindEventParser()
        self.assertEqual(
            parser.feed(
                "/org/freedesktop/login1: org.freedesktop.login1.Manager.PrepareForSleep (true,)"
            ),
            ("PrepareForSleep", True),
        )
        self.assertEqual(
            parser.feed(
                "/org/freedesktop/login1: org.freedesktop.login1.Manager.PrepareForSleep (false,)"
            ),
            ("PrepareForSleep", False),
        )
        self.assertEqual(
            parser.feed("PrepareForShutdown true"),
            ("PrepareForShutdown", True),
        )
        # Multi-line busctl/dbus-monitor style
        self.assertIsNone(
            parser.feed(
                "‣ Type=signal  Endian=l  Flags=1  Version=1  Member=PrepareForShutdown"
            )
        )
        self.assertEqual(parser.feed("    boolean true"), ("PrepareForShutdown", True))

    def test_mocked_prepare_for_sleep_and_shutdown_end_to_end(self) -> None:
        reims_ctl, state_file, reims_log = create_mock_reims_ctl(self.tmp, initial_state="running")
        quiesce_marker = self.tmp / "quiesced.txt"
        quiesce_cmd = make_executable(
            self.tmp / "mock-quiesce",
            f"#!/bin/bash\necho ok > {quiesce_marker}\n",
        )
        mock_monitor = make_executable(
            self.tmp / "mock-logind-monitor",
            """#!/usr/bin/env python3
import time
print("/org/freedesktop/login1: org.freedesktop.login1.Manager.PrepareForSleep (false,)", flush=True)
time.sleep(0.05)
print("/org/freedesktop/login1: org.freedesktop.login1.Manager.PrepareForSleep (true,)", flush=True)
time.sleep(0.3)
""",
        )
        cfg = self.tmp / "config.json"
        # Even with idle_pause_minutes=0, PrepareForSleep(true) must protect disk by pausing.
        cfg.write_text(
            json.dumps(
                {
                    "vm_name": "macos",
                    "idle_pause_minutes": 0,
                    "idle_poll_seconds": 0.1,
                    "state_dir": str(self.state_dir),
                    "test_lock_path": str(self.lock_file),
                    "quiesce_command": [str(quiesce_cmd)],
                    "pause_on_sleep": True,
                }
            ),
            encoding="utf-8",
        )

        res = subprocess.run(
            [
                str(IDLE_DAEMON_BIN),
                "--config",
                str(cfg),
                "--reims-ctl",
                str(reims_ctl),
                "--window-state-file",
                str(self.win_state),
                "--logind-cmd",
                str(mock_monitor),
                "--max-ticks",
                "4",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "paused")
        self.assertTrue(quiesce_marker.is_file())
        self.assertIn("pause macos", reims_log.read_text(encoding="utf-8").splitlines())

    def test_pause_on_sleep_disabled_ignores_prepare_for_sleep(self) -> None:
        reims_ctl, state_file, _log = create_mock_reims_ctl(self.tmp, initial_state="running")
        daemon = self.mod.CoronaIdleDaemon(
            vm_name="macos",
            reims_ctl=str(reims_ctl),
            idle_pause_minutes=15.0,
            poll_seconds=1.0,
            test_lock_path=self.lock_file,
            state_dir=self.state_dir,
            window_state_file=self.win_state,
            pause_on_sleep=False,
            pause_on_shutdown=True,
        )
        self.assertEqual(daemon.handle_logind_event("PrepareForSleep", True), "sleep_disabled")
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "running")
        self.assertEqual(
            daemon.handle_logind_event("PrepareForShutdown", True), "paused_for_shutdown"
        )
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "paused")

    def test_compositor_ipc_window_detection_and_win_pid_fallback(self) -> None:
        mock_bin = self.tmp / "mock-bin"
        mock_bin.mkdir()
        make_executable(
            mock_bin / "hyprctl",
            """#!/bin/bash
if [[ "$1" == "clients" && "$2" == "-j" ]]; then
  echo '[{"class":"corona.com.apple.Safari"},{"class":"kitty"},{"class":"reims-vgpu"}]'
fi
""",
        )
        make_executable(
            mock_bin / "swaymsg",
            """#!/bin/bash
if [[ "$1" == "-t" && "$2" == "get_tree" ]]; then
  echo '{"nodes":[{"app_id":"corona.com.apple.TextEdit","nodes":[]},{"app_id":"foot","floating_nodes":[{"app_id":"corona.com.apple.Preview"}]}]}'
fi
""",
        )
        make_executable(
            mock_bin / "niri",
            """#!/bin/bash
if [[ "$1" == "msg" && "$2" == "-j" && "$3" == "windows" ]]; then
  echo '[{"id":1,"app_id":"corona.com.apple.Notes"},{"id":2,"app_id":"firefox"}]'
fi
""",
        )

        old_env = dict(os.environ)
        try:
            os.environ["PATH"] = f"{mock_bin}:{old_env.get('PATH', '/usr/bin:/bin')}"
            os.environ.pop("SWAYSOCK", None)
            os.environ.pop("NIRI_SOCKET", None)
            os.environ["HYPRLAND_INSTANCE_SIGNATURE"] = "sig"
            self.assertEqual(self.mod.detect_compositor_window_count(), 1)

            os.environ.pop("HYPRLAND_INSTANCE_SIGNATURE", None)
            os.environ["SWAYSOCK"] = "/tmp/sway.sock"
            self.assertEqual(self.mod.detect_compositor_window_count(), 2)

            os.environ.pop("SWAYSOCK", None)
            os.environ["NIRI_SOCKET"] = "/tmp/niri.sock"
            self.assertEqual(self.mod.detect_compositor_window_count(), 1)
        finally:
            os.environ.clear()
            os.environ.update(old_env)

    def test_cli_once_reads_config_json_and_pauses(self) -> None:
        reims_ctl, state_file, _log = create_mock_reims_ctl(self.tmp, initial_state="running")
        # Record old last-activity so --once triggers pause immediately.
        (self.state_dir / "last-activity").write_text(f"{time.time() - 3600:.1f}\n", encoding="utf-8")
        cfg = self.tmp / "config.json"
        cfg.write_text(
            json.dumps(
                {
                    "vm_name": "macos",
                    "idle_pause_minutes": 15,
                    "state_dir": str(self.state_dir),
                    "test_lock_path": str(self.lock_file),
                    "reims_ctl": str(reims_ctl),
                }
            ),
            encoding="utf-8",
        )
        res = subprocess.run(
            [
                str(IDLE_DAEMON_BIN),
                "--config",
                str(cfg),
                "--no-logind",
                "--once",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), "paused")
        self.assertEqual(state_file.read_text(encoding="utf-8").strip(), "paused")


class TestHandoffBidirectionalSecurity(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory(prefix="corona-handoff-test-")
        self.tmp = Path(self.tmp_obj.name)
        self.host_root = self.tmp / "share"
        self.outside = self.tmp / "outside"
        self.sibling = self.tmp / "share2"
        self.guest_root = "/Volumes/Shared"

        (self.host_root / "sub dir").mkdir(parents=True)
        self.outside.mkdir(parents=True)
        self.sibling.mkdir(parents=True)

        self.doc = self.host_root / "sub dir" / "plan v1.pdf"
        self.doc.write_text("pdf", encoding="utf-8")
        self.secret = self.outside / "secret.key"
        self.secret.write_text("top-secret", encoding="utf-8")
        self.sibling_file = self.sibling / "leak.txt"
        self.sibling_file.write_text("leak", encoding="utf-8")

        self.internal_link = self.host_root / "alias.pdf"
        self.internal_link.symlink_to(self.doc)
        self.escape_link = self.host_root / "escape.key"
        self.escape_link.symlink_to(self.secret)
        self.hop_link = self.host_root / "hop.key"
        self.hop_link.symlink_to(self.escape_link)
        self.dangling_escape = self.host_root / "dangling.key"
        self.dangling_escape.symlink_to("/etc/corona-nonexistent-file")

        self.open_log = self.tmp / "open.log"
        self.mock_opener = make_executable(
            self.tmp / "mock-open",
            f"#!/bin/bash\nprintf '%s\\n' \"$1\" >> {self.open_log}\n",
        )

        self.config_path = self.tmp / "config.json"
        self.config_path.write_text(
            json.dumps(
                {
                    "virtiofs": {
                        "host_root": str(self.host_root),
                        "guest_root": self.guest_root,
                    }
                }
            ),
            encoding="utf-8",
        )

    def tearDown(self) -> None:
        self.tmp_obj.cleanup()

    def _run_handoff(
        self,
        args: list[str],
        *,
        config: Path | None = None,
    ) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.tmp),
            "CORONA_XDG_OPEN": str(self.mock_opener),
            "CORONA_CONFIG": str(config or self.config_path),
        }
        return subprocess.run(
            [str(HANDOFF_BIN), *args],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
            env=env,
        )

    def test_bidirectional_roundtrip_via_config_json(self) -> None:
        # Host -> Guest
        r1 = self._run_handoff(["--host-to-guest", str(self.doc)])
        self.assertEqual(r1.returncode, 0, r1.stderr)
        guest_path = r1.stdout.strip()
        self.assertEqual(guest_path, "/Volumes/Shared/sub dir/plan v1.pdf")

        # Guest -> Host
        r2 = self._run_handoff(["--guest-to-host", guest_path])
        self.assertEqual(r2.returncode, 0, r2.stderr)
        self.assertEqual(r2.stdout.strip(), os.path.realpath(self.doc))

        # Root directory itself translates cleanly both ways
        r3 = self._run_handoff(["--host-to-guest", str(self.host_root)])
        self.assertEqual(r3.returncode, 0, r3.stderr)
        self.assertEqual(r3.stdout.strip(), "/Volumes/Shared")

        # Contained internal symlink resolves canonically
        r4 = self._run_handoff(["--host-to-guest", str(self.internal_link)])
        self.assertEqual(r4.returncode, 0, r4.stderr)
        self.assertEqual(r4.stdout.strip(), "/Volumes/Shared/sub dir/plan v1.pdf")

    def test_flat_config_keys_supported(self) -> None:
        flat_cfg = self.tmp / "flat-config.json"
        flat_cfg.write_text(
            json.dumps({"host_root": str(self.host_root), "guest_root": self.guest_root}),
            encoding="utf-8",
        )
        res = self._run_handoff(["--host-to-guest", str(self.doc)], config=flat_cfg)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), "/Volumes/Shared/sub dir/plan v1.pdf")

    def test_host_to_guest_blocks_traversal_and_symlink_escapes(self) -> None:
        attacks = [
            f"{self.host_root}/../outside/secret.key",
            f"{self.host_root}\\..\\outside\\secret.key",
            str(self.secret),
            str(self.sibling_file),
            str(self.escape_link),
            str(self.hop_link),
            str(self.dangling_escape),
            str(self.host_root / "does-not-exist.txt"),
            f"{self.doc}\n/etc/passwd",
        ]
        for attack in attacks:
            res = self._run_handoff(["--host-to-guest", attack])
            self.assertEqual(res.returncode, 2, f"Expected host->guest rejection for {attack!r}")

    def test_guest_to_host_blocks_traversal_and_symlink_escapes(self) -> None:
        attacks = [
            "/Volumes/Shared/../../etc/passwd",
            "/Volumes/Shared/sub dir/../../outside/secret.key",
            "/Volumes/Shared2/leak.txt",
            "/Volumes/Shared/escape.key",
            "/Volumes/Shared/hop.key",
            "/Volumes/Shared/dangling.key",
            "relative/path.txt",
            "/Volumes/Shared/sub dir/plan v1.pdf\x07",
        ]
        for attack in attacks:
            self.open_log.write_text("", encoding="utf-8")
            res = self._run_handoff(["--file", attack])
            self.assertEqual(res.returncode, 2, f"Expected guest->host rejection for {attack!r}")
            self.assertEqual(self.open_log.read_text(encoding="utf-8"), "")

    def test_strict_url_allowlist_and_forbidden_config_override(self) -> None:
        for good in (
            "https://aurora-silicon.org/docs?a=1&b=2#sec",
            "http://127.0.0.1:8080/health",
            "mailto:dev@example.org?subject=Test",
        ):
            self.open_log.write_text("", encoding="utf-8")
            res = self._run_handoff(["--url", good])
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(self.open_log.read_text(encoding="utf-8").strip(), good)

        for bad in (
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<h1>pwn</h1>",
            "https://example.com/a;rm -rf /",
            "https://example.com/$(id)",
            "https://example.com/ok\nfile:///etc/passwd",
        ):
            self.open_log.write_text("", encoding="utf-8")
            res = self._run_handoff(["--url", bad])
            self.assertEqual(res.returncode, 2, f"Expected URL rejection for {bad!r}")
            self.assertEqual(self.open_log.read_text(encoding="utf-8"), "")

        # Config cannot weaken allowlist with permanently forbidden schemes.
        bad_cfg = self.tmp / "bad-schemes.json"
        bad_cfg.write_text(
            json.dumps({"allowed_schemes": ["https", "file"]}),
            encoding="utf-8",
        )
        res = self._run_handoff(["--url", "file:///etc/passwd"], config=bad_cfg)
        self.assertEqual(res.returncode, 2)

    def test_gui_unified_config_keys_shared_folder_and_handoff_toggle(self) -> None:
        gui_cfg = self.tmp / "gui-config.json"
        gui_cfg.write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "idle_pause_minutes": 15,
                    "virtiofs_home": True,
                    "shared_folder_path": str(self.host_root),
                    "linux_handoff": True,
                }
            ),
            encoding="utf-8",
        )
        r_h2g = self._run_handoff(["--host-to-guest", str(self.doc)], config=gui_cfg)
        self.assertEqual(r_h2g.returncode, 0, r_h2g.stderr)
        self.assertEqual(r_h2g.stdout.strip(), "/Volumes/CoronaHost/sub dir/plan v1.pdf")

        r_g2h = self._run_handoff(
            ["--guest-to-host", "/Volumes/CoronaHost/sub dir/plan v1.pdf"],
            config=gui_cfg,
        )
        self.assertEqual(r_g2h.returncode, 0, r_g2h.stderr)
        self.assertEqual(r_g2h.stdout.strip(), str(self.doc.resolve()))

        # Setting linux_handoff=false blocks macOS -> Linux URL and file handoff cleanly.
        disabled_cfg = self.tmp / "gui-disabled.json"
        disabled_cfg.write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "virtiofs_home": False,
                    "shared_folder_path": str(self.host_root),
                    "linux_handoff": False,
                }
            ),
            encoding="utf-8",
        )
        self.open_log.write_text("", encoding="utf-8")
        r_url_off = self._run_handoff(["--url", "https://aurora-silicon.org/docs"], config=disabled_cfg)
        self.assertEqual(r_url_off.returncode, 2)
        self.assertEqual(self.open_log.read_text(encoding="utf-8"), "")
        # virtiofs_home=false prevents shared_folder_path from exposing host directories.
        r_share_off = self._run_handoff(["--host-to-guest", str(self.doc)], config=disabled_cfg)
        self.assertEqual(r_share_off.returncode, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
