# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Atomic, schema-versioned configuration management for Corona GUI."""

from __future__ import annotations

import json
import os
import tempfile
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1

VALID_THEMES: tuple[str, ...] = ("system", "light", "dark")
VALID_MAXPX: tuple[str, ...] = ("auto", "0", "2560", "3200", "3840")
VALID_SCALE: tuple[str, ...] = ("auto", "1", "2")
VALID_NOCOPY: tuple[str, ...] = ("fast", "on", "off")
VALID_IDLE_MINUTES: tuple[int, ...] = (0, 10, 20, 30, 60)
VALID_IDLE_PAUSE_MINUTES: tuple[int, ...] = (0, 5, 15, 30)
VALID_DISPLAY_QUALITY: tuple[str, ...] = ("native_hidpi", "balanced_3k", "fast_1440p")
RAM_GB_MIN = 4
RAM_GB_MAX = 16

DEFAULT_SHARED_FOLDER = "~/Downloads"
DEFAULT_GUEST_SHARED_ROOT = "/Volumes/CoronaHost"

THEME_LABELS: dict[str, str] = {
    "system": "Auto (System)",
    "light": "Light",
    "dark": "Dark",
}

DISPLAY_QUALITY_LABELS: dict[str, str] = {
    "native_hidpi": "Native HiDPI 2×",
    "balanced_3k": "Balanced 3K",
    "fast_1440p": "Fast 1440p",
}

DISPLAY_QUALITY_SETTINGS: dict[str, tuple[str, str]] = {
    "native_hidpi": ("0", "2"),
    "balanced_3k": ("3200", "auto"),
    "fast_1440p": ("2560", "auto"),
}

MAXPX_LABELS: dict[str, str] = {
    "auto": "Auto",
    "0": "Native",
    "2560": "2560 px",
    "3200": "3200 px",
    "3840": "3840 px",
}

MAXPX_BADGES: dict[str, str] = {
    "auto": "Auto · 1440p on 4K/5K",
    "0": "Native",
    "2560": "2560px Cap",
    "3200": "3200px Cap",
    "3840": "3840px (4K)",
}

SCALE_LABELS: dict[str, str] = {
    "auto": "Auto",
    "1": "1× Standard",
    "2": "2× HiDPI",
}

NOCOPY_LABELS: dict[str, str] = {
    "fast": "Fast",
    "on": "Standard",
    "off": "Off (Copy)",
}

IDLE_LABELS: dict[int, str] = {
    0: "Off",
    10: "10 min",
    20: "20 min",
    30: "30 min",
    60: "60 min",
}

IDLE_PAUSE_LABELS: dict[int, str] = {
    0: "Off",
    5: "5m",
    15: "15m",
    30: "30m",
}

# Built-in stock macOS apps excluded from Linux shortcuts by default (still user-selectable).
STOCK_APPLE_BUNDLE_IDS: frozenset[str] = frozenset(
    {
        "com.apple.safari",
        "com.apple.mail",
        "com.apple.preview",
        "com.apple.textedit",
        "com.apple.notes",
        "com.apple.ical",
        "com.apple.finder",
        "com.apple.systempreferences",
        "com.apple.calculator",
        "com.apple.terminal",
        "com.apple.reminders",
        "com.apple.addressbook",
        "com.apple.mobilesms",
        "com.apple.facetime",
        "com.apple.maps",
        "com.apple.weather",
        "com.apple.stocks",
        "com.apple.news",
        "com.apple.photos",
        "com.apple.music",
        "com.apple.tv",
        "com.apple.podcasts",
        "com.apple.ibooksx",
        "com.apple.clock",
        "com.apple.freeform",
        "com.apple.home",
        "com.apple.chess",
        "com.apple.stickies",
        "com.apple.fontbook",
        "com.apple.diskutility",
        "com.apple.activitymonitor",
        "com.apple.console",
        "com.apple.screenshot.launcher",
        "com.apple.automator",
        "com.apple.quicktimeplayerx",
        "com.apple.voicememos",
        "com.apple.dictionary",
        "com.apple.appstore",
        "com.apple.photobooth",
        "com.apple.shortcuts",
        "com.apple.tips",
        "com.apple.passwords",
    }
)

