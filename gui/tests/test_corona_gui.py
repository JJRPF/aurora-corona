# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Unit tests for Corona GUI config, CLI argv generation, catalog, probes, and mock backend."""

from __future__ import annotations

import json
import os
import socket
import sys
import tempfile
import unittest
from collections import namedtuple
from pathlib import Path

GUI_DIR = Path(__file__).resolve().parents[1]
if str(GUI_DIR) not in sys.path:
    sys.path.insert(0, str(GUI_DIR))

from corona_gui.backend import (  # noqa: E402
    AppEntry,
    MockCoronaBackend,
    VMStatus,
    build_desktop_argv,
    build_open_argv,
    build_status_argv,
    build_stop_argv,
    build_sync_launchers_argv,
    load_app_catalog,
    parse_app_catalog_data,
)
from corona_gui.config import (  # noqa: E402
    SCHEMA_VERSION,
    CoronaConfig,
    load_config,
    save_config,
    validate_ipsw_path,
)
from corona_gui.diagnostics import (  # noqa: E402
    collect_safe_diagnostics,
    detect_compositor,
    format_diagnostics_report,
    probe_system_checks,
    sanitize_text,
)

DiskUsage = namedtuple("DiskUsage", ["total", "used", "free"])


class TestConfig(unittest.TestCase):
    def test_defaults_and_schema_version(self) -> None:
        cfg = CoronaConfig()
        self.assertEqual(cfg.schema_version, SCHEMA_VERSION)
        self.assertEqual(cfg.maxpx, "auto")
        self.assertEqual(cfg.scale, "auto")
        self.assertFalse(cfg.hud_enabled)
        self.assertEqual(cfg.ram_gb, 8)
        self.assertEqual(cfg.idle_stop_minutes, 20)
        self.assertFalse(cfg.virtiofs_home)
        self.assertTrue(cfg.clipboard_sync)
        self.assertTrue(cfg.linux_handoff)
        self.assertTrue(cfg.auto_sync_launchers)
        self.assertEqual(cfg.ipsw_path, "")
        self.assertFalse(cfg.setup_completed)

    def test_atomic_save_and_reload(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / "corona" / "config.json"
            original = CoronaConfig(
                maxpx="2560",
                scale="2",
                hud_enabled=True,
                ram_gb=12,
                idle_stop_minutes=30,
                virtiofs_home=True,
                clipboard_sync=False,
                linux_handoff=True,
                auto_sync_launchers=False,
                ipsw_path="/tmp/sample.ipsw",
                setup_completed=True,
            )
            saved_path = save_config(original, cfg_path)
            self.assertEqual(saved_path, cfg_path)
            self.assertTrue(cfg_path.is_file())
            # No stray temp files left behind
            self.assertEqual(list(cfg_path.parent.iterdir()), [cfg_path])

            loaded = load_config(cfg_path)
            self.assertEqual(loaded, original)

    def test_corrupt_or_out_of_range_values_fallback_safely(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            corrupt = Path(tmp) / "corrupt.json"
            corrupt.write_text("{not valid json", encoding="utf-8")
            self.assertEqual(load_config(corrupt), CoronaConfig())

            clamped = Path(tmp) / "clamped.json"
            clamped.write_text(
                json.dumps(
                    {
                        "maxpx": "native",
                        "scale": "99",
                        "ram_gb": 64,
                        "idle_stop_minutes": 22,
                        "clipboard_sync": "false",
                        "hud_enabled": "yes",
                    }
                ),
                encoding="utf-8",
            )
            loaded = load_config(clamped)
            self.assertEqual(loaded.maxpx, "0")
            self.assertEqual(loaded.scale, "auto")
            self.assertEqual(loaded.ram_gb, 16)
            self.assertEqual(loaded.idle_stop_minutes, 20)
            self.assertFalse(loaded.clipboard_sync)
            self.assertTrue(loaded.hud_enabled)

    def test_display_preset_badge(self) -> None:
        self.assertIn("Auto", CoronaConfig().display_preset_badge())
        cfg = CoronaConfig(maxpx="0", scale="2", hud_enabled=True)
        badge = cfg.display_preset_badge()
        self.assertIn("Native", badge)
        self.assertIn("2× HiDPI", badge)
        self.assertIn("HUD", badge)

    def test_validate_ipsw_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bad_ext = Path(tmp) / "macos.dmg"
            bad_ext.write_bytes(b"data")
            ok, _ = validate_ipsw_path(str(bad_ext))
            self.assertFalse(ok)

            empty = Path(tmp) / "empty.ipsw"
            empty.write_bytes(b"")
            ok, _ = validate_ipsw_path(str(empty))
            self.assertFalse(ok)

            good = Path(tmp) / "restore.ipsw"
            good.write_bytes(b"PK\x03\x04dummy")
            ok, msg = validate_ipsw_path(str(good))
            self.assertTrue(ok)
            self.assertIn("restore.ipsw", msg)


class TestCLIArgvGeneration(unittest.TestCase):
    def test_open_argv_defaults(self) -> None:
        cfg = CoronaConfig()
        argv = build_open_argv("Safari", cfg, corona_bin="/opt/corona")
        self.assertEqual(
            argv,
            ["/opt/corona", "open", "Safari", "maxpx=auto", "--clipboard"],
        )

    def test_open_argv_explicit_display_and_hud(self) -> None:
        cfg = CoronaConfig(maxpx="2560", scale="2", hud_enabled=True, clipboard_sync=False)
        argv = build_open_argv(
            "System Settings",
            cfg,
            corona_bin="corona",
            file_path="/tmp/doc.pdf",
            nocopy="fast",
        )
        self.assertEqual(
            argv,
            [
                "corona",
                "open",
                "System Settings",
                "maxpx=2560",
                "scale=2",
                "--stats",
                "--file",
                "/tmp/doc.pdf",
                "nocopy=fast",
            ],
        )

    def test_desktop_argv(self) -> None:
        cfg = CoronaConfig(maxpx="0", scale="1", hud_enabled=True)
        argv = build_desktop_argv(cfg, corona_bin="corona", fullscreen=True, nocopy="fast")
        self.assertEqual(
            argv,
            [
                "corona",
                "desktop",
                "--fullscreen",
                "maxpx=0",
                "scale=1",
                "--stats",
                "nocopy=fast",
            ],
        )

    def test_status_stop_and_sync_argv(self) -> None:
        self.assertEqual(build_status_argv(corona_bin="/bin/corona"), ["/bin/corona", "status", "--json"])
        self.assertEqual(build_stop_argv(corona_bin="/bin/corona"), ["/bin/corona", "stop"])
        self.assertEqual(
            build_sync_launchers_argv("/tmp/apps.json", corona_bin="/bin/corona", sync_bin="/bin/sync"),
            ["/bin/sync", "--corona-bin", "/bin/corona", "/tmp/apps.json"],
        )


class TestAppCatalog(unittest.TestCase):
    def test_parse_dict_and_list_catalog_formats(self) -> None:
        data = {
            "apps": [
                {
                    "name": "Safari",
                    "bundle_id": "com.apple.Safari",
                    "categories": ["Network", "WebBrowser"],
                },
                {
                    "name": "My App",
                    "app_arg": "My Custom App",
                    "categories": "Development;Utility;",
                },
                {"name": "Safari"},  # duplicate ignored
                {"name": ""},  # invalid ignored
            ]
        }
        apps = parse_app_catalog_data(data)
        self.assertEqual(len(apps), 2)
        self.assertEqual(apps[0].name, "Safari")
        self.assertEqual(apps[0].app_arg, "Safari")
        self.assertEqual(apps[1].app_arg, "My Custom App")
        self.assertEqual(apps[1].categories, ("Development", "Utility"))

    def test_load_catalog_from_file_and_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            missing = Path(tmp) / "missing.json"
            fallback_apps, is_fb = load_app_catalog(missing)
            self.assertTrue(is_fb)
            self.assertGreaterEqual(len(fallback_apps), 5)

            valid = Path(tmp) / "apps.json"
            valid.write_text(
                json.dumps([{"name": "Preview", "bundle_id": "com.apple.Preview"}]),
                encoding="utf-8",
            )
            loaded, is_fb = load_app_catalog(valid)
            self.assertFalse(is_fb)
            self.assertEqual(len(loaded), 1)
            self.assertEqual(loaded[0].name, "Preview")


class TestProbesAndPrivacyDiagnostics(unittest.TestCase):
    def test_detect_compositor(self) -> None:
        name, wl = detect_compositor({"HYPRLAND_INSTANCE_SIGNATURE": "secret-sig", "WAYLAND_DISPLAY": "wayland-1"})
        self.assertEqual(name, "Hyprland")
        self.assertTrue(wl)
        name, wl = detect_compositor({"XDG_CURRENT_DESKTOP": "KDE", "WAYLAND_DISPLAY": "wayland-0"})
        self.assertEqual(name, "KDE Plasma")
        self.assertTrue(wl)
        name, wl = detect_compositor({"DISPLAY": ":0"})
        self.assertFalse(wl)

    def test_prerequisite_probes_resilient(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake_kvm = Path(tmp) / "kvm"
            fake_kvm.write_text("", encoding="utf-8")
            checks = probe_system_checks(
                env={"WAYLAND_DISPLAY": "wayland-1", "XDG_CURRENT_DESKTOP": "GNOME"},
                kvm_path=fake_kvm,
                kvm_access_fn=lambda _p: True,
                reims_probe=lambda: None,
                disk_usage_fn=lambda _p: DiskUsage(500 * 1024**3, 100 * 1024**3, 120 * 1024**3),
                disk_target=Path(tmp),
                mem_probe=lambda: (32.0, 20.0),
            )
            by_key = {c.key: c for c in checks}
            self.assertEqual(by_key["kvm"].status, "ok")
            self.assertEqual(by_key["wayland"].status, "ok")
            self.assertEqual(by_key["reims"].status, "warn")
            self.assertEqual(by_key["disk"].status, "ok")
            self.assertEqual(by_key["memory"].status, "ok")

            # Missing KVM and low disk space
            checks_bad = probe_system_checks(
                env={},
                kvm_path=Path(tmp) / "no-kvm",
                reims_probe=lambda: None,
                disk_usage_fn=lambda _p: DiskUsage(100 * 1024**3, 90 * 1024**3, 10 * 1024**3),
                disk_target=Path(tmp),
                mem_probe=lambda: (16.0, 6.0),
            )
            bad_map = {c.key: c for c in checks_bad}
            self.assertEqual(bad_map["kvm"].status, "fail")
            self.assertEqual(bad_map["disk"].status, "fail")
            self.assertEqual(bad_map["wayland"].status, "warn")

    def test_diagnostics_never_leaks_identifiers_or_secrets(self) -> None:
        host = socket.gethostname()
        with tempfile.TemporaryDirectory() as tmp:
            cache_dir = Path(tmp)
            secret_log = (
                f"host={host} serial=C02TEST12345 ECID: 0x0011223344556677 "
                "uuid=123e4567-e89b-12d3-a456-426614174000 "
                "Authorization: Bearer super_secret_token_999999 "
                "token=ghp_abcdefghijklmnopqrstuvwxyz123456 "
                "path=/home/alice/private /Users/bob/Desktop\n"
            )
            (cache_dir / "open.log").write_text(secret_log, encoding="utf-8")

            diag = collect_safe_diagnostics(
                config=CoronaConfig(),
                vm_state="stopped",
                cache_dir=cache_dir,
                env={"WAYLAND_DISPLAY": "wayland-1", "XDG_CURRENT_DESKTOP": "Hyprland"},
            )
            report = format_diagnostics_report(diag)
            for forbidden in (
                "C02TEST12345",
                "0x0011223344556677",
                "123e4567-e89b-12d3-a456-426614174000",
                "super_secret_token_999999",
                "ghp_abcdefghijklmnopqrstuvwxyz123456",
                "/home/alice",
                "/Users/bob",
            ):
                self.assertNotIn(forbidden, report)
            if len(host) >= 3 and host.lower() != "localhost":
                self.assertNotIn(host, report)


class TestMockBackend(unittest.TestCase):
    def test_state_transitions_and_no_disk_writes(self) -> None:
        scheduled: list = []

        def fake_scheduler(_ms: int, fn) -> int:
            scheduled.append(fn)
            return len(scheduled)

        backend = MockCoronaBackend(
            scheduler=fake_scheduler,
            initial_state="stopped",
            transition_ms=100,
        )
        seen_states: list[str] = []
        backend.add_status_listener(lambda st: seen_states.append(st.vm_state))

        results: list[str] = []
        backend.start_vm(on_done=lambda r: results.append(r.message))
        self.assertEqual(backend.status.vm_state, "starting")
        self.assertEqual(len(scheduled), 1)
        scheduled.pop(0)()
        self.assertEqual(backend.status.vm_state, "running")
        self.assertEqual(seen_states, ["starting", "running"])
        self.assertTrue(results)

        backend.pause_vm()
        self.assertEqual(backend.status.vm_state, "paused")

        app = AppEntry(name="Safari", app_arg="Safari")
        backend.launch_app(app)
        self.assertEqual(backend.status.vm_state, "starting")
        scheduled.pop(0)()
        self.assertEqual(backend.status.vm_state, "running")
        self.assertEqual(backend.status.app, "Safari")

        backend.stop_vm()
        self.assertEqual(backend.status.vm_state, "stopped")

        # Config save stays in memory only
        updated = CoronaConfig(maxpx="3840", ram_gb=12)
        backend.save_config(updated)
        self.assertEqual(backend.config.maxpx, "3840")
        self.assertEqual(backend.config.ram_gb, 12)
        self.assertEqual(backend.config_path, Path("/dev/null"))

    def test_vm_status_json_parsing(self) -> None:
        st = VMStatus.from_json_dict(
            {
                "vm_state": "running",
                "vm": "macos-nocopy",
                "mode": "app",
                "app": "Notes",
                "speed": "fast",
                "fullscreen": False,
                "tunnel": "up",
            }
        )
        self.assertEqual(st.vm_state, "running")
        self.assertEqual(st.mode, "app")
        self.assertEqual(st.app, "Notes")
        self.assertEqual(st.speed, "fast")


if __name__ == "__main__":
    unittest.main()
