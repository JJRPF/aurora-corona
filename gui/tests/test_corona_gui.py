# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Unit tests for Corona GUI config, theme, icons, shortcuts, CLI argv, probes, and mock backend."""

from __future__ import annotations

import json
import socket
import struct
import sys
import tempfile
import unittest
from collections import namedtuple
from pathlib import Path

GUI_DIR = Path(__file__).resolve().parents[1]
if str(GUI_DIR) not in sys.path:
    sys.path.insert(0, str(GUI_DIR))

from corona_gui.backend import (  # noqa: E402
    DEMO_APPS,
    AppEntry,
    MockCoronaBackend,
    VMStatus,
    app_shortcut_key,
    build_desktop_argv,
    build_handoff_argv,
    build_open_argv,
    build_status_argv,
    build_stop_argv,
    build_sync_launchers_argv,
    filter_catalog_for_shortcuts,
    is_stock_macos_app,
    load_app_catalog,
    parse_app_catalog_data,
    resolve_selected_shortcut_keys,
    smart_default_shortcut_keys,
)
from corona_gui.config import (  # noqa: E402
    SCHEMA_VERSION,
    CoronaConfig,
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


if __name__ == "__main__":
    unittest.main()
