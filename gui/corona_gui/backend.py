# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""Backend orchestration, CLI invocation, Seamless Mode lifecycle, catalog, and mock backend."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import threading
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence

from .config import (
    DEFAULT_GUEST_SHARED_ROOT,
    STOCK_APPLE_APP_NAMES,
    STOCK_APPLE_BUNDLE_IDS,
    CoronaConfig,
    get_config_path,
    get_data_dir,
    load_config,
    save_config,
)
from .diagnostics import (
    SystemCheck,
    collect_safe_diagnostics,
    find_reims_binary,
    probe_system_checks,
    sanitize_text,
)

Callback = Callable[[Any], None]
Dispatcher = Callable[[Callable[[], Any]], Any]

DEFAULT_VM_NAME = "macos-nocopy"


def _default_dispatcher(fn: Callable[[], Any]) -> Any:
    """Invoke callback directly when no GLib main loop dispatcher is provided."""
    return fn()


@dataclass(frozen=True)
class CommandOutput:
    """Normalized subprocess result for injectable/mockable command execution."""

    returncode: int
    stdout: str = ""
    stderr: str = ""


CommandRunner = Callable[[list[str], int, str | None, Mapping[str, str] | None], CommandOutput]


def _default_command_runner(
    argv: list[str],
    timeout: int,
    stdin_text: str | None = None,
    env: Mapping[str, str] | None = None,
) -> CommandOutput:
    run_env: dict[str, str] | None = None
    if env:
        run_env = dict(os.environ)
        run_env.update(env)
    proc = subprocess.run(
        argv,
        input=stdin_text,
        env=run_env,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )
    return CommandOutput(
        returncode=proc.returncode,
        stdout=proc.stdout or "",
        stderr=proc.stderr or "",
    )


@dataclass(frozen=True)
class AppEntry:
    """Single macOS application entry shown in the Apps launcher."""

    name: str
    app_arg: str
    bundle_id: str = ""
    categories: tuple[str, ...] = ("Utility",)
    icon_png: str = ""
    icon_icns: str = ""
    icon_path: str = ""
    icon: str = ""
    mimetypes: tuple[str, ...] = ()
    symbolic_icon: str = "application-x-executable-symbolic"
    subtitle: str = "macOS Application"

    def to_catalog_dict(self) -> dict[str, Any]:
        """Serialize back into a corona-sync-apps compatible catalog entry."""
        entry: dict[str, Any] = {
            "name": self.name,
            "app_arg": self.app_arg,
            "bundle_id": self.bundle_id,
            "categories": list(self.categories),
        }
        if self.icon_png:
            entry["icon_png"] = self.icon_png
        if self.icon_icns:
            entry["icon_icns"] = self.icon_icns
        if self.icon_path and not self.icon_png and self.icon_path.lower().endswith(".png"):
            entry["icon_png"] = self.icon_path
        elif self.icon_path and not self.icon_icns and self.icon_path.lower().endswith(".icns"):
            entry["icon_icns"] = self.icon_path
        if self.mimetypes:
            entry["mimetypes"] = list(self.mimetypes)
        return entry


def filter_apps(apps: Sequence[AppEntry], query: str) -> list[AppEntry]:
    """Filter macOS app entries by name, subtitle, bundle ID, or category."""
    q = (query or "").strip().lower()
    if not q:
        return list(apps)
    out: list[AppEntry] = []
    for app in apps:
        haystack = " ".join((app.name, app.subtitle, app.bundle_id, *app.categories)).lower()
        if q in haystack:
            out.append(app)
    return out


def app_shortcut_key(app: AppEntry) -> str:
    """Return a stable canonical identifier for storing per-app shortcut selection."""
    return app.bundle_id.strip() if app.bundle_id.strip() else (app.app_arg.strip() or app.name.strip())


def is_stock_macos_app(app: AppEntry) -> bool:
    """Return True for built-in Apple stock macOS apps excluded from shortcuts by default."""
    bid = app.bundle_id.strip().lower()
    if bid in STOCK_APPLE_BUNDLE_IDS:
        return True
    name = app.name.strip().lower()
    return name in STOCK_APPLE_APP_NAMES


def smart_default_shortcut_keys(apps: Sequence[AppEntry]) -> set[str]:
    """Select non-stock / productivity / third-party apps by default."""
    return {app_shortcut_key(app) for app in apps if not is_stock_macos_app(app)}


def resolve_selected_shortcut_keys(
    apps: Sequence[AppEntry],
    config: CoronaConfig,
) -> set[str]:
    """Resolve the active set of shortcut keys from config or smart defaults."""
    if config.shortcut_apps_configured or config.shortcut_apps is not None:
        configured = set(config.shortcut_apps or [])
        configured_lower = {k.lower() for k in configured}
        selected: set[str] = set()
        for app in apps:
            key = app_shortcut_key(app)
            if key in configured or key.lower() in configured_lower or app.name in configured:
                selected.add(key)
        return selected
    return smart_default_shortcut_keys(apps)


def filter_catalog_for_shortcuts(
    apps: Sequence[AppEntry],
    selected_keys: set[str],
) -> dict[str, list[dict[str, Any]]]:
    """Build a corona-sync-apps JSON payload containing only checked apps."""
    selected_lower = {k.lower() for k in selected_keys}
    filtered = [
        app.to_catalog_dict()
        for app in apps
        if app_shortcut_key(app) in selected_keys or app_shortcut_key(app).lower() in selected_lower
    ]
    return {"apps": filtered}


@dataclass(frozen=True)
class VMStatus:
    """Current macOS VM lifecycle state."""

    vm_state: str = "stopped"  # "stopped" | "starting" | "running" | "paused"
    vm: str | None = None
    mode: str = "none"  # "none" | "app" | "desktop"
    app: str | None = None
    speed: str | None = None
    fullscreen: bool = False
    tunnel: str = "down"

    @classmethod
    def from_json_dict(cls, data: Mapping[str, Any]) -> VMStatus:
        raw_state = str(data.get("vm_state") or "stopped").strip().lower()
        if raw_state not in ("stopped", "starting", "running", "paused"):
            raw_state = "stopped"
        raw_mode = str(data.get("mode") or "none").strip().lower()
        if raw_mode not in ("none", "app", "desktop"):
            raw_mode = "none"
        return cls(
            vm_state=raw_state,
            vm=str(data["vm"]) if data.get("vm") else None,
            mode=raw_mode,
            app=str(data["app"]) if data.get("app") else None,
            speed=str(data["speed"]) if data.get("speed") else None,
            fullscreen=bool(data.get("fullscreen", False)),
            tunnel=str(data.get("tunnel") or "down"),
        )


@dataclass(frozen=True)
class ActionResult:
    """Outcome of an asynchronous backend action."""

    ok: bool
    message: str
    stdout: str = ""
    stderr: str = ""
    returncode: int = 0


