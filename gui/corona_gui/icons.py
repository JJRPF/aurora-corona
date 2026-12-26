# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Real macOS app icon resolution (.png/.svg/.webp, .icns PNG extraction, hicolor, fallback)."""

from __future__ import annotations

import hashlib
import re
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, TYPE_CHECKING

from .config import get_xdg_data_home

if TYPE_CHECKING:
    from .backend import AppEntry

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

# Ordered highest resolution / retina chunk first (matches corona-sync-apps).
ICNS_PNG_CHUNKS: tuple[bytes, ...] = (
    b"ic10",  # 1024x1024
    b"ic09",  # 512x512
    b"ic14",  # 512x512
    b"ic08",  # 256x256
    b"ic13",  # 256x256
    b"ic07",  # 128x128
    b"ic12",  # 64x64
    b"ic11",  # 32x32
    b"icp6",  # 64x64
    b"icp5",  # 32x32
    b"icp4",  # 16x16
)
ICNS_PRIORITY: dict[bytes, int] = {chunk: idx for idx, chunk in enumerate(ICNS_PNG_CHUNKS)}

HICOLOR_PREFERRED_SIZES: tuple[str, ...] = (
    "512x512",
    "256x256",
    "1024x1024",
    "128x128",
    "64x64",
    "48x48",
)
IMAGE_FILE_SUFFIXES: frozenset[str] = frozenset({".png", ".svg", ".webp"})


@dataclass(frozen=True)
class ResolvedIcon:
    """Resolved app icon descriptor (real file, extracted PNG bytes, themed name, or symbolic)."""

    kind: str  # "file" | "bytes" | "theme" | "symbolic"
    path: Path | None = None
    png_bytes: bytes | None = None
    icon_name: str = ""


def slugify(text: str) -> str:
    """Convert a display name or bundle ID into a lowercase slug matching corona-sync-apps."""
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")


def app_icon_slug(name: str, bundle_id: str = "") -> str:
    """Compute the deterministic corona-<slug> base name matching corona-sync-apps."""
    base = slugify(name) or slugify(bundle_id)
    if not base:
        digest = hashlib.sha256(f"{name}\0{bundle_id}".encode("utf-8")).hexdigest()[:8]
        base = f"app-{digest}"
    if base == "desktop":
        b_slug = slugify(bundle_id)
        base = b_slug if b_slug and b_slug != "desktop" else "desktop-app"
    return base


def parse_png_dimensions(data: bytes) -> tuple[int, int] | None:
    """Validate PNG signature and IHDR chunk, returning (width, height)."""
    if len(data) < 24 or not data.startswith(PNG_SIGNATURE):
        return None
    ihdr_len, ihdr_type = struct.unpack(">I4s", data[8:16])
    if ihdr_len != 13 or ihdr_type != b"IHDR":
        return None
    width, height = struct.unpack(">II", data[16:24])
    if width == 0 or height == 0 or width > 65536 or height > 65536:
        return None
    return width, height


def extract_png_from_icns(icns_bytes: bytes) -> tuple[bytes, int, int] | None:
    """Extract the highest-resolution embedded PNG from raw .icns bytes."""
    if len(icns_bytes) < 8 or icns_bytes[:4] != b"icns":
        return None
    declared_len = struct.unpack(">I", icns_bytes[4:8])[0]
    if declared_len < 8:
        return None
    limit = min(declared_len, len(icns_bytes))

    best_key: tuple[int, int, int] | None = None
    best_result: tuple[bytes, int, int] | None = None
    offset = 8
    while offset + 8 <= limit:
        chunk_type = icns_bytes[offset : offset + 4]
        chunk_len = struct.unpack(">I", icns_bytes[offset + 4 : offset + 8])[0]
        if chunk_len < 8 or offset + chunk_len > limit:
            break
        if chunk_type in ICNS_PRIORITY:
            payload = icns_bytes[offset + 8 : offset + chunk_len]
            dims = parse_png_dimensions(payload)
            if dims is not None:
                w, h = dims
                rank = (max(w, h), min(w, h), -ICNS_PRIORITY[chunk_type])
                if best_key is None or rank > best_key:
                    best_key = rank
                    best_result = (payload, w, h)
        offset += chunk_len
    return best_result


def _try_load_explicit_icon(raw_path: str) -> ResolvedIcon | None:
    cleaned = (raw_path or "").strip()
    if not cleaned:
        return None
    path = Path(cleaned).expanduser()
    if not path.is_file():
        return None
    suffix = path.suffix.lower()
    if suffix in IMAGE_FILE_SUFFIXES:
        try:
            if suffix == ".png":
                if parse_png_dimensions(path.read_bytes()) is None:
                    return None
            elif path.stat().st_size <= 0:
                return None
        except OSError:
            return None
        return ResolvedIcon(kind="file", path=path)
    if suffix == ".icns":
        try:
            extracted = extract_png_from_icns(path.read_bytes())
        except OSError:
            return None
        if extracted is not None:
            return ResolvedIcon(kind="bytes", path=path, png_bytes=extracted[0])
    return None


def find_hicolor_icon(icon_name: str, xdg_data_home: Path | None = None) -> Path | None:
    """Search XDG hicolor icon dirs for corona-<slug>.png (or .svg)."""
    data_home = get_xdg_data_home(xdg_data_home)
    icons_root = data_home / "icons"
    hicolor = icons_root / "hicolor"

    if hicolor.is_dir():
        for size in HICOLOR_PREFERRED_SIZES:
            for ext in (".png", ".svg"):
                candidate = hicolor / size / "apps" / f"{icon_name}{ext}"
                if candidate.is_file():
                    return candidate
        for candidate in sorted(hicolor.glob(f"*/apps/{icon_name}.png"), reverse=True):
            if candidate.is_file():
                return candidate

    legacy = icons_root / f"{icon_name}.png"
    if legacy.is_file():
        return legacy
    return None


