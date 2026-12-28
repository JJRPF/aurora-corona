# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Apps view: Seamless Mode lifecycle/performance card and 1-click macOS app launcher."""

from __future__ import annotations

from dataclasses import dataclass, replace
from typing import Callable

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gtk, Pango  # noqa: E402

from ..backend import (  # noqa: E402
    ActionResult,
    AppEntry,
    CoronaBackend,
    VMStatus,
    filter_apps,
    is_app_launching,
    is_app_running,
    is_waiting_for_window,
    should_use_warm_add,
)
from ..config import (  # noqa: E402
    DISPLAY_QUALITY_LABELS,
    IDLE_PAUSE_LABELS,
    VALID_DISPLAY_QUALITY,
    VALID_IDLE_PAUSE_MINUTES,
    CoronaConfig,
)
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


def describe_vm_status(status: VMStatus) -> tuple[str, str]:
    """Return (css_state, pill_label) reflecting honest window-mapping readiness."""
    if status.vm_state == "stopped":
        return "stopped", _STATUS_LABELS["stopped"]
    if status.vm_state == "paused":
        return "paused", _STATUS_LABELS["paused"]
    if status.vm_state == "starting":
        if status.launching_app:
            return "starting", "Waiting for window…"
        return "starting", _STATUS_LABELS["starting"]
    if is_waiting_for_window(status):
        return "starting", "Waiting for window…"
    return "running", _STATUS_LABELS["running"]


@dataclass
class _AppTileWidgets:
    app: AppEntry
    tile: Gtk.Box
    status_pill: Gtk.Box
    status_label: Gtk.Label
    sub_label: Gtk.Label
    launch_btn: Gtk.Button
    close_btn: Gtk.Button


