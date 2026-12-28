# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Main Libadwaita application and window shell for Corona GUI."""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path
from typing import Sequence

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk  # noqa: E402

from . import APP_ID, APP_NAME  # noqa: E402
from .backend import CoronaBackend, MockCoronaBackend, VMStatus  # noqa: E402
from .config import (  # noqa: E402
    VALID_THEMES,
    CoronaConfig,
    should_show_header_setup_button,
)
from .theme import apply_theme  # noqa: E402
from .views import (  # noqa: E402
    AppsView,
    DiagnosticsView,
    SettingsView,
    present_shortcuts_dialog,
    present_wizard_dialog,
)
from .views.apps import describe_vm_status  # noqa: E402

SIDEBAR_PAGES: tuple[str, ...] = ("apps", "settings", "diagnostics")
VALID_CAPTURE_PAGES: tuple[str, ...] = ("apps", "settings", "wizard", "diagnostics", "shortcuts")

_NAV_ITEMS: tuple[tuple[str, str, str], ...] = (
    ("apps", "Apps", "view-app-grid-symbolic"),
    ("settings", "Settings", "emblem-system-symbolic"),
    ("diagnostics", "Diagnostics", "utilities-terminal-symbolic"),
)

_PAGE_TITLES: dict[str, str] = {key: title for key, title, _ in _NAV_ITEMS}


def _load_css() -> None:
    css_path = Path(__file__).resolve().parent / "style.css"
    if not css_path.is_file():
        return
    provider = Gtk.CssProvider()
    provider.load_from_path(str(css_path))
    display = Gdk.Display.get_default()
    if display is not None:
        Gtk.StyleContext.add_provider_for_display(
            display,
            provider,
            Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION,
        )