def resolve_app_icon(
    app: AppEntry,
    *,
    xdg_data_home: Path | None = None,
    theme_has_icon: Callable[[str], bool] | None = None,
) -> ResolvedIcon:
    """Resolve the best available icon for a macOS app, falling back to symbolic."""
    # 1. Explicit local paths on the catalog entry (png/svg/webp/icns)
    for candidate in (app.icon_png, app.icon_path, app.icon_icns, app.icon):
        resolved = _try_load_explicit_icon(candidate)
        if resolved is not None:
            return resolved

    # 2. Hicolor icon installed by corona-sync-apps ($XDG_DATA_HOME/icons/hicolor/.../corona-<slug>.png)
    slug = app_icon_slug(app.name, app.bundle_id)
    hicolor_name = f"corona-{slug}"
    hicolor_path = find_hicolor_icon(hicolor_name, xdg_data_home=xdg_data_home)
    if hicolor_path is not None:
        return ResolvedIcon(kind="file", path=hicolor_path, icon_name=hicolor_name)

    # Also check bundle-suffixed slug variant if bundle_id exists
    if app.bundle_id:
        b_slug = slugify(app.bundle_id)
        if b_slug and b_slug != slug:
            for alt_name in (f"corona-{slug}-{b_slug}", f"corona-{b_slug}"):
                alt_path = find_hicolor_icon(alt_name, xdg_data_home=xdg_data_home)
                if alt_path is not None:
                    return ResolvedIcon(kind="file", path=alt_path, icon_name=alt_name)

    # 3. GTK IconTheme lookup for corona-<slug> or explicit themed icon name
    if theme_has_icon is not None:
        if theme_has_icon(hicolor_name):
            return ResolvedIcon(kind="theme", icon_name=hicolor_name)
        explicit_name = (app.icon or "").strip()
        if explicit_name and "/" not in explicit_name and theme_has_icon(explicit_name):
            return ResolvedIcon(kind="theme", icon_name=explicit_name)

    # 4. Symbolic placeholder fallback
    return ResolvedIcon(kind="symbolic", icon_name=app.symbolic_icon)


def build_app_icon_widget(
    app: AppEntry,
    *,
    size: int = 44,
    xdg_data_home: Path | None = None,
):
    """Build a crisp GTK4 icon widget (real rounded app icon or tinted symbolic badge)."""
    import gi

    gi.require_version("Gtk", "4.0")
    from gi.repository import Gdk, Gio, GLib, Gtk  # noqa: E402

    display = Gdk.Display.get_default()
    icon_theme = Gtk.IconTheme.get_for_display(display) if display is not None else None
    theme_lookup = (lambda name: bool(icon_theme.has_icon(name))) if icon_theme is not None else None

    resolved = resolve_app_icon(
        app,
        xdg_data_home=xdg_data_home,
        theme_has_icon=theme_lookup,
    )

    if resolved.kind in ("file", "bytes"):
        texture = None
        if resolved.kind == "bytes" and resolved.png_bytes:
            try:
                texture = Gdk.Texture.new_from_bytes(GLib.Bytes.new(resolved.png_bytes))
            except GLib.Error:
                texture = None
        elif resolved.kind == "file" and resolved.path is not None:
            if resolved.path.suffix.lower() == ".svg":
                img = Gtk.Image.new_from_file(str(resolved.path))
                img.set_pixel_size(size)
                img.set_size_request(size, size)
                frame = Gtk.Box(halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
                frame.add_css_class("app-real-icon")
                frame.set_size_request(size, size)
                frame.set_overflow(Gtk.Overflow.HIDDEN)
                frame.append(img)
                return frame
            try:
                texture = Gdk.Texture.new_from_file(Gio.File.new_for_path(str(resolved.path)))
            except GLib.Error:
                texture = None

        if texture is not None:
            picture = Gtk.Picture.new_for_paintable(texture)
            picture.set_can_shrink(True)
            picture.set_content_fit(Gtk.ContentFit.COVER)
            picture.set_size_request(size, size)
            frame = Gtk.Box(halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
            frame.add_css_class("app-real-icon")
            frame.set_size_request(size, size)
            frame.set_overflow(Gtk.Overflow.HIDDEN)
            frame.append(picture)
            return frame

    if resolved.kind == "theme" and resolved.icon_name:
        img = Gtk.Image.new_from_icon_name(resolved.icon_name)
        img.set_pixel_size(size)
        img.set_size_request(size, size)
        frame = Gtk.Box(halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        frame.add_css_class("app-real-icon")
        frame.set_size_request(size, size)
        frame.set_overflow(Gtk.Overflow.HIDDEN)
        frame.append(img)
        return frame

    # Symbolic placeholder fallback
    badge = Gtk.Box(
        halign=Gtk.Align.CENTER,
        valign=Gtk.Align.CENTER,
        hexpand=False,
        vexpand=False,
    )
    badge.add_css_class("app-icon-badge")
    badge.set_size_request(size, size)
    img = Gtk.Image.new_from_icon_name(resolved.icon_name or app.symbolic_icon)
    img.set_pixel_size(max(18, int(size * 0.5)))
    img.set_size_request(size, size)
    img.set_halign(Gtk.Align.CENTER)
    img.set_valign(Gtk.Align.CENTER)
    badge.append(img)
    return badge