_APP_ICON_HINTS: dict[str, tuple[str, str]] = {
    "safari": ("web-browser-symbolic", "Web Browser"),
    "textedit": ("accessories-text-editor-symbolic", "Text Editor"),
    "notes": ("document-edit-symbolic", "Notes & Writing"),
    "preview": ("image-x-generic-symbolic", "PDF & Image Viewer"),
    "finder": ("system-file-manager-symbolic", "File Manager"),
    "system settings": ("preferences-system-symbolic", "macOS Preferences"),
    "calculator": ("accessories-calculator-symbolic", "Calculator"),
    "terminal": ("utilities-terminal-symbolic", "Command Line"),
    "mail": ("mail-unread-symbolic", "Email Client"),
    "calendar": ("x-office-calendar-symbolic", "Schedule & Events"),
    "music": ("audio-x-generic-symbolic", "Media Player"),
    "photos": ("camera-photo-symbolic", "Photo Library"),
    "messages": ("user-available-symbolic", "Messaging"),
    "pages": ("x-office-document-symbolic", "Word Processor"),
    "numbers": ("x-office-spreadsheet-symbolic", "Spreadsheet"),
    "keynote": ("x-office-presentation-symbolic", "Presentations"),
    "logic pro": ("audio-x-generic-symbolic", "Digital Audio Workstation"),
    "final cut pro": ("video-x-generic-symbolic", "Video Editor"),
    "pixelmator pro": ("applications-graphics-symbolic", "Image Editor"),
    "xcode": ("utilities-terminal-symbolic", "Developer IDE"),
}


def _infer_icon_and_subtitle(name: str, categories: tuple[str, ...]) -> tuple[str, str]:
    low = name.strip().lower()
    if low in _APP_ICON_HINTS:
        return _APP_ICON_HINTS[low]
    cats = {c.lower() for c in categories}
    if "network" in cats or "webbrowser" in cats:
        return "web-browser-symbolic", "Internet"
    if "office" in cats:
        return "x-office-document-symbolic", "Productivity"
    if "development" in cats:
        return "utilities-terminal-symbolic", "Developer Tool"
    if "graphics" in cats:
        return "image-x-generic-symbolic", "Graphics"
    if "audiovideo" in cats or "audio" in cats:
        return "audio-x-generic-symbolic", "Media"
    if "settings" in cats or "system" in cats:
        return "preferences-system-symbolic", "System"
    return "application-x-executable-symbolic", "macOS Application"


FALLBACK_APPS: tuple[AppEntry, ...] = (
    AppEntry(
        name="Safari",
        app_arg="Safari",
        bundle_id="com.apple.Safari",
        categories=("Network", "WebBrowser"),
        symbolic_icon="web-browser-symbolic",
        subtitle="Web Browser",
    ),
    AppEntry(
        name="TextEdit",
        app_arg="TextEdit",
        bundle_id="com.apple.TextEdit",
        categories=("Office", "Utility"),
        symbolic_icon="accessories-text-editor-symbolic",
        subtitle="Text Editor",
    ),
    AppEntry(
        name="Notes",
        app_arg="Notes",
        bundle_id="com.apple.Notes",
        categories=("Office", "Utility"),
        symbolic_icon="document-edit-symbolic",
        subtitle="Notes & Writing",
    ),
    AppEntry(
        name="Preview",
        app_arg="Preview",
        bundle_id="com.apple.Preview",
        categories=("Graphics", "Viewer"),
        symbolic_icon="image-x-generic-symbolic",
        subtitle="PDF & Image Viewer",
    ),
    AppEntry(
        name="Finder",
        app_arg="Finder",
        bundle_id="com.apple.finder",
        categories=("System", "FileManager"),
        symbolic_icon="system-file-manager-symbolic",
        subtitle="File Manager",
    ),
    AppEntry(
        name="System Settings",
        app_arg="System Settings",
        bundle_id="com.apple.systempreferences",
        categories=("Settings", "System"),
        symbolic_icon="preferences-system-symbolic",
        subtitle="macOS Preferences",
    ),
    AppEntry(
        name="Calculator",
        app_arg="Calculator",
        bundle_id="com.apple.calculator",
        categories=("Utility",),
        symbolic_icon="accessories-calculator-symbolic",
        subtitle="Calculator",
    ),
    AppEntry(
        name="Terminal",
        app_arg="Terminal",
        bundle_id="com.apple.Terminal",
        categories=("System", "TerminalEmulator"),
        symbolic_icon="utilities-terminal-symbolic",
        subtitle="Command Line",
    ),
)


def repo_root_from_module() -> Path:
    """Return the repository root containing gui/ and scripts/."""
    return Path(__file__).resolve().parents[2]


def resolve_corona_bin(
    *,
    env: Mapping[str, str] | None = None,
    repo_root: Path | None = None,
    which_fn: Callable[[str], str | None] = shutil.which,
) -> str:
    """Locate the Corona CLI executable (env override, repo scripts/corona, or PATH)."""
    e = env if env is not None else os.environ
    override = (e.get("CORONA_BIN") or "").strip()
    if override:
        return override

    root = repo_root if repo_root is not None else repo_root_from_module()
    local_script = root / "scripts" / "corona"
    if local_script.is_file() and os.access(local_script, os.X_OK):
        return str(local_script)

    found = which_fn("corona")
    if found:
        return found
    return "corona"


def resolve_sync_apps_bin(
    *,
    env: Mapping[str, str] | None = None,
    repo_root: Path | None = None,
    which_fn: Callable[[str], str | None] = shutil.which,
) -> str | None:
    """Locate corona-sync-apps if installed in PATH or repo linux/ directory."""
    e = env if env is not None else os.environ
    override = (e.get("CORONA_SYNC_APPS_BIN") or "").strip()
    if override:
        return override

    root = repo_root if repo_root is not None else repo_root_from_module()
    local_bin = root / "linux" / "corona-sync-apps"
    if local_bin.is_file() and os.access(local_bin, os.X_OK):
        return str(local_bin)

    return which_fn("corona-sync-apps")


def resolve_wake_launch_bin(
    *,
    env: Mapping[str, str] | None = None,
    sync_bin: str | None = None,
    repo_root: Path | None = None,
    which_fn: Callable[[str], str | None] = shutil.which,
) -> str | None:
    """Locate corona-wake-launch (env override, sibling of sync_bin, repo linux/, or PATH)."""
    e = env if env is not None else os.environ
    override = (e.get("CORONA_WAKE_LAUNCH_BIN") or "").strip()
    if override:
        return override

    if sync_bin:
        sibling = Path(sync_bin).expanduser().parent / "corona-wake-launch"
        if sibling.is_file() and os.access(sibling, os.X_OK):
            return str(sibling)
        if "/" in sync_bin:
            return None

    root = repo_root if repo_root is not None else repo_root_from_module()
    local_bin = root / "linux" / "corona-wake-launch"
    if local_bin.is_file() and os.access(local_bin, os.X_OK):
        return str(local_bin)

    return which_fn("corona-wake-launch")


