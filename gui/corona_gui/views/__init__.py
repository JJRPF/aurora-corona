# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Libadwaita view components for Corona GUI."""

from __future__ import annotations

from .apps import AppsView
from .diagnostics import DiagnosticsView
from .settings import SettingsView
from .shortcuts import ShortcutsDialogView, present_shortcuts_dialog
from .wizard import SetupWizardView, present_wizard_dialog

__all__ = [
    "AppsView",
    "DiagnosticsView",
    "SettingsView",
    "SetupWizardView",
    "ShortcutsDialogView",
    "present_shortcuts_dialog",
    "present_wizard_dialog",
]
