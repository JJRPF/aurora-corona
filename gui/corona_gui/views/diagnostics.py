# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Diagnostics view: sanitized environment summary, log viewer, and copy report."""

from __future__ import annotations

from typing import Any, Callable

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gtk, Pango  # noqa: E402

from ..backend import CoronaBackend  # noqa: E402
from ..diagnostics import format_diagnostics_report  # noqa: E402


class DiagnosticsView(Gtk.Box):
    """Privacy-safe system environment summary and recent log viewer."""

    def __init__(
        self,
        backend: CoronaBackend,
        *,
        on_toast: Callable[[str], None],
    ) -> None:
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self._backend = backend
        self._on_toast = on_toast
        self._latest: dict[str, Any] = {}
        self._env_rows: list[Adw.ActionRow] = []

        banner = Adw.Banner(
            title="Privacy-safe diagnostics: serials, ECIDs, UUIDs, tokens, and hostnames are never collected.",
            revealed=True,
        )
        self.append(banner)

        scrolled = Gtk.ScrolledWindow(
            hscrollbar_policy=Gtk.PolicyType.NEVER,
            vscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
            vexpand=True,
        )
        self.append(scrolled)

        clamp = Adw.Clamp(
            maximum_size=920,
            margin_top=18,
            margin_bottom=24,
            margin_start=18,
            margin_end=18,
        )
        scrolled.set_child(clamp)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=18)
        clamp.set_child(root)

        # ---- Top Actions ----
        header_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        root.append(header_row)

        title_lbl = Gtk.Label(label="Environment & Logs", xalign=0.0, hexpand=True)
        title_lbl.add_css_class("title-3")
        header_row.append(title_lbl)

        refresh_btn = Gtk.Button()
        refresh_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        refresh_inner.append(Gtk.Image.new_from_icon_name("view-refresh-symbolic"))
        refresh_inner.append(Gtk.Label(label="Refresh"))
        refresh_btn.set_child(refresh_inner)
        refresh_btn.connect("clicked", lambda _b: self.refresh())
        header_row.append(refresh_btn)

        copy_btn = Gtk.Button()
        copy_btn.add_css_class("suggested-action")
        copy_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        copy_inner.append(Gtk.Image.new_from_icon_name("edit-copy-symbolic"))
        copy_inner.append(Gtk.Label(label="Copy Diagnostics"))
        copy_btn.set_child(copy_inner)
        copy_btn.connect("clicked", self._on_copy_clicked)
        header_row.append(copy_btn)

        # ---- Environment Summary Group ----
        self._env_group = Adw.PreferencesGroup(
            title="Environment Summary",
            description="Safe runtime overview for troubleshooting across Linux distributions and compositors.",
        )
        root.append(self._env_group)

        # ---- Recent Logs Viewer ----
        logs_header = Gtk.Label(label="Recent Corona Logs", xalign=0.0)
        logs_header.add_css_class("heading")
        root.append(logs_header)

        log_frame = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        log_frame.add_css_class("card")
        log_frame.add_css_class("log-card")
        root.append(log_frame)

        log_scroll = Gtk.ScrolledWindow(
            min_content_height=220,
            hscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
            vscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
        )
        log_frame.append(log_scroll)

        self._log_view = Gtk.TextView(
            editable=False,
            cursor_visible=False,
            wrap_mode=Gtk.WrapMode.NONE,
            monospace=True,
        )
        self._log_view.add_css_class("log-textview")
        log_scroll.set_child(self._log_view)

        self.refresh()

    def refresh(self) -> None:
        self._latest = self._backend.collect_diagnostics()
        for row in self._env_rows:
            self._env_group.remove(row)
        self._env_rows.clear()

        cfg = self._latest.get("config") or {}
        items = (
            (
                "System & Kernel",
                f"{self._latest.get('os', 'Unknown')} · {self._latest.get('kernel', 'Unknown')}",
            ),
            (
                "Wayland & Display",
                f"{self._latest.get('compositor', 'Unknown')} · {self._latest.get('display', 'Unknown')}",
            ),
            (
                "Corona CLI & Reims",
                f"CLI: {self._latest.get('corona_cli', 'Unknown')} · Reims: {self._latest.get('reims_status', 'Unknown')}",
            ),
            (
                "VM Status",
                f"{self._latest.get('vm_state', 'stopped')} (mode: {self._latest.get('vm_mode', 'none')})",
            ),
            (
                "Display Policy",
                f"maxpx={cfg.get('maxpx', 'auto')}, scale={cfg.get('scale', 'auto')}, hud={'on' if cfg.get('hud_enabled') else 'off'}",
            ),
        )
        for label, value in items:
            row = Adw.ActionRow(use_markup=False)
            row.set_title(label)
            val_lbl = Gtk.Label(label=value, ellipsize=Pango.EllipsizeMode.END)
            val_lbl.add_css_class("dim-label")
            row.add_suffix(val_lbl)
            self._env_group.add(row)
            self._env_rows.append(row)

        buf = self._log_view.get_buffer()
        buf.set_text(str(self._latest.get("logs", "")))

    def _on_copy_clicked(self, _btn: Gtk.Button) -> None:
        report = format_diagnostics_report(self._latest)
        display = Gdk.Display.get_default()
        if display is None:
            self._on_toast("Clipboard unavailable in this display session")
            return
        display.get_clipboard().set(report)
        self._on_toast("Sanitized diagnostics copied to clipboard")
