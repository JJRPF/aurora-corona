# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Unit tests for Corona GUI config, theme, icons, shortcuts, CLI argv, probes, and mock backend."""

from __future__ import annotations

import json
import os
import plistlib
import socket
import struct
import sys
import tempfile
import threading
import unittest
import zlib
from collections import namedtuple
from pathlib import Path

GUI_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = GUI_DIR.parent
if str(GUI_DIR) not in sys.path:
    sys.path.insert(0, str(GUI_DIR))

from corona_gui.backend import (  # noqa: E402
    DEMO_APPS,
    FALLBACK_APPS,
    ActionResult,
    AppEntry,
    CommandOutput,
    CoronaBackend,
    MockCoronaBackend,
    VMStatus,
    app_shortcut_key,
    build_desktop_argv,
    build_handoff_argv,
    build_launch_env,
    build_open_argv,
    build_reims_pause_argv,
    build_reims_resume_argv,
    build_scan_vm_argv,
    build_status_argv,
    build_stop_argv,
    build_sync_launchers_argv,
    filter_apps,
    filter_catalog_for_shortcuts,
    is_stock_macos_app,
    load_app_catalog,
    parse_app_catalog_data,
    resolve_selected_shortcut_keys,
    resolve_wake_launch_bin,
    smart_default_shortcut_keys,
)
from corona_gui.config import (  # noqa: E402
    DEFAULT_GUEST_SHARED_ROOT,
    DEFAULT_SHARED_FOLDER,
    SCHEMA_VERSION,
    VALID_DISPLAY_QUALITY,
    VALID_IDLE_PAUSE_MINUTES,
    CoronaConfig,
    format_display_path,
    infer_display_quality,
    load_config,
    save_config,
    should_show_header_setup_button,
    validate_ipsw_path,
)
from corona_gui.diagnostics import (  # noqa: E402
    collect_safe_diagnostics,
    detect_compositor,
    format_diagnostics_report,
    probe_system_checks,
)
from corona_gui.icons import (  # noqa: E402
    PNG_SIGNATURE,
    app_icon_slug,
    extract_png_from_icns,
    resolve_app_icon,
)
from corona_gui.theme import (  # noqa: E402
    detect_system_prefers_dark,
    resolve_adw_color_scheme_name,
)

DiskUsage = namedtuple("DiskUsage", ["total", "used", "free"])


def _make_fake_png(width: int, height: int) -> bytes:
    """Construct minimal valid PNG signature + IHDR bytes for unit tests."""
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    ihdr_chunk = struct.pack(">I4s", 13, b"IHDR") + ihdr + b"\x00\x00\x00\x00"
    iend_chunk = struct.pack(">I4s", 0, b"IEND") + b"\x00\x00\x00\x00"
    return PNG_SIGNATURE + ihdr_chunk + iend_chunk


def _make_fake_icns(chunks: list[tuple[bytes, bytes]]) -> bytes:
    body = b"".join(chunk_type + struct.pack(">I", len(payload) + 8) + payload for chunk_type, payload in chunks)
    return b"icns" + struct.pack(">I", len(body) + 8) + body