class CoronaWindow(Adw.ApplicationWindow):
    """Main responsive Libadwaita window with NavigationSplitView and ToastOverlay."""

    def __init__(
        self,
        app: Adw.Application,
        backend: CoronaBackend,
        *,
        initial_page: str = "apps",
        wizard_step: int = 1,
        theme_override: str | None = None,
    ) -> None:
        super().__init__(
            application=app,
            title=APP_NAME,
            default_width=1060,
            default_height=720,
        )
        self.set_size_request(720, 520)
        self._backend = backend
        self._theme_override = theme_override
        self._nav_rows: dict[str, Gtk.ListBoxRow] = {}
        self._status_timer_id: int | None = None
        self._pending_modal = initial_page if initial_page in ("wizard", "shortcuts") else None
        self._wizard_step = wizard_step

        self._style_manager = Adw.StyleManager.get_default()
        self._style_handler_id = self._style_manager.connect(
            "notify::dark", self._on_dark_mode_changed
        )
        self._apply_effective_theme(backend.config.theme)

        self._toast_overlay = Adw.ToastOverlay()
        self.set_content(self._toast_overlay)

        self._split_view = Adw.NavigationSplitView(
            min_sidebar_width=210,
            max_sidebar_width=260,
            sidebar_width_fraction=0.23,
        )
        self._toast_overlay.set_child(self._split_view)

        bp = Adw.Breakpoint.new(Adw.BreakpointCondition.parse("max-width: 680sp"))
        bp.add_setter(self._split_view, "collapsed", True)
        self.add_breakpoint(bp)

        # ---- Sidebar (3 clean items: Apps, Settings, Diagnostics) ----
        sidebar_toolbar = Adw.ToolbarView()
        sidebar_header = Adw.HeaderBar(show_end_title_buttons=False)
        brand_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        brand_icon = Gtk.Image.new_from_icon_name("computer-symbolic")
        brand_title = Gtk.Label(label=APP_NAME)
        brand_title.add_css_class("heading")
        brand_box.append(brand_icon)
        brand_box.append(brand_title)
        if backend.is_demo:
            demo_lbl = Gtk.Label(label="Demo")
            demo_lbl.add_css_class("demo-badge")
            brand_box.append(demo_lbl)
        sidebar_header.set_title_widget(brand_box)
        sidebar_toolbar.add_top_bar(sidebar_header)

        sidebar_body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        sidebar_toolbar.set_content(sidebar_body)

        self._nav_list = Gtk.ListBox(
            selection_mode=Gtk.SelectionMode.SINGLE,
            vexpand=True,
        )
        self._nav_list.add_css_class("navigation-sidebar")
        self._nav_list.connect("row-selected", self._on_nav_row_selected)
        sidebar_body.append(self._nav_list)

        for key, label, icon_name in _NAV_ITEMS:
            row = Gtk.ListBoxRow()
            row._page_key = key  # type: ignore[attr-defined]
            box = Gtk.Box(
                orientation=Gtk.Orientation.HORIZONTAL,
                spacing=10,
                margin_top=6,
                margin_bottom=6,
                margin_start=6,
                margin_end=6,
            )
            box.append(Gtk.Image.new_from_icon_name(icon_name))
            box.append(Gtk.Label(label=label, xalign=0.0))
            row.set_child(box)
            self._nav_list.append(row)
            self._nav_rows[key] = row

        # Bottom compact VM status strip
        self._sidebar_status_box = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL,
            spacing=8,
        )
        self._sidebar_status_box.add_css_class("sidebar-status-box")
        self._sidebar_dot = Gtk.Box(valign=Gtk.Align.CENTER)
        self._sidebar_dot.add_css_class("status-dot")
        self._sidebar_status_box.append(self._sidebar_dot)
        self._sidebar_status_label = Gtk.Label(label="VM: Stopped", xalign=0.0, hexpand=True)
        self._sidebar_status_label.add_css_class("caption")
        self._sidebar_status_box.append(self._sidebar_status_label)
        sidebar_body.append(self._sidebar_status_box)

        sidebar_page = Adw.NavigationPage.new(sidebar_toolbar, APP_NAME)
        self._split_view.set_sidebar(sidebar_page)

        # ---- Content Pane ----
        content_toolbar = Adw.ToolbarView()
        content_header = Adw.HeaderBar()
        self._content_title = Adw.WindowTitle(title="Apps", subtitle="")
        content_header.set_title_widget(self._content_title)

        # Shown ONLY while setup_completed is False (first-time onboarding);
        # once completed, users can re-run setup anytime from Settings.
        self._wizard_header_btn = Gtk.Button(label="Guided Setup")
        self._wizard_header_btn.add_css_class("suggested-action")
        self._wizard_header_btn.set_tooltip_text("Complete initial Corona setup")
        self._wizard_header_btn.connect("clicked", lambda _b: self.open_wizard_dialog())
        content_header.pack_end(self._wizard_header_btn)
        content_toolbar.add_top_bar(content_header)

        self._pages_stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
        content_toolbar.set_content(self._pages_stack)

        self._apps_view = AppsView(
            backend,
            on_toast=self.show_toast,
            on_open_shortcuts=self.open_shortcuts_dialog,
            on_config_changed=self._handle_config_changed,
        )
        self._settings_view = SettingsView(
            backend,
            on_config_changed=self._handle_config_changed,
            on_toast=self.show_toast,
            on_open_shortcuts=self.open_shortcuts_dialog,
            on_open_wizard=self.open_wizard_dialog,
        )
        self._diagnostics_view = DiagnosticsView(backend, on_toast=self.show_toast)

        self._pages_stack.add_named(self._apps_view, "apps")
        self._pages_stack.add_named(self._settings_view, "settings")
        self._pages_stack.add_named(self._diagnostics_view, "diagnostics")

        self._content_page = Adw.NavigationPage.new(content_toolbar, "Apps")
        self._split_view.set_content(self._content_page)

        # Subscribe to backend status updates
        backend.add_status_listener(self._handle_status_changed)
        self._handle_status_changed(backend.status)
        self._sync_header_setup_visibility(backend.config)

        base_page = initial_page if initial_page in SIDEBAR_PAGES else "apps"
        self.select_page(base_page)

        if self._pending_modal is not None:
            self.connect("map", self._on_open_pending_modal)

        if not backend.is_demo:
            backend.refresh_status()
            self._status_timer_id = GLib.timeout_add_seconds(3, self._on_poll_status)

        self.connect("close-request", self._on_close_request)

    def _apply_effective_theme(self, config_theme: str) -> None:
        effective = self._theme_override if self._theme_override in VALID_THEMES else config_theme
        apply_theme(effective, self._style_manager)
        self._sync_dark_css_class()

    def _sync_dark_css_class(self) -> None:
        if self._style_manager.get_dark():
            self.add_css_class("dark-theme")
        else:
            self.remove_css_class("dark-theme")

    def _on_dark_mode_changed(self, *_args: object) -> None:
        self._sync_dark_css_class()

    def _sync_header_setup_visibility(self, config: CoronaConfig) -> None:
        self._wizard_header_btn.set_visible(should_show_header_setup_button(config))

    def show_toast(self, message: str) -> None:
        toast = Adw.Toast.new(message)
        toast.set_timeout(3)
        self._toast_overlay.add_toast(toast)

    def select_page(self, page_key: str) -> None:
        key = page_key if page_key in SIDEBAR_PAGES else "apps"
        row = self._nav_rows.get(key)
        if row is not None and self._nav_list.get_selected_row() is not row:
            self._nav_list.select_row(row)
        self._activate_page(key)

    def _activate_page(self, key: str) -> None:
        self._pages_stack.set_visible_child_name(key)
        title = _PAGE_TITLES.get(key, APP_NAME)
        self._content_title.set_title(title)
        self._content_page.set_title(title)
        if key == "diagnostics":
            self._diagnostics_view.refresh()
        self._split_view.set_show_content(True)

    def _on_nav_row_selected(
        self,
        _listbox: Gtk.ListBox,
        row: Gtk.ListBoxRow | None,
    ) -> None:
        if row is None:
            return
        key = getattr(row, "_page_key", "apps")
        self._activate_page(key)

    def _handle_config_changed(self, config: CoronaConfig) -> None:
        self._theme_override = None
        self._apply_effective_theme(config.theme)
        self._sync_header_setup_visibility(config)
        self._apps_view.update_config(config)
        self._settings_view.sync_from_config(config)
        if self._pages_stack.get_visible_child_name() == "diagnostics":
            self._diagnostics_view.refresh()

    def _handle_status_changed(self, status: VMStatus) -> None:
        self._apps_view.update_status(status)
        pill_state, pill_label = describe_vm_status(status)
        for cls in ("status-stopped", "status-starting", "status-running", "status-paused"):
            self._sidebar_status_box.remove_css_class(cls)
        self._sidebar_status_box.add_css_class(f"status-{pill_state}")
        self._sidebar_status_label.set_label(f"VM: {pill_label}")

    def open_wizard_dialog(self, initial_step: int = 1) -> None:
        present_wizard_dialog(
            self,
            self._backend,
            on_config_changed=self._handle_config_changed,
            on_toast=self.show_toast,
            initial_step=initial_step,
        )

    def open_shortcuts_dialog(self) -> None:
        present_shortcuts_dialog(
            self,
            self._backend,
            on_config_changed=self._handle_config_changed,
            on_toast=self.show_toast,
        )

    def _on_open_pending_modal(self, _win: Gtk.Window) -> None:
        target = self._pending_modal
        if target is None:
            return
        self._pending_modal = None

        def _present() -> bool:
            if target == "wizard":
                self.open_wizard_dialog(initial_step=self._wizard_step)
            elif target == "shortcuts":
                self.open_shortcuts_dialog()
            return False

        GLib.idle_add(_present)

    def _on_poll_status(self) -> bool:
        self._backend.refresh_status()
        return True

    def _on_close_request(self, _win: Gtk.Window) -> bool:
        if self._status_timer_id is not None:
            GLib.source_remove(self._status_timer_id)
            self._status_timer_id = None
        if self._style_handler_id:
            self._style_manager.disconnect(self._style_handler_id)
            self._style_handler_id = 0
        return False