def resolve_reims_bin(
    *,
    env: Mapping[str, str] | None = None,
    which_fn: Callable[[str], str | None] = shutil.which,
) -> str | None:
    """Locate reims-ctl for VM lifecycle pause/resume commands."""
    found = find_reims_binary(env=env, which_fn=which_fn)
    return str(found) if found is not None else None


def build_launch_env(config: CoronaConfig) -> dict[str, str]:
    """Build optional environment overrides passed to `corona open` / `desktop`."""
    cfg = config.normalized()
    env: dict[str, str] = {
        "M2V_MULTIMIP_FEEDBACK_LOOP": "1",
        "CORONA_LINUX_HANDOFF": "1" if cfg.linux_handoff else "0",
    }
    if cfg.virtiofs_home and cfg.shared_folder_path:
        env["CORONA_HOST_ROOT"] = str(Path(cfg.shared_folder_path).expanduser())
        env["CORONA_GUEST_ROOT"] = DEFAULT_GUEST_SHARED_ROOT
    return env


def build_open_argv(
    app_arg: str,
    config: CoronaConfig,
    *,
    corona_bin: str = "corona",
    file_path: str | None = None,
    nocopy: str | None = None,
) -> list[str]:
    """Build exact argv list for `corona open` matching scripts/corona."""
    cfg = config.normalized()
    argv = [corona_bin, "open", app_arg, f"maxpx={cfg.maxpx}"]
    if cfg.scale in ("1", "2"):
        argv.append(f"scale={cfg.scale}")
    if cfg.clipboard_sync:
        argv.append("--clipboard")
    if cfg.hud_enabled:
        argv.append("--stats")
    if file_path:
        argv.extend(["--file", file_path])
    if nocopy in ("fast", "on", "off"):
        argv.append(f"nocopy={nocopy}")
    return argv


def build_desktop_argv(
    config: CoronaConfig,
    *,
    corona_bin: str = "corona",
    fullscreen: bool = False,
    nocopy: str | None = None,
) -> list[str]:
    """Build exact argv list for `corona desktop` matching scripts/corona-mode.sh."""
    cfg = config.normalized()
    argv = [corona_bin, "desktop"]
    if fullscreen:
        argv.append("--fullscreen")
    argv.append(f"maxpx={cfg.maxpx}")
    if cfg.scale in ("1", "2"):
        argv.append(f"scale={cfg.scale}")
    if cfg.hud_enabled:
        argv.append("--stats")
    if nocopy in ("fast", "on", "off"):
        argv.append(f"nocopy={nocopy}")
    return argv


def build_status_argv(*, corona_bin: str = "corona") -> list[str]:
    """Build argv for `corona status --json`."""
    return [corona_bin, "status", "--json"]


def build_stop_argv(*, corona_bin: str = "corona") -> list[str]:
    """Build argv for `corona stop`."""
    return [corona_bin, "stop"]


def build_reims_pause_argv(vm_name: str, *, reims_bin: str = "reims-ctl") -> list[str]:
    """Build argv for `reims-ctl pause <vm>`."""
    return [reims_bin, "pause", vm_name or DEFAULT_VM_NAME]


def build_reims_resume_argv(vm_name: str, *, reims_bin: str = "reims-ctl") -> list[str]:
    """Build argv for `reims-ctl resume <vm>`."""
    return [reims_bin, "resume", vm_name or DEFAULT_VM_NAME]


def build_sync_launchers_argv(
    catalog_path: Path | str = "-",
    *,
    corona_bin: str = "corona",
    sync_bin: str | None = "corona-sync-apps",
    scan_vm: bool = False,
    catalog_only: bool = False,
    catalog_out: Path | str | None = None,
    launcher_bin: str | None = None,
) -> list[str]:
    """Build argv for `corona-sync-apps` (or `corona sync-apps`), supporting `--scan-vm` or stdin `-`."""
    if sync_bin:
        argv: list[str] = [sync_bin]
    else:
        argv = [corona_bin, "sync-apps"]

    if scan_vm:
        argv.extend(["--scan-vm", "--corona-bin", corona_bin])
        if launcher_bin and not catalog_only:
            argv.extend(["--launcher-bin", launcher_bin])
        if catalog_only:
            argv.append("--catalog-only")
        if catalog_out is not None:
            argv.extend(["--catalog-out", str(catalog_out)])
        return argv

    argv.extend(["--corona-bin", corona_bin])
    if launcher_bin:
        argv.extend(["--launcher-bin", launcher_bin])
    argv.append(str(catalog_path))
    return argv


def build_scan_vm_argv(
    *,
    corona_bin: str = "corona",
    sync_bin: str | None = "corona-sync-apps",
    catalog_out: Path | str | None = None,
    data_dir: Path | str | None = None,
) -> list[str]:
    """Build argv to scan the running macOS VM and refresh apps.json without writing .desktop files."""
    if sync_bin:
        argv = [sync_bin, "--scan-vm", "--catalog-only", "--corona-bin", corona_bin]
    else:
        argv = [corona_bin, "sync-apps", "--scan-vm", "--catalog-only", "--corona-bin", corona_bin]
    if data_dir is not None:
        argv.extend(["--data-dir", str(data_dir)])
    if catalog_out is not None:
        argv.extend(["--catalog-out", str(catalog_out)])
    return argv


def build_handoff_argv(
    *,
    corona_bin: str = "corona",
    url: str | None = None,
    guest_file: str | None = None,
    guest_root: str | None = None,
    host_root: str | None = None,
    allow_schemes: str | None = None,
    dry_run: bool = False,
) -> list[str]:
    """Build exact argv for `corona handoff` matching linux/corona-handoff."""
    if bool(url) == bool(guest_file):
        raise ValueError("Specify exactly one of url or guest_file")
    argv = [corona_bin, "handoff"]
    if url:
        argv.extend(["--url", url])
    else:
        assert guest_file is not None
        argv.extend(["--file", guest_file])
        if guest_root:
            argv.extend(["--guest-root", guest_root])
        if host_root:
            argv.extend(["--host-root", host_root])
    if allow_schemes:
        argv.extend(["--allow-schemes", allow_schemes])
    if dry_run:
        argv.append("--dry-run")
    return argv


def get_catalog_path(override: Path | str | None = None) -> Path:
    """Return ~/.local/share/corona/apps.json (respecting XDG_DATA_HOME)."""
    if override is not None:
        return Path(override).expanduser()
    return get_data_dir() / "apps.json"