STOCK_APPLE_APP_NAMES: frozenset[str] = frozenset(
    {
        "safari",
        "mail",
        "preview",
        "textedit",
        "notes",
        "calendar",
        "finder",
        "system settings",
        "system preferences",
        "calculator",
        "terminal",
        "reminders",
        "contacts",
        "messages",
        "facetime",
        "maps",
        "weather",
        "stocks",
        "news",
        "photos",
        "music",
        "tv",
        "podcasts",
        "books",
        "clock",
        "freeform",
        "home",
        "chess",
        "stickies",
        "font book",
        "disk utility",
        "activity monitor",
        "console",
        "screenshot",
        "automator",
        "quicktime player",
        "voice memos",
        "dictionary",
        "app store",
        "photo booth",
        "shortcuts",
        "tips",
        "passwords",
    }
)


def _coerce_bool(value: Any, default: bool) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return bool(value)
    if isinstance(value, str):
        low = value.strip().lower()
        if low in ("1", "true", "yes", "on"):
            return True
        if low in ("0", "false", "no", "off"):
            return False
    return default


def _coerce_theme(value: Any, default: str = "system") -> str:
    if value is None:
        return default
    raw = str(value).strip().lower()
    if raw == "auto":
        raw = "system"
    if raw in VALID_THEMES:
        return raw
    return default


def _coerce_maxpx(value: Any, default: str = "auto") -> str:
    if value is None:
        return default
    raw = str(value).strip().lower()
    if raw == "native":
        raw = "0"
    if raw in VALID_MAXPX:
        return raw
    return default


def _coerce_scale(value: Any, default: str = "auto") -> str:
    if value is None:
        return default
    raw = str(value).strip().lower()
    if raw in VALID_SCALE:
        return raw
    return default


def _coerce_nocopy(value: Any, default: str = "fast") -> str:
    if value is None:
        return default
    if isinstance(value, bool):
        return "on" if value else "off"
    raw = str(value).strip().lower()
    if raw == "fast":
        return "fast"
    if raw in ("on", "1", "true", "nocopy"):
        return "on"
    if raw in ("off", "0", "false", "copy"):
        return "off"
    return default


def infer_display_quality(maxpx: str, scale: str) -> str:
    """Infer the closest Seamless Mode display quality preset from maxpx/scale."""
    m = _coerce_maxpx(maxpx)
    s = _coerce_scale(scale)
    if m == "0" and s == "2":
        return "native_hidpi"
    if m in ("3200", "3840"):
        return "balanced_3k"
    return "fast_1440p"


def _coerce_display_quality(value: Any, maxpx: str, scale: str) -> str:
    if value is not None:
        raw = str(value).strip().lower()
        if raw in VALID_DISPLAY_QUALITY:
            return raw
    return infer_display_quality(maxpx, scale)


def _coerce_ram_gb(value: Any, default: int = 8) -> int:
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        return default
    return max(RAM_GB_MIN, min(RAM_GB_MAX, parsed))


def _coerce_idle_minutes(value: Any, default: int = 20) -> int:
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        return default
    if parsed in VALID_IDLE_MINUTES:
        return parsed
    return min(VALID_IDLE_MINUTES, key=lambda opt: abs(opt - parsed))


def _coerce_idle_pause_minutes(value: Any, default: int = 15) -> int:
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        return default
    if parsed in VALID_IDLE_PAUSE_MINUTES:
        return parsed
    return min(VALID_IDLE_PAUSE_MINUTES, key=lambda opt: abs(opt - parsed))


def _coerce_shared_folder_path(value: Any, default: str = DEFAULT_SHARED_FOLDER) -> str:
    if not isinstance(value, str):
        return default
    cleaned = value.strip()
    return cleaned if cleaned else default


def _coerce_shortcut_apps(value: Any) -> list[str] | None:
    if value is None:
        return None
    if not isinstance(value, list):
        return None
    seen: set[str] = set()
    cleaned: list[str] = []
    for item in value:
        if not isinstance(item, str):
            continue
        val = item.strip()
        if val and val not in seen:
            seen.add(val)
            cleaned.append(val)
    return cleaned


def format_display_path(path_str: str, home: Path | None = None) -> str:
    """Shorten a home-rooted path to ~/... for clean, privacy-friendly display."""
    cleaned = (path_str or "").strip() or DEFAULT_SHARED_FOLDER
    if cleaned.startswith("~"):
        return cleaned
    base = home if home is not None else Path.home()
    try:
        rel = Path(cleaned).resolve().relative_to(base.resolve())
        return "~" if str(rel) == "." else f"~/{rel.as_posix()}"
    except (ValueError, OSError):
        return cleaned


