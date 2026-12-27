<!-- SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later -->
# Corona GUI

Native **GTK4 + Libadwaita** desktop control center for Corona (`com.aurorasilicon.Corona`), built with Python and PyGObject to work cleanly across Linux distributions and Wayland compositors (Fedora GNOME/KDE, Omarchy Hyprland, Arch ARM, NixOS).

## Features

- **Appearance & Dark Mode:** Follows your desktop color scheme automatically (`Auto (System)` via freedesktop portal with graceful fallback to `GTK_THEME`, Omarchy theme mode, and `gsettings`), or forces **Light** / **Dark** mode from Settings or `--theme`.
- **Seamless Mode Lifecycle & Performance Card:** Live VM status pill (`Running`, `Paused`, `Stopped`, `Starting…`), **Open macOS Desktop**, 1-click **Pause / Resume** (wired to `reims-ctl pause/resume` with clean fallback when unavailable), **Start / Stop VM**, **Display Quality** preset (`Native HiDPI 2×`, `Balanced 3K`, `Fast 1440p`), and **Idle Auto-Pause** selector (`Off`, `5m`, `15m`, `30m`) persisted in `~/.config/corona/config.json`.
- **Apps (default view):** 1-click searchable macOS app launcher grid reading `~/.local/share/corona/apps.json` with real cached icons (`.png`/`.svg`/`.webp`/`.icns` and hicolor `corona-<slug>`), per-app **Launch** buttons that auto-resume a paused VM before opening the window, **Linux Shortcuts…** selector, and **Sync to Linux App Launcher** (invokes `corona-sync-apps --scan-vm` when the VM is running).
- **Linux Shortcuts Selector:** Pick exactly which macOS apps get Linux `.desktop` entries (**Select All**, **Select None**, **Smart Defaults** that skip built-in stock macOS apps while keeping productivity and third-party apps enabled), automatically pruning unchecked Corona shortcuts on sync.
- **Settings:** Native Libadwaita preferences persisted atomically to `~/.config/corona/config.json`:
  - **Appearance:** Auto (System), Light, Dark.
  - **Display & Performance:** Seamless quality preset (`Native HiDPI 2×`, `Balanced 3K`, `Fast 1440p`), resolution cap (`auto`, `0`/native, `2560`, `3200`, `3840`), HiDPI scale (`auto`, `1`, `2`), and Performance HUD (`--stats`).
  - **VM & Resources:** Guest RAM (`4–16` GiB), idle auto-pause (`Off`, `5m`, `15m`, `30m`), and idle auto-stop (`Off`, `10`, `20`, `30`, `60` min).
  - **Handoff & Shared Folder:** macOS → Linux URL handoff (`http`/`https`/`mailto`), shared Linux folder (`virtiofs`) toggle and configurable host folder path, clipboard sync (`--clipboard`), automatic `.desktop` launcher sync, and Linux App Shortcuts picker.
  - **Setup:** Re-run the guided Setup Wizard modal anytime (the top-bar **Guided Setup** button automatically hides once initial setup completes).
- **Diagnostics:** Privacy-safe environment summary and log viewer with one-click **Copy Diagnostics**. Serial numbers, ECIDs, UUIDs, tokens, and hostnames are never collected or copied.

## Running

```bash
# Normal mode (uses repo scripts/corona or corona on PATH)
./gui/corona-gui

# Demo mode (mock backend; never writes ~/.config/corona or boots a VM)
./gui/corona-gui --demo
./gui/corona-gui --demo --theme dark
# or:
CORONA_GUI_DEMO=1 ./gui/corona-gui
```

## Dependencies

- Python 3.10+
- PyGObject (`python-gobject` / `python3-gobject`)
- GTK 4 (`gtk4`) and Libadwaita 1 (`libadwaita`)

## Verification

```bash
# Python unit tests + bytecode check
python3 -m unittest discover -s gui/tests -v

# Desktop entry validation
desktop-file-validate gui/com.aurorasilicon.Corona.desktop

# Offline headless Wayland render & screenshot test in both dark and light modes (no VM started)
./window/test/gui-offline.sh
```
