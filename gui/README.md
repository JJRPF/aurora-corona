<!-- SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later -->
# Corona GUI

Native **GTK4 + Libadwaita** desktop control center for Corona (`com.aurorasilicon.Corona`), built with Python and PyGObject to work cleanly across Linux distributions and Wayland compositors (Fedora GNOME/KDE, Omarchy Hyprland, Arch ARM, NixOS).

## Features

- **Appearance & Dark Mode:** Follows your desktop color scheme automatically (`Auto (System)` via freedesktop portal with graceful fallback to `GTK_THEME`, Omarchy theme mode, and `gsettings`), or forces **Light** / **Dark** mode from Settings or `--theme`.
- **Apps (default view):** Live VM status pill (`Stopped`, `Starting`, `Running`, `Paused`), **Open macOS Desktop** and **Start / Stop VM** actions, active display preset badge, searchable macOS app launcher reading `~/.local/share/corona/apps.json` (with real `.png`/`.svg`/`.webp`/`.icns` and hicolor `corona-<slug>` icon rendering plus symbolic fallback), **Linux Shortcuts…** selector, and **Sync Linux Launchers**.
- **Linux Shortcuts Selector:** Pick exactly which macOS apps get Linux `.desktop` entries (**Select All**, **Select None**, **Smart Defaults** that skip built-in stock macOS apps while keeping productivity and third-party apps enabled), automatically pruning unchecked Corona shortcuts on sync.
- **Settings:** Native Libadwaita preferences persisted atomically to `~/.config/corona/config.json`:
  - **Appearance:** Auto (System), Light, Dark.
  - **Display & Performance:** Resolution cap (`auto`, `0`/native, `2560`, `3200`, `3840`), HiDPI scale (`auto`, `1`, `2`), and Performance HUD (`--stats`).
  - **VM & Resources:** Guest RAM (`4–16` GiB), idle auto-stop policy (`Off`, `10`, `20`, `30`, `60` min), and experimental `virtiofs` shared home toggle.
  - **Desktop Integration:** Clipboard sync (`--clipboard`), Linux URL/file handoff, automatic `.desktop` launcher sync, and Linux App Shortcuts picker.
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
