# action-history.yazi

Unified undo/redo for [Yazi](https://yazi-rs.github.io): create, rename (also bulk rename), move, paste and trash, shared by every Yazi window. Linux only.

## Install

```sh
ya pkg add yongLivelo/action-history
```

`~/.config/yazi/init.lua`:

```lua
require("action-history"):setup()
```

`~/.config/yazi/keymap.toml`:

```toml
[[mgr.prepend_keymap]]
on = "u"
run = "plugin action-history -- --action=undo"
desc = "Undo last file operation"

[[mgr.prepend_keymap]]
on = "U"
run = "plugin action-history -- --action=redo"
desc = "Redo last undone file operation"

[[mgr.prepend_keymap]]
on = "a"
run = "plugin action-history -- --action=create"
desc = "Create a file or directory (tracked)"
```

Needs `gio` (glib2) for trashing. Optional: `trash-undo` / `trash-redo` on `PATH` (from [yongLivelo/dotfiles](https://github.com/yongLivelo/dotfiles), `.local/bin`), which `u` and `U` fall back to when the history is empty.

## Behaviour

- `u` undoes the newest entry, `U` redoes it. Undoing a create or a paste trashes what was made; undoing a trash brings back the copy from that trash, not a newer copy of the same path.
- With no history left, `u` runs `trash-undo` (restores the last trashed batch, also from outside Yazi), and `U` can redo that. `U` with nothing to redo does nothing.
- A permanent delete (`D`) can't be undone: `u` says so once and moves on to older entries. So does an entry whose files are gone since (a created file you deleted, a trashed one you emptied from the trash), so it never blocks older ones.
- All Yazi windows share one history: `$XDG_STATE_HOME/yazi-action-history/history.json` (100 entries).
- On drives where `gio` won't trash (like `/tmp`), undo uses that drive's own `.Trash-<uid>`, as Yazi's `d` does.
- Pastes recorded by [sys-clipboard.yazi](https://github.com/yongLivelo/sys-clipboard.yazi) are undone too: `u` trashes the pasted copy and puts an overwritten file back.

The comments in `main.lua` cover the edge cases.

## Tests

```sh
lua tests/main.lua
```

Plain Lua with Yazi's APIs stubbed. State and trash live in a temp folder and the trash commands are fakes, so it never touches your real history or trash. Prints `ok: yazi action-history`, or a `FAIL:` line per broken check and exits non-zero.

## License

MIT (`LICENSE`).