class TestConfig(unittest.TestCase):
    def test_defaults_and_schema_version(self) -> None:
        cfg = CoronaConfig()
        self.assertEqual(cfg.schema_version, SCHEMA_VERSION)
        self.assertEqual(cfg.theme, "system")
        self.assertEqual(cfg.maxpx, "auto")
        self.assertEqual(cfg.scale, "auto")
        self.assertFalse(cfg.hud_enabled)
        self.assertEqual(cfg.ram_gb, 8)
        self.assertEqual(cfg.idle_stop_minutes, 20)
        self.assertFalse(cfg.virtiofs_home)
        self.assertTrue(cfg.clipboard_sync)
        self.assertTrue(cfg.linux_handoff)
        self.assertTrue(cfg.auto_sync_launchers)
        self.assertIsNone(cfg.shortcut_apps)
        self.assertFalse(cfg.shortcut_apps_configured)
        self.assertEqual(cfg.ipsw_path, "")
        self.assertFalse(cfg.setup_completed)

    def test_atomic_save_and_reload(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / "corona" / "config.json"
            original = CoronaConfig(
                theme="dark",
                maxpx="2560",
                scale="2",
                hud_enabled=True,
                ram_gb=12,
                idle_stop_minutes=30,
                virtiofs_home=True,
                clipboard_sync=False,
                linux_handoff=True,
                auto_sync_launchers=False,
                shortcut_apps=["com.apple.Safari", "com.apple.iWork.Pages"],
                shortcut_apps_configured=True,
                ipsw_path="/tmp/sample.ipsw",
                setup_completed=True,
            )
            saved_path = save_config(original, cfg_path)
            self.assertEqual(saved_path, cfg_path)
            self.assertTrue(cfg_path.is_file())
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
                        "theme": "AUTO",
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
            self.assertEqual(loaded.theme, "system")
            self.assertEqual(loaded.maxpx, "0")
            self.assertEqual(loaded.scale, "auto")
            self.assertEqual(loaded.ram_gb, 16)
            self.assertEqual(loaded.idle_stop_minutes, 20)
            self.assertFalse(loaded.clipboard_sync)
            self.assertTrue(loaded.hud_enabled)

    def test_setup_wizard_header_visibility(self) -> None:
        self.assertTrue(should_show_header_setup_button(CoronaConfig(setup_completed=False)))
        self.assertFalse(should_show_header_setup_button(CoronaConfig(setup_completed=True)))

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


class TestThemeResolution(unittest.TestCase):
    def test_explicit_light_dark_and_system_schemes(self) -> None:
        self.assertEqual(
            resolve_adw_color_scheme_name("light", system_supports_color_schemes=True),
            "FORCE_LIGHT",
        )
        self.assertEqual(
            resolve_adw_color_scheme_name("dark", system_supports_color_schemes=False),
            "FORCE_DARK",
        )
        self.assertEqual(
            resolve_adw_color_scheme_name(
                "system", system_supports_color_schemes=True, fallback_prefers_dark=True
            ),
            "DEFAULT",
        )
        self.assertEqual(
            resolve_adw_color_scheme_name(
                "system", system_supports_color_schemes=False, fallback_prefers_dark=True
            ),
            "PREFER_DARK",
        )
        self.assertEqual(
            resolve_adw_color_scheme_name(
                "system", system_supports_color_schemes=False, fallback_prefers_dark=False
            ),
            "PREFER_LIGHT",
        )

    def test_system_dark_fallback_detection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            # GTK_THEME dark/light
            self.assertTrue(
                detect_system_prefers_dark(
                    env={"GTK_THEME": "Adwaita:dark"}, home=home, gsettings_fn=lambda: None
                )
            )
            self.assertFalse(
                detect_system_prefers_dark(
                    env={"GTK_THEME": "Adwaita:light"}, home=home, gsettings_fn=lambda: None
                )
            )
            # Omarchy theme directory without light.mode => dark
            omarchy_dir = home / ".config" / "omarchy" / "current" / "theme"
            omarchy_dir.mkdir(parents=True)
            self.assertTrue(
                detect_system_prefers_dark(env={}, home=home, gsettings_fn=lambda: None)
            )
            # With light.mode => light
            (omarchy_dir / "light.mode").write_text("", encoding="utf-8")
            self.assertFalse(
                detect_system_prefers_dark(env={}, home=home, gsettings_fn=lambda: None)
            )
            # gsettings fallback when no Omarchy dir
            self.assertTrue(
                detect_system_prefers_dark(
                    env={},
                    home=Path(tmp) / "other",
                    gsettings_fn=lambda: "prefer-dark",
                )
            )


class TestIcons(unittest.TestCase):
    def test_extract_highest_resolution_png_from_icns(self) -> None:
        png_128 = _make_fake_png(128, 128)
        png_512 = _make_fake_png(512, 512)
        icns_data = _make_fake_icns([(b"ic07", png_128), (b"ic09", png_512)])
        extracted = extract_png_from_icns(icns_data)
        self.assertIsNotNone(extracted)
        assert extracted is not None
        raw, w, h = extracted
        self.assertEqual((w, h), (512, 512))
        self.assertEqual(raw, png_512)

    def test_resolve_png_icns_hicolor_theme_and_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # 1. Explicit PNG
            png_path = root / "safari.png"
            png_path.write_bytes(_make_fake_png(256, 256))
            app_png = AppEntry(name="Safari", app_arg="Safari", icon_png=str(png_path))
            res = resolve_app_icon(app_png, xdg_data_home=root)
            self.assertEqual(res.kind, "file")
            self.assertEqual(res.path, png_path)

            # 2. Explicit ICNS
            icns_path = root / "pages.icns"
            icns_path.write_bytes(_make_fake_icns([(b"ic08", _make_fake_png(256, 256))]))
            app_icns = AppEntry(name="Pages", app_arg="Pages", icon_icns=str(icns_path))
            res_icns = resolve_app_icon(app_icns, xdg_data_home=root)
            self.assertEqual(res_icns.kind, "bytes")
            self.assertIsNotNone(res_icns.png_bytes)

            # 3. Hicolor icon installed by corona-sync-apps
            hicolor_file = root / "icons" / "hicolor" / "256x256" / "apps" / "corona-keynote.png"
            hicolor_file.parent.mkdir(parents=True)
            hicolor_file.write_bytes(_make_fake_png(256, 256))
            app_hi = AppEntry(name="Keynote", app_arg="Keynote", bundle_id="com.apple.iWork.Keynote")
            res_hi = resolve_app_icon(app_hi, xdg_data_home=root)
            self.assertEqual(res_hi.kind, "file")
            self.assertEqual(res_hi.path, hicolor_file)

            # 4. IconTheme lookup
            app_theme = AppEntry(name="Numbers", app_arg="Numbers", bundle_id="com.apple.iWork.Numbers")
            res_theme = resolve_app_icon(
                app_theme,
                xdg_data_home=root,
                theme_has_icon=lambda n: n == f"corona-{app_icon_slug('Numbers')}",
            )
            self.assertEqual(res_theme.kind, "theme")
            self.assertEqual(res_theme.icon_name, "corona-numbers")

            # 5. Symbolic fallback when no icon exists
            app_fb = AppEntry(
                name="Notes",
                app_arg="Notes",
                symbolic_icon="document-edit-symbolic",
            )
            res_fb = resolve_app_icon(app_fb, xdg_data_home=root, theme_has_icon=lambda _n: False)
            self.assertEqual(res_fb.kind, "symbolic")
            self.assertEqual(res_fb.icon_name, "document-edit-symbolic")


class TestShortcutsSelection(unittest.TestCase):
    def test_smart_defaults_exclude_stock_and_keep_productivity_apps(self) -> None:
        apps = list(DEMO_APPS)
        defaults = smart_default_shortcut_keys(apps)
        # Built-in stock apps are excluded by default
        for stock_name in ("Safari", "Mail", "Preview", "TextEdit", "Notes", "Finder", "Terminal"):
            app = next(a for a in apps if a.name == stock_name)
            self.assertTrue(is_stock_macos_app(app))
            self.assertNotIn(app_shortcut_key(app), defaults)
        # Productivity & third-party apps are included by default
        for prod_name in ("Pages", "Keynote", "Numbers", "Pixelmator Pro"):
            app = next(a for a in apps if a.name == prod_name)
            self.assertFalse(is_stock_macos_app(app))
            self.assertIn(app_shortcut_key(app), defaults)

    def test_select_all_select_none_and_custom_including_stock(self) -> None:
        apps = list(DEMO_APPS)
        # Select None
        cfg_none = CoronaConfig(shortcut_apps=[], shortcut_apps_configured=True)
        sel_none = resolve_selected_shortcut_keys(apps, cfg_none)
        self.assertEqual(sel_none, set())
        self.assertEqual(filter_catalog_for_shortcuts(apps, sel_none), {"apps": []})

        # Select All
        all_keys = [app_shortcut_key(a) for a in apps]
        cfg_all = CoronaConfig(shortcut_apps=all_keys, shortcut_apps_configured=True)
        sel_all = resolve_selected_shortcut_keys(apps, cfg_all)
        self.assertEqual(len(sel_all), len(apps))

        # Explicitly include Safari + Pixelmator Pro
        cfg_custom = CoronaConfig(
            shortcut_apps=["com.apple.Safari", "com.pixelmatorteam.pixelmator.x"],
            shortcut_apps_configured=True,
        )
        sel_custom = resolve_selected_shortcut_keys(apps, cfg_custom)
        filtered = filter_catalog_for_shortcuts(apps, sel_custom)
        self.assertEqual(
            {entry["name"] for entry in filtered["apps"]},
            {"Safari", "Pixelmator Pro"},
        )

    def test_mock_backend_syncs_filtered_catalog_only(self) -> None:
        backend = MockCoronaBackend()
        backend.save_config(
            CoronaConfig(
                shortcut_apps=["com.apple.Safari", "com.apple.iWork.Keynote"],
                shortcut_apps_configured=True,
            )
        )
        messages: list[str] = []
        backend.sync_launchers(on_done=lambda r: messages.append(r.message))
        self.assertIsNotNone(backend.last_synced_catalog)
        assert backend.last_synced_catalog is not None
        names = {a["name"] for a in backend.last_synced_catalog["apps"]}
        self.assertEqual(names, {"Safari", "Keynote"})
        self.assertTrue(any("2 of" in m for m in messages))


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
            build_sync_launchers_argv("-", corona_bin="/bin/corona", sync_bin="/bin/sync"),
            ["/bin/sync", "--corona-bin", "/bin/corona", "-"],
        )
        self.assertEqual(
            build_sync_launchers_argv("-", corona_bin="/bin/corona", sync_bin=None),
            ["/bin/corona", "sync-apps", "--corona-bin", "/bin/corona", "-"],
        )
        self.assertEqual(
            build_scan_vm_argv(
                corona_bin="/bin/corona",
                sync_bin="/bin/sync",
                catalog_out="/tmp/apps.json",
            ),
            [
                "/bin/sync",
                "--scan-vm",
                "--catalog-only",
                "--corona-bin",
                "/bin/corona",
                "--catalog-out",
                "/tmp/apps.json",
            ],
        )
        self.assertEqual(
            build_scan_vm_argv(corona_bin="/bin/corona", sync_bin=None),
            ["/bin/corona", "sync-apps", "--scan-vm", "--catalog-only", "--corona-bin", "/bin/corona"],
        )
        self.assertEqual(
            build_handoff_argv(corona_bin="/bin/corona", url="https://example.com", dry_run=True),
            ["/bin/corona", "handoff", "--url", "https://example.com", "--dry-run"],
        )
        self.assertEqual(
            build_handoff_argv(
                corona_bin="/bin/corona",
                guest_file="/Volumes/Linux/doc.pdf",
                guest_root="/Volumes/Linux",
                host_root="/tmp/share",
            ),
            [
                "/bin/corona",
                "handoff",
                "--file",
                "/Volumes/Linux/doc.pdf",
                "--guest-root",
                "/Volumes/Linux",
                "--host-root",
                "/tmp/share",
            ],
        )


