# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
"""System prerequisite probes and privacy-safe diagnostics collection."""

from __future__ import annotations

import glob
import json
import os
import re
import shutil
import socket
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence

from .config import CoronaConfig, get_cache_dir, get_data_dir

MIN_DISK_RECOMMENDED_GB = 40.0
MIN_DISK_REQUIRED_GB = 20.0
MIN_RAM_RECOMMENDED_GB = 11.0
MIN_RAM_REQUIRED_GB = 8.0

_UUID_RE = re.compile(
    r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"
)
_KEY_SECRET_RE = re.compile(
    r"(?i)\b(serial(?:[-_ ]?number)?|ecid|udid|machine[-_ ]?id|hardware[-_ ]?uuid|"
    r"board[-_ ]?id|mlb|rom|token|api[-_ ]?key|password|passwd|secret|authorization)"
    r"(\s*[:=]\s*)(?:Bearer\s+)?([^\s,;\"']+)"
)
_BEARER_RE = re.compile(r"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{8,}")
_TOKEN_PREFIX_RE = re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9]{16,}|sk-[A-Za-z0-9]{16,})\b")
_HOME_PATH_RE = re.compile(r"(?:/home|/Users)/[A-Za-z0-9._-]+")
_ECID_HEX_RE = re.compile(r"(?i)\b0x[0-9a-f]{12,16}\b")


@dataclass(frozen=True)
class SystemCheck:
    """Single prerequisite check result for the Setup Wizard."""

    key: str
    title: str
    status: str  # "ok" | "warn" | "fail"
    summary: str
    detail: str


def detect_compositor(env: Mapping[str, str] | None = None) -> tuple[str, bool]:
    """Identify the desktop compositor safely without exposing session tokens."""
    e = env if env is not None else os.environ
    is_wayland = bool(e.get("WAYLAND_DISPLAY") or e.get("XDG_SESSION_TYPE", "").lower() == "wayland")

    override = (e.get("CORONA_COMPOSITOR") or "").strip().lower()
    if override in ("hyprland", "sway", "niri", "generic"):
        names = {
            "hyprland": "Hyprland",
            "sway": "Sway",
            "niri": "Niri",
            "generic": "Wayland (Generic)",
        }
        return names[override], is_wayland

    if e.get("HYPRLAND_INSTANCE_SIGNATURE"):
        return "Hyprland", True
    if e.get("SWAYSOCK"):
        return "Sway", True
    if e.get("NIRI_SOCKET"):
        return "Niri", True

    desktop = f"{e.get('XDG_CURRENT_DESKTOP', '')}:{e.get('XDG_SESSION_DESKTOP', '')}".lower()
    if "hyprland" in desktop:
        return "Hyprland", is_wayland
    if "sway" in desktop:
        return "Sway", is_wayland
    if "niri" in desktop:
        return "Niri", is_wayland
    if "gnome" in desktop:
        return "GNOME", is_wayland
    if "kde" in desktop or "plasma" in desktop:
        return "KDE Plasma", is_wayland
    if "cosmic" in desktop:
        return "COSMIC", is_wayland
    if is_wayland:
        return "Wayland", True
    if e.get("DISPLAY"):
        return "X11 (Wayland required)", False
    return "Unknown / Headless", False


def find_reims_binary(
    env: Mapping[str, str] | None = None,
    home: Path | None = None,
    which_fn: Callable[[str], str | None] = shutil.which,
) -> Path | None:
    """Locate reims-ctl without running it."""
    e = env if env is not None else os.environ
    explicit = (e.get("REIMS_CTL") or "").strip()
    if explicit:
        p = Path(explicit).expanduser()
        if p.is_file() and os.access(p, os.X_OK):
            return p

    base_home = home if home is not None else Path.home()
    pattern = str(base_home / ".local" / "opt" / "reims" / "pkg" / "*" / "bin" / "reims-ctl")
    matches = sorted(glob.glob(pattern))
    for match in reversed(matches):
        p = Path(match)
        if p.is_file() and os.access(p, os.X_OK):
            return p

    found = which_fn("reims-ctl")
    if found:
        return Path(found)
    return None


def read_memory_gib(meminfo_path: Path = Path("/proc/meminfo")) -> tuple[float, float] | None:
    """Return (total_gib, available_gib) from /proc/meminfo, or None."""
    try:
        text = meminfo_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    total_kb = avail_kb = 0
    for line in text.splitlines():
        if line.startswith("MemTotal:"):
            parts = line.split()
            if len(parts) >= 2 and parts[1].isdigit():
                total_kb = int(parts[1])
        elif line.startswith("MemAvailable:"):
            parts = line.split()
            if len(parts) >= 2 and parts[1].isdigit():
                avail_kb = int(parts[1])
    if total_kb <= 0:
        return None
    return total_kb / (1024 * 1024), avail_kb / (1024 * 1024)


