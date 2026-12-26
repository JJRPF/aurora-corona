<!-- SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later -->
# Corona GUI

Native **GTK4 + Libadwaita** desktop control center for Corona (`com.aurorasilicon.Corona`), built with Python and PyGObject to work cleanly across Linux distributions and Wayland compositors (Fedora GNOME/KDE, Omarchy Hyprland, Arch ARM, NixOS).

## Features

- **Apps (default view):** Live VM status pill (`Stopped`, `Starting`, `Running`, `Paused`), **Open macOS Desktop** and **Start / Stop VM** actions, active display preset badge, searchable macOS app launcher reading `~/.local/share/corona/apps.json` (with starter fallback list), and **Sync Linux Launchers**.
- **Settings:** Native Libadwaita preferences persisted atomically to `~/.config/corona/config.json`:
  - **Display & Performance:** Resolution cap (`auto`, `0`/native, `2560`, `3200`, `3840`), HiDPI scale (`auto`, `1`, `2`), and Performance HUD (`--stats`).
  - **VM & Resources:** Guest RAM (`4–16` GiB), idle auto-stop policy (`Off`, `10`, `20`, `30`, `60` min), and experimental `virtiofs` shared home toggle.
  - **Desktop Integration:** Clipboard sync (`--clipboard`), Linux URL/file handoff, and automatic `.desktop` launcher sync.
- **Setup Wizard:** Four-step guided setup (available both in the sidebar and as a modal `Adw.Dialog`):
  1. System readiness checks (KVM, Wayland compositor, Reims, disk space, memory).
  2. Native file chooser for your own Apple macOS `.ipsw` restore image (validates extension and readability; Corona never includes or downloads Apple firmware).
  3. Recommended everyday defaults.
  4. Guided VM provisioning and macOS Screen Recording / Accessibility permissions checklist.
- **Diagnostics:** Privacy-safe environment summary and log viewer with one-click **Copy Diagnostics**. Serial numbers, ECIDs, UUIDs, tokens, and hostnames are never collected or copied.

## Running

```bash
# Normal mode (uses repo scripts/corona or corona on PATH)
./gui/corona-gui

# Demo mode (mock backend; never writes ~/.config/corona or boots a VM)
./gui/corona-gui --demo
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
python3 -m py_compile gui/corona-gui gui/corona_gui/*.py gui/corona_gui/views/*.py gui/tests/*.py

# Desktop entry validation
desktop-file-validate gui/com.aurorasilicon.Corona.desktop

# Offline headless Wayland render & screenshot test (no VM started)
./window/test/gui-offline.sh
```