@dataclass
class CoronaConfig:
    """User preferences persisted in ~/.config/corona/config.json."""

    schema_version: int = SCHEMA_VERSION
    # Appearance
    theme: str = "system"
    # Display & Performance
    display_quality: str = "fast_1440p"
    maxpx: str = "auto"
    scale: str = "auto"
    nocopy: str = "fast"
    hud_enabled: bool = False
    # VM & Resources
    ram_gb: int = 8
    idle_pause_minutes: int = 15
    idle_stop_minutes: int = 20
    virtiofs_home: bool = False
    shared_folder_path: str = DEFAULT_SHARED_FOLDER
    # Desktop Integration
    clipboard_sync: bool = True
    linux_handoff: bool = True
    auto_sync_launchers: bool = True
    shortcut_apps: list[str] | None = None
    shortcut_apps_configured: bool = False
    # Setup
    ipsw_path: str = ""
    setup_completed: bool = False

    def normalized(self) -> CoronaConfig:
        """Return a copy with all fields validated and clamped."""
        shortcuts = _coerce_shortcut_apps(self.shortcut_apps)
        configured = _coerce_bool(self.shortcut_apps_configured, shortcuts is not None)
        maxpx = _coerce_maxpx(self.maxpx)
        scale = _coerce_scale(self.scale)
        return CoronaConfig(
            schema_version=SCHEMA_VERSION,
            theme=_coerce_theme(self.theme),
            display_quality=_coerce_display_quality(self.display_quality, maxpx, scale),
            maxpx=maxpx,
            scale=scale,
            nocopy=_coerce_nocopy(self.nocopy),
            hud_enabled=_coerce_bool(self.hud_enabled, False),
            ram_gb=_coerce_ram_gb(self.ram_gb, 8),
            idle_pause_minutes=_coerce_idle_pause_minutes(self.idle_pause_minutes, 15),
            idle_stop_minutes=_coerce_idle_minutes(self.idle_stop_minutes, 20),
            virtiofs_home=_coerce_bool(self.virtiofs_home, False),
            shared_folder_path=_coerce_shared_folder_path(self.shared_folder_path),
            clipboard_sync=_coerce_bool(self.clipboard_sync, True),
            linux_handoff=_coerce_bool(self.linux_handoff, True),
            auto_sync_launchers=_coerce_bool(self.auto_sync_launchers, True),
            shortcut_apps=shortcuts,
            shortcut_apps_configured=configured,
            ipsw_path=str(self.ipsw_path).strip() if isinstance(self.ipsw_path, str) else "",
            setup_completed=_coerce_bool(self.setup_completed, False),
        )

    def with_display_quality(self, preset: str) -> CoronaConfig:
        """Return a copy with display_quality and its matching maxpx/scale applied."""
        key = preset.strip().lower() if isinstance(preset, str) else "fast_1440p"
        if key not in DISPLAY_QUALITY_SETTINGS:
            key = "fast_1440p"
        maxpx, scale = DISPLAY_QUALITY_SETTINGS[key]
        return replace(self, display_quality=key, maxpx=maxpx, scale=scale).normalized()

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> CoronaConfig:
        """Construct a validated CoronaConfig from a JSON mapping."""
        if not isinstance(data, dict):
            return cls()
        defaults = cls()
        shortcuts = _coerce_shortcut_apps(data.get("shortcut_apps"))
        configured = _coerce_bool(
            data.get("shortcut_apps_configured"),
            shortcuts is not None,
        )
        maxpx = _coerce_maxpx(data.get("maxpx"), defaults.maxpx)
        scale = _coerce_scale(data.get("scale"), defaults.scale)
        raw_nocopy = data["nocopy"] if "nocopy" in data else data.get("speed")
        return cls(
            schema_version=SCHEMA_VERSION,
            theme=_coerce_theme(data.get("theme"), defaults.theme),
            display_quality=_coerce_display_quality(data.get("display_quality"), maxpx, scale),
            maxpx=maxpx,
            scale=scale,
            nocopy=_coerce_nocopy(raw_nocopy, defaults.nocopy),
            hud_enabled=_coerce_bool(data.get("hud_enabled"), defaults.hud_enabled),
            ram_gb=_coerce_ram_gb(data.get("ram_gb"), defaults.ram_gb),
            idle_pause_minutes=_coerce_idle_pause_minutes(
                data.get("idle_pause_minutes"), defaults.idle_pause_minutes
            ),
            idle_stop_minutes=_coerce_idle_minutes(
                data.get("idle_stop_minutes"), defaults.idle_stop_minutes
            ),
            virtiofs_home=_coerce_bool(data.get("virtiofs_home"), defaults.virtiofs_home),
            shared_folder_path=_coerce_shared_folder_path(
                data.get("shared_folder_path"), defaults.shared_folder_path
            ),
            clipboard_sync=_coerce_bool(data.get("clipboard_sync"), defaults.clipboard_sync),
            linux_handoff=_coerce_bool(data.get("linux_handoff"), defaults.linux_handoff),
            auto_sync_launchers=_coerce_bool(
                data.get("auto_sync_launchers"), defaults.auto_sync_launchers
            ),
            shortcut_apps=shortcuts,
            shortcut_apps_configured=configured,
            ipsw_path=(
                str(data.get("ipsw_path", "")).strip()
                if isinstance(data.get("ipsw_path"), str)
                else ""
            ),
            setup_completed=_coerce_bool(
                data.get("setup_completed"), defaults.setup_completed
            ),
        )

    @classmethod
    def recommended_defaults(
        cls,
        *,
        ipsw_path: str = "",
        setup_completed: bool = False,
        theme: str = "system",
    ) -> CoronaConfig:
        """Return Corona's recommended default configuration."""
        return cls(
            schema_version=SCHEMA_VERSION,
            theme=_coerce_theme(theme),
            display_quality="fast_1440p",
            maxpx="auto",
            scale="auto",
            nocopy="fast",
            hud_enabled=False,
            ram_gb=8,
            idle_pause_minutes=15,
            idle_stop_minutes=20,
            virtiofs_home=False,
            shared_folder_path=DEFAULT_SHARED_FOLDER,
            clipboard_sync=True,
            linux_handoff=True,
            auto_sync_launchers=True,
            shortcut_apps=None,
            shortcut_apps_configured=False,
            ipsw_path=ipsw_path,
            setup_completed=setup_completed,
        )

    def to_dict(self) -> dict[str, Any]:
        """Serialize to a clean JSON-ready dictionary."""
        return asdict(self.normalized())

    def display_preset_badge(self) -> str:
        """Short label summarizing the active display & scaling preset."""
        if (self.maxpx, self.scale) == DISPLAY_QUALITY_SETTINGS.get(self.display_quality):
            parts = [DISPLAY_QUALITY_LABELS.get(self.display_quality, self.display_quality)]
        else:
            base = MAXPX_BADGES.get(self.maxpx, self.maxpx)
            parts = [base]
            if self.scale == "1":
                parts.append("1×")
            elif self.scale == "2":
                parts.append("2× HiDPI")
        if self.hud_enabled:
            parts.append("HUD")
        return " · ".join(parts)

    def safe_summary(self) -> dict[str, Any]:
        """Return a privacy-safe configuration summary for diagnostics."""
        return {
            "schema_version": self.schema_version,
            "theme": self.theme,
            "display_quality": self.display_quality,
            "maxpx": self.maxpx,
            "scale": self.scale,
            "nocopy": self.nocopy,
            "hud_enabled": self.hud_enabled,
            "ram_gb": self.ram_gb,
            "idle_pause_minutes": self.idle_pause_minutes,
            "idle_stop_minutes": self.idle_stop_minutes,
            "virtiofs_home": self.virtiofs_home,
            "shared_folder_configured": bool(self.shared_folder_path),
            "clipboard_sync": self.clipboard_sync,
            "linux_handoff": self.linux_handoff,
            "auto_sync_launchers": self.auto_sync_launchers,
            "shortcut_apps_configured": self.shortcut_apps_configured,
            "shortcut_apps_count": len(self.shortcut_apps) if self.shortcut_apps is not None else None,
            "ipsw_configured": bool(self.ipsw_path),
            "setup_completed": self.setup_completed,
        }