def read_os_pretty_name(os_release_path: Path = Path("/etc/os-release")) -> str:
    """Read OS PRETTY_NAME from /etc/os-release safely."""
    try:
        for line in os_release_path.read_text(encoding="utf-8", errors="replace").splitlines():
            if line.startswith("PRETTY_NAME="):
                val = line.split("=", 1)[1].strip().strip('"').strip("'")
                if val:
                    return val
    except OSError:
        pass
    return "Linux"


def probe_system_checks(
    *,
    env: Mapping[str, str] | None = None,
    kvm_path: Path = Path("/dev/kvm"),
    kvm_access_fn: Callable[[Path], bool] | None = None,
    reims_path: Path | None = None,
    reims_probe: Callable[[], Path | None] | None = None,
    disk_usage_fn: Callable[[Path], Any] = shutil.disk_usage,
    disk_target: Path | None = None,
    mem_probe: Callable[[], tuple[float, float] | None] = read_memory_gib,
) -> list[SystemCheck]:
    """Run resilient prerequisite probes for the Setup Wizard."""
    checks: list[SystemCheck] = []

    # 1. KVM / Virtualization
    if kvm_path.exists():
        rw_ok = (
            kvm_access_fn(kvm_path)
            if kvm_access_fn is not None
            else os.access(kvm_path, os.R_OK | os.W_OK)
        )
        if rw_ok:
            checks.append(
                SystemCheck(
                    key="kvm",
                    title="KVM Hardware Virtualization",
                    status="ok",
                    summary="Available (/dev/kvm ready)",
                    detail="Hardware virtualization is accessible for the current user.",
                )
            )
        else:
            checks.append(
                SystemCheck(
                    key="kvm",
                    title="KVM Hardware Virtualization",
                    status="warn",
                    summary="/dev/kvm exists but lacks permissions",
                    detail="Add your user to the 'kvm' group and re-login to boot macOS VMs.",
                )
            )
    else:
        checks.append(
            SystemCheck(
                key="kvm",
                title="KVM Hardware Virtualization",
                status="fail",
                summary="/dev/kvm not found",
                detail="Requires an Apple Silicon Linux kernel with KVM enabled.",
            )
        )

    # 2. Wayland Compositor
    comp_name, is_wayland = detect_compositor(env)
    if is_wayland:
        checks.append(
            SystemCheck(
                key="wayland",
                title="Wayland Compositor",
                status="ok",
                summary=f"{comp_name} (Wayland active)",
                detail="Native Wayland session detected for tiled macOS windows.",
            )
        )
    else:
        checks.append(
            SystemCheck(
                key="wayland",
                title="Wayland Compositor",
                status="warn",
                summary=comp_name,
                detail="Corona renders macOS tiles natively under a Wayland compositor.",
            )
        )

    # 3. Reims Virtual GPU binary
    resolved_reims = (
        reims_path
        if reims_path is not None
        else (reims_probe() if reims_probe is not None else find_reims_binary(env))
    )
    if resolved_reims is not None:
        checks.append(
            SystemCheck(
                key="reims",
                title="Reims Virtual GPU (reims-ctl)",
                status="ok",
                summary="Installed",
                detail=f"Found at {sanitize_text(str(resolved_reims))}.",
            )
        )
    else:
        checks.append(
            SystemCheck(
                key="reims",
                title="Reims Virtual GPU (reims-ctl)",
                status="warn",
                summary="Not found in PATH or ~/.local/opt/reims",
                detail="Install a reims-vgpu release before creating or starting the macOS VM.",
            )
        )

    # 4. Disk Space
    target = disk_target if disk_target is not None else get_data_dir()
    probe_dir = target
    while not probe_dir.exists() and probe_dir.parent != probe_dir:
        probe_dir = probe_dir.parent
    try:
        usage = disk_usage_fn(probe_dir)
        free_gb = usage.free / (1024**3)
        if free_gb >= MIN_DISK_RECOMMENDED_GB:
            checks.append(
                SystemCheck(
                    key="disk",
                    title="Available Disk Space",
                    status="ok",
                    summary=f"{free_gb:.1f} GiB free",
                    detail="Sufficient space for a macOS VM disk and restore image.",
                )
            )
        elif free_gb >= MIN_DISK_REQUIRED_GB:
            checks.append(
                SystemCheck(
                    key="disk",
                    title="Available Disk Space",
                    status="warn",
                    summary=f"{free_gb:.1f} GiB free (40+ GiB recommended)",
                    detail="Usable for a minimal VM, but extra space is recommended for macOS apps.",
                )
            )
        else:
            checks.append(
                SystemCheck(
                    key="disk",
                    title="Available Disk Space",
                    status="fail",
                    summary=f"{free_gb:.1f} GiB free (minimum 20 GiB)",
                    detail="Free up disk space before provisioning a macOS guest image.",
                )
            )
    except OSError:
        checks.append(
            SystemCheck(
                key="disk",
                title="Available Disk Space",
                status="warn",
                summary="Unable to inspect disk usage",
                detail="Could not query free disk space for ~/.local/share.",
            )
        )

    # 5. Host Memory
    mem = mem_probe()
    if mem is not None:
        total_gb, avail_gb = mem
        if avail_gb >= MIN_RAM_RECOMMENDED_GB:
            checks.append(
                SystemCheck(
                    key="memory",
                    title="Host Memory",
                    status="ok",
                    summary=f"{avail_gb:.1f} GiB available / {total_gb:.0f} GiB total",
                    detail="Plenty of memory headroom for the macOS guest and graphics stack.",
                )
            )
        elif avail_gb >= MIN_RAM_REQUIRED_GB:
            checks.append(
                SystemCheck(
                    key="memory",
                    title="Host Memory",
                    status="warn",
                    summary=f"{avail_gb:.1f} GiB available / {total_gb:.0f} GiB total",
                    detail="Close heavy apps or lower VM RAM in Settings if boot reports low memory.",
                )
            )
        else:
            checks.append(
                SystemCheck(
                    key="memory",
                    title="Host Memory",
                    status="warn",
                    summary=f"{avail_gb:.1f} GiB available / {total_gb:.0f} GiB total",
                    detail="Corona typically needs 9–11 GiB free before booting an 8 GiB guest.",
                )
            )

    return checks