class TestAppCatalog(unittest.TestCase):
    def test_parse_dict_and_list_catalog_formats(self) -> None:
        data = {
            "apps": [
                {
                    "name": "Safari",
                    "bundle_id": "com.apple.Safari",
                    "categories": ["Network", "WebBrowser"],
                    "icon_path": "/tmp/safari.png",
                },
                {
                    "name": "My App",
                    "app_arg": "My Custom App",
                    "categories": "Development;Utility;",
                },
                {"name": "Safari"},
                {"name": ""},
            ]
        }
        apps = parse_app_catalog_data(data)
        self.assertEqual(len(apps), 2)
        self.assertEqual(apps[0].name, "Safari")
        self.assertEqual(apps[0].icon_path, "/tmp/safari.png")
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
                config=CoronaConfig(theme="dark"),
                vm_state="stopped",
                cache_dir=cache_dir,
                env={"WAYLAND_DISPLAY": "wayland-1", "XDG_CURRENT_DESKTOP": "Hyprland"},
            )
            report = format_diagnostics_report(diag)
            self.assertIn("theme=dark", report)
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

        updated = CoronaConfig(theme="dark", maxpx="3840", ram_gb=12)
        backend.save_config(updated)
        self.assertEqual(backend.config.theme, "dark")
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

    def test_mock_backend_refresh_apps_from_vm(self) -> None:
        running = MockCoronaBackend(initial_state="running")
        reloads: list[int] = []
        running.add_apps_listener(lambda: reloads.append(1))
        res_list: list[ActionResult] = []
        running.refresh_apps_from_vm(on_done=res_list.append)
        self.assertEqual(len(reloads), 1)
        self.assertTrue(res_list[0].ok)
        self.assertIn("refresh_apps_from_vm", running.action_log)

        stopped = MockCoronaBackend(initial_state="stopped")
        res_stopped: list[ActionResult] = []
        stopped.refresh_apps_from_vm(on_done=res_stopped.append)
        self.assertFalse(res_stopped[0].ok)