def should_show_header_setup_button(config: CoronaConfig) -> bool:
    """Show the top-bar Guided Setup CTA only before initial setup completes."""
    return not bool(config.setup_completed)


def get_config_dir(override: Path | str | None = None) -> Path:
    """Resolve Corona's XDG configuration directory."""
    if override is not None:
        return Path(override).expanduser()
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    if xdg:
        return Path(xdg).expanduser() / "corona"
    return Path.home() / ".config" / "corona"


def get_config_path(override: Path | str | None = None) -> Path:
    """Resolve the path to ~/.config/corona/config.json (or $CORONA_CONFIG_FILE / $CORONA_CONFIG)."""
    if override is not None:
        p = Path(override).expanduser()
        return p if p.suffix == ".json" else p / "config.json"
    env_cfg = (
        os.environ.get("CORONA_CONFIG_FILE", "").strip()
        or os.environ.get("CORONA_CONFIG", "").strip()
    )
    if env_cfg:
        return Path(env_cfg).expanduser()
    return get_config_dir() / "config.json"


def get_xdg_data_home(override: Path | str | None = None) -> Path:
    """Resolve XDG_DATA_HOME (defaults to ~/.local/share)."""
    if override is not None:
        return Path(override).expanduser()
    xdg = os.environ.get("XDG_DATA_HOME", "").strip()
    if xdg:
        return Path(xdg).expanduser()
    return Path.home() / ".local" / "share"