def _parse_str_list(raw: Any, default: tuple[str, ...] = ()) -> tuple[str, ...]:
    if isinstance(raw, list):
        items = [str(x).strip().strip(";") for x in raw if isinstance(x, str) and x.strip()]
        return tuple(items) if items else default
    if isinstance(raw, str):
        items = [part.strip() for part in raw.split(";") if part.strip()]
        return tuple(items) if items else default
    return default


def parse_app_catalog_data(parsed: Any) -> list[AppEntry]:
    """Parse decoded JSON catalog (either a list or {'apps': [...]}) into AppEntry objects."""
    if isinstance(parsed, dict) and isinstance(parsed.get("apps"), list):
        raw_entries = parsed["apps"]
    elif isinstance(parsed, list):
        raw_entries = parsed
    else:
        return []

    apps: list[AppEntry] = []
    seen_names: set[str] = set()
    for item in raw_entries:
        if not isinstance(item, dict):
            continue
        name = item.get("name")
        if not isinstance(name, str) or not name.strip():
            continue
        clean_name = name.strip()
        if clean_name.lower() in seen_names:
            continue
        seen_names.add(clean_name.lower())

        raw_arg = item.get("app_arg")
        app_arg = raw_arg.strip() if isinstance(raw_arg, str) and raw_arg.strip() else clean_name
        raw_bid = item.get("bundle_id")
        bundle_id = raw_bid.strip() if isinstance(raw_bid, str) else ""
        categories = _parse_str_list(item.get("categories"), default=("Utility",))
        mimetypes = _parse_str_list(item.get("mimetypes"), default=())
        icon_png = str(item.get("icon_png") or "").strip()
        icon_icns = str(item.get("icon_icns") or "").strip()
        icon_path = str(item.get("icon_path") or "").strip()
        icon = str(item.get("icon") or "").strip()
        sym_icon, default_sub = _infer_icon_and_subtitle(clean_name, categories)
        raw_sub = item.get("subtitle") or item.get("comment")
        subtitle = raw_sub.strip() if isinstance(raw_sub, str) and raw_sub.strip() else default_sub

        apps.append(
            AppEntry(
                name=clean_name,
                app_arg=app_arg,
                bundle_id=bundle_id,
                categories=categories,
                icon_png=icon_png,
                icon_icns=icon_icns,
                icon_path=icon_path,
                icon=icon,
                mimetypes=mimetypes,
                symbolic_icon=sym_icon,
                subtitle=subtitle,
            )
        )
    return apps


def load_app_catalog(catalog_path: Path | str | None = None) -> tuple[list[AppEntry], bool]:
    """Load apps.json or fall back to the curated default macOS app list.

    Returns (entries, is_fallback).
    """
    path = get_catalog_path(catalog_path)
    if path.is_file():
        try:
            parsed = json.loads(path.read_text(encoding="utf-8"))
            entries = parse_app_catalog_data(parsed)
            if entries:
                return entries, False
        except (OSError, json.JSONDecodeError, ValueError):
            pass
    return list(FALLBACK_APPS), True