class TestVMCatalogScanAndGUIReload(unittest.TestCase):
    @staticmethod
    def _make_valid_png_bytes(width: int = 128, height: int = 128) -> bytes:
        def chunk(ctype: bytes, data: bytes) -> bytes:
            crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
            return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

        ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
        raw = (b"\x00" + b"\x20\x60\xd0" * width) * height
        return PNG_SIGNATURE + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")

    def _create_fake_macos_bundles(self, root: Path) -> tuple[Path, Path, Path]:
        apps_dir = root / "Applications"
        user_apps_dir = root / "UserApplications"
        sys_apps_dir = root / "SystemApplications"
        cryptex_dir = root / "Cryptexes"
        for d in (apps_dir, user_apps_dir, sys_apps_dir, cryptex_dir):
            d.mkdir(parents=True, exist_ok=True)

        sample_icns = _make_fake_icns([(b"ic08", self._make_valid_png_bytes(256, 256))])

        def write_app(parent: Path, folder: str, info: dict, *, binary: bool = False, icon_name: str | None = None) -> Path:
            bundle = parent / folder
            res_dir = bundle / "Contents" / "Resources"
            res_dir.mkdir(parents=True, exist_ok=True)
            with open(bundle / "Contents" / "Info.plist", "wb") as fh:
                plistlib.dump(info, fh, fmt=plistlib.FMT_BINARY if binary else plistlib.FMT_XML)
            if icon_name:
                (res_dir / icon_name).write_bytes(sample_icns)
            return bundle

        write_app(
            apps_dir,
            "Gemini.app",
            {
                "CFBundleDisplayName": "Gemini",
                "CFBundleIdentifier": "com.google.Gemini",
                "LSApplicationCategoryType": "public.app-category.productivity",
                "CFBundleIconFile": "AppIcon",
            },
            icon_name="AppIcon.icns",
        )
        write_app(
            user_apps_dir,
            "Autodesk Fusion.app",
            {
                "CFBundleDisplayName": "Autodesk Fusion",
                "CFBundleIdentifier": "com.autodesk.fusion360",
                "LSApplicationCategoryType": "public.app-category.graphics-design",
                "CFBundleIconName": "FusionIcon",
            },
            binary=True,
            icon_name="FusionIcon.icns",
        )
        write_app(
            cryptex_dir,
            "Safari.app",
            {
                "CFBundleName": "Safari",
                "CFBundleIdentifier": "com.apple.Safari",
                "CFBundleIconFile": "compass.icns",
            },
            binary=True,
            icon_name="compass.icns",
        )
        os.symlink("../Cryptexes/Safari.app", apps_dir / "Safari.app")
        write_app(
            sys_apps_dir,
            "PlainTool.app",
            {
                "CFBundleName": "PlainTool",
                "CFBundleIdentifier": "com.example.plaintool",
                "CFBundleIconFile": "MissingIcon.icns",
            },
        )
        os.symlink("/nonexistent/Broken.app", apps_dir / "Broken.app")
        write_app(apps_dir, ".Hidden.app", {"CFBundleName": "Hidden", "CFBundleIdentifier": "com.example.hidden"})
        return apps_dir, user_apps_dir, sys_apps_dir

    def _write_mock_tools(
        self,
        tmp: Path,
        *,
        status_json: str,
        scan_roots: str,
        fail_ssh: bool = False,
    ) -> tuple[Path, Path, Path, Path]:
        tmp.mkdir(parents=True, exist_ok=True)
        corona_log = tmp / "corona.log"
        ssh_log = tmp / "ssh.log"
        mock_corona = tmp / "mock-corona"
        mock_corona.write_text(
            "#!/bin/bash\n"
            f'printf "%s\\n" "$*" >> "{corona_log}"\n'
            'if [ "${1:-}" = "status" ] && [ "${2:-}" = "--json" ]; then\n'
            f"  printf '%s\\n' '{status_json}'\n"
            "  exit 0\n"
            "fi\n"
            "exit 1\n",
            encoding="utf-8",
        )
        mock_corona.chmod(0o755)

        mock_guest = tmp / "mock-guest.sh"
        if fail_ssh:
            mock_guest.write_text(
                "#!/bin/bash\n"
                f'printf "port=%s\\n" "${{CORONA_SSH_PORT:-unset}}" >> "{ssh_log}"\n'
                'echo "ssh error password=supersecret uuid=123e4567-e89b-12d3-a456-426614174000" >&2\n'
                "exit 255\n",
                encoding="utf-8",
            )
        else:
            mock_guest.write_text(
                "#!/bin/bash\n"
                f'printf "port=%s\\n" "${{CORONA_SSH_PORT:-unset}}" >> "{ssh_log}"\n'
                'if [ "${1:-}" = "ssh" ]; then\n'
                "  shift\n"
                f'  CORONA_SCAN_ROOTS="{scan_roots}" exec sh -s\n'
                "fi\n"
                "exit 1\n",
                encoding="utf-8",
            )
        mock_guest.chmod(0o755)
        return mock_corona, mock_guest, corona_log, ssh_log

    def test_sync_launchers_scans_running_vm_reloads_gui_and_syncs_new_apps(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            xdg_dir = tmp / "xdg"
            cfg_path = tmp / "config.json"
            catalog_path = xdg_dir / "corona" / "apps.json"
            apps_dir, user_apps_dir, sys_apps_dir = self._create_fake_macos_bundles(tmp / "guest")
            scan_roots = os.pathsep.join((str(apps_dir), str(user_apps_dir), str(sys_apps_dir)))

            status_json = json.dumps(
                {
                    "vm_state": "running",
                    "vm": "macos-nocopy",
                    "mode": "desktop",
                    "app": None,
                    "speed": "fast",
                    "fullscreen": False,
                    "tunnel": "up",
                }
            )
            mock_corona, mock_guest, corona_log, ssh_log = self._write_mock_tools(
                tmp, status_json=status_json, scan_roots=scan_roots
            )

            old_env = {k: os.environ.get(k) for k in ("XDG_DATA_HOME", "CORONA_GUEST_SH", "CORONA_STATUS_BIN")}
            try:
                os.environ["XDG_DATA_HOME"] = str(xdg_dir)
                os.environ["CORONA_GUEST_SH"] = str(mock_guest)
                os.environ["CORONA_STATUS_BIN"] = str(mock_corona)

                backend = CoronaBackend(
                    config_path=cfg_path,
                    catalog_path=catalog_path,
                    corona_bin=str(mock_corona),
                    sync_apps_bin=str(REPO_ROOT / "linux" / "corona-sync-apps"),
                )

                # Initially no apps.json -> starter fallback list.
                initial_apps, is_fb = backend.load_apps()
                self.assertTrue(is_fb)
                self.assertEqual(len(initial_apps), len(FALLBACK_APPS))

                reloaded_names: list[set[str]] = []
                backend.add_apps_listener(
                    lambda: reloaded_names.append({a.name for a in backend.load_apps()[0]})
                )

                done_ev = threading.Event()
                results: list[ActionResult] = []

                def on_done(res: ActionResult) -> None:
                    results.append(res)
                    done_ev.set()

                backend.sync_launchers(on_done=on_done)
                self.assertTrue(done_ev.wait(timeout=15), "sync_launchers timed out")
                self.assertTrue(results[0].ok, results[0].message)
                self.assertIn("Refreshed 4 macOS apps", results[0].message)

                # GUI apps listener fired immediately after scan with newly installed apps.
                self.assertTrue(reloaded_names)
                self.assertEqual(
                    reloaded_names[-1],
                    {"Gemini", "Autodesk Fusion", "Safari", "PlainTool"},
                )

                loaded_apps, is_fb_after = backend.load_apps()
                self.assertFalse(is_fb_after)
                by_name = {a.name: a for a in loaded_apps}
                self.assertIn("Gemini", by_name)
                self.assertIn("Autodesk Fusion", by_name)
                self.assertIn("Safari", by_name)

                # Cached .icns resolves cleanly for GUI rendering; missing icon falls back to symbolic.
                gem_icon = resolve_app_icon(by_name["Gemini"], xdg_data_home=xdg_dir)
                self.assertEqual(gem_icon.kind, "bytes")
                fus_icon = resolve_app_icon(by_name["Autodesk Fusion"], xdg_data_home=xdg_dir)
                self.assertEqual(fus_icon.kind, "bytes")
                plain_icon = resolve_app_icon(by_name["PlainTool"], xdg_data_home=xdg_dir)
                self.assertEqual(plain_icon.kind, "symbolic")

                # Smart defaults synced third-party apps (Gemini, Autodesk Fusion) to .desktop files
                # using corona-wake-launch automatically when present alongside corona-sync-apps.
                gem_desktop = xdg_dir / "applications" / "corona-gemini.desktop"
                fus_desktop = xdg_dir / "applications" / "corona-autodesk-fusion.desktop"
                desk_desktop = xdg_dir / "applications" / "corona-desktop.desktop"
                self.assertTrue(gem_desktop.is_file())
                self.assertTrue(fus_desktop.is_file())
                self.assertTrue(desk_desktop.is_file())
                self.assertFalse((xdg_dir / "applications" / "corona-safari.desktop").is_file())
                wake_path = str(REPO_ROOT / "linux" / "corona-wake-launch")
                self.assertIn(f"Exec={wake_path} --app Gemini %f", gem_desktop.read_text(encoding="utf-8"))
                self.assertIn(f"Exec={wake_path} --desktop", desk_desktop.read_text(encoding="utf-8"))

                # Port 2223 was used for macos-nocopy and no guest path leaked into apps.json.
                self.assertIn("port=2223", ssh_log.read_text(encoding="utf-8"))
                raw_catalog = catalog_path.read_text(encoding="utf-8")
                self.assertNotIn(str(tmp / "guest"), raw_catalog)
                host = socket.gethostname()
                if len(host) >= 3 and host.lower() != "localhost":
                    self.assertNotIn(host, raw_catalog)
                self.assertNotIn("open ", corona_log.read_text(encoding="utf-8"))
            finally:
                for k, v in old_env.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v

    def test_stopped_vm_and_ssh_failure_fallback_gracefully_without_booting(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            xdg_dir = tmp / "xdg"
            cfg_path = tmp / "config.json"
            catalog_path = xdg_dir / "corona" / "apps.json"

            # 1) Stopped VM: never calls SSH, never boots VM, falls back cleanly.
            stopped_status = json.dumps(
                {
                    "vm_state": "stopped",
                    "vm": None,
                    "mode": "none",
                    "app": None,
                    "speed": None,
                    "fullscreen": False,
                    "tunnel": "down",
                }
            )
            mock_corona, mock_guest, corona_log, ssh_log = self._write_mock_tools(
                tmp, status_json=stopped_status, scan_roots=""
            )

            old_env = {k: os.environ.get(k) for k in ("XDG_DATA_HOME", "CORONA_GUEST_SH", "CORONA_STATUS_BIN")}
            try:
                os.environ["XDG_DATA_HOME"] = str(xdg_dir)
                os.environ["CORONA_GUEST_SH"] = str(mock_guest)
                os.environ["CORONA_STATUS_BIN"] = str(mock_corona)

                backend = CoronaBackend(
                    config_path=cfg_path,
                    catalog_path=catalog_path,
                    corona_bin=str(mock_corona),
                    sync_apps_bin=str(REPO_ROOT / "linux" / "corona-sync-apps"),
                )

                ev = threading.Event()
                res_refresh: list[ActionResult] = []
                backend.refresh_apps_from_vm(on_done=lambda r: (res_refresh.append(r), ev.set()))
                self.assertTrue(ev.wait(timeout=10))
                self.assertFalse(res_refresh[0].ok)
                self.assertIn("not running", res_refresh[0].message.lower())
                self.assertFalse(ssh_log.exists() and ssh_log.read_text(encoding="utf-8").strip())

                # sync_launchers still succeeds using fallback catalog without booting a VM.
                ev2 = threading.Event()
                res_sync: list[ActionResult] = []
                backend.sync_launchers(on_done=lambda r: (res_sync.append(r), ev2.set()))
                self.assertTrue(ev2.wait(timeout=10))
                self.assertTrue(res_sync[0].ok, res_sync[0].message)
                self.assertNotIn("open", corona_log.read_text(encoding="utf-8"))
                self.assertNotIn("desktop", corona_log.read_text(encoding="utf-8"))

                # 2) Running VM with SSH failure: sanitizes error and preserves existing apps.json.
                catalog_path.parent.mkdir(parents=True, exist_ok=True)
                catalog_path.write_text(
                    json.dumps({"apps": [{"name": "ExistingApp", "app_arg": "ExistingApp", "bundle_id": "com.example.existing"}]}),
                    encoding="utf-8",
                )
                running_status = json.dumps(
                    {"vm_state": "running", "vm": "macos", "mode": "desktop", "app": None, "speed": "copy", "fullscreen": False, "tunnel": "up"}
                )
                mock_corona2, mock_guest2, _cl2, _sl2 = self._write_mock_tools(
                    tmp / "sshfail", status_json=running_status, scan_roots="", fail_ssh=True
                )
                os.environ["CORONA_GUEST_SH"] = str(mock_guest2)
                os.environ["CORONA_STATUS_BIN"] = str(mock_corona2)

                backend2 = CoronaBackend(
                    config_path=cfg_path,
                    catalog_path=catalog_path,
                    corona_bin=str(mock_corona2),
                    sync_apps_bin=str(REPO_ROOT / "linux" / "corona-sync-apps"),
                )
                ev3 = threading.Event()
                res_fail: list[ActionResult] = []
                backend2.refresh_apps_from_vm(on_done=lambda r: (res_fail.append(r), ev3.set()))
                self.assertTrue(ev3.wait(timeout=10))
                self.assertFalse(res_fail[0].ok)
                self.assertNotIn("supersecret", res_fail[0].message)
                self.assertNotIn("123e4567-e89b-12d3-a456-426614174000", res_fail[0].message)

                # Existing apps.json intact and still syncs cleanly.
                apps_still, is_fb = backend2.load_apps()
                self.assertFalse(is_fb)
                self.assertEqual([a.name for a in apps_still], ["ExistingApp"])
            finally:
                for k, v in old_env.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v


class TestSeamlessModeConfig(unittest.TestCase):
    def test_seamless_defaults_and_persistence(self) -> None:
        cfg = CoronaConfig()
        self.assertEqual(cfg.display_quality, "fast_1440p")
        self.assertEqual(cfg.idle_pause_minutes, 15)
        self.assertEqual(cfg.shared_folder_path, DEFAULT_SHARED_FOLDER)
        self.assertEqual(VALID_IDLE_PAUSE_MINUTES, (0, 5, 15, 30))
        self.assertEqual(VALID_DISPLAY_QUALITY, ("native_hidpi", "balanced_3k", "fast_1440p"))

        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / "config.json"
            updated = cfg.with_display_quality("native_hidpi")
            updated.idle_pause_minutes = 30
            updated.virtiofs_home = True
            updated.shared_folder_path = "~/SharedMac"
            updated.linux_handoff = False
            save_config(updated, cfg_path)

            reloaded = load_config(cfg_path)
            self.assertEqual(reloaded.display_quality, "native_hidpi")
            self.assertEqual(reloaded.maxpx, "0")
            self.assertEqual(reloaded.scale, "2")
            self.assertEqual(reloaded.idle_pause_minutes, 30)
            self.assertTrue(reloaded.virtiofs_home)
            self.assertEqual(reloaded.shared_folder_path, "~/SharedMac")
            self.assertFalse(reloaded.linux_handoff)

            summary = reloaded.safe_summary()
            self.assertEqual(summary["display_quality"], "native_hidpi")
            self.assertEqual(summary["idle_pause_minutes"], 30)
            self.assertTrue(summary["shared_folder_configured"])
            self.assertNotIn("shared_folder_path", summary)

    def test_display_quality_presets_and_coercion(self) -> None:
        base = CoronaConfig()

        native = base.with_display_quality("native_hidpi")
        self.assertEqual((native.maxpx, native.scale), ("0", "2"))
        self.assertEqual(native.display_preset_badge(), "Native HiDPI 2×")

        balanced = base.with_display_quality("balanced_3k")
        self.assertEqual((balanced.maxpx, balanced.scale), ("3200", "auto"))
        self.assertEqual(balanced.display_preset_badge(), "Balanced 3K")

        fast = base.with_display_quality("fast_1440p")
        self.assertEqual((fast.maxpx, fast.scale), ("2560", "auto"))
        self.assertEqual(fast.display_preset_badge(), "Fast 1440p")

        self.assertEqual(infer_display_quality("0", "2"), "native_hidpi")
        self.assertEqual(infer_display_quality("3200", "auto"), "balanced_3k")
        self.assertEqual(infer_display_quality("2560", "auto"), "fast_1440p")

        # Out-of-range idle_pause_minutes snaps to nearest valid option
        snapped = CoronaConfig.from_dict({"idle_pause_minutes": 12, "display_quality": "invalid"})
        self.assertEqual(snapped.idle_pause_minutes, 15)
        self.assertEqual(snapped.display_quality, "fast_1440p")

    def test_format_display_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake_home = Path(tmp)
            sub = fake_home / "Projects" / "Share"
            sub.mkdir(parents=True)
            self.assertEqual(format_display_path(str(sub), home=fake_home), "~/Projects/Share")
            self.assertEqual(format_display_path(str(fake_home), home=fake_home), "~")
            self.assertEqual(format_display_path("~/Downloads", home=fake_home), "~/Downloads")
            self.assertEqual(format_display_path("", home=fake_home), DEFAULT_SHARED_FOLDER)


class TestPauseResumeAndSeamlessBackend(unittest.TestCase):
    def test_pause_and_resume_state_machine_with_mock_runner(self) -> None:
        calls: list[list[str]] = []

        def fake_runner(argv, _timeout, _stdin, _env):
            calls.append(list(argv))
            return CommandOutput(returncode=0, stdout="ok\n")

        with tempfile.TemporaryDirectory() as tmp:
            backend = CoronaBackend(
                config_path=Path(tmp) / "config.json",
                catalog_path=Path(tmp) / "apps.json",
                corona_bin="/opt/corona",
                reims_bin="/opt/reims-ctl",
                command_runner=fake_runner,
                run_sync=True,
            )
            backend.status = VMStatus(vm_state="running", vm="macos-nocopy", speed="fast", tunnel="up")

            seen_states: list[str] = []
            backend.add_status_listener(lambda st: seen_states.append(st.vm_state))

            pause_res: list[ActionResult] = []
            backend.pause_vm(on_done=pause_res.append)
            self.assertTrue(pause_res[0].ok)
            self.assertEqual(backend.status.vm_state, "paused")
            self.assertEqual(calls[-1], build_reims_pause_argv("macos-nocopy", reims_bin="/opt/reims-ctl"))

            resume_res: list[ActionResult] = []
            backend.resume_vm(on_done=resume_res.append)
            self.assertTrue(resume_res[0].ok)
            self.assertEqual(backend.status.vm_state, "running")
            self.assertEqual(calls[-1], build_reims_resume_argv("macos-nocopy", reims_bin="/opt/reims-ctl"))
            self.assertEqual(seen_states, ["paused", "running"])

    def test_pause_resume_clean_fallback_when_reims_unavailable_or_failing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            # Missing reims-ctl binary
            backend = CoronaBackend(
                config_path=Path(tmp) / "config.json",
                catalog_path=Path(tmp) / "apps.json",
                corona_bin="/opt/corona",
                reims_bin="",
                run_sync=True,
            )
            backend.status = VMStatus(vm_state="running", vm="macos-nocopy")

            res_list: list[ActionResult] = []
            backend.pause_vm(on_done=res_list.append)
            self.assertFalse(res_list[0].ok)
            self.assertIn("reims-ctl not found", res_list[0].message)
            self.assertEqual(backend.status.vm_state, "running")

            # Guard when stopped
            backend.status = VMStatus(vm_state="stopped")
            res_stopped: list[ActionResult] = []
            backend.pause_vm(on_done=res_stopped.append)
            self.assertFalse(res_stopped[0].ok)
            res_resume_stopped: list[ActionResult] = []
            backend.resume_vm(on_done=res_resume_stopped.append)
            self.assertFalse(res_resume_stopped[0].ok)

            # Non-zero exit from reims-ctl
            failing_backend = CoronaBackend(
                config_path=Path(tmp) / "config2.json",
                catalog_path=Path(tmp) / "apps2.json",
                corona_bin="/opt/corona",
                reims_bin="/opt/reims-ctl",
                command_runner=lambda _a, _t, _s, _e: CommandOutput(1, "", "pause not supported"),
                run_sync=True,
            )
            failing_backend.status = VMStatus(vm_state="running", vm="macos-nocopy")
            fail_res: list[ActionResult] = []
            failing_backend.pause_vm(on_done=fail_res.append)
            self.assertFalse(fail_res[0].ok)
            self.assertIn("pause not supported", fail_res[0].message)
            self.assertEqual(failing_backend.status.vm_state, "running")

    def test_launch_app_auto_resumes_paused_vm_and_passes_seamless_env(self) -> None:
        recorded: list[tuple[list[str], dict[str, str] | None]] = []

        def fake_runner(argv, _timeout, _stdin, env):
            recorded.append((list(argv), dict(env) if env else None))
            if argv[:3] == ["/opt/corona", "status", "--json"]:
                return CommandOutput(
                    0,
                    json.dumps({"vm_state": "running", "vm": "macos-nocopy", "mode": "app", "app": "Safari"}),
                )
            return CommandOutput(0, "ok\n")

        with tempfile.TemporaryDirectory() as tmp:
            backend = CoronaBackend(
                config_path=Path(tmp) / "config.json",
                catalog_path=Path(tmp) / "apps.json",
                corona_bin="/opt/corona",
                reims_bin="/opt/reims-ctl",
                command_runner=fake_runner,
                run_sync=True,
            )
            cfg = backend.config.with_display_quality("balanced_3k")
            cfg.virtiofs_home = True
            cfg.shared_folder_path = tmp
            cfg.linux_handoff = True
            backend.save_config(cfg)
            backend.status = VMStatus(vm_state="paused", vm="macos-nocopy", speed="fast")

            results: list[ActionResult] = []
            backend.launch_app(AppEntry(name="Safari", app_arg="Safari"), on_done=results.append)

            self.assertTrue(results[0].ok)
            self.assertIn("Resumed VM", results[0].message)
            # 1st call: reims-ctl resume macos-nocopy
            self.assertEqual(recorded[0][0], ["/opt/reims-ctl", "resume", "macos-nocopy"])
            # 2nd call: corona open Safari maxpx=3200 --clipboard with M2V_MULTIMIP_FEEDBACK_LOOP=1
            self.assertEqual(
                recorded[1][0],
                ["/opt/corona", "open", "Safari", "maxpx=3200", "--clipboard"],
            )
            env_passed = recorded[1][1] or {}
            self.assertEqual(env_passed.get("M2V_MULTIMIP_FEEDBACK_LOOP"), "1")
            self.assertEqual(env_passed.get("CORONA_LINUX_HANDOFF"), "1")
            self.assertEqual(env_passed.get("CORONA_HOST_ROOT"), tmp)
            self.assertEqual(env_passed.get("CORONA_GUEST_ROOT"), DEFAULT_GUEST_SHARED_ROOT)
            self.assertEqual(backend.status.vm_state, "running")

    def test_sync_launchers_invokes_scan_vm_when_running(self) -> None:
        recorded: list[tuple[list[str], str | None]] = []

        def fake_runner(argv, _timeout, stdin_text, _env):
            recorded.append((list(argv), stdin_text))
            return CommandOutput(0, "synced\n")

        with tempfile.TemporaryDirectory() as tmp:
            catalog = Path(tmp) / "apps.json"
            catalog.write_text(
                json.dumps(
                    {
                        "apps": [
                            {"name": "Safari", "bundle_id": "com.apple.Safari"},
                            {"name": "Pages", "bundle_id": "com.apple.iWork.Pages"},
                        ]
                    }
                ),
                encoding="utf-8",
            )
            backend = CoronaBackend(
                config_path=Path(tmp) / "config.json",
                catalog_path=catalog,
                corona_bin="/opt/corona",
                sync_apps_bin="/opt/corona-sync-apps",
                command_runner=fake_runner,
                run_sync=True,
            )

            # 1. Running VM + default shortcut config => --scan-vm --catalog-only then smart-default stdin sync
            backend.status = VMStatus(vm_state="running", vm="macos-nocopy")
            res1: list[ActionResult] = []
            backend.sync_launchers(scan_vm_if_running=True, on_done=res1.append)
            self.assertTrue(res1[0].ok)
            self.assertEqual(
                recorded[0][0],
                [
                    "/opt/corona-sync-apps",
                    "--scan-vm",
                    "--catalog-only",
                    "--corona-bin",
                    "/opt/corona",
                    "--catalog-out",
                    str(catalog),
                ],
            )
            self.assertIsNone(recorded[0][1])
            self.assertEqual(
                recorded[1][0],
                ["/opt/corona-sync-apps", "--corona-bin", "/opt/corona", "-"],
            )
            default_payload = json.loads(recorded[1][1] or "{}")
            # Smart defaults keep productivity app Pages and exclude stock Safari.
            self.assertEqual([a["name"] for a in default_payload["apps"]], ["Pages"])

            # 2. Running VM + custom shortcut selection => --scan-vm --catalog-only then stdin sync
            recorded.clear()
            backend.save_config(
                CoronaConfig(shortcut_apps=["com.apple.iWork.Pages"], shortcut_apps_configured=True)
            )
            res2: list[ActionResult] = []
            backend.sync_launchers(scan_vm_if_running=True, on_done=res2.append)
            self.assertTrue(res2[0].ok)
            self.assertEqual(
                recorded[0][0],
                [
                    "/opt/corona-sync-apps",
                    "--scan-vm",
                    "--catalog-only",
                    "--corona-bin",
                    "/opt/corona",
                    "--catalog-out",
                    str(catalog),
                ],
            )
            self.assertEqual(
                recorded[1][0],
                ["/opt/corona-sync-apps", "--corona-bin", "/opt/corona", "-"],
            )
            synced_payload = json.loads(recorded[1][1] or "{}")
            self.assertEqual([a["name"] for a in synced_payload["apps"]], ["Pages"])

            # 3. Stopped VM => local catalog sync only (no --scan-vm)
            recorded.clear()
            backend.status = VMStatus(vm_state="stopped")
            res3: list[ActionResult] = []
            backend.sync_launchers(scan_vm_if_running=True, on_done=res3.append)
            self.assertTrue(res3[0].ok)
            self.assertEqual(len(recorded), 1)
            self.assertNotIn("--scan-vm", recorded[0][0])

    def test_app_grid_filtering_and_launch_commands_by_quality_preset(self) -> None:
        apps = list(DEMO_APPS)
        self.assertEqual(len(filter_apps(apps, "")), len(apps))
        self.assertEqual([a.name for a in filter_apps(apps, "pixel")], ["Pixelmator Pro"])
        self.assertEqual([a.name for a in filter_apps(apps, "com.apple.safari")], ["Safari"])
        self.assertEqual(
            {a.name for a in filter_apps(apps, "spreadsheet")},
            {"Numbers"},
        )
        self.assertEqual(filter_apps(apps, "nonexistent-app-xyz"), [])

        # Launch command construction across all 3 presets
        base = CoronaConfig()
        self.assertEqual(
            build_open_argv("Pages", base.with_display_quality("native_hidpi"), corona_bin="corona"),
            ["corona", "open", "Pages", "maxpx=0", "scale=2", "--clipboard"],
        )
        self.assertEqual(
            build_open_argv("Pages", base.with_display_quality("balanced_3k"), corona_bin="corona"),
            ["corona", "open", "Pages", "maxpx=3200", "--clipboard"],
        )
        self.assertEqual(
            build_open_argv("Pages", base.with_display_quality("fast_1440p"), corona_bin="corona"),
            ["corona", "open", "Pages", "maxpx=2560", "--clipboard"],
        )

        env_off = build_launch_env(CoronaConfig(linux_handoff=False, virtiofs_home=False))
        self.assertEqual(env_off["M2V_MULTIMIP_FEEDBACK_LOOP"], "1")
        self.assertEqual(env_off["CORONA_LINUX_HANDOFF"], "0")
        self.assertNotIn("CORONA_HOST_ROOT", env_off)

    def test_mock_backend_paused_auto_resume_and_scan_vm(self) -> None:
        backend = MockCoronaBackend(initial_state="paused", transition_ms=0)
        self.assertEqual(backend.status.vm_state, "paused")

        res_launch: list[ActionResult] = []
        backend.launch_app(AppEntry(name="Keynote", app_arg="Keynote"), on_done=res_launch.append)
        self.assertTrue(res_launch[0].ok)
        self.assertIn("Resumed VM", res_launch[0].message)
        self.assertEqual(backend.status.vm_state, "running")
        self.assertIn("auto_resume", backend.action_log)

        res_sync: list[ActionResult] = []
        backend.sync_launchers(scan_vm_if_running=True, on_done=res_sync.append)
        self.assertTrue(res_sync[0].ok)
        self.assertIn("Scanned VM", res_sync[0].message)
        self.assertTrue(any(entry.startswith("sync_launchers:scan_vm:") for entry in backend.action_log))

    def test_wake_launch_bin_resolution_and_argv_wiring(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            sync_bin = tmp / "corona-sync-apps"
            wake_bin = tmp / "corona-wake-launch"
            sync_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            sync_bin.chmod(0o755)
            # Without sibling wake-launch, explicit sync_bin path resolves to None.
            self.assertIsNone(resolve_wake_launch_bin(env={}, sync_bin=str(sync_bin), which_fn=lambda _: None))

            # Once sibling corona-wake-launch exists, resolve_wake_launch_bin finds it automatically.
            wake_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            wake_bin.chmod(0o755)
            self.assertEqual(resolve_wake_launch_bin(env={}, sync_bin=str(sync_bin)), str(wake_bin))
            self.assertEqual(
                build_sync_launchers_argv(
                    "-",
                    corona_bin="/opt/corona",
                    sync_bin=str(sync_bin),
                    launcher_bin=str(wake_bin),
                ),
                [str(sync_bin), "--corona-bin", "/opt/corona", "--launcher-bin", str(wake_bin), "-"],
            )

            recorded: list[list[str]] = []
            catalog = tmp / "apps.json"
            catalog.write_text(
                json.dumps({"apps": [{"name": "Pages", "bundle_id": "com.apple.iWork.Pages"}]}),
                encoding="utf-8",
            )
            backend = CoronaBackend(
                config_path=tmp / "config.json",
                catalog_path=catalog,
                corona_bin="/opt/corona",
                sync_apps_bin=str(sync_bin),
                command_runner=lambda argv, _t, _s, _e: (recorded.append(list(argv)), CommandOutput(0, "ok"))[1],
                run_sync=True,
            )
            res: list[ActionResult] = []
            backend.sync_launchers(scan_vm_if_running=False, on_done=res.append)
            self.assertTrue(res[0].ok)
            self.assertEqual(
                recorded[-1],
                [str(sync_bin), "--corona-bin", "/opt/corona", "--launcher-bin", str(wake_bin), "-"],
            )

    def test_unified_config_json_alignment_across_linux_ux_scripts(self) -> None:
        import subprocess

        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            shared_dir = tmp / "SharedMac"
            shared_dir.mkdir()
            sample = shared_dir / "report.pdf"
            sample.write_text("demo", encoding="utf-8")

            cfg_path = tmp / "config.json"
            save_config(
                CoronaConfig(
                    idle_pause_minutes=5,
                    virtiofs_home=True,
                    shared_folder_path=str(shared_dir),
                    linux_handoff=True,
                ),
                cfg_path,
            )

            # 1) corona-handoff reads GUI shared_folder_path + virtiofs_home + linux_handoff=true
            ho_script = str(REPO_ROOT / "linux" / "corona-handoff")
            p1 = subprocess.run(
                [sys.executable, ho_script, "--config", str(cfg_path), "--host-to-guest", str(sample)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p1.returncode, 0, p1.stderr)
            self.assertEqual(p1.stdout.strip(), f"{DEFAULT_GUEST_SHARED_ROOT}/report.pdf")

            p2 = subprocess.run(
                [
                    sys.executable,
                    ho_script,
                    "--config",
                    str(cfg_path),
                    "--dry-run",
                    "--url",
                    "https://aurora-silicon.org/docs",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p2.returncode, 0, p2.stderr)
            self.assertEqual(p2.stdout.strip(), "https://aurora-silicon.org/docs")

            # 2) corona-wake-launch translates host file via GUI shared_folder_path
            wl_script = str(REPO_ROOT / "linux" / "corona-wake-launch")
            p3 = subprocess.run(
                [
                    sys.executable,
                    wl_script,
                    "--config",
                    str(cfg_path),
                    "--dry-run",
                    "--app",
                    "Preview",
                    str(sample),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p3.returncode, 0, p3.stderr)
            self.assertIn(f"{DEFAULT_GUEST_SHARED_ROOT}/report.pdf", p3.stdout)

            # 3) Disabling linux_handoff and virtiofs_home in GUI config is honored by corona-handoff
            save_config(
                CoronaConfig(
                    idle_pause_minutes=0,
                    virtiofs_home=False,
                    shared_folder_path=str(shared_dir),
                    linux_handoff=False,
                ),
                cfg_path,
            )
            p4 = subprocess.run(
                [
                    sys.executable,
                    ho_script,
                    "--config",
                    str(cfg_path),
                    "--dry-run",
                    "--url",
                    "https://aurora-silicon.org/docs",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p4.returncode, 2)
            self.assertIn("disabled", p4.stderr.lower())

            p5 = subprocess.run(
                [sys.executable, ho_script, "--config", str(cfg_path), "--host-to-guest", str(sample)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p5.returncode, 2)


class TestUIAndModelSmoke(unittest.TestCase):
    def test_app_modules_import_and_cli_args_parse(self) -> None:
        from corona_gui.app import SIDEBAR_PAGES, build_arg_parser
        from corona_gui.views.apps import AppsView
        from corona_gui.views.diagnostics import DiagnosticsView
        from corona_gui.views.settings import SettingsView

        self.assertEqual(SIDEBAR_PAGES, ("apps", "settings", "diagnostics"))
        self.assertTrue(hasattr(AppsView, "update_status"))
        self.assertTrue(hasattr(AppsView, "update_config"))
        self.assertTrue(hasattr(SettingsView, "sync_from_config"))
        self.assertTrue(hasattr(DiagnosticsView, "refresh"))

        args = build_arg_parser().parse_args(["--demo", "--theme", "dark", "--capture-page", "settings"])
        self.assertTrue(args.demo)
        self.assertEqual(args.theme, "dark")
        self.assertEqual(args.capture_page, "settings")

    def test_views_model_and_stylesheet_smoke(self) -> None:
        css_path = GUI_DIR / "corona_gui" / "style.css"
        css_text = css_path.read_text(encoding="utf-8")
        for required_class in (
            ".hero-card",
            ".card-controls-bar",
            ".app-launch-btn",
            ".status-running",
            ".status-paused",
            ".status-stopped",
            ".dark-theme",
        ):
            self.assertIn(required_class, css_text)

        from corona_gui.views.apps import _STATUS_CLASSES, _STATUS_LABELS

        for state in ("running", "paused", "stopped", "starting"):
            self.assertIn(state, _STATUS_LABELS)
            self.assertIn(f"status-{state}", _STATUS_CLASSES)

        import gi

        gi.require_version("Gtk", "4.0")
        gi.require_version("Adw", "1")
        from gi.repository import Adw, Gdk, Gtk

        if not Gtk.init_check() or Gdk.Display.get_default() is None:
            return
        Adw.init()

        from corona_gui.views.apps import AppsView
        from corona_gui.views.settings import SettingsView

        backend = MockCoronaBackend(initial_state="running", transition_ms=0)
        toasts: list[str] = []
        changed: list[CoronaConfig] = []

        apps_view = AppsView(
            backend,
            on_toast=toasts.append,
            on_open_shortcuts=lambda: None,
            on_config_changed=changed.append,
        )
        settings_view = SettingsView(
            backend,
            on_config_changed=changed.append,
            on_toast=toasts.append,
            on_open_shortcuts=lambda: None,
            on_open_wizard=lambda: None,
        )

        # Exercise state transitions and config updates across both views
        backend.pause_vm()
        apps_view.update_status(backend.status)
        self.assertEqual(apps_view._pause_resume_label.get_label(), "Resume")

        backend.resume_vm()
        apps_view.update_status(backend.status)
        self.assertEqual(apps_view._pause_resume_label.get_label(), "Pause")

        new_cfg = backend.save_config(backend.config.with_display_quality("native_hidpi"))
        apps_view.update_config(new_cfg)
        settings_view.sync_from_config(new_cfg)
        self.assertEqual(apps_view._preset_badge.get_label(), "Native HiDPI 2×")


if __name__ == "__main__":
    unittest.main()
