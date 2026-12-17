# rex-mouse-follow-focus

Keep the macOS pointer on the Rex pane that has keyboard focus, so the scroll
wheel goes to the pane you are working in instead of the one it happens to
hover.

Rex routes the wheel by pointer position, not focus. When you switch panes with
the keyboard, the pointer stays behind and the next scroll lands in the old
pane. This daemon moves the pointer to the focused pane, just inside its right
edge, so it neither blocks the text nor the next scroll.

## Requirements

- macOS (the daemon reads the accessibility tree and warps the cursor)
- a Swift toolchain for building (`swiftc` from Xcode Command Line Tools)
- Rex, with Rust-free plugins loaded by [Amber](https://github.com/rawnly/amber)

The daemon needs no new permissions: reading the accessibility tree uses the
permission the launching terminal already has, and warping the cursor needs
none.

## Install

Build the daemon:

```sh
swiftc -O -sdk "$(xcrun --show-sdk-path)" main.swift -o rex-mouse-follow-focus
```

Then register the plugin in `~/.config/rex/init.lua`, inside `amber.setup`:

```lua
{
  "leovoon/rex-mouse-follow-focus",
  path = "/path/to/rex-mouse-follow-focus",
  main = "rex-mouse-follow-focus",
  opts = { keys = { menu = "ctrl+alt+m", toggle = "ctrl+alt+shift+m" } },
},
```

Reload the config (`rex config reload`), then press `ctrl+alt+m` and pick
**Enable**. The daemon is detached and keeps running across Rex restarts.

## Rex plugin

The plugin in `lua/rex-mouse-follow-focus/` adds a `rex.ui` menu and actions.

Keys (from `opts.keys`):

- `ctrl+alt+m` opens the menu: Enable/Disable, Position, Offset, Restart
- `ctrl+alt+shift+m` toggles the daemon directly

Menu items:

- **Enable / Disable** starts or stops the daemon
- **Position** picks where in the pane the pointer parks: right edge
  (default), center, or left edge
- **Offset** sets the distance in points from that edge (default 24)
- **Restart** applies changed settings to a running daemon

Plugin options: `anchor`, `margin`, `binary`, `rex_bin`, `enabled`, `keys`.

Settings changed from the menu are stored in
`~/.local/state/rex/amber/leovoon/rex-mouse-follow-focus/state.json`. The daemon
reads the same file (`--config-file`) and reloads on `SIGUSR1`, so Position and
Offset changes apply without a restart. Its log is `daemon.log` beside it.

`setup` never starts the daemon, because it also runs on `rex config check`.
Enable it once with the key; the detached daemon then survives Rex restarts.

## Run without the plugin

```sh
./rex-mouse-follow-focus
```

Flags:

- `--dry-run` log focus changes and layout rectangles without moving the mouse
- `--anchor right|center|left` where inside the pane to park the pointer
- `--margin N` points from the pane edge for the left/right anchors (default 24)
- `--session session:...` follow one session only
- `--rex PATH` use a specific rex binary
- `--pid-file PATH` single-instance guard (`flock`, released on shutdown)
- `--config-file PATH` JSON settings to reload live on `SIGUSR1`
- `--log-file PATH` bounded log file for a detached daemon
- `--verbose` log skipped warps and other detail

Stop it with `Ctrl-C` or `pkill rex-mouse-follow-focus`.

## How it works

1. Listens to `rex events --all --json` and reacts to `session_view_changed`.
2. Reads that session's view (`rex api call -s <session> session.view`) for the
   focused block and the normalized rectangle of every block.
3. Matches the session to its Rex window by scoring each window's terminal
   accessibility frames against the session's pane rectangles.
4. Anchors against the terminal frame that matches the focused block, so app
   chrome such as the Rex sidebar cannot shift the pointer.
5. Warps the cursor with `CGWarpMouseCursorPosition`, but only when Rex is
   frontmost and the pointer is not already where it belongs.

It follows every session on the server, so it does not need to be started from
a Rex pane.

When a layout changes under the same focus (a sidebar opens, a divider moves),
it waits 200 ms for the layout to settle and re-anchors only if the pointer is
still in the old pane, so it does not fight a drag or a click in the sidebar.

## Limits

- Floating layers are ignored; only tiled layouts are mapped.
- The daemon is macOS-only. The plugin and its menu are portable Rex.
