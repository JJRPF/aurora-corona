# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Settings view built with native Libadwaita PreferencesPage groups."""

from __future__ import annotations

from dataclasses import replace
from typing import Callable

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gtk  # noqa: E402

from ..backend import CoronaBackend  # noqa: E402
from ..config import (  # noqa: E402
    IDLE_LABELS,
    MAXPX_LABELS,
    RAM_GB_MAX,
    RAM_GB_MIN,
    SCALE_LABELS,
    THEME_LABELS,
    VALID_IDLE_MINUTES,
    VALID_MAXPX,
    VALID_SCALE,
    VALID_THEMES,
    CoronaConfig,
)


class SettingsView(Gtk.Box):
    """Native Libadwaita settings page for Appearance, Display, VM, Integration, and Setup."""

    def __init__(
        self,
        backend: CoronaBackend,
        *,
        on_config_changed: Callable[[CoronaConfig], None],
        on_toast: Callable[[str], None],
        on_open_shortcuts: Callable[[], None],
        on_open_wizard: Callable[[], None],
    ) -> None:
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self._backend = backend
        self._on_config_changed = on_config_changed
        self._on_toast = on_toast
        self._on_open_shortcuts = on_open_shortcuts
        self._on_open_wizard = on_open_wizard
        self._syncing = False

        page = Adw.PreferencesPage()
        page.set_vexpand(True)
        self.append(page)

        # ---- Group 1: Appearance ----
        appearance_group = Adw.PreferencesGroup(
            title="Appearance",
            description="Follow your desktop color scheme automatically or force Light / Dark mode.",
        )
        page.add(appearance_group)

        self._theme_row = Adw.ComboRow(
            title="Appearance",
            subtitle="Syncs live with your desktop theme when set to Auto (System)",
        )
        self._theme_row.set_model(
            Gtk.StringList.new([THEME_LABELS[k] for k in VALID_THEMES])
        )
        self._theme_row.connect("notify::selected", self._on_any_changed)
        appearance_group.add(self._theme_row)

        # ---- Group 2: Display & Performance ----
        display_group = Adw.PreferencesGroup(
            title="Display &amp; Performance",
            description="Controls resolution cap, HiDPI scaling, and performance telemetry passed to Corona.",
        )
        page.add(display_group)

        self._maxpx_row = Adw.ComboRow(
            title="Display Resolution Cap",
            subtitle="Auto uses 1440p on 4K/5K external monitors and native 2× on 3K laptop panels",
        )
        self._maxpx_row.set_model(
            Gtk.StringList.new([MAXPX_LABELS[k] for k in VALID_MAXPX])
        )
        self._maxpx_row.connect("notify::selected", self._on_any_changed)
        display_group.add(self._maxpx_row)

        self._scale_row = Adw.ComboRow(
            title="HiDPI Scale",
            subtitle="Match the focused Wayland monitor or force a 1× / 2× guest backing scale",
        )
        self._scale_row.set_model(
            Gtk.StringList.new([SCALE_LABELS[k] for k in VALID_SCALE])
        )
        self._scale_row.connect("notify::selected", self._on_any_changed)
        display_group.add(self._scale_row)

        self._hud_row = Adw.SwitchRow(
            title="Performance HUD",
            subtitle="Show frame rate and latency telemetry overlay on macOS windows (--stats)",
        )
        self._hud_row.connect("notify::active", self._on_any_changed)
        display_group.add(self._hud_row)

        # ---- Group 3: VM & Resources ----
        vm_group = Adw.PreferencesGroup(
            title="VM &amp; Resources",
            description="Memory ceiling, idle lifecycle policy, and shared storage preferences.",
        )
        page.add(vm_group)

        ram_adj = Gtk.Adjustment(
            value=float(backend.config.ram_gb),
            lower=float(RAM_GB_MIN),
            upper=float(RAM_GB_MAX),
            step_increment=1.0,
            page_increment=2.0,
        )
        self._ram_row = Adw.SpinRow(
            title="Guest Memory (GiB)",
            subtitle="Target RAM allocation (4–16 GiB) · Dynamic RAM reclamation coming in a future backend update",
            adjustment=ram_adj,
            digits=0,
        )
        self._ram_row.connect("notify::value", self._on_any_changed)
        vm_group.add(self._ram_row)

        self._idle_row = Adw.ComboRow(
            title="Idle Auto-Stop",
            subtitle="Stop the VM after macOS windows remain closed · Automated daemon hook upcoming",
        )
        self._idle_row.set_model(
            Gtk.StringList.new([IDLE_LABELS[m] for m in VALID_IDLE_MINUTES])
        )
        self._idle_row.connect("notify::selected", self._on_any_changed)
        vm_group.add(self._idle_row)

        self._virtiofs_row = Adw.SwitchRow(
            title="Shared Home Folder (virtiofs)",
            subtitle="Mount host folders at /Volumes/CoronaHost · Preview preference pending virtiofs backend",
        )
        self._virtiofs_row.connect("notify::active", self._on_any_changed)
        vm_group.add(self._virtiofs_row)

        # ---- Group 4: Desktop Integration ----
        integ_group = Adw.PreferencesGroup(
            title="Desktop Integration",
            description="Bridge clipboards, URL/file handoff, and Linux desktop launchers.",
        )
        page.add(integ_group)

        self._clipboard_row = Adw.SwitchRow(
            title="Clipboard Sync",
            subtitle="Share plain text two-way between Linux and macOS apps (--clipboard)",
        )
        self._clipboard_row.connect("notify::active", self._on_any_changed)
        integ_group.add(self._clipboard_row)

        self._handoff_row = Adw.SwitchRow(
            title="Linux Link &amp; File Handoff",
            subtitle="Open links and shared files from macOS in your default Linux apps via xdg-open",
        )
        self._handoff_row.connect("notify::active", self._on_any_changed)
        integ_group.add(self._handoff_row)

        self._autosync_row = Adw.SwitchRow(
            title="Auto-Sync App Launchers",
            subtitle="Keep selected macOS .desktop entries updated in your Linux application menu",
        )
        self._autosync_row.connect("notify::active", self._on_any_changed)
        integ_group.add(self._autosync_row)

        shortcuts_row = Adw.ActionRow(use_markup=False)
        shortcuts_row.set_title("Linux App Shortcuts")
        shortcuts_row.set_subtitle(
            "Choose which macOS apps appear in your Linux launcher menu"
        )
        shortcuts_btn = Gtk.Button(label="Choose Apps…", valign=Gtk.Align.CENTER)
        shortcuts_btn.connect("clicked", lambda _b: self._on_open_shortcuts())
        shortcuts_row.add_suffix(shortcuts_btn)
        shortcuts_row.set_activatable_widget(shortcuts_btn)
        integ_group.add(shortcuts_row)

        # ---- Group 5: Setup ----
        setup_group = Adw.PreferencesGroup(
            title="Setup",
            description="Re-run system readiness checks, select a macOS .ipsw image, or review guest permissions.",
        )
        page.add(setup_group)

        wizard_row = Adw.ActionRow(use_markup=False)
        wizard_row.set_title("Setup Wizard")
        wizard_row.set_subtitle("Re-run guided setup and macOS permissions checklist")
        wizard_btn = Gtk.Button(label="Re-run Guided Setup…", valign=Gtk.Align.CENTER)
        wizard_btn.connect("clicked", lambda _b: self._on_open_wizard())
        wizard_row.add_suffix(wizard_btn)
        wizard_row.set_activatable_widget(wizard_btn)
        setup_group.add(wizard_row)

        self.sync_from_config(self._backend.config)

    def sync_from_config(self, config: CoronaConfig) -> None:
        """Populate UI widgets from a CoronaConfig without re-triggering saves."""
        self._syncing = True
        try:
            theme_idx = VALID_THEMES.index(config.theme) if config.theme in VALID_THEMES else 0
            self._theme_row.set_selected(theme_idx)

            maxpx_idx = VALID_MAXPX.index(config.maxpx) if config.maxpx in VALID_MAXPX else 0
            self._maxpx_row.set_selected(maxpx_idx)

            scale_idx = VALID_SCALE.index(config.scale) if config.scale in VALID_SCALE else 0
            self._scale_row.set_selected(scale_idx)

            self._hud_row.set_active(config.hud_enabled)
            self._ram_row.set_value(float(config.ram_gb))

            idle_idx = (
                VALID_IDLE_MINUTES.index(config.idle_stop_minutes)
                if config.idle_stop_minutes in VALID_IDLE_MINUTES
                else VALID_IDLE_MINUTES.index(20)
            )
            self._idle_row.set_selected(idle_idx)
            self._virtiofs_row.set_active(config.virtiofs_home)
            self._clipboard_row.set_active(config.clipboard_sync)
            self._handoff_row.set_active(config.linux_handoff)
            self._autosync_row.set_active(config.auto_sync_launchers)
        finally:
            self._syncing = False

    def _on_any_changed(self, *_args: object) -> None:
        if self._syncing:
            return
        theme_idx = min(self._theme_row.get_selected(), len(VALID_THEMES) - 1)
        maxpx_idx = min(self._maxpx_row.get_selected(), len(VALID_MAXPX) - 1)
        scale_idx = min(self._scale_row.get_selected(), len(VALID_SCALE) - 1)
        idle_idx = min(self._idle_row.get_selected(), len(VALID_IDLE_MINUTES) - 1)

        updated = replace(
            self._backend.config,
            theme=VALID_THEMES[theme_idx],
            maxpx=VALID_MAXPX[maxpx_idx],
            scale=VALID_SCALE[scale_idx],
            hud_enabled=self._hud_row.get_active(),
            ram_gb=int(round(self._ram_row.get_value())),
            idle_stop_minutes=VALID_IDLE_MINUTES[idle_idx],
            virtiofs_home=self._virtiofs_row.get_active(),
            clipboard_sync=self._clipboard_row.get_active(),
            linux_handoff=self._handoff_row.get_active(),
            auto_sync_launchers=self._autosync_row.get_active(),
        )
        try:
            saved = self._backend.save_config(updated)
            self._on_config_changed(saved)
        except OSError as exc:
            self._on_toast(f"Could not save settings: {exc}")
