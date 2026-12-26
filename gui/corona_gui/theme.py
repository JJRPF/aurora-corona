# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Appearance and system color-scheme synchronization for Corona GUI."""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path
from typing import Callable, Mapping

from .config import VALID_THEMES


def _run_gsettings_color_scheme() -> str | None:
    if not shutil.which("gsettings"):
        return None
    try:
        proc = subprocess.run(
            ["gsettings", "get", "org.gnome.desktop.interface", "color-scheme"],
            capture_output=True,
            text=True,
            timeout=1.5,
            check=False,
        )
        if proc.returncode == 0:
            return proc.stdout.strip().strip("'\"")
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def detect_system_prefers_dark(
    *,
    env: Mapping[str, str] | None = None,
    home: Path | None = None,
    gsettings_fn: Callable[[], str | None] | None = None,
) -> bool | None:
    """Fallback system dark-mode detection when the freedesktop portal is unavailable."""
    e = env if env is not None else os.environ

    gtk_theme = (e.get("GTK_THEME") or "").strip().lower()
    if gtk_theme:
        if gtk_theme.endswith(":dark") or "-dark" in gtk_theme:
            return True
        if gtk_theme.endswith(":light") or "-light" in gtk_theme:
            return False

    base_home = home if home is not None else Path.home()
    omarchy_theme_dir = base_home / ".config" / "omarchy" / "current" / "theme"
    if omarchy_theme_dir.is_dir():
        return not (omarchy_theme_dir / "light.mode").exists()

    probe = gsettings_fn if gsettings_fn is not None else _run_gsettings_color_scheme
    val = (probe() or "").strip().lower()
    if "dark" in val:
        return True
    if "light" in val:
        return False
    return None


def resolve_adw_color_scheme_name(
    theme: str,
    *,
    system_supports_color_schemes: bool,
    fallback_prefers_dark: bool | None = None,
) -> str:
    """Resolve theme preference to an Adw.ColorScheme enum member name."""
    norm = (theme or "system").strip().lower()
    if norm not in VALID_THEMES:
        norm = "system"
    if norm == "light":
        return "FORCE_LIGHT"
    if norm == "dark":
        return "FORCE_DARK"
    if system_supports_color_schemes:
        return "DEFAULT"
    if fallback_prefers_dark is True:
        return "PREFER_DARK"
    if fallback_prefers_dark is False:
        return "PREFER_LIGHT"
    return "DEFAULT"


def apply_theme(theme: str, style_manager: object | None = None) -> str:
    """Apply 'system' | 'light' | 'dark' to Adw.StyleManager and return scheme name."""
    import gi

    gi.require_version("Adw", "1")
    from gi.repository import Adw  # noqa: E402

    sm = style_manager if style_manager is not None else Adw.StyleManager.get_default()
    portal_ok = bool(sm.get_system_supports_color_schemes())  # type: ignore[attr-defined]
    fallback = None if portal_ok else detect_system_prefers_dark()
    scheme_name = resolve_adw_color_scheme_name(
        theme,
        system_supports_color_schemes=portal_ok,
        fallback_prefers_dark=fallback,
    )
    scheme = getattr(Adw.ColorScheme, scheme_name, Adw.ColorScheme.DEFAULT)
    sm.set_color_scheme(scheme)  # type: ignore[attr-defined]
    return scheme_name
