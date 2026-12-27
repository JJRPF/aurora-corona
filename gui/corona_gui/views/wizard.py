# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""4-step Setup Wizard usable as both a sidebar page and a modal Adw.Dialog."""

from __future__ import annotations

from dataclasses import replace
from pathlib import Path
from typing import Callable

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gio, GLib, Gtk, Pango  # noqa: E402

from ..backend import CoronaBackend  # noqa: E402
from ..config import CoronaConfig, validate_ipsw_path  # noqa: E402
from ..diagnostics import SystemCheck  # noqa: E402

_STEP_TITLES: tuple[str, ...] = (
    "1. System Checks",
    "2. macOS Image",
    "3. Defaults",
    "4. Permissions",
)

_STATUS_ICON: dict[str, tuple[str, str]] = {
    "ok": ("object-select-symbolic", "success"),
    "warn": ("dialog-warning-symbolic", "warning"),
    "fail": ("dialog-error-symbolic", "error"),
}


class SetupWizardView(Gtk.Box):
    """Guided 4-step Corona setup flow."""

    def __init__(
        self,
        backend: CoronaBackend,
        *,
        on_config_changed: Callable[[CoronaConfig], None],
        on_toast: Callable[[str], None],
        on_complete: Callable[[], None] | None = None,
    ) -> None:
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self._backend = backend
        self._on_config_changed = on_config_changed
        self._on_toast = on_toast
        self._on_complete = on_complete
        self._step_index = 0
        self._check_rows: list[Adw.ActionRow] = []

        # ---- Stepper Header ----
        stepper_box = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL,
            spacing=8,
            halign=Gtk.Align.CENTER,
            margin_top=14,
            margin_bottom=10,
            margin_start=14,
            margin_end=14,
        )
        self.append(stepper_box)

        self._step_buttons: list[Gtk.Button] = []
        for idx, title in enumerate(_STEP_TITLES):
            btn = Gtk.Button(label=title)
            btn.add_css_class("flat")
            btn.add_css_class("step-chip")
            btn.connect("clicked", lambda _b, target=idx: self.set_step(target))
            stepper_box.append(btn)
            self._step_buttons.append(btn)

        self.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))

        # ---- Step Stack ----
        scrolled = Gtk.ScrolledWindow(
            hscrollbar_policy=Gtk.PolicyType.NEVER,
            vscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
            vexpand=True,
        )
        self.append(scrolled)

        clamp = Adw.Clamp(
            maximum_size=780,
            margin_top=18,
            margin_bottom=20,
            margin_start=18,
            margin_end=18,
        )
        scrolled.set_child(clamp)

        self._stack = Gtk.Stack(
            transition_type=Gtk.StackTransitionType.SLIDE_LEFT_RIGHT,
            vhomogeneous=False,
        )
        clamp.set_child(self._stack)

        self._stack.add_named(self._build_step1_checks(), "step-0")
        self._stack.add_named(self._build_step2_ipsw(), "step-1")
        self._stack.add_named(self._build_step3_defaults(), "step-2")
        self._stack.add_named(self._build_step4_provisioning(), "step-3")

        # ---- Bottom Navigation Bar ----
        self.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))
        footer = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL,
            spacing=12,
            margin_top=12,
            margin_bottom=12,
            margin_start=18,
            margin_end=18,
        )
        self.append(footer)

        self._back_btn = Gtk.Button(label="Previous")
        self._back_btn.add_css_class("pill")
        self._back_btn.connect("clicked", self._on_prev_clicked)
        footer.append(self._back_btn)

        self._step_caption = Gtk.Label(label="Step 1 of 4", hexpand=True)
        self._step_caption.add_css_class("dim-label")
        footer.append(self._step_caption)

        self._next_btn = Gtk.Button(label="Next")
        self._next_btn.add_css_class("suggested-action")
        self._next_btn.add_css_class("pill")
        self._next_btn.connect("clicked", self._on_next_clicked)
        footer.append(self._next_btn)

        self.refresh_checks()
        self.sync_from_config(self._backend.config)
        self.set_step(0)

    def _build_step1_checks(self) -> Gtk.Widget:
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)

        intro = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        title = Gtk.Label(label="Welcome to Corona", xalign=0.0)
        title.add_css_class("title-2")
        intro.append(title)
        desc = Gtk.Label(
            label=(
                "Corona runs macOS inside a KVM virtual machine on Apple Silicon Linux and tiles "
                "macOS apps natively on your Wayland desktop. Linux owns your hardware and macOS "
                "remains unmodified with System Integrity Protection enabled."
            ),
            xalign=0.0,
            wrap=True,
        )
        desc.add_css_class("dim-label")
        intro.append(desc)
        box.append(intro)

        self._checks_group = Adw.PreferencesGroup(
            title="System Readiness Checks",
            description="Corona verifies KVM, Wayland, Reims, storage, and memory before provisioning.",
        )
        recheck_btn = Gtk.Button(label="Re-check")
        recheck_btn.add_css_class("flat")
        recheck_btn.connect("clicked", lambda _b: self.refresh_checks())
        self._checks_group.set_header_suffix(recheck_btn)
        box.append(self._checks_group)

        return box

    def _build_step2_ipsw(self) -> Gtk.Widget:
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)

        title = Gtk.Label(label="Select Your macOS Restore Image", xalign=0.0)
        title.add_css_class("title-2")
        box.append(title)

        desc = Gtk.Label(
            label=(
                "Bring your own Apple macOS .ipsw restore image obtained for your Mac. "
                "Corona never ships, embeds, or links to Apple firmware or disk images."
            ),
            xalign=0.0,
            wrap=True,
        )
        desc.add_css_class("dim-label")
        box.append(desc)

        group = Adw.PreferencesGroup(title="Restore Image (.ipsw)")
        box.append(group)

        self._ipsw_row = Adw.ActionRow(use_markup=False)
        self._ipsw_row.set_title("No .ipsw file selected")
        self._ipsw_row.set_subtitle("Choose a local .ipsw file on your disk")
        self._ipsw_icon = Gtk.Image.new_from_icon_name("drive-optical-symbolic")
        self._ipsw_row.add_prefix(self._ipsw_icon)

        btn_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8, valign=Gtk.Align.CENTER)
        choose_btn = Gtk.Button(label="Choose .ipsw…")
        choose_btn.add_css_class("suggested-action")
        choose_btn.connect("clicked", self._on_choose_ipsw_clicked)
        btn_box.append(choose_btn)

        clear_btn = Gtk.Button(label="Clear")
        clear_btn.add_css_class("flat")
        clear_btn.connect("clicked", self._on_clear_ipsw_clicked)
        btn_box.append(clear_btn)

        self._ipsw_row.add_suffix(btn_box)
        group.add(self._ipsw_row)

        self._ipsw_status_label = Gtk.Label(
            label="Select a readable .ipsw file to validate it before VM creation.",
            xalign=0.0,
            wrap=True,
        )
        self._ipsw_status_label.add_css_class("dim-label")
        box.append(self._ipsw_status_label)

        return box

    def _build_step3_defaults(self) -> Gtk.Widget:
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)

        title = Gtk.Label(label="Recommended Defaults", xalign=0.0)
        title.add_css_class("title-2")
        box.append(title)

        desc = Gtk.Label(
            label=(
                "These defaults balance crisp display output, seamless Linux desktop integration, "
                "and low idle resource usage. You can change any of them later in Settings."
            ),
            xalign=0.0,
            wrap=True,
        )
        desc.add_css_class("dim-label")
        box.append(desc)

        group = Adw.PreferencesGroup(title="Everyday Experience")
        apply_btn = Gtk.Button(label="Restore Recommended")
        apply_btn.add_css_class("flat")
        apply_btn.connect("clicked", self._on_apply_recommended_clicked)
        group.set_header_suffix(apply_btn)
        box.append(group)

        self._w_clip = Adw.SwitchRow(
            title="Clipboard Sync",
            subtitle="Share plain text between Linux and macOS (Recommended: ON)",
        )
        self._w_clip.connect("notify::active", self._on_wizard_defaults_toggled)
        group.add(self._w_clip)

        self._w_handoff = Adw.SwitchRow(
            title="Linux Link &amp; File Handoff",
            subtitle="Open links and shared files in your default Linux apps (Recommended: ON)",
        )
        self._w_handoff.connect("notify::active", self._on_wizard_defaults_toggled)
        group.add(self._w_handoff)

        self._w_sync = Adw.SwitchRow(
            title="Auto-Sync Linux Launchers",
            subtitle="Expose macOS apps in your Linux launcher menu (Recommended: ON)",
        )
        self._w_sync.connect("notify::active", self._on_wizard_defaults_toggled)
        group.add(self._w_sync)

        preset_group = Adw.PreferencesGroup(title="Performance &amp; Power Preset")
        box.append(preset_group)

        self._w_display_row = Adw.ActionRow(use_markup=False)
        self._w_display_row.set_title("Display Scaling Preset")
        self._w_display_row.set_subtitle(
            "Auto — 1440p cap on 4K/5K external monitors, native 2× on 3K laptops"
        )
        self._w_display_row.add_prefix(Gtk.Image.new_from_icon_name("video-display-symbolic"))
        preset_group.add(self._w_display_row)

        self._w_idle_row = Adw.ActionRow(use_markup=False)
        self._w_idle_row.set_title("Idle Auto-Stop")
        self._w_idle_row.set_subtitle("20 minutes after the last macOS window closes")
        self._w_idle_row.add_prefix(Gtk.Image.new_from_icon_name("alarm-symbolic"))
        preset_group.add(self._w_idle_row)

        return box

    def _build_step4_provisioning(self) -> Gtk.Widget:
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)

        title = Gtk.Label(label="Provisioning & macOS Permissions", xalign=0.0)
        title.add_css_class("title-2")
        box.append(title)

        desc = Gtk.Label(
            label=(
                "Complete these one-time steps to connect your macOS guest with Corona. "
                "Check off each item as you go."
            ),
            xalign=0.0,
            wrap=True,
        )
        desc.add_css_class("dim-label")
        box.append(desc)

        group = Adw.PreferencesGroup(title="Setup Checklist")
        box.append(group)

        steps = (
            (
                "1. Create macOS VM",
                "Initialize the VM disk with reims-ctl using your selected .ipsw image and finish macOS first-boot setup.",
            ),
            (
                "2. Install CoronaAgent.app",
                "Place the signed CoronaAgent.app helper inside macOS so windows, menus, and app catalogs stay connected.",
            ),
            (
                "3. Grant Screen Recording & Accessibility",
                "In macOS System Settings → Privacy & Security, enable Screen Recording and Accessibility for CoronaAgent.",
            ),
            (
                "4. Ready to Launch",
                "Click Complete Setup below to return to the Apps view and launch your first macOS window.",
            ),
        )
        self._checklist_boxes: list[Gtk.CheckButton] = []
        for idx, (st_title, st_sub) in enumerate(steps):
            row = Adw.ActionRow(use_markup=False)
            row.set_title(st_title)
            row.set_subtitle(st_sub)
            chk = Gtk.CheckButton(valign=Gtk.Align.CENTER)
            if self._backend.is_demo and idx < 3:
                chk.set_active(True)
            row.add_prefix(chk)
            row.set_activatable_widget(chk)
            group.add(row)
            self._checklist_boxes.append(chk)

        return box

    def refresh_checks(self) -> None:
        for row in self._check_rows:
            self._checks_group.remove(row)
        self._check_rows.clear()

        checks: list[SystemCheck] = self._backend.probe_checks()
        for chk in checks:
            row = Adw.ActionRow(use_markup=False)
            row.set_title(chk.title)
            row.set_subtitle(chk.detail)
            icon_name, css_cls = _STATUS_ICON.get(chk.status, ("dialog-information-symbolic", ""))
            icon = Gtk.Image.new_from_icon_name(icon_name)
            if css_cls:
                icon.add_css_class(css_cls)
            row.add_prefix(icon)

            badge = Gtk.Label(label=chk.summary, ellipsize=Pango.EllipsizeMode.END)
            badge.add_css_class("caption")
            if css_cls:
                badge.add_css_class(css_cls)
            row.add_suffix(badge)

            self._checks_group.add(row)
            self._check_rows.append(row)

    def sync_from_config(self, config: CoronaConfig) -> None:
        self._updating = True
        try:
            self._w_clip.set_active(config.clipboard_sync)
            self._w_handoff.set_active(config.linux_handoff)
            self._w_sync.set_active(config.auto_sync_launchers)
            self._w_display_row.set_subtitle(config.display_preset_badge())
            idle_desc = (
                f"{config.idle_stop_minutes} minutes after the last macOS window closes"
                if config.idle_stop_minutes
                else "Disabled (VM remains running until stopped manually)"
            )
            self._w_idle_row.set_subtitle(idle_desc)
            self._update_ipsw_display(config.ipsw_path)
        finally:
            self._updating = False

    def _update_ipsw_display(self, path_str: str) -> None:
        for cls in ("success", "warning", "error"):
            self._ipsw_icon.remove_css_class(cls)
        if not path_str:
            self._ipsw_row.set_title("No .ipsw file selected")
            self._ipsw_row.set_subtitle("Choose a local Apple macOS .ipsw restore image")
            self._ipsw_status_label.set_label(
                "Select a readable .ipsw file to validate it before VM creation."
            )
            return

        ok, msg = validate_ipsw_path(path_str)
        self._ipsw_row.set_title(Path(path_str).name)
        self._ipsw_row.set_subtitle(msg)
        self._ipsw_icon.add_css_class("success" if ok else "warning")
        self._ipsw_status_label.set_label(msg)

    def set_step(self, index: int) -> None:
        self._step_index = max(0, min(len(_STEP_TITLES) - 1, index))
        self._stack.set_visible_child_name(f"step-{self._step_index}")
        for idx, btn in enumerate(self._step_buttons):
            if idx == self._step_index:
                btn.add_css_class("step-chip-active")
            else:
                btn.remove_css_class("step-chip-active")
        self._back_btn.set_sensitive(self._step_index > 0)
        self._step_caption.set_label(f"Step {self._step_index + 1} of {len(_STEP_TITLES)}")
        self._next_btn.set_label(
            "Complete Setup" if self._step_index == len(_STEP_TITLES) - 1 else "Next"
        )

    def _on_prev_clicked(self, _btn: Gtk.Button) -> None:
        self.set_step(self._step_index - 1)

    def _on_next_clicked(self, _btn: Gtk.Button) -> None:
        if self._step_index < len(_STEP_TITLES) - 1:
            self.set_step(self._step_index + 1)
            return
        updated = replace(self._backend.config, setup_completed=True)
        try:
            saved = self._backend.save_config(updated)
            self._on_config_changed(saved)
            self._on_toast("Corona setup saved")
        except OSError as exc:
            self._on_toast(f"Could not save setup state: {exc}")
        if self._on_complete is not None:
            self._on_complete()

    def _on_choose_ipsw_clicked(self, _btn: Gtk.Button) -> None:
        dialog = Gtk.FileDialog(title="Select Apple macOS Restore Image (.ipsw)")
        ipsw_filter = Gtk.FileFilter()
        ipsw_filter.set_name("Apple Restore Images (*.ipsw)")
        ipsw_filter.add_pattern("*.ipsw")
        ipsw_filter.add_pattern("*.IPSW")
        filters = Gio.ListStore.new(Gtk.FileFilter)
        filters.append(ipsw_filter)
        dialog.set_filters(filters)
        dialog.set_default_filter(ipsw_filter)

        root_win = self.get_root()
        parent = root_win if isinstance(root_win, Gtk.Window) else None
        dialog.open(parent, None, self._on_ipsw_file_chosen)

    def _on_ipsw_file_chosen(self, dialog: Gtk.FileDialog, result: Gio.AsyncResult) -> None:
        try:
            gfile = dialog.open_finish(result)
        except GLib.Error:
            return
        if gfile is None:
            return
        selected = gfile.get_path() or ""
        ok, msg = validate_ipsw_path(selected)
        self._update_ipsw_display(selected)
        if not ok:
            self._on_toast(msg)
            return
        updated = replace(self._backend.config, ipsw_path=selected)
        try:
            saved = self._backend.save_config(updated)
            self._on_config_changed(saved)
            self._on_toast("Restore image validated and saved")
        except OSError as exc:
            self._on_toast(f"Could not save restore image path: {exc}")

    def _on_clear_ipsw_clicked(self, _btn: Gtk.Button) -> None:
        updated = replace(self._backend.config, ipsw_path="")
        try:
            saved = self._backend.save_config(updated)
            self._on_config_changed(saved)
            self._update_ipsw_display("")
        except OSError as exc:
            self._on_toast(f"Could not update config: {exc}")

    def _on_apply_recommended_clicked(self, _btn: Gtk.Button) -> None:
        rec = CoronaConfig.recommended_defaults(
            ipsw_path=self._backend.config.ipsw_path,
            setup_completed=self._backend.config.setup_completed,
        )
        try:
            saved = self._backend.save_config(rec)
            self.sync_from_config(saved)
            self._on_config_changed(saved)
            self._on_toast("Recommended defaults applied")
        except OSError as exc:
            self._on_toast(f"Could not save defaults: {exc}")

    def _on_wizard_defaults_toggled(self, *_args: object) -> None:
        if getattr(self, "_updating", False):
            return
        updated = replace(
            self._backend.config,
            clipboard_sync=self._w_clip.get_active(),
            linux_handoff=self._w_handoff.get_active(),
            auto_sync_launchers=self._w_sync.get_active(),
        )
        try:
            saved = self._backend.save_config(updated)
            self._on_config_changed(saved)
        except OSError as exc:
            self._on_toast(f"Could not save setting: {exc}")


def present_wizard_dialog(
    parent: Gtk.Widget,
    backend: CoronaBackend,
    *,
    on_config_changed: Callable[[CoronaConfig], None],
    on_toast: Callable[[str], None],
    initial_step: int = 1,
) -> Adw.Dialog:
    """Present the Setup Wizard inside a modal Adw.Dialog."""
    dialog = Adw.Dialog(
        title="Corona Setup Wizard",
        content_width=760,
        content_height=610,
    )
    toolbar_view = Adw.ToolbarView()
    toolbar_view.add_top_bar(Adw.HeaderBar())
    wizard = SetupWizardView(
        backend,
        on_config_changed=on_config_changed,
        on_toast=on_toast,
        on_complete=lambda: dialog.close(),
    )
    if 1 <= initial_step <= 4:
        wizard.set_step(initial_step - 1)
    toolbar_view.set_content(wizard)
    dialog.set_child(toolbar_view)
    dialog.present(parent)
    return dialog