class CoronaBackend:
    """Asynchronous Corona CLI + reims-ctl backend (never blocks GTK main thread)."""

    is_demo: bool = False

    def __init__(
        self,
        *,
        config_path: Path | None = None,
        catalog_path: Path | None = None,
        corona_bin: str | None = None,
        sync_apps_bin: str | None = None,
        wake_launch_bin: str | None = None,
        reims_bin: str | None = None,
        dispatcher: Dispatcher | None = None,
        command_runner: CommandRunner | None = None,
        run_sync: bool = False,
    ) -> None:
        self._config_path = get_config_path(config_path)
        self._catalog_path = get_catalog_path(catalog_path)
        self._corona_bin = corona_bin or resolve_corona_bin()
        self._sync_apps_bin = sync_apps_bin
        self._wake_launch_bin = wake_launch_bin
        self._reims_bin = reims_bin
        self._dispatcher: Dispatcher = dispatcher or _default_dispatcher
        self._runner: CommandRunner = command_runner or _default_command_runner
        self._run_sync = run_sync
        self.config: CoronaConfig = load_config(self._config_path)
        self.status: VMStatus = VMStatus()
        self._status_listeners: list[Callable[[VMStatus], None]] = []
        self._apps_listeners: list[Callable[[], None]] = []

    @property
    def corona_bin(self) -> str:
        return self._corona_bin

    @property
    def config_path(self) -> Path:
        return self._config_path

    @property
    def catalog_path(self) -> Path:
        return self._catalog_path

    def _get_sync_bin(self) -> str | None:
        if self._sync_apps_bin is not None:
            return self._sync_apps_bin or None
        return resolve_sync_apps_bin()

    def _get_wake_launch_bin(self, sync_bin: str | None = None) -> str | None:
        if self._wake_launch_bin is not None:
            return self._wake_launch_bin or None
        return resolve_wake_launch_bin(sync_bin=sync_bin)

    def _get_reims_bin(self) -> str | None:
        if self._reims_bin is not None:
            return self._reims_bin or None
        return resolve_reims_bin()

    def _active_vm_name(self) -> str:
        return self.status.vm or DEFAULT_VM_NAME

    def add_status_listener(self, fn: Callable[[VMStatus], None]) -> None:
        if fn not in self._status_listeners:
            self._status_listeners.append(fn)

    def _emit_status(self, new_status: VMStatus) -> None:
        self.status = new_status
        for listener in list(self._status_listeners):
            self._dispatcher(lambda cb=listener, st=new_status: cb(st))

    def add_apps_listener(self, fn: Callable[[], None]) -> None:
        if fn not in self._apps_listeners:
            self._apps_listeners.append(fn)

    def _emit_apps_changed(self) -> None:
        for listener in list(self._apps_listeners):
            self._dispatcher(lambda cb=listener: cb())

    def save_config(self, config: CoronaConfig) -> CoronaConfig:
        self.config = config.normalized()
        save_config(self.config, self._config_path)
        return self.config

    def load_apps(self) -> tuple[list[AppEntry], bool]:
        return load_app_catalog(self._catalog_path)

    def probe_checks(self) -> list[SystemCheck]:
        return probe_system_checks()

    def collect_diagnostics(self) -> dict[str, Any]:
        return collect_safe_diagnostics(
            config=self.config,
            vm_state=self.status.vm_state,
            vm_mode=self.status.mode,
            corona_bin=self._corona_bin,
            demo_mode=False,
        )

    def _exec_command(
        self,
        argv: list[str],
        *,
        timeout: int = 120,
        stdin_text: str | None = None,
        env: Mapping[str, str] | None = None,
        success_msg: str = "Done",
        error_prefix: str = "Command failed",
    ) -> ActionResult:
        try:
            out = self._runner(argv, timeout, stdin_text, env)
            ok = out.returncode == 0
            if ok:
                msg = success_msg
            else:
                detail = (out.stderr or out.stdout or f"exit {out.returncode}").strip().splitlines()
                tail = sanitize_text(detail[-1]) if detail else f"exit {out.returncode}"
                msg = f"{error_prefix}: {tail}"
            return ActionResult(
                ok=ok,
                message=msg,
                stdout=out.stdout,
                stderr=out.stderr,
                returncode=out.returncode,
            )
        except FileNotFoundError:
            return ActionResult(
                ok=False,
                message=f"{error_prefix}: executable not found ({argv[0]})",
                returncode=127,
            )
        except subprocess.TimeoutExpired:
            return ActionResult(
                ok=False,
                message=f"{error_prefix}: timed out after {timeout}s",
                returncode=124,
            )
        except OSError as exc:
            return ActionResult(
                ok=False,
                message=f"{error_prefix}: {exc}",
                returncode=1,
            )

    def _spawn(self, target: Callable[[], None]) -> None:
        if self._run_sync:
            target()
        else:
            threading.Thread(target=target, daemon=True).start()

    def _run_async(
        self,
        argv: list[str],
        *,
        timeout: int = 120,
        stdin_text: str | None = None,
        env: Mapping[str, str] | None = None,
        on_done: Callable[[ActionResult], None] | None = None,
        success_msg: str = "Done",
        error_prefix: str = "Command failed",
        post_worker: Callable[[ActionResult], None] | None = None,
    ) -> None:
        def worker() -> None:
            res = self._exec_command(
                argv,
                timeout=timeout,
                stdin_text=stdin_text,
                env=env,
                success_msg=success_msg,
                error_prefix=error_prefix,
            )
            if post_worker is not None:
                post_worker(res)
            if on_done is not None:
                self._dispatcher(lambda r=res: on_done(r))

        self._spawn(worker)

    def refresh_status(self, on_done: Callable[[VMStatus], None] | None = None) -> None:
        argv = build_status_argv(corona_bin=self._corona_bin)

        def after(res: ActionResult) -> None:
            st = self.status
            if res.ok and res.stdout.strip():
                try:
                    parsed = json.loads(res.stdout)
                    if isinstance(parsed, dict):
                        st = VMStatus.from_json_dict(parsed)
                except (json.JSONDecodeError, ValueError):
                    pass
            elif res.returncode == 127:
                st = VMStatus(vm_state="stopped")
            self._emit_status(st)
            if on_done is not None:
                self._dispatcher(lambda s=st: on_done(s))

        self._run_async(argv, timeout=10, post_worker=after)

    def pause_vm(self, on_done: Callable[[ActionResult], None] | None = None) -> None:
        """Pause a running VM via `reims-ctl pause <vm>`, with clean fallback if unavailable."""
        if self.status.vm_state != "running":
            res = ActionResult(
                ok=False,
                message="VM must be running to pause.",
                returncode=1,
            )
            if on_done is not None:
                self._dispatcher(lambda: on_done(res))
            return

        reims_bin = self._get_reims_bin()
        if not reims_bin:
            res = ActionResult(
                ok=False,
                message="Pause unavailable: reims-ctl not found (use Stop VM instead).",
                returncode=127,
            )
            if on_done is not None:
                self._dispatcher(lambda: on_done(res))
            return

        vm_name = self._active_vm_name()
        argv = build_reims_pause_argv(vm_name, reims_bin=reims_bin)

        def after(res: ActionResult) -> None:
            if res.ok:
                self._emit_status(
                    VMStatus(
                        vm_state="paused",
                        vm=vm_name,
                        mode="none",
                        speed=self.status.speed,
                        tunnel="down",
                    )
                )

        self._run_async(
            argv,
            timeout=30,
            on_done=on_done,
            success_msg="macOS VM paused",
            error_prefix="Pause unavailable",
            post_worker=after,
        )

    def resume_vm(self, on_done: Callable[[ActionResult], None] | None = None) -> None:
        """Resume a paused VM via `reims-ctl resume <vm>`, with clean fallback if unavailable."""
        if self.status.vm_state == "running":
            res = ActionResult(ok=True, message="macOS VM is already running")
            if on_done is not None:
                self._dispatcher(lambda: on_done(res))
            return
        if self.status.vm_state != "paused":
            res = ActionResult(
                ok=False,
                message="VM is not paused (use Start VM to boot).",
                returncode=1,
            )
            if on_done is not None:
                self._dispatcher(lambda: on_done(res))
            return

        reims_bin = self._get_reims_bin()
        if not reims_bin:
            res = ActionResult(
                ok=False,
                message="Resume unavailable: reims-ctl not found (use Start VM instead).",
                returncode=127,
            )
            if on_done is not None:
                self._dispatcher(lambda: on_done(res))
            return

        vm_name = self._active_vm_name()
        argv = build_reims_resume_argv(vm_name, reims_bin=reims_bin)

        def after(res: ActionResult) -> None:
            if res.ok:
                self._emit_status(
                    VMStatus(
                        vm_state="running",
                        vm=vm_name,
                        mode="none",
                        speed=self.status.speed or "fast",
                        tunnel="up",
                    )
                )

        self._run_async(
            argv,
            timeout=30,
            on_done=on_done,
            success_msg="macOS VM resumed",
            error_prefix="Resume unavailable",
            post_worker=after,
        )

    def launch_app(
        self,
        app: AppEntry,
        on_done: Callable[[ActionResult], None] | None = None,
    ) -> None:
        """Open a macOS app, auto-resuming a paused VM first when needed."""
        was_paused = self.status.vm_state == "paused"
        vm_name = self._active_vm_name()
        if self.status.vm_state in ("stopped", "paused"):
            self._emit_status(
                VMStatus(vm_state="starting", vm=self.status.vm, mode="app", app=app.name)
            )

        open_argv = build_open_argv(app.app_arg, self.config, corona_bin=self._corona_bin)
        launch_env = build_launch_env(self.config)
        reims_bin = self._get_reims_bin() if was_paused else None

        def worker() -> None:
            resumed = False
            if was_paused and reims_bin:
                resume_res = self._exec_command(
                    build_reims_resume_argv(vm_name, reims_bin=reims_bin),
                    timeout=30,
                    success_msg="macOS VM resumed",
                    error_prefix="Could not resume VM",
                )
                if resume_res.ok:
                    resumed = True
                    self._emit_status(
                        VMStatus(
                            vm_state="running",
                            vm=vm_name,
                            mode="app",
                            app=app.name,
                            speed=self.status.speed or "fast",
                            tunnel="up",
                        )
                    )

            success_msg = (
                f"Resumed VM and opened {app.name}" if resumed else f"{app.name} is open"
            )
            res = self._exec_command(
                open_argv,
                timeout=180,
                env=launch_env,
                success_msg=success_msg,
                error_prefix=f"Could not open {app.name}",
            )
            self.refresh_status()
            if on_done is not None:
                self._dispatcher(lambda r=res: on_done(r))

        self._spawn(worker)

    def open_desktop(
        self,
        *,
        fullscreen: bool = False,
        on_done: Callable[[ActionResult], None] | None = None,
    ) -> None:
        was_paused = self.status.vm_state == "paused"
        vm_name = self._active_vm_name()
        if self.status.vm_state in ("stopped", "paused"):
            self._emit_status(VMStatus(vm_state="starting", vm=self.status.vm, mode="desktop"))
        argv = build_desktop_argv(
            self.config, corona_bin=self._corona_bin, fullscreen=fullscreen
        )
        launch_env = build_launch_env(self.config)
        reims_bin = self._get_reims_bin() if was_paused else None

        def worker() -> None:
            if was_paused and reims_bin:
                self._exec_command(
                    build_reims_resume_argv(vm_name, reims_bin=reims_bin),
                    timeout=30,
                    success_msg="macOS VM resumed",
                    error_prefix="Could not resume VM",
                )
            res = self._exec_command(
                argv,
                timeout=180,
                env=launch_env,
                success_msg="macOS Desktop is open",
                error_prefix="Could not open macOS Desktop",
            )
            self.refresh_status()
            if on_done is not None:
                self._dispatcher(lambda r=res: on_done(r))

        self._spawn(worker)

    def start_vm(self, on_done: Callable[[ActionResult], None] | None = None) -> None:
        """Start the VM (resumes if paused, otherwise opens macOS Desktop)."""
        if self.status.vm_state == "paused":
            self.resume_vm(on_done=on_done)
            return
        self.open_desktop(fullscreen=False, on_done=on_done)

    def stop_vm(self, on_done: Callable[[ActionResult], None] | None = None) -> None:
        argv = build_stop_argv(corona_bin=self._corona_bin)

        def after(res: ActionResult) -> None:
            if res.ok:
                self._emit_status(VMStatus(vm_state="stopped"))
            else:
                self.refresh_status()

        self._run_async(
            argv,
            timeout=90,
            on_done=on_done,
            success_msg="macOS VM stopped cleanly",
            error_prefix="Could not stop VM",
            post_worker=after,
        )

    def _effective_sync_bin(self) -> str | None:
        return self._get_sync_bin()

    def _probe_vm_running_sync(self) -> bool:
        """Read-only check via `corona status --json` (never boots a VM)."""
        if self._runner is not _default_command_runner:
            return self.status.vm_state == "running"
        argv = build_status_argv(corona_bin=self._corona_bin)
        res = self._exec_command(argv, timeout=8, error_prefix="Status check failed")
        if res.ok and res.stdout.strip():
            try:
                parsed = json.loads(res.stdout)
                if isinstance(parsed, dict) and "vm_state" in parsed:
                    st = VMStatus.from_json_dict(parsed)
                    self._emit_status(st)
                    return st.vm_state == "running"
            except (json.JSONDecodeError, ValueError):
                pass
        return self.status.vm_state == "running"

    def _refresh_catalog_from_vm_sync(self) -> tuple[bool, str]:
        """Attempt to scan the running macOS VM into apps.json (never boots a VM)."""
        if self.status.vm_state != "running" and not self._probe_vm_running_sync():
            return False, "macOS VM is not running; using existing app catalog"

        sync_bin = self._effective_sync_bin()
        argv = build_scan_vm_argv(
            corona_bin=self._corona_bin,
            sync_bin=sync_bin,
            catalog_out=self._catalog_path,
        )
        res = self._exec_command(
            argv,
            timeout=60,
            success_msg="Refreshed macOS app catalog from running VM",
            error_prefix="Could not scan macOS apps",
        )
        if not res.ok:
            return False, res.message

        self._emit_apps_changed()
        return True, res.message

    def refresh_apps_from_vm(
        self,
        *,
        on_done: Callable[[ActionResult], None] | None = None,
    ) -> None:
        """Scan the running macOS VM to refresh apps.json and reload GUI apps."""
        def worker() -> None:
            ok, note = self._refresh_catalog_from_vm_sync()
            if ok:
                apps, _is_fb = self.load_apps()
                res = ActionResult(
                    ok=True,
                    message=f"Found {len(apps)} macOS apps from running VM",
                )
            else:
                res = ActionResult(ok=False, message=note, returncode=1)
            if on_done is not None:
                self._dispatcher(lambda r=res: on_done(r))

        self._spawn(worker)

    def sync_launchers(
        self,
        *,
        selected_keys: set[str] | None = None,
        scan_vm_if_running: bool = True,
        on_done: Callable[[ActionResult], None] | None = None,
    ) -> None:
        """Sync macOS apps into Linux XDG .desktop launchers.

        When `scan_vm_if_running` is True and the VM is running (and no explicit
        `selected_keys` override was passed), refreshes `apps.json` + cached icons
        from the live VM via `--scan-vm --catalog-only` first, reloads GUI listeners,
        then syncs the selected apps (honoring smart defaults or custom selection).
        """
        def worker() -> None:
            scanned = False
            if scan_vm_if_running and selected_keys is None:
                scanned, _scan_note = self._refresh_catalog_from_vm_sync()

            apps, _is_fb = self.load_apps()
            keys = (
                selected_keys
                if selected_keys is not None
                else resolve_selected_shortcut_keys(apps, self.config)
            )
            filtered_payload = filter_catalog_for_shortcuts(apps, keys)
            chosen_count = len(filtered_payload["apps"])
            stdin_json = json.dumps(filtered_payload)
            sync_bin = self._effective_sync_bin()
            launcher_bin = self._get_wake_launch_bin(sync_bin=sync_bin)
            argv = build_sync_launchers_argv(
                "-",
                corona_bin=self._corona_bin,
                sync_bin=sync_bin,
                launcher_bin=launcher_bin,
            )
            if scanned:
                success_msg = (
                    f"Refreshed {len(apps)} macOS apps · "
                    f"Synced {chosen_count} of {len(apps)} Linux shortcuts"
                )
            else:
                success_msg = f"Synced {chosen_count} of {len(apps)} Linux shortcuts"

            res = self._exec_command(
                argv,
                timeout=30,
                stdin_text=stdin_json,
                success_msg=success_msg,
                error_prefix="Launcher sync failed",
            )
            if on_done is not None:
                self._dispatcher(lambda r=res: on_done(r))

        self._spawn(worker)