def sanitize_text(text: str, extra_secrets: Sequence[str] = ()) -> str:
    """Scrub hostnames, UUIDs, serials, ECIDs, tokens, and home usernames from text."""
    if not text:
        return ""

    out = text
    out = _BEARER_RE.sub("Bearer <redacted>", out)
    out = _TOKEN_PREFIX_RE.sub("<redacted-token>", out)
    out = _KEY_SECRET_RE.sub(r"\1\2<redacted>", out)
    out = _UUID_RE.sub("<redacted-uuid>", out)
    out = _ECID_HEX_RE.sub("<redacted-id>", out)
    out = _HOME_PATH_RE.sub("~", out)

    host_candidates: set[str] = set()
    try:
        hn = socket.gethostname().strip()
        if hn and len(hn) >= 3 and hn.lower() != "localhost":
            host_candidates.add(hn)
            short = hn.split(".", 1)[0]
            if short and len(short) >= 3 and short.lower() != "localhost":
                host_candidates.add(short)
    except OSError:
        pass

    for item in (*extra_secrets, *sorted(host_candidates, key=len, reverse=True)):
        if item and len(item) >= 3:
            out = re.sub(re.escape(item), "<redacted>", out, flags=re.IGNORECASE)

    return out


def probe_display_summary(env: Mapping[str, str] | None = None) -> str:
    """Safely summarize active monitor resolution and scale without serials or names."""
    e = env if env is not None else os.environ
    if e.get("HYPRLAND_INSTANCE_SIGNATURE") and shutil.which("hyprctl"):
        try:
            proc = subprocess.run(
                ["hyprctl", "monitors", "-j"],
                capture_output=True,
                text=True,
                timeout=2,
                check=False,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                monitors = json.loads(proc.stdout)
                if isinstance(monitors, list):
                    active = [
                        m
                        for m in monitors
                        if isinstance(m, dict)
                        and m.get("width", 0) > 0
                        and m.get("height", 0) > 0
                        and m.get("disabled") is not True
                    ]
                    mon = next((m for m in active if m.get("focused")), active[0] if active else None)
                    if mon:
                        w = int(mon.get("width", 0))
                        h = int(mon.get("height", 0))
                        scale = float(mon.get("scale", 1.0) or 1.0)
                        hz = mon.get("refreshRate")
                        hz_part = f" @ {round(float(hz))} Hz" if hz else ""
                        return f"{w}×{h} (scale {scale:g}×{hz_part})"
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
    return "Active Wayland display" if e.get("WAYLAND_DISPLAY") else "Unavailable"


def read_recent_logs(cache_dir: Path | None = None, max_lines_per_file: int = 35) -> str:
    """Read and sanitize recent Corona runtime log tails."""
    cdir = cache_dir if cache_dir is not None else get_cache_dir()
    log_names = ("open.log", "win.log", "tunnel.log")
    sections: list[str] = []
    for name in log_names:
        p = cdir / name
        if not p.is_file():
            continue
        try:
            lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        tail = lines[-max_lines_per_file:]
        if tail:
            cleaned = "\n".join(sanitize_text(line) for line in tail)
            sections.append(f"--- {name} ---\n{cleaned}")
    if not sections:
        return "No recent Corona logs found in ~/.cache/corona."
    return "\n\n".join(sections)


def collect_safe_diagnostics(
    *,
    config: CoronaConfig,
    vm_state: str,
    vm_mode: str = "none",
    corona_bin: str = "corona",
    env: Mapping[str, str] | None = None,
    cache_dir: Path | None = None,
    demo_mode: bool = False,
) -> dict[str, Any]:
    """Collect a privacy-safe diagnostics payload (no serials, ECID, UUID, tokens, hostnames)."""
    e = env if env is not None else os.environ
    comp_name, is_wayland = detect_compositor(e)
    un = os.uname()
    kernel_arch = f"{un.sysname} {un.release} ({un.machine})"
    reims_bin = find_reims_binary(e)

    corona_available = (
        (Path(corona_bin).is_file() and os.access(corona_bin, os.X_OK))
        or shutil.which(corona_bin) is not None
    )

    if demo_mode:
        logs = (
            "--- open.log (demo) ---\n"
            "corona: starting the VM macos-nocopy (fast DMA-BUF ring)\n"
            "corona: display mode resolved to 2560x1470@1 (auto 1440p cap)\n"
            "corona: Safari is on the screen\n\n"
            "--- win.log (demo) ---\n"
            "corona-win: imported 8-slot tiled DMA-BUF ring\n"
            "corona-win: mapped xdg_toplevel app_id=corona.com.apple.Safari"
        )
    else:
        logs = read_recent_logs(cache_dir=cache_dir)

    summary = {
        "os": sanitize_text(read_os_pretty_name()),
        "kernel": sanitize_text(kernel_arch),
        "compositor": f"{comp_name} ({'Wayland' if is_wayland else 'Non-Wayland'})",
        "display": sanitize_text(probe_display_summary(e)),
        "corona_cli": "Available" if corona_available else ("Demo Mode" if demo_mode else "Not found"),
        "reims_status": "Installed" if reims_bin else ("Demo Mode" if demo_mode else "Not found"),
        "vm_state": vm_state,
        "vm_mode": vm_mode,
        "demo_mode": demo_mode,
        "config": config.safe_summary(),
        "logs": sanitize_text(logs),
    }
    return summary


def format_diagnostics_report(diag: Mapping[str, Any]) -> str:
    """Render a sanitized diagnostics dict into copy-ready plain text."""
    cfg = diag.get("config") or {}
    lines = [
        "Corona Diagnostics Report (Sanitized)",
        "=====================================",
        f"OS:          {diag.get('os', 'Unknown')}",
        f"Kernel:      {diag.get('kernel', 'Unknown')}",
        f"Compositor:  {diag.get('compositor', 'Unknown')}",
        f"Display:     {diag.get('display', 'Unknown')}",
        f"Corona CLI:  {diag.get('corona_cli', 'Unknown')}",
        f"Reims:       {diag.get('reims_status', 'Unknown')}",
        f"VM State:    {diag.get('vm_state', 'unknown')} (mode={diag.get('vm_mode', 'none')})",
        f"Appearance:  theme={cfg.get('theme', 'system')}",
        f"Display Cfg: quality={cfg.get('display_quality', 'fast_1440p')}, maxpx={cfg.get('maxpx', 'auto')}, scale={cfg.get('scale', 'auto')}, nocopy={cfg.get('nocopy', 'fast')}, hud={cfg.get('hud_enabled', False)}",
        f"VM Cfg:      ram_gb={cfg.get('ram_gb', 8)}, idle_pause_min={cfg.get('idle_pause_minutes', 15)}, idle_stop_min={cfg.get('idle_stop_minutes', 20)}, virtiofs={cfg.get('virtiofs_home', False)}",
        f"Integration: clipboard={cfg.get('clipboard_sync', True)}, handoff={cfg.get('linux_handoff', True)}, auto_sync={cfg.get('auto_sync_launchers', True)}",
        "",
        "Recent Logs:",
        str(diag.get("logs", "")),
    ]
    return sanitize_text("\n".join(lines)) + "\n"
