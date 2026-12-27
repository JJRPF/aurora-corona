# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Linux Shortcuts chooser dialog: pick which macOS apps get XDG .desktop shortcuts."""

from __future__ import annotations

from dataclasses import replace
from typing import Callable

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gtk  # noqa: E402

from ..backend import (  # noqa: E402
    ActionResult,
    AppEntry,
    CoronaBackend,
    app_shortcut_key,
    is_stock_macos_app,
    resolve_selected_shortcut_keys,
    smart_default_shortcut_keys,
)
from ..config import CoronaConfig  # noqa: E402
from ..icons import build_app_icon_widget  # noqa: E402


class ShortcutsDialogView(Gtk.Box):
    """Interactive selector for choosing which macOS apps get Linux menu shortcuts."""

    def __init__(
        self,
        backend: CoronaBackend,
        *,
        on_config_changed: Callable[[CoronaConfig], None],
        on_toast: Callable[[str], None],
        on_close: Callable[[], None] | None = None,
    ) -> None:
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self._backend = backend
        self._on_config_changed = on_config_changed
        self._on_toast = on_toast
        self._on_close = on_close

        self._apps, _is_fb = backend.load_apps()
        self._selected: set[str] = set(resolve_selected_shortcut_keys(self._apps, backend.config))
        self._switches: dict[str, Gtk.Switch] = {}
        self._rows: list[tuple[AppEntry, Adw.ActionRow]] = []
        self._syncing = False

        # ---- Top Controls ----
        controls = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL,
            spacing=10,
            margin_top=14,
            margin_bottom=12,
            margin_start=18,
            margin_end=18,
        )
        self.append(controls)

        intro = Gtk.Label(
            label=(
                "Choose which macOS apps appear in your Linux application launcher. "
                "Built-in macOS apps are unchecked by default, and any unchecked Corona shortcut "
                "is automatically pruned on sync."
            ),
            xalign=0.0,
            wrap=True,
        )
        intro.add_css_class("dim-label")
        controls.append(intro)

        bar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        controls.append(bar)

        self._search_entry = Gtk.SearchEntry(
            placeholder_text="Filter macOS apps…",
            hexpand=True,
        )
        self._search_entry.connect("search-changed", self._on_search_changed)
        bar.append(self._search_entry)

        sel_all_btn = Gtk.Button(label="Select All")
        sel_all_btn.connect("clicked", self._on_select_all)
        bar.append(sel_all_btn)

        sel_none_btn = Gtk.Button(label="Select None")
        sel_none_btn.connect("clicked", self._on_select_none)
        bar.append(sel_none_btn)

        smart_btn = Gtk.Button(label="Smart Defaults")
        smart_btn.add_css_class("flat")
        smart_btn.set_tooltip_text("Select productivity & third-party apps; skip built-in Apple stock apps")
        smart_btn.connect("clicked", self._on_smart_defaults)
        bar.append(smart_btn)

        meta_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        controls.append(meta_row)

        self._count_label = Gtk.Label(label="", xalign=0.0, hexpand=True)
        self._count_label.add_css_class("caption")
        self._count_label.add_css_class("dim-label")
        meta_row.append(self._count_label)

        self.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))

        # ---- Scrollable App List ----
        scrolled = Gtk.ScrolledWindow(
            hscrollbar_policy=Gtk.PolicyType.NEVER,
            vscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
            vexpand=True,
        )
        self.append(scrolled)

        list_box_wrap = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL,
            margin_top=12,
            margin_bottom=14,
            margin_start=18,
            margin_end=18,
        )
        scrolled.set_child(list_box_wrap)

        self._listbox = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        self._listbox.add_css_class("boxed-list")
        list_box_wrap.append(self._listbox)

        # Sort: non-stock apps first, then built-in stock apps, alphabetically within each group
        sorted_apps = sorted(
            self._apps,
            key=lambda a: (1 if is_stock_macos_app(a) else 0, a.name.lower()),
        )
        for app in sorted_apps:
            key = app_shortcut_key(app)
            stock = is_stock_macos_app(app)

            row = Adw.ActionRow(use_markup=False)
            row.set_title(app.name)
            sub_parts = [app.subtitle]
            if app.bundle_id:
                sub_parts.append(app.bundle_id)
            row.set_subtitle(" · ".join(sub_parts))

            icon_widget = build_app_icon_widget(app, size=34)
            icon_widget.set_valign(Gtk.Align.CENTER)
            row.add_prefix(icon_widget)

            tag = Gtk.Label(
                label="Built-in" if stock else "App",
                valign=Gtk.Align.CENTER,
            )
            tag.add_css_class("tag-pill")
            tag.add_css_class("tag-stock" if stock else "tag-app")
            row.add_suffix(tag)

            sw = Gtk.Switch(valign=Gtk.Align.CENTER)
            sw.set_active(key in self._selected)
            sw.connect("notify::active", self._on_switch_toggled, key)
            row.add_suffix(sw)
            row.set_activatable_widget(sw)

            self._listbox.append(row)
            self._switches[key] = sw
            self._rows.append((app, row))

        # ---- Footer ----
        self.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))
        footer = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL,
            spacing=10,
            margin_top=12,
            margin_bottom=12,
            margin_start=18,
            margin_end=18,
        )
        self.append(footer)

        cancel_btn = Gtk.Button(label="Cancel")
        cancel_btn.add_css_class("pill")
        cancel_btn.connect("clicked", lambda _b: self._close())
        footer.append(cancel_btn)

        spacer = Gtk.Box(hexpand=True)
        footer.append(spacer)

        self._save_btn = Gtk.Button(label="Save & Sync")
        self._save_btn.add_css_class("suggested-action")
        self._save_btn.add_css_class("pill")
        self._save_btn.connect("clicked", self._on_save_and_sync)
        footer.append(self._save_btn)

        self._update_count_label()

    def _update_count_label(self) -> None:
        total = len(self._apps)
        chosen = len(self._selected)
        self._count_label.set_label(f"{chosen} of {total} selected for Linux shortcuts")

    def _apply_selection_set(self, new_keys: set[str]) -> None:
        self._syncing = True
        try:
            self._selected = set(new_keys)
            for key, sw in self._switches.items():
                sw.set_active(key in self._selected)
        finally:
            self._syncing = False
        self._update_count_label()

    def _on_switch_toggled(self, sw: Gtk.Switch, _pspec: object, key: str) -> None:
        if self._syncing:
            return
        if sw.get_active():
            self._selected.add(key)
        else:
            self._selected.discard(key)
        self._update_count_label()

    def _on_select_all(self, _btn: Gtk.Button) -> None:
        self._apply_selection_set({app_shortcut_key(a) for a in self._apps})

    def _on_select_none(self, _btn: Gtk.Button) -> None:
        self._apply_selection_set(set())

    def _on_smart_defaults(self, _btn: Gtk.Button) -> None:
        self._apply_selection_set(smart_default_shortcut_keys(self._apps))

    def _on_search_changed(self, entry: Gtk.SearchEntry) -> None:
        q = entry.get_text().strip().lower()
        for app, row in self._rows:
            if not q:
                row.set_visible(True)
            else:
                haystack = " ".join((app.name, app.subtitle, app.bundle_id, *app.categories)).lower()
                row.set_visible(q in haystack)

    def _on_save_and_sync(self, _btn: Gtk.Button) -> None:
        self._save_btn.set_sensitive(False)
        selected_sorted = sorted(self._selected)
        updated = replace(
            self._backend.config,
            shortcut_apps=selected_sorted,
            shortcut_apps_configured=True,
        )
        try:
            saved = self._backend.save_config(updated)
            self._on_config_changed(saved)
        except OSError as exc:
            self._save_btn.set_sensitive(True)
            self._on_toast(f"Could not save shortcut selection: {exc}")
            return

        def done(res: ActionResult) -> None:
            self._save_btn.set_sensitive(True)
            self._on_toast(res.message)
            self._close()

        self._backend.sync_launchers(selected_keys=set(self._selected), on_done=done)

    def _close(self) -> None:
        if self._on_close is not None:
            self._on_close()


def present_shortcuts_dialog(
    parent: Gtk.Widget,
    backend: CoronaBackend,
    *,
    on_config_changed: Callable[[CoronaConfig], None],
    on_toast: Callable[[str], None],
) -> Adw.Dialog:
    """Present the Linux Shortcuts chooser inside a modal Adw.Dialog."""
    dialog = Adw.Dialog(
        title="Linux Shortcuts",
        content_width=640,
        content_height=620,
    )
    toolbar_view = Adw.ToolbarView()
    toolbar_view.add_top_bar(Adw.HeaderBar())
    body = ShortcutsDialogView(
        backend,
        on_config_changed=on_config_changed,
        on_toast=on_toast,
        on_close=lambda: dialog.close(),
    )
    toolbar_view.set_content(body)
    dialog.set_child(toolbar_view)
    dialog.present(parent)
    return dialog