DEMO_APPS: tuple[AppEntry, ...] = (
    AppEntry(
        name="Pages",
        app_arg="Pages",
        bundle_id="com.apple.iWork.Pages",
        categories=("Office",),
        symbolic_icon="x-office-document-symbolic",
        subtitle="Word Processor",
    ),
    AppEntry(
        name="Keynote",
        app_arg="Keynote",
        bundle_id="com.apple.iWork.Keynote",
        categories=("Office",),
        symbolic_icon="x-office-presentation-symbolic",
        subtitle="Presentations",
    ),
    AppEntry(
        name="Numbers",
        app_arg="Numbers",
        bundle_id="com.apple.iWork.Numbers",
        categories=("Office",),
        symbolic_icon="x-office-spreadsheet-symbolic",
        subtitle="Spreadsheet",
    ),
    AppEntry(
        name="Pixelmator Pro",
        app_arg="Pixelmator Pro",
        bundle_id="com.pixelmatorteam.pixelmator.x",
        categories=("Graphics",),
        symbolic_icon="applications-graphics-symbolic",
        subtitle="Image Editor",
    ),
    AppEntry(
        name="Safari",
        app_arg="Safari",
        bundle_id="com.apple.Safari",
        categories=("Network", "WebBrowser"),
        symbolic_icon="web-browser-symbolic",
        subtitle="Web Browser",
    ),
    AppEntry(
        name="Notes",
        app_arg="Notes",
        bundle_id="com.apple.Notes",
        categories=("Office", "Utility"),
        symbolic_icon="document-edit-symbolic",
        subtitle="Notes & Writing",
    ),
    AppEntry(
        name="Preview",
        app_arg="Preview",
        bundle_id="com.apple.Preview",
        categories=("Graphics", "Viewer"),
        symbolic_icon="image-x-generic-symbolic",
        subtitle="PDF & Image Viewer",
    ),
    AppEntry(
        name="TextEdit",
        app_arg="TextEdit",
        bundle_id="com.apple.TextEdit",
        categories=("Office", "Utility"),
        symbolic_icon="accessories-text-editor-symbolic",
        subtitle="Rich Text Editor",
    ),
    AppEntry(
        name="Mail",
        app_arg="Mail",
        bundle_id="com.apple.mail",
        categories=("Network", "Email"),
        symbolic_icon="mail-unread-symbolic",
        subtitle="Email Client",
    ),
    AppEntry(
        name="Calendar",
        app_arg="Calendar",
        bundle_id="com.apple.iCal",
        categories=("Office", "Calendar"),
        symbolic_icon="x-office-calendar-symbolic",
        subtitle="Schedule & Events",
    ),
    AppEntry(
        name="Finder",
        app_arg="Finder",
        bundle_id="com.apple.finder",
        categories=("System", "FileManager"),
        symbolic_icon="system-file-manager-symbolic",
        subtitle="File Manager",
    ),
    AppEntry(
        name="System Settings",
        app_arg="System Settings",
        bundle_id="com.apple.systempreferences",
        categories=("Settings", "System"),
        symbolic_icon="preferences-system-symbolic",
        subtitle="macOS Preferences",
    ),
    AppEntry(
        name="Calculator",
        app_arg="Calculator",
        bundle_id="com.apple.calculator",
        categories=("Utility",),
        symbolic_icon="accessories-calculator-symbolic",
        subtitle="Calculator",
    ),
    AppEntry(
        name="Terminal",
        app_arg="Terminal",
        bundle_id="com.apple.Terminal",
        categories=("System", "TerminalEmulator"),
        symbolic_icon="utilities-terminal-symbolic",
        subtitle="Command Line",
    ),
)