def get_data_dir(override: Path | str | None = None) -> Path:
    """Resolve Corona's XDG data directory (~/.local/share/corona)."""
    if override is not None:
        return Path(override).expanduser()
    return get_xdg_data_home() / "corona"


def get_cache_dir(override: Path | str | None = None) -> Path:
    """Resolve Corona's XDG cache directory (~/.cache/corona)."""
    if override is not None:
        return Path(override).expanduser()
    xdg = os.environ.get("XDG_CACHE_HOME", "").strip()
    if xdg:
        return Path(xdg).expanduser() / "corona"
    return Path.home() / ".cache" / "corona"


def load_config(path: Path | str | None = None) -> CoronaConfig:
    """Load config.json, returning safe defaults if missing or malformed."""
    cfg_path = get_config_path(path)
    if not cfg_path.is_file():
        return CoronaConfig()
    try:
        raw = cfg_path.read_text(encoding="utf-8")
        if not raw.strip():
            return CoronaConfig()
        parsed = json.loads(raw)
        if not isinstance(parsed, dict):
            return CoronaConfig()
        return CoronaConfig.from_dict(parsed)
    except (OSError, json.JSONDecodeError, ValueError):
        return CoronaConfig()


def save_config(config: CoronaConfig, path: Path | str | None = None) -> Path:
    """Atomically write config.json via sibling temp file + fsync + replace."""
    cfg_path = get_config_path(path)
    cfg_path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(config.to_dict(), indent=2, sort_keys=True) + "\n"
    data = payload.encode("utf-8")

    fd, tmp_name = tempfile.mkstemp(prefix=f".{cfg_path.name}.", dir=str(cfg_path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp_path, 0o644)
        os.replace(tmp_path, cfg_path)
    except Exception:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    return cfg_path


def validate_ipsw_path(path_str: str) -> tuple[bool, str]:
    """Validate a user-supplied macOS .ipsw restore image path."""
    cleaned = (path_str or "").strip()
    if not cleaned:
        return False, "No restore image selected yet."

    path = Path(cleaned).expanduser()
    if path.suffix.lower() != ".ipsw":
        return False, "Selected file must have a .ipsw extension."
    if not path.exists():
        return False, "Selected .ipsw file does not exist."
    if not path.is_file():
        return False, "Selected path is not a regular file."
    if not os.access(path, os.R_OK):
        return False, "Selected .ipsw file is not readable."
    try:
        size_bytes = path.stat().st_size
    except OSError as exc:
        return False, f"Cannot read file metadata: {exc}"
    if size_bytes <= 0:
        return False, "Selected .ipsw file is empty."

    if size_bytes >= 1024**3:
        size_label = f"{size_bytes / (1024**3):.2f} GiB"
    elif size_bytes >= 1024**2:
        size_label = f"{size_bytes / (1024**2):.1f} MiB"
    else:
        size_label = f"{size_bytes} bytes"
    return True, f"Valid .ipsw restore image ({path.name}, {size_label})."
