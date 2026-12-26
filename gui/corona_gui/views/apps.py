# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Apps view: live VM status hero, primary desktop/VM controls, and macOS app launcher."""

from __future__ import annotations

from typing import Callable

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gtk, Pango  # noqa: E402

from ..backend import ActionResult, AppEntry, CoronaBackend, VMStatus  # noqa: E402
from ..config import CoronaConfig  # noqa: E402
from ..icons import build_app_icon_widget  # noqa: E402

_STATUS_LABELS: dict[str, str] = {
    "stopped": "Stopped",
    "starting": "Starting…",
    "running": "Running",
    "paused": "Paused",
}

_STATUS_CLASSES: tuple[str, ...] = (
    "status-stopped",
    "status-starting",
    "status-running",
    "status-paused",
)


class AppsView(Gtk.Box):
    """Default view showing VM controls and searchable macOS app launcher."""

    def __init__(
        self,
        backend: CoronaBackend,
        *,
        on_toast: Callable[[str], None],
        on_open_shortcuts: Callable[[], None],
    ) -> None:
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self._backend = backend
        self._on_toast = on_toast
        self._on_open_shortcuts = on_open_shortcuts
        self._apps: list[AppEntry] = []
        self._is_fallback = False
        self._query = ""

        scrolled = Gtk.ScrolledWindow(
            hscrollbar_policy=Gtk.PolicyType.NEVER,
            vscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
            vexpand=True,
        )
        self.append(scrolled)

        clamp = Adw.Clamp(
            maximum_size=980,
            tightening_threshold=640,
            margin_top=18,
            margin_bottom=24,
            margin_start=18,
            margin_end=18,
        )
        scrolled.set_child(clamp)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=18)
        clamp.set_child(root)

        # ---- Hero VM Control Card ----
        hero = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL,
            spacing=16,
        )
        hero.add_css_class("card")
        hero.add_css_class("hero-card")
        root.append(hero)

        left_col = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL,
            spacing=8,
            hexpand=True,
            valign=Gtk.Align.CENTER,
        )
        hero.append(left_col)

        pills_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        left_col.append(pills_row)

        self._status_pill = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=7)
        self._status_pill.add_css_class("status-pill")
        self._status_pill.add_css_class("status-stopped")
        status_dot = Gtk.Box()
        status_dot.add_css_class("status-dot")
        status_dot.set_valign(Gtk.Align.CENTER)
        self._status_pill.append(status_dot)
        self._status_label = Gtk.Label(label="Stopped")
        self._status_pill.append(self._status_label)
        pills_row.append(self._status_pill)

        self._preset_badge = Gtk.Label(label=self._backend.config.display_preset_badge())
        self._preset_badge.add_css_class("preset-badge")
        self._preset_badge.set_ellipsize(Pango.EllipsizeMode.END)
        pills_row.append(self._preset_badge)

        self._vm_detail_label = Gtk.Label(
            label="macOS VM ready · Click any app or open the full macOS desktop",
            xalign=0.0,
            wrap=True,
        )
        self._vm_detail_label.add_css_class("dim-label")
        left_col.append(self._vm_detail_label)

        actions_box = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL,
            spacing=10,
            valign=Gtk.Align.CENTER,
        )
        hero.append(actions_box)

        self._desktop_btn = Gtk.Button()
        self._desktop_btn.add_css_class("suggested-action")
        self._desktop_btn.add_css_class("pill")
        desktop_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        desktop_inner.append(Gtk.Image.new_from_icon_name("video-display-symbolic"))
        desktop_inner.append(Gtk.Label(label="Open macOS Desktop"))
        self._desktop_btn.set_child(desktop_inner)
        self._desktop_btn.connect("clicked", self._on_open_desktop_clicked)
        actions_box.append(self._desktop_btn)

        self._vm_toggle_btn = Gtk.Button()
        self._vm_toggle_btn.add_css_class("pill")
        toggle_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        self._vm_toggle_icon = Gtk.Image.new_from_icon_name("media-playback-start-symbolic")
        self._vm_toggle_label = Gtk.Label(label="Start VM")
        toggle_inner.append(self._vm_toggle_icon)
        toggle_inner.append(self._vm_toggle_label)
        self._vm_toggle_btn.set_child(toggle_inner)
        self._vm_toggle_btn.connect("clicked", self._on_vm_toggle_clicked)
        actions_box.append(self._vm_toggle_btn)

        # ---- Launcher Header + Search + Shortcuts + Sync ----
        toolbar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        root.append(toolbar)

        self._search_entry = Gtk.SearchEntry(
            placeholder_text="Search macOS apps…",
            hexpand=True,
        )
        self._search_entry.connect("search-changed", self._on_search_changed)
        toolbar.append(self._search_entry)

        self._count_label = Gtk.Label(label="")
        self._count_label.add_css_class("dim-label")
        self._count_label.add_css_class("caption")
        self._count_label.set_valign(Gtk.Align.CENTER)
        toolbar.append(self._count_label)

        self._refresh_btn = Gtk.Button(icon_name="view-refresh-symbolic")
        self._refresh_btn.set_tooltip_text(
            "Refresh installed macOS apps from the running VM"
        )
        self._refresh_btn.connect("clicked", self._on_refresh_clicked)
        toolbar.append(self._refresh_btn)

        shortcuts_btn = Gtk.Button()
        sc_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        sc_inner.append(Gtk.Image.new_from_icon_name("view-list-symbolic"))
        sc_inner.append(Gtk.Label(label="Linux Shortcuts…"))
        shortcuts_btn.set_child(sc_inner)
        shortcuts_btn.set_tooltip_text("Choose which macOS apps get Linux menu shortcuts")
        shortcuts_btn.connect("clicked", lambda _b: self._on_open_shortcuts())
        toolbar.append(shortcuts_btn)

        self._sync_btn = Gtk.Button()
        sync_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        sync_inner.append(Gtk.Image.new_from_icon_name("emblem-synchronizing-symbolic"))
        sync_inner.append(Gtk.Label(label="Sync Linux Launchers"))
        self._sync_btn.set_child(sync_inner)
        self._sync_btn.set_tooltip_text(
            "Refresh apps from the running macOS VM and sync selected .desktop launchers"
        )
        self._sync_btn.connect("clicked", self._on_sync_clicked)
        toolbar.append(self._sync_btn)

        self._fallback_label = Gtk.Label(
            label="Showing starter macOS apps — start macOS and click Refresh or Sync Linux Launchers to discover installed apps.",
            xalign=0.0,
            wrap=True,
        )
        self._fallback_label.add_css_class("dim-label")
        self._fallback_label.add_css_class("caption")
        self._fallback_label.set_visible(False)
        root.append(self._fallback_label)

        # ---- App Grid / Empty State Stack ----
        self._content_stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
        root.append(self._content_stack)

        self._flowbox = Gtk.FlowBox(
            homogeneous=True,
            max_children_per_line=4,
            min_children_per_line=2,
            column_spacing=12,
            row_spacing=12,
            selection_mode=Gtk.SelectionMode.NONE,
            valign=Gtk.Align.START,
        )
        self._content_stack.add_named(self._flowbox, "grid")

        empty = Adw.StatusPage(
            icon_name="system-search-symbolic",
            title="No Matching Apps",
            description="Try a different search term or sync launchers from macOS.",
        )
        self._content_stack.add_named(empty, "empty")

        self._backend.add_apps_listener(self.reload_apps)
        self.reload_apps()
        self.update_status(self._backend.status)
        self.update_config(self._backend.config)

    def reload_apps(self) -> None:
        self._apps, self._is_fallback = self._backend.load_apps()
        self._fallback_label.set_visible(self._is_fallback)
        self._render_apps()

    def update_config(self, config: CoronaConfig) -> None:
        self._preset_badge.set_label(config.display_preset_badge())
        self.update_status(self._backend.status)

    def update_status(self, status: VMStatus) -> None:
        for css_cls in _STATUS_CLASSES:
            self._status_pill.remove_css_class(css_cls)
        self._status_pill.add_css_class(f"status-{status.vm_state}")
        self._status_label.set_label(_STATUS_LABELS.get(status.vm_state, status.vm_state.title()))

        cfg = self._backend.config
        if status.vm_state == "running":
            speed_txt = "Fast DMA-BUF" if status.speed == "fast" else (status.speed or "DMA-BUF")
            if status.mode == "app" and status.app:
                detail = f"Active: {status.app} · {speed_txt} · {cfg.ram_gb} GiB RAM"
            elif status.mode == "desktop":
                detail = f"Full macOS Desktop · {speed_txt} · {cfg.ram_gb} GiB RAM"
            else:
                detail = f"Guest running ({speed_txt}) · {cfg.ram_gb} GiB RAM"
            self._vm_toggle_label.set_label("Stop VM")
            self._vm_toggle_icon.set_from_icon_name("media-playback-stop-symbolic")
            self._vm_toggle_btn.add_css_class("destructive-action")
            self._vm_toggle_btn.set_sensitive(True)
            self._desktop_btn.set_sensitive(True)
        elif status.vm_state == "starting":
            detail = "Booting macOS guest and initializing display ring…"
            self._vm_toggle_label.set_label("Starting…")
            self._vm_toggle_icon.set_from_icon_name("content-loading-symbolic")
            self._vm_toggle_btn.remove_css_class("destructive-action")
            self._vm_toggle_btn.set_sensitive(False)
            self._desktop_btn.set_sensitive(False)
        elif status.vm_state == "paused":
            detail = f"Guest paused · Click Start VM or an app to resume · {cfg.ram_gb} GiB RAM"
            self._vm_toggle_label.set_label("Start VM")
            self._vm_toggle_icon.set_from_icon_name("media-playback-start-symbolic")
            self._vm_toggle_btn.remove_css_class("destructive-action")
            self._vm_toggle_btn.set_sensitive(True)
            self._desktop_btn.set_sensitive(True)
        else:
            idle_txt = f"{cfg.idle_stop_minutes} min idle stop" if cfg.idle_stop_minutes else "Idle stop off"
            detail = f"VM stopped · {cfg.ram_gb} GiB configured · {idle_txt}"
            self._vm_toggle_label.set_label("Start VM")
            self._vm_toggle_icon.set_from_icon_name("media-playback-start-symbolic")
            self._vm_toggle_btn.remove_css_class("destructive-action")
            self._vm_toggle_btn.set_sensitive(True)
            self._desktop_btn.set_sensitive(True)

        self._vm_detail_label.set_label(detail)

    def _filtered_apps(self) -> list[AppEntry]:
        q = self._query.strip().lower()
        if not q:
            return list(self._apps)
        out: list[AppEntry] = []
        for app in self._apps:
            haystack = " ".join((app.name, app.subtitle, app.bundle_id, *app.categories)).lower()
            if q in haystack:
                out.append(app)
        return out

    def _clear_flowbox(self) -> None:
        child = self._flowbox.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            self._flowbox.remove(child)
            child = nxt

    def _build_app_tile(self, app: AppEntry) -> Gtk.Button:
        btn = Gtk.Button()
        btn.add_css_class("card")
        btn.add_css_class("app-tile")
        btn.set_tooltip_text(f"Open {app.name} via Corona")

        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        btn.set_child(row)

        row.append(build_app_icon_widget(app, size=44))

        text_col = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL,
            spacing=2,
            valign=Gtk.Align.CENTER,
            hexpand=True,
        )
        name_lbl = Gtk.Label(
            label=app.name,
            xalign=0.0,
            ellipsize=Pango.EllipsizeMode.END,
        )
        name_lbl.add_css_class("heading")
        text_col.append(name_lbl)

        sub_lbl = Gtk.Label(
            label=app.subtitle,
            xalign=0.0,
            ellipsize=Pango.EllipsizeMode.END,
        )
        sub_lbl.add_css_class("dim-label")
        sub_lbl.add_css_class("caption")
        text_col.append(sub_lbl)
        row.append(text_col)

        btn.connect("clicked", lambda _b, target=app: self._on_launch_app(target))
        return btn

    def _render_apps(self) -> None:
        self._clear_flowbox()
        visible = self._filtered_apps()
        noun = "app" if len(visible) == 1 else "apps"
        self._count_label.set_label(f"{len(visible)} {noun}")
        if not visible:
            self._content_stack.set_visible_child_name("empty")
            return
        for app in visible:
            self._flowbox.append(self._build_app_tile(app))
        self._content_stack.set_visible_child_name("grid")

    def _on_search_changed(self, entry: Gtk.SearchEntry) -> None:
        self._query = entry.get_text()
        self._render_apps()

    def _on_launch_app(self, app: AppEntry) -> None:
        self._on_toast(f"Opening {app.name}…")

        def done(res: ActionResult) -> None:
            self._on_toast(res.message)

        self._backend.launch_app(app, on_done=done)

    def _on_open_desktop_clicked(self, _btn: Gtk.Button) -> None:
        self._on_toast("Opening macOS Desktop…")

        def done(res: ActionResult) -> None:
            self._on_toast(res.message)

        self._backend.open_desktop(fullscreen=False, on_done=done)

    def _on_vm_toggle_clicked(self, _btn: Gtk.Button) -> None:
        state = self._backend.status.vm_state
        if state == "running":
            self._on_toast("Stopping macOS VM…")
            self._backend.stop_vm(on_done=lambda res: self._on_toast(res.message))
        else:
            self._on_toast("Starting macOS VM…")
            self._backend.start_vm(on_done=lambda res: self._on_toast(res.message))

    def _on_refresh_clicked(self, _btn: Gtk.Button) -> None:
        self._refresh_btn.set_sensitive(False)
        self._sync_btn.set_sensitive(False)

        def done(res: ActionResult) -> None:
            self._refresh_btn.set_sensitive(True)
            self._sync_btn.set_sensitive(True)
            self.reload_apps()
            self._on_toast(res.message)

        self._backend.refresh_apps_from_vm(on_done=done)

    def _on_sync_clicked(self, _btn: Gtk.Button) -> None:
        self._refresh_btn.set_sensitive(False)
        self._sync_btn.set_sensitive(False)

        def done(res: ActionResult) -> None:
            self._refresh_btn.set_sensitive(True)
            self._sync_btn.set_sensitive(True)
            self.reload_apps()
            self._on_toast(res.message)

        self._backend.sync_launchers(on_done=done)