class AppsView(Gtk.Box):
    """Default view with Seamless Mode VM lifecycle/performance card and macOS app grid."""

    def __init__(
        self,
        backend: CoronaBackend,
        *,
        on_toast: Callable[[str], None],
        on_open_shortcuts: Callable[[], None],
        on_config_changed: Callable[[CoronaConfig], None] | None = None,
    ) -> None:
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self._backend = backend
        self._on_toast = on_toast
        self._on_open_shortcuts = on_open_shortcuts
        self._on_config_changed = on_config_changed
        self._apps: list[AppEntry] = []
        self._tile_widgets: list[_AppTileWidgets] = []
        self._is_fallback = False
        self._query = ""
        self._syncing = False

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

        # ---- Seamless Mode Lifecycle & Performance Card ----
        hero = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        hero.add_css_class("card")
        hero.add_css_class("hero-card")
        root.append(hero)

        top_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=14)
        hero.append(top_row)

        left_col = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL,
            spacing=8,
            hexpand=True,
            valign=Gtk.Align.CENTER,
        )
        top_row.append(left_col)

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
            spacing=8,
            valign=Gtk.Align.CENTER,
        )
        top_row.append(actions_box)

        self._desktop_btn = Gtk.Button()
        self._desktop_btn.add_css_class("suggested-action")
        self._desktop_btn.add_css_class("pill")
        desktop_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=7)
        desktop_inner.append(Gtk.Image.new_from_icon_name("video-display-symbolic"))
        desktop_inner.append(Gtk.Label(label="Open macOS Desktop"))
        self._desktop_btn.set_child(desktop_inner)
        self._desktop_btn.connect("clicked", self._on_open_desktop_clicked)
        actions_box.append(self._desktop_btn)

        self._pause_resume_btn = Gtk.Button()
        self._pause_resume_btn.add_css_class("pill")
        pr_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=7)
        self._pause_resume_icon = Gtk.Image.new_from_icon_name("media-playback-pause-symbolic")
        self._pause_resume_label = Gtk.Label(label="Pause")
        pr_inner.append(self._pause_resume_icon)
        pr_inner.append(self._pause_resume_label)
        self._pause_resume_btn.set_child(pr_inner)
        self._pause_resume_btn.connect("clicked", self._on_pause_resume_clicked)
        actions_box.append(self._pause_resume_btn)

        self._vm_toggle_btn = Gtk.Button()
        self._vm_toggle_btn.add_css_class("pill")
        toggle_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=7)
        self._vm_toggle_icon = Gtk.Image.new_from_icon_name("media-playback-start-symbolic")
        self._vm_toggle_label = Gtk.Label(label="Start VM")
        toggle_inner.append(self._vm_toggle_icon)
        toggle_inner.append(self._vm_toggle_label)
        self._vm_toggle_btn.set_child(toggle_inner)
        self._vm_toggle_btn.connect("clicked", self._on_vm_toggle_clicked)
        actions_box.append(self._vm_toggle_btn)

        hero.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))

        # Quick Seamless Performance & Idle Controls
        controls_bar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=18)
        controls_bar.add_css_class("card-controls-bar")
        hero.append(controls_bar)

        quality_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        quality_lbl = Gtk.Label(label="Display Quality")
        quality_lbl.add_css_class("card-control-label")
        quality_lbl.add_css_class("dim-label")
        quality_lbl.set_valign(Gtk.Align.CENTER)
        quality_box.append(quality_lbl)

        self._quality_dropdown = Gtk.DropDown.new_from_strings(
            [DISPLAY_QUALITY_LABELS[k] for k in VALID_DISPLAY_QUALITY]
        )
        self._quality_dropdown.set_tooltip_text(
            "Choose rendering resolution and HiDPI scaling preset for macOS windows"
        )
        self._quality_dropdown.connect("notify::selected", self._on_quality_changed)
        quality_box.append(self._quality_dropdown)
        controls_bar.append(quality_box)

        idle_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        idle_lbl = Gtk.Label(label="Idle Auto-Pause")
        idle_lbl.add_css_class("card-control-label")
        idle_lbl.add_css_class("dim-label")
        idle_lbl.set_valign(Gtk.Align.CENTER)
        idle_box.append(idle_lbl)

        self._idle_pause_dropdown = Gtk.DropDown.new_from_strings(
            [IDLE_PAUSE_LABELS[m] for m in VALID_IDLE_PAUSE_MINUTES]
        )
        self._idle_pause_dropdown.set_tooltip_text(
            "Automatically pause the macOS VM after inactivity (saved in ~/.config/corona/config.json)"
        )
        self._idle_pause_dropdown.connect("notify::selected", self._on_idle_pause_changed)
        idle_box.append(self._idle_pause_dropdown)
        controls_bar.append(idle_box)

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
        sync_inner.append(Gtk.Label(label="Sync to Linux App Launcher"))
        self._sync_btn.set_child(sync_inner)
        self._sync_btn.set_tooltip_text(
            "Scan installed macOS apps & icons from the running VM and sync selected Linux .desktop launchers"
        )
        self._sync_btn.connect("clicked", self._on_sync_clicked)
        toolbar.append(self._sync_btn)

        self._fallback_label = Gtk.Label(
            label="Showing starter macOS apps — start macOS and click Refresh or Sync to Linux App Launcher to scan installed guest apps & icons.",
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
            max_children_per_line=3,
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
        self.update_config(self._backend.config)
        self.update_status(self._backend.status)

    def reload_apps(self) -> None:
        self._apps, self._is_fallback = self._backend.load_apps()
        self._fallback_label.set_visible(self._is_fallback)
        self._render_apps()

    def update_config(self, config: CoronaConfig) -> None:
        self._syncing = True
        try:
            self._preset_badge.set_label(config.display_preset_badge())
            q_idx = (
                VALID_DISPLAY_QUALITY.index(config.display_quality)
                if config.display_quality in VALID_DISPLAY_QUALITY
                else VALID_DISPLAY_QUALITY.index("fast_1440p")
            )
            self._quality_dropdown.set_selected(q_idx)

            pause_idx = (
                VALID_IDLE_PAUSE_MINUTES.index(config.idle_pause_minutes)
                if config.idle_pause_minutes in VALID_IDLE_PAUSE_MINUTES
                else VALID_IDLE_PAUSE_MINUTES.index(15)
            )
            self._idle_pause_dropdown.set_selected(pause_idx)
        finally:
            self._syncing = False
        self.update_status(self._backend.status)

    def update_status(self, status: VMStatus) -> None:
        pill_state, pill_label = describe_vm_status(status)
        for css_cls in _STATUS_CLASSES:
            self._status_pill.remove_css_class(css_cls)
        self._status_pill.add_css_class(f"status-{pill_state}")
        self._status_label.set_label(pill_label)

        cfg = self._backend.config
        pause_txt = (
            f"Auto-pause {IDLE_PAUSE_LABELS[cfg.idle_pause_minutes]}"
            if cfg.idle_pause_minutes
            else "Auto-pause Off"
        )
        if status.vm_state == "running":
            speed_txt = "Fast DMA-BUF" if status.speed == "fast" else (status.speed or "DMA-BUF")
            if is_waiting_for_window(status):
                waiting_name = status.launching_app or status.app or "macOS app"
                detail = (
                    f"Waiting for {waiting_name} window… · {speed_txt} · "
                    f"{cfg.ram_gb} GiB RAM · {pause_txt}"
                )
            elif status.windows:
                seen_apps: list[str] = []
                for win in status.windows:
                    label = win.app or win.title or "macOS App"
                    if label not in seen_apps:
                        seen_apps.append(label)
                if len(seen_apps) > 3:
                    active_txt = f"{', '.join(seen_apps[:3])} +{len(seen_apps) - 3} more"
                else:
                    active_txt = ", ".join(seen_apps)
                detail = f"Active: {active_txt} · {speed_txt} · {cfg.ram_gb} GiB RAM · {pause_txt}"
            elif status.mode == "app" and status.app:
                detail = f"Active: {status.app} · {speed_txt} · {cfg.ram_gb} GiB RAM · {pause_txt}"
            elif status.mode == "desktop":
                detail = f"Full macOS Desktop · {speed_txt} · {cfg.ram_gb} GiB RAM · {pause_txt}"
            else:
                detail = f"Guest running ({speed_txt}) · {cfg.ram_gb} GiB RAM · {pause_txt}"
            self._pause_resume_label.set_label("Pause")
            self._pause_resume_icon.set_from_icon_name("media-playback-pause-symbolic")
            self._pause_resume_btn.set_sensitive(True)
            self._pause_resume_btn.set_tooltip_text("Pause the running macOS VM")

            self._vm_toggle_label.set_label("Stop VM")
            self._vm_toggle_icon.set_from_icon_name("media-playback-stop-symbolic")
            self._vm_toggle_btn.add_css_class("destructive-action")
            self._vm_toggle_btn.set_sensitive(True)
            self._desktop_btn.set_sensitive(True)
        elif status.vm_state == "starting":
            if status.launching_app:
                detail = f"Starting macOS and waiting for {status.launching_app} window…"
            else:
                detail = "Booting or resuming macOS guest and initializing display ring…"
            self._pause_resume_label.set_label("Pause")
            self._pause_resume_icon.set_from_icon_name("media-playback-pause-symbolic")
            self._pause_resume_btn.set_sensitive(False)
            self._pause_resume_btn.set_tooltip_text("Wait for VM transition to finish")

            self._vm_toggle_label.set_label("Starting…")
            self._vm_toggle_icon.set_from_icon_name("content-loading-symbolic")
            self._vm_toggle_btn.remove_css_class("destructive-action")
            self._vm_toggle_btn.set_sensitive(False)
            self._desktop_btn.set_sensitive(False)
        elif status.vm_state == "paused":
            detail = (
                f"Guest paused · Click Resume or Launch any app to wake instantly · {cfg.ram_gb} GiB RAM"
            )
            self._pause_resume_label.set_label("Resume")
            self._pause_resume_icon.set_from_icon_name("media-playback-start-symbolic")
            self._pause_resume_btn.set_sensitive(True)
            self._pause_resume_btn.set_tooltip_text("Resume paused macOS VM")

            self._vm_toggle_label.set_label("Stop VM")
            self._vm_toggle_icon.set_from_icon_name("media-playback-stop-symbolic")
            self._vm_toggle_btn.add_css_class("destructive-action")
            self._vm_toggle_btn.set_sensitive(True)
            self._desktop_btn.set_sensitive(True)
        else:
            detail = f"VM stopped · {cfg.ram_gb} GiB configured · {pause_txt}"
            self._pause_resume_label.set_label("Pause")
            self._pause_resume_icon.set_from_icon_name("media-playback-pause-symbolic")
            self._pause_resume_btn.set_sensitive(False)
            self._pause_resume_btn.set_tooltip_text("Start the macOS VM before pausing")

            self._vm_toggle_label.set_label("Start VM")
            self._vm_toggle_icon.set_from_icon_name("media-playback-start-symbolic")
            self._vm_toggle_btn.remove_css_class("destructive-action")
            self._vm_toggle_btn.set_sensitive(True)
            self._desktop_btn.set_sensitive(True)

        self._vm_detail_label.set_label(detail)
        self._refresh_app_tiles(status)

    def _apply_tile_state(self, tw: _AppTileWidgets, status: VMStatus) -> None:
        running = is_app_running(tw.app, status)
        launching = is_app_launching(tw.app, status)

        tw.tile.remove_css_class("app-tile-running")
        tw.tile.remove_css_class("app-tile-launching")
        tw.status_pill.remove_css_class("status-running")
        tw.status_pill.remove_css_class("status-starting")

        if running:
            tw.tile.add_css_class("app-tile-running")
            tw.status_pill.add_css_class("status-running")
            tw.status_label.set_label("Running")
            tw.status_pill.set_visible(True)
            tw.sub_label.set_label(tw.app.subtitle)
            tw.launch_btn.set_visible(False)
            tw.close_btn.set_visible(True)
            tw.close_btn.set_sensitive(True)
            tw.close_btn.set_tooltip_text(f"Close {tw.app.name}")
        elif launching:
            tw.tile.add_css_class("app-tile-launching")
            tw.status_pill.add_css_class("status-starting")
            tw.status_label.set_label("Waiting…")
            tw.status_pill.set_visible(True)
            tw.sub_label.set_label("Waiting for window…")
            tw.launch_btn.set_visible(True)
            tw.launch_btn.set_label("Opening…")
            tw.launch_btn.set_sensitive(False)
            tw.launch_btn.set_tooltip_text(f"Waiting for {tw.app.name} window to map…")
            tw.close_btn.set_visible(False)
        else:
            tw.status_pill.set_visible(False)
            tw.sub_label.set_label(tw.app.subtitle)
            tw.launch_btn.set_visible(True)
            tw.launch_btn.set_label("Launch")
            tw.launch_btn.set_sensitive(True)
            tw.close_btn.set_visible(False)
            if status.vm_state == "paused":
                tw.launch_btn.set_tooltip_text(f"Resume VM and launch {tw.app.name}")
            elif should_use_warm_add(status):
                tw.launch_btn.set_tooltip_text(
                    f"Open {tw.app.name} alongside running macOS apps"
                )
            else:
                tw.launch_btn.set_tooltip_text(f"Launch {tw.app.name} via Corona")

    def _refresh_app_tiles(self, status: VMStatus) -> None:
        for tw in self._tile_widgets:
            self._apply_tile_state(tw, status)

    def _filtered_apps(self) -> list[AppEntry]:
        return filter_apps(self._apps, self._query)

    def _clear_flowbox(self) -> None:
        child = self._flowbox.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            self._flowbox.remove(child)
            child = nxt
        self._tile_widgets.clear()

    def _build_app_tile(self, app: AppEntry) -> Gtk.Box:
        tile = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        tile.add_css_class("card")
        tile.add_css_class("app-tile")

        info_box = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL,
            spacing=12,
            hexpand=True,
        )
        info_box.append(build_app_icon_widget(app, size=44))

        text_col = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL,
            spacing=3,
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

        meta_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        text_col.append(meta_row)

        status_pill = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL,
            spacing=5,
            valign=Gtk.Align.CENTER,
        )
        status_pill.add_css_class("app-status-pill")
        dot = Gtk.Box(valign=Gtk.Align.CENTER)
        dot.add_css_class("status-dot")
        dot.add_css_class("app-status-dot")
        status_pill.append(dot)
        status_lbl = Gtk.Label(label="Running")
        status_pill.append(status_lbl)
        status_pill.set_visible(False)
        meta_row.append(status_pill)

        sub_lbl = Gtk.Label(
            label=app.subtitle,
            xalign=0.0,
            ellipsize=Pango.EllipsizeMode.END,
            hexpand=True,
        )
        sub_lbl.add_css_class("dim-label")
        sub_lbl.add_css_class("caption")
        meta_row.append(sub_lbl)
        info_box.append(text_col)

        click = Gtk.GestureClick.new()
        click.connect("released", lambda _g, _n, _x, _y, target=app: self._on_launch_app(target))
        info_box.add_controller(click)
        tile.append(info_box)

        actions_box = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL,
            spacing=6,
            valign=Gtk.Align.CENTER,
        )
        tile.append(actions_box)

        launch_btn = Gtk.Button(label="Launch", valign=Gtk.Align.CENTER)
        launch_btn.add_css_class("app-launch-btn")
        launch_btn.connect("clicked", lambda _b, target=app: self._on_launch_app(target))
        actions_box.append(launch_btn)

        close_btn = Gtk.Button(label="Close", valign=Gtk.Align.CENTER)
        close_btn.add_css_class("app-close-btn")
        close_btn.set_visible(False)
        close_btn.connect(
            "clicked",
            lambda b, target=app: self._on_close_app(target, b),
        )
        actions_box.append(close_btn)

        tw = _AppTileWidgets(
            app=app,
            tile=tile,
            status_pill=status_pill,
            status_label=status_lbl,
            sub_label=sub_lbl,
            launch_btn=launch_btn,
            close_btn=close_btn,
        )
        self._apply_tile_state(tw, self._backend.status)
        self._tile_widgets.append(tw)

        return tile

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

    def _on_quality_changed(self, dropdown: Gtk.DropDown, _pspec: object) -> None:
        if self._syncing:
            return
        idx = min(dropdown.get_selected(), len(VALID_DISPLAY_QUALITY) - 1)
        preset = VALID_DISPLAY_QUALITY[idx]
        updated = self._backend.config.with_display_quality(preset)
        try:
            saved = self._backend.save_config(updated)
            self._preset_badge.set_label(saved.display_preset_badge())
            if self._on_config_changed is not None:
                self._on_config_changed(saved)
        except OSError as exc:
            self._on_toast(f"Could not save display quality: {exc}")

    def _on_idle_pause_changed(self, dropdown: Gtk.DropDown, _pspec: object) -> None:
        if self._syncing:
            return
        idx = min(dropdown.get_selected(), len(VALID_IDLE_PAUSE_MINUTES) - 1)
        minutes = VALID_IDLE_PAUSE_MINUTES[idx]
        updated = replace(self._backend.config, idle_pause_minutes=minutes)
        try:
            saved = self._backend.save_config(updated)
            self.update_status(self._backend.status)
            if self._on_config_changed is not None:
                self._on_config_changed(saved)
        except OSError as exc:
            self._on_toast(f"Could not save idle auto-pause: {exc}")

    def _on_launch_app(self, app: AppEntry) -> None:
        if self._backend.status.vm_state == "paused":
            self._on_toast(f"Resuming VM and opening {app.name}…")
        else:
            self._on_toast(f"Opening {app.name}…")

        def done(res: ActionResult) -> None:
            self._on_toast(res.message)

        self._backend.launch_app(app, on_done=done)

    def _on_close_app(self, app: AppEntry, btn: Gtk.Button) -> None:
        btn.set_sensitive(False)
        self._on_toast(f"Closing {app.name}…")

        def done(res: ActionResult) -> None:
            btn.set_sensitive(True)
            self._on_toast(res.message)

        self._backend.close_app(app, on_done=done)

    def _on_open_desktop_clicked(self, _btn: Gtk.Button) -> None:
        if self._backend.status.vm_state == "paused":
            self._on_toast("Resuming VM and opening macOS Desktop…")
        else:
            self._on_toast("Opening macOS Desktop…")

        def done(res: ActionResult) -> None:
            self._on_toast(res.message)

        self._backend.open_desktop(fullscreen=False, on_done=done)

    def _on_pause_resume_clicked(self, _btn: Gtk.Button) -> None:
        state = self._backend.status.vm_state
        if state == "running":
            self._pause_resume_btn.set_sensitive(False)
            self._on_toast("Pausing macOS VM…")

            def done_pause(res: ActionResult) -> None:
                self.update_status(self._backend.status)
                self._on_toast(res.message)

            self._backend.pause_vm(on_done=done_pause)
        elif state == "paused":
            self._pause_resume_btn.set_sensitive(False)
            self._on_toast("Resuming macOS VM…")

            def done_resume(res: ActionResult) -> None:
                self.update_status(self._backend.status)
                self._on_toast(res.message)

            self._backend.resume_vm(on_done=done_resume)

    def _on_vm_toggle_clicked(self, _btn: Gtk.Button) -> None:
        state = self._backend.status.vm_state
        if state in ("running", "paused"):
            self._on_toast("Stopping macOS VM…")
            self._backend.stop_vm(on_done=lambda res: self._on_toast(res.message))
        else:
            self._on_toast("Starting macOS VM…")
            self._backend.start_vm(on_done=lambda res: self._on_toast(res.message))

    def _on_refresh_clicked(self, _btn: Gtk.Button) -> None:
        self._refresh_btn.set_sensitive(False)
        self._sync_btn.set_sensitive(False)
        self._on_toast("Refreshing installed macOS apps from VM…")

        def done(res: ActionResult) -> None:
            self._refresh_btn.set_sensitive(True)
            self._sync_btn.set_sensitive(True)
            self.reload_apps()
            self._on_toast(res.message)

        self._backend.refresh_apps_from_vm(on_done=done)

    def _on_sync_clicked(self, _btn: Gtk.Button) -> None:
        self._refresh_btn.set_sensitive(False)
        self._sync_btn.set_sensitive(False)
        if self._backend.status.vm_state == "running":
            self._on_toast("Scanning macOS VM apps & syncing Linux launchers…")
        else:
            self._on_toast("Syncing Linux app launchers…")

        def done(res: ActionResult) -> None:
            self._refresh_btn.set_sensitive(True)
            self._sync_btn.set_sensitive(True)
            self.reload_apps()
            self._on_toast(res.message)

        self._backend.sync_launchers(scan_vm_if_running=True, on_done=done)
