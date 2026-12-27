# Changelog

## 1.1.1

### Changed

- Extract APK and Pull check the names a device reports more strictly, and
  Extract APK always saves inside its own folder.

## 1.1.0

### Added

- **AI, optional and off by default.** Settings has a new AI section with
  two switches, and nothing runs until one is turned on.
  - **Agent bridge (MCP):** a loopback-only MCP server (Streamable HTTP,
    bearer token) for Claude Code, Codex, OpenCode and other MCP clients.
    Read tools: devices, device info, live logcat with a cursor and
    long-polling, the crash buffer, screenshots, the UI tree, packages,
    files and dumpsys. Control tools (taps, swipes, typing, keys, launching
    apps) and shell tools (any `adb shell` command, install, uninstall,
    clear data) each need their own switch. An app-bar chip and an activity
    log show what the agent is doing.
  - **Built-in assistant:** Ollama, Claude API or any OpenAI-compatible
    server. Adds an Assistant tab, **Explain errors** in Logcat and a
    command helper in Shell that types a suggested command without running
    it.
- No new dependencies: HTTP, JSON-RPC and streaming use `dart:io`.

### Fixed

- adb commands started by DroidDeck no longer outlive it. Closing the app, a
  crash or a kill left `adb logcat` running in the background, still
  streaming from the phone, along with any recording, transfer or install in
  progress: adb ignores a closed output pipe, so it never noticed. Each of
  them now runs under a small `/bin/sh` watchdog that stops it as soon as
  DroidDeck goes away. In the Flatpak, where adb runs on the host through
  flatpak-spawn, the host adb is stopped with `flatpak-spawn --watch-bus`.
  The adb server itself keeps running, as before (`adb kill-server` stops
  it).

### Security

- Apps tab: package names reported by the device are checked against
  Android's naming rule before they reach a local path or an adb command. A
  hostile device or USB gadget could report a name like
  `../../.config/autostart` and make **Extract APK** write files outside its
  folder; such names are now ignored (#12).

## 1.0.4

### Fixed

- Files tab: **Push here** opens a file picker (#8). The picker failed
  silently on every desktop, so the Apps tab's APK picker always fell back to
  a typed path and the Screen tab's **Save…** always reported "Save
  cancelled". Desktops without an XDG desktop portal, such as many XFCE
  installs, now get GTK's own file dialog instead.
- Apps tab: cancelling the APK picker no longer opens a typed-path prompt.
- Shell tab: Ctrl+C copies selected text and still interrupts when nothing
  is selected, and a right click opens a Copy/Paste menu (#9). Ctrl+Shift+V
  and Shift+Insert paste, Ctrl+Insert copies. Ctrl+A reaches the shell again
  (start of line); select all moves to Ctrl+Shift+A.

## 1.0.3

### Added

- Files tab: **Rename…** in a file or folder's menu. The dialog preselects the
  name without its extension. A name that is already taken is refused rather
  than overwritten. Changing only the case (`IMG.JPG` → `img.jpg`) works on
  the case-insensitive `/sdcard`.

### Changed

- Files tab: the New folder and Rename dialogs reject a name that contains `/`
  or is `.` or `..`, and keep the button disabled until the name is valid.

## 1.0.2

### Added

- Linux arm64 build: a `droiddeck_<version>_arm64.deb` next to the x86-64 one.
- `adb-deck` snap for Snap Store, strictly confined, for amd64 and arm64. adb
  is bundled in the snap.
- CI builds, tests and smoke-runs the app and the snap on native x64 and arm64
  runners, and attaches the `.deb` of each architecture to a published release.

### Changed

- `packaging/build_deb.sh` builds the package for the architecture of the
  machine it runs on (amd64 or arm64).
- The README install section names the arm64 package.

## 1.0.1

### Fixed

- Shell tab: the built-in terminal sets `TERM=xterm-256color`, so full-screen
  tools such as `top` and `vi` render correctly when DroidDeck is launched from
  the app grid.

### Changed

- Wireless tab: after enabling TCP debugging, a note explains that port 5555
  stays open on the device, with a one-click **Revert to USB** (`adb usb`)
  button.

## 1.0.0

First release: live device dashboard, logcat viewer, app manager, device file
explorer, screen tools, wireless debugging and an interactive adb shell.