class MockCoronaBackend(CoronaBackend):
    """Demo / offline mock backend that never touches ~/.config/corona or boots a VM."""

    is_demo: bool = True

    def __init__(
        self,
        *,
        dispatcher: Dispatcher | None = None,
        scheduler: Callable[[int, Callable[[], bool]], Any] | None = None,
        initial_state: str = "running",
        transition_ms: int = 350,
        setup_completed: bool = True,
    ) -> None:
        self._config_path = Path("/dev/null")
        self._catalog_path = Path("/dev/null")
        self._corona_bin = "corona"
        self._sync_apps_bin = "corona-sync-apps"
        self._wake_launch_bin = None
        self._reims_bin = "reims-ctl"
        self._dispatcher: Dispatcher = dispatcher or _default_dispatcher
        self._runner = _default_command_runner
        self._run_sync = True
        self._scheduler = scheduler
        self._transition_ms = max(0, transition_ms)
        self.config: CoronaConfig = CoronaConfig.recommended_defaults(
            setup_completed=setup_completed
        )
        if initial_state == "running":
            self.status = VMStatus(
                vm_state="running",
                vm=DEFAULT_VM_NAME,
                mode="app",
                app="Safari",
                speed="fast",
                tunnel="up",
            )
        elif initial_state == "paused":
            self.status = VMStatus(
                vm_state="paused",
                vm=DEFAULT_VM_NAME,
                mode="none",
                speed="fast",
                tunnel="down",
            )
        else:
            self.status = VMStatus(vm_state=initial_state)
        self._status_listeners: list[Callable[[VMStatus], None]] = []
        self._apps_listeners: list[Callable[[], None]] = []
        self.action_log: list[str] = []
        self.last_synced_catalog: dict[str, list[dict[str, Any]]] | None = None

    def save_config(self, config: CoronaConfig) -> CoronaConfig:
        # In-memory only: never writes to ~/.config/corona in demo mode.
        self.config = config.normalized()
        self.action_log.append("save_config")
        return self.config

    def load_apps(self) -> tuple[list[AppEntry], bool]:
        return list(DEMO_APPS), False

    def probe_checks(self) -> list[SystemCheck]:
        return [
            SystemCheck(
                key="kvm",
                title="KVM Hardware Virtualization",
                status="ok",
                summary="Available (/dev/kvm ready)",
                detail="Apple Silicon KVM acceleration verified (demo).",
            ),
            SystemCheck(
                key="wayland",
                title="Wayland Compositor",
                status="ok",
                summary="Hyprland (Wayland active)",
                detail="Zero-copy DMA-BUF presentation supported (demo).",
            ),
            SystemCheck(
                key="reims",
                title="Reims Virtual GPU (reims-ctl)",
                status="ok",
                summary="Installed (fast DMA-BUF ring)",
                detail="Found at ~/.local/opt/reims/pkg/current/bin/reims-ctl (demo).",
            ),
            SystemCheck(
                key="disk",
                title="Available Disk Space",
                status="ok",
                summary="142.5 GiB free",
                detail="Sufficient space for a macOS VM disk and restore image (demo).",
            ),
            SystemCheck(
                key="memory",
                title="Host Memory",
                status="ok",
                summary="19.4 GiB available / 32 GiB total",
                detail="Plenty of headroom for an 8 GiB guest (demo).",
            ),
        ]

    def collect_diagnostics(self) -> dict[str, Any]:
        return collect_safe_diagnostics(
            config=self.config,
            vm_state=self.status.vm_state,
            vm_mode=self.status.mode,
            corona_bin=self._corona_bin,
            demo_mode=True,
        )

    def _schedule(self, delay_ms: int, fn: Callable[[], None]) -> None:
        if self._scheduler is not None and delay_ms > 0:
            def _wrapped() -> bool:
                fn()
                return False

            self._scheduler(delay_ms, _wrapped)
        else:
            self._dispatcher(fn)

    def refresh_status(self, on_done: Callable[[VMStatus], None] | None = None) -> None:
        self._emit_status(self.status)
        if on_done is not None:
            self._dispatcher(lambda: on_done(self.status))

    def start_vm(self, on_done: Callable[[ActionResult], None] | None = None) -> None:
        if self.status.vm_state == "paused":
            self.resume_vm(on_done=on_done)
            return
        self.action_log.append("start_vm")
        if self.status.vm_state == "running":
            if on_done is not None:
                self._dispatcher(lambda: on_done(ActionResult(True, "macOS VM is already running")))
            return

        self._emit_status(VMStatus(vm_state="starting", vm=DEFAULT_VM_NAME, mode="none"))

        def finish() -> None:
            self._emit_status(
                VMStatus(
                    vm_state="running",
                    vm=DEFAULT_VM_NAME,
                    mode="none",
                    speed="fast",
                    tunnel="up",
                )
            )
            if on_done is not None:
                on_done(ActionResult(True, "macOS VM started (demo)"))

        self._schedule(self._transition_ms, finish)

    def pause_vm(self, on_done: Callable[[ActionResult], None] | None = None) -> None:
        self.action_log.append("pause_vm")
        if self.status.vm_state != "running":
            if on_done is not None:
                self._dispatcher(lambda: on_done(ActionResult(False, "VM is not running")))
            return
        self._emit_status(
            VMStatus(
                vm_state="paused",
                vm=self.status.vm or DEFAULT_VM_NAME,
                mode="none",
                speed=self.status.speed or "fast",
                tunnel="down",
            )
        )
        if on_done is not None:
            self._dispatcher(lambda: on_done(ActionResult(True, "macOS VM paused (demo)")))

    def resume_vm(self, on_done: Callable[[ActionResult], None] | None = None) -> None:
        self.action_log.append("resume_vm")
        if self.status.vm_state == "running":
            if on_done is not None:
                self._dispatcher(lambda: on_done(ActionResult(True, "macOS VM is already running")))
            return
        if self.status.vm_state != "paused":
            if on_done is not None:
                self._dispatcher(lambda: on_done(ActionResult(False, "VM is not paused")))
            return
        self._emit_status(
            VMStatus(
                vm_state="running",
                vm=self.status.vm or DEFAULT_VM_NAME,
                mode="none",
                speed=self.status.speed or "fast",
                tunnel="up",
            )
        )
        if on_done is not None:
            self._dispatcher(lambda: on_done(ActionResult(True, "macOS VM resumed (demo)")))

    def stop_vm(self, on_done: Callable[[ActionResult], None] | None = None) -> None:
        self.action_log.append("stop_vm")
        self._emit_status(VMStatus(vm_state="stopped"))
        if on_done is not None:
            self._dispatcher(lambda: on_done(ActionResult(True, "macOS VM stopped (demo)")))

    def launch_app(
        self,
        app: AppEntry,
        on_done: Callable[[ActionResult], None] | None = None,
    ) -> None:
        was_paused = self.status.vm_state == "paused"
        if was_paused:
            self.action_log.append("auto_resume")
        self.action_log.append(f"launch_app:{app.app_arg}")
        needs_boot = self.status.vm_state != "running"
        if needs_boot:
            self._emit_status(
                VMStatus(vm_state="starting", vm=DEFAULT_VM_NAME, mode="app", app=app.name)
            )

        def finish() -> None:
            self._emit_status(
                VMStatus(
                    vm_state="running",
                    vm=DEFAULT_VM_NAME,
                    mode="app",
                    app=app.name,
                    speed="fast",
                    tunnel="up",
                )
            )
            msg = (
                f"Resumed VM and opened {app.name} (demo)"
                if was_paused
                else f"Opened {app.name} (demo)"
            )
            if on_done is not None:
                on_done(ActionResult(True, msg))

        self._schedule(self._transition_ms if needs_boot else 0, finish)

    def open_desktop(
        self,
        *,
        fullscreen: bool = False,
        on_done: Callable[[ActionResult], None] | None = None,
    ) -> None:
        was_paused = self.status.vm_state == "paused"
        if was_paused:
            self.action_log.append("auto_resume")
        self.action_log.append(f"open_desktop:fullscreen={fullscreen}")
        was_inactive = self.status.vm_state != "running"
        if was_inactive:
            self._emit_status(VMStatus(vm_state="starting", vm=DEFAULT_VM_NAME, mode="desktop"))

        def finish() -> None:
            self._emit_status(
                VMStatus(
                    vm_state="running",
                    vm=DEFAULT_VM_NAME,
                    mode="desktop",
                    speed="fast",
                    fullscreen=fullscreen,
                    tunnel="up",
                )
            )
            if on_done is not None:
                on_done(ActionResult(True, "macOS Desktop opened (demo)"))

        self._schedule(self._transition_ms if was_inactive else 0, finish)

    def refresh_apps_from_vm(
        self,
        *,
        on_done: Callable[[ActionResult], None] | None = None,
    ) -> None:
        self.action_log.append("refresh_apps_from_vm")
        if self.status.vm_state != "running":
            res = ActionResult(
                ok=False,
                message="macOS VM is not running; using existing app catalog (demo)",
                returncode=1,
            )
        else:
            self._emit_apps_changed()
            res = ActionResult(
                ok=True,
                message=f"Found {len(DEMO_APPS)} macOS apps from running VM (demo)",
            )
        if on_done is not None:
            self._dispatcher(lambda: on_done(res))

    def sync_launchers(
        self,
        *,
        selected_keys: set[str] | None = None,
        scan_vm_if_running: bool = False,
        on_done: Callable[[ActionResult], None] | None = None,
    ) -> None:
        scanned = bool(
            scan_vm_if_running and selected_keys is None and self.status.vm_state == "running"
        )
        apps, _is_fb = self.load_apps()
        keys = (
            selected_keys
            if selected_keys is not None
            else resolve_selected_shortcut_keys(apps, self.config)
        )
        filtered = filter_catalog_for_shortcuts(apps, keys)
        self.last_synced_catalog = filtered
        chosen = len(filtered["apps"])
        prefix = "sync_launchers:scan_vm:" if scanned else "sync_launchers:"
        self.action_log.append(f"{prefix}{chosen}/{len(apps)}")
        msg = (
            f"Scanned VM & synced {chosen} of {len(apps)} Linux shortcuts (demo)"
            if scanned
            else f"Synced {chosen} of {len(apps)} Linux shortcuts (demo)"
        )
        res = ActionResult(ok=True, message=msg)
        if on_done is not None:
            self._dispatcher(lambda: on_done(res))
