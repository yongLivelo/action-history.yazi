# action-history.yazi

Unified undo/redo for [Yazi](https://yazi-rs.github.io): create (also bulk create), link, rename (also bulk rename), move, paste and trash, shared by every Yazi window. Linux only.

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

[[mgr.prepend_keymap]]
on = "A"
run = "plugin action-history -- --action=bulk_create"
desc = "Create several files or directories (tracked)"

[[mgr.prepend_keymap]]
on = "-"
run = "plugin action-history -- --action=link"
desc = "Symlink the absolute path of yanked files (tracked)"

[[mgr.prepend_keymap]]
on = "_"
run = "plugin action-history -- --action=link --relative"
desc = "Symlink the relative path of yanked files (tracked)"

[[mgr.prepend_keymap]]
on = "<C-->"
run = "plugin action-history -- --action=hardlink"
desc = "Hardlink yanked files (tracked)"
```

Needs `setsid` and `findmnt` (util-linux), and `gio` (glib2) for trashing. Optional: `trash-undo` on `PATH` (from [yongLivelo/dotfiles](https://github.com/yongLivelo/dotfiles), `.local/bin`), which `u` falls back to when the history is empty (see below).

## Behaviour

- `u` undoes the newest entry, `U` redoes it. Undoing a create or a paste trashes what was made; undoing a trash brings back the copy from that trash, not a newer copy of the same path. `u` first waits 0.7 s, because Yazi reports a trash or paste up to half a second late.
- Yazi doesn't report what its own `a`, `A`, `-`, `_` and `<C-->` make, so `u` only knows the files made with the keys above, which do the same. `A` opens `$EDITOR` (or `vi`) for the names, one per line, then shows them and asks. One `u` trashes all that one key press made; for a link that is the link, never the file it points to.
- Quitting Yazi in the middle of an undo or redo keeps its entry: the same key does the rest next time. If the terminal closes, a file being moved is still moved whole; if nothing else was left to move, the next press only drops the entry ("no longer exist").
- If the drive fills up while an undo or redo copies a file to it, the part copied is removed and the file stays where it was: free some space and press the same key again.
- If something is in the way (a new file has the old name, or a folder the file has to leave or go back to is read-only now), `u` says so and keeps the entry: make room and press `u` again. Do that outside Yazi, or `u` first undoes the change that made room. A second `u` right after the message drops the entry if the same thing is still in the way, and goes on to older ones; a trashed file stays in the trash. `U` works the same way, but making room in Yazi leaves it nothing to redo, as every new action does.
- Yazi reports a big trash, paste, move or delete in groups about half a second apart; groups less than 0.7 s apart are undone by one `u`. So two separate actions of one kind that end that close together become one undo, and a paste whose files take longer than that each still needs several.
- With no history left, `u` runs `trash-undo` (restores the last trashed batch, also from outside Yazi), and `U` trashes those same files again (not if one of their names holds a line break). Not while `U` can still redo a create or a paste: the newest files in the trash may be the ones that undo put there, so `u` then says "Nothing to undo". `U` with nothing to redo does nothing.
- A permanent delete (`D`) can't be undone: `u` says so once and moves on to older entries. So does an entry whose files are gone since (a created file you deleted, a trashed one you emptied from the trash), so it never blocks older ones.
- A forced paste (`P`) of a folder onto one of the same name merges the two, and Yazi doesn't report that. `u` leaves the whole paste alone, and drops its entry, when a pasted folder holds a name the source folder doesn't have (also a file added since) or when that source is gone or remote: trash it by hand if you want it gone. After a forced cut and paste nothing is left to compare with: `u` moves the whole folder back, with the files it held before.
- A forced cut and paste of two files with the same name (from two folders) leaves only one of them, and nothing tells which. `u` leaves that file where it is ("gone since") and moves the others back.
- A cut and paste to another drive that couldn't delete an original (a folder you can't write to) is undone as a paste: `u` trashes the copy and leaves the original (a folder whose original was partly deleted is left alone, and its entry dropped). Files of the same cut that did move are a separate entry, undone first.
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