def _glib_dispatch(fn: object) -> None:
    def _runner() -> bool:
        fn()  # type: ignore[operator]
        return False

    GLib.idle_add(_runner)


class CoronaApplication(Adw.Application):
    """Libadwaita application entry point (`com.aurorasilicon.Corona`)."""

    def __init__(
        self,
        *,
        demo: bool = False,
        capture_page: str = "apps",
        wizard_step: int = 1,
        theme_override: str | None = None,
        quit_after_ms: int = 0,
        ready_file: str | None = None,
    ) -> None:
        flags = Gio.ApplicationFlags.DEFAULT_FLAGS
        if demo or quit_after_ms > 0:
            flags |= Gio.ApplicationFlags.NON_UNIQUE
        super().__init__(application_id=APP_ID, flags=flags)
        self._demo = demo
        self._capture_page = capture_page
        self._wizard_step = wizard_step
        self._theme_override = theme_override
        self._quit_after_ms = max(0, quit_after_ms)
        self._ready_file = ready_file
        self._window: CoronaWindow | None = None

    def do_startup(self) -> None:
        Adw.Application.do_startup(self)
        _load_css()

    def do_activate(self) -> None:
        if self._window is None:
            if self._demo:
                backend: CoronaBackend = MockCoronaBackend(
                    dispatcher=_glib_dispatch,
                    scheduler=GLib.timeout_add,
                )
            else:
                backend = CoronaBackend(dispatcher=_glib_dispatch)
            self._window = CoronaWindow(
                self,
                backend,
                initial_page=self._capture_page,
                wizard_step=self._wizard_step,
                theme_override=self._theme_override,
            )
            if self._ready_file:
                self._window.connect("map", self._on_window_mapped)
            if self._quit_after_ms > 0:
                GLib.timeout_add(self._quit_after_ms, self._on_quit_timeout)
        self._window.present()

    def _on_window_mapped(self, _win: Gtk.Window) -> None:
        if not self._ready_file:
            return
        ready_path = Path(self._ready_file)

        def _touch_ready() -> bool:
            try:
                ready_path.parent.mkdir(parents=True, exist_ok=True)
                ready_path.write_text("ready\n", encoding="utf-8")
            except OSError:
                pass
            return False

        GLib.timeout_add(300, _touch_ready)

    def _on_quit_timeout(self) -> bool:
        self.quit()
        return False


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="corona-gui",
        description="Corona desktop control center for running macOS apps on Linux.",
    )
    parser.add_argument(
        "--demo",
        action="store_true",
        help="Run with a mock backend (never touches ~/.config/corona or boots a VM).",
    )
    parser.add_argument(
        "--theme",
        choices=VALID_THEMES,
        default=None,
        help="Override appearance theme for this session (system, light, or dark).",
    )
    parser.add_argument(
        "--capture-page",
        "--page",
        dest="capture_page",
        choices=VALID_CAPTURE_PAGES,
        default="apps",
        help="Open directly on a view or modal (apps, settings, wizard, diagnostics, shortcuts).",
    )
    parser.add_argument(
        "--wizard-step",
        type=int,
        choices=(1, 2, 3, 4),
        default=1,
        help="Initial step (1-4) when opening the Setup Wizard.",
    )
    parser.add_argument(
        "--quit-after-ms",
        type=int,
        default=0,
        help="Automatically exit after N milliseconds (used by headless verification).",
    )
    parser.add_argument(
        "--ready-file",
        default=None,
        help="Write a marker file once the main window has mapped and settled.",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(list(argv) if argv is not None else None)
    demo_env = os.environ.get("CORONA_GUI_DEMO", "").strip().lower() in ("1", "true", "yes", "on")
    demo_mode = bool(args.demo or demo_env)

    app = CoronaApplication(
        demo=demo_mode,
        capture_page=args.capture_page,
        wizard_step=args.wizard_step,
        theme_override=args.theme,
        quit_after_ms=args.quit_after_ms,
        ready_file=args.ready_file,
    )
    return int(app.run([]))
