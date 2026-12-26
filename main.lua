--- @since 25.12.29

local MAX_HISTORY = 100

-- an XDG base folder: $var, or ~ plus the default
local function xdg(var, default)
	local base = os.getenv(var)
	return (base and base ~= "") and base or (os.getenv("HOME") or "") .. default
end

local function state_dir()
	return xdg("XDG_STATE_HOME", "/.local/state") .. "/yazi-action-history"
end

-- not ya.json_encode: it writes a non-UTF-8 file name as a byte array, which decodes to a table
local function json_escape(s)
	s = s:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
	return s
end

-- only strings, lists and objects: history entries hold nothing else
local function json_encode(v)
	if type(v) == "string" then
		return '"' .. json_escape(v) .. '"'
	end
	local out = {}
	if #v > 0 or next(v) == nil then
		for i = 1, #v do
			out[#out + 1] = json_encode(v[i])
		end
		return "[" .. table.concat(out, ",") .. "]"
	end
	local keys = {}
	for k in pairs(v) do
		keys[#keys + 1] = k
	end
	table.sort(keys)
	for _, k in ipairs(keys) do
		out[#out + 1] = json_encode(k) .. ":" .. json_encode(v[k])
	end
	return "{" .. table.concat(out, ",") .. "}"
end

local function json_decode(s)
	local i = 1
	local function skip()
		while s:sub(i, i):match("%s") do
			i = i + 1
		end
	end
	local function parse()
		skip()
		local c = s:sub(i, i)
		if c == '"' then
			i = i + 1
			local out = {}
			while i <= #s do
				local ch = s:sub(i, i)
				if ch == '"' then
					i = i + 1
					return table.concat(out)
				end
				if ch == "\\" then
					local n = s:sub(i + 1, i + 1)
					if n == '"' or n == "\\" then
						out[#out + 1] = n
					elseif n == "n" then
						out[#out + 1] = "\n"
					elseif n == "r" then
						out[#out + 1] = "\r"
					elseif n == "t" then
						out[#out + 1] = "\t"
					else
						out[#out + 1] = n
					end
					i = i + 2
				else
					out[#out + 1] = ch
					i = i + 1
				end
			end
			return table.concat(out)
		elseif c == "{" then
			i = i + 1
			local obj = {}
			skip()
			if s:sub(i, i) == "}" then
				i = i + 1
				return obj
			end
			while i <= #s do
				local k = parse()
				skip()
				if s:sub(i, i) == ":" then
					i = i + 1
				end
				local v = parse()
				if k ~= nil then
					obj[k] = v
				end
				skip()
				local d = s:sub(i, i)
				i = i + 1
				if d == "}" then
					break
				end
			end
			return obj
		elseif c == "[" then
			i = i + 1
			local arr = {}
			skip()
			if s:sub(i, i) == "]" then
				i = i + 1
				return arr
			end
			while i <= #s do
				arr[#arr + 1] = parse()
				skip()
				local d = s:sub(i, i)
				i = i + 1
				if d == "]" then
					break
				end
			end
			return arr
		end
	end
	local ok, res = pcall(parse)
	if ok then
		return res
	end
	return nil
end

local function state_file()
	return state_dir() .. "/history.json"
end

local function read_state_file()
	local f = io.open(state_file(), "r")
	if not f then
		return ""
	end
	local s = f:read("*a") or ""
	f:close()
	return s
end

-- Is the history file's text no longer `seen`? The size is looked at once more after the read, which takes
-- about 1 ms for a history of 10,000 files: long enough for another window to save meanwhile
local function changed_since(seen)
	if read_state_file() ~= seen then
		return true
	end
	local f = io.open(state_file(), "r")
	local size = f and f:seek("end") or 0
	if f then
		f:close()
	end
	return size ~= #seen
end

local function load_state(raw)
	raw = raw or read_state_file()
	local data = json_decode(raw)
	if type(data) ~= "table" then
		return {}, {}
	end
	local undo = type(data.undo) == "table" and data.undo or {}
	local redo = type(data.redo) == "table" and data.redo or {}
	-- a file cut off by a power loss or a partial copy: its last entry may end in half a path, and u would trash
	-- whatever that names
	if not raw:find("%]%s*}%s*$") then
		table.remove(#undo > 0 and undo or redo)
	end
	-- older versions saved a trash-undo without its paths: which files it restored is unknown, so drop it
	for _, stack in ipairs({ undo, redo }) do
		for i = #stack, 1, -1 do
			if stack[i].kind == "trash" and #(stack[i].paths or {}) == 0 then
				table.remove(stack, i)
			end
		end
	end
	return undo, redo
end

-- seen: the history text these stacks were made from. If another window wrote the file since, nothing is
-- saved and the second result is true
local function save_state(undo_stack, redo_stack, seen)
	local path = state_file()
	-- a temp file per save: two windows saving at once must not write into the same one
	local tmp = ("%s.tmp.%d.%d"):format(path, os.time(), math.random(1, 2 ^ 30))
	local f = io.open(tmp, "w")
	if not f then
		-- only then make the folder (a shell per save is slow; fs.create is async-only, this runs sync)
		os.execute("mkdir -p -- '" .. state_dir():gsub("'", "'\\''") .. "'")
		f = io.open(tmp, "w")
		if not f then
			return
		end
	end
	local text = json_encode({ undo = undo_stack or {}, redo = redo_stack or {} })
	-- a short write (full disk) must not replace the history with a cut-off file
	local written = f:write(text)
	written = f:close() and written
	-- shortcut: a write in the few microseconds between this check and the rename is still lost; needs a file lock,
	-- which plain Lua doesn't have
	local stale = written and seen and changed_since(seen)
	if written and not stale and os.rename(tmp, path) then
		return text
	end
	os.remove(tmp)
	return nil, stale
end

-- Read the history file before every change: each yazi window writes the whole file, so a copy
-- kept in memory would drop what another window recorded meanwhile. Parsing is the slow part
-- (tens of ms with a big bulk rename in the history), so it only happens when the text differs
-- from what this window last read or wrote.
local function ensure_state(state)
	local raw = read_state_file()
	if raw ~= state._raw then
		state._raw = raw
		state._undo_stack, state._redo_stack = load_state(raw)
	end
end

local function notify(level, msg)
	ya.notify({
		title = "History",
		-- yazi shows nothing at all for text that isn't valid UTF-8, which a file name may not be
		content = utf8.len(msg) and msg or msg:gsub("[\x80-\xff]", "?"),
		timeout = 3,
		level = level,
	})
end

-- Every change to the history goes through here: fn(state) changes the stacks, then they are saved. If another
-- window saved meanwhile, its history is read and fn runs again on that, so fn must be safe to run twice.
-- Remembers the text written, so this window's next change needn't parse it again. Returns what fn returns.
local function change(state, fn)
	local result, stale
	repeat
		ensure_state(state)
		result = fn(state)
		state._raw, stale = save_state(state._undo_stack, state._redo_stack, state._raw)
	until not stale
	if not state._raw then
		notify("error", "Could not save undo history: " .. state_file())
	end
	return result
end

-- add an entry on top of a stack, keeping MAX_HISTORY
local function add(stack, entry)
	table.insert(stack, entry)
	if #stack > MAX_HISTORY then
		table.remove(stack, 1)
	end
end

-- a new action: nothing is left to redo
local function push_undo(state, entry)
	change(state, function()
		state._redo_stack = {}
		add(state._undo_stack, entry)
	end)
end

-- A trash, paste, move or delete reported by yazi, which reports a big one in groups about 0.5 s apart: a
-- group soon after this window's last report joins its entry, so one undo takes all of them.
-- Compared as a table, not by its text: an entry that was undone, or read back after another window's
-- change, is a new table and is left alone.
-- shortcut: two actions of one kind that end within 0.7 s become one undo, and a file that takes longer than
-- that splits its action in two; fine until yazi's events say which action they belong to
local function push_report(state, entry)
	local now = ya.time()
	change(state, function()
		local last = state._undo_stack[#state._undo_stack]
		local joins = last and last == state._reported and last.kind == entry.kind and not last.try_at
		if joins and now - state._reported_at < 0.7 then
			for _, key in ipairs({ "items", "paths", "from" }) do
				for _, it in ipairs(entry[key] or {}) do
					table.insert(last[key], it)
				end
			end
		else
			state._redo_stack = {}
			add(state._undo_stack, entry)
			state._reported = entry
		end
	end)
	state._reported_at = now
end

local push_undo_sync = ya.sync(push_undo)

local push_redo_sync = ya.sync(function(state, entry)
	change(state, function()
		add(state._redo_stack, entry)
	end)
end)

-- The newest entry of a stack ("_undo_stack" or "_redo_stack") as JSON text, or nil. It stays in the
-- history until `finish`, so a quit or crash halfway leaves it there and the next press does the rest.
-- try_at: the time of the first try, saved now so that retry knows how old the copies already trashed are.
-- The second result is the message that kept this same entry on the last press in this window, or nil.
local start = ya.sync(function(state, name, now)
	ensure_state(state)
	if #state[name] == 0 then
		return nil -- nothing to save
	end
	local text = change(state, function()
		local entry = state[name][#state[name]]
		if entry then
			entry.try_at = entry.try_at or now
			return json_encode(entry)
		end
	end)
	return text, text == state._kept and state._why or nil
end)

-- End the work on the entry `start` gave as `text`: it moves to the stack `to`, is updated in place when
-- `to` is its own stack (a retry), or is dropped without one. Found by its text, not taken from the top:
-- a new action may have been recorded meanwhile. why: the message that keeps it, for `start`.
local finish = ya.sync(function(state, name, text, to, entry, why)
	if to and to ~= name then
		entry.try_at, entry.half = nil, nil
	end
	state._kept, state._why = to == name and json_encode(entry) or nil, why
	change(state, function()
		local stack = state[name]
		for i = #stack, 1, -1 do
			if json_encode(stack[i]) == text then
				if to == name then
					stack[i] = entry
				else
					table.remove(stack, i)
				end
				break
			end
		end
		if to and to ~= name then
			add(state[to], entry)
		end
	end)
end)

-- undoing a create or a paste put its files in the trash, where trash-undo would find them
local undid_new_files = ya.sync(function(state)
	ensure_state(state)
	for _, entry in ipairs(state._redo_stack) do
		if entry.kind == "create" or entry.kind == "paste" then
			return true
		end
	end
	return false
end)

-- each key press runs in its own task: a second u/U while one still runs would take the next entry
-- and see files half-moved, so it waits its turn instead (per window; windows rarely undo at once)
-- returns the action still running, or nil once this one holds the claim
local claim = ya.sync(function(state, action)
	if state._busy then
		return state._busy
	end
	state._busy = action
end)

local release = ya.sync(function(state)
	state._busy = nil
end)

-- a Url's file path: in search results tostring gives "search://kw:1:1//dir/f", which mv and the trash
-- can't use. nil for a remote Url (sftp://...): its path would name an unrelated file on the local disk
local function path_of(u)
	local spec = u.spec or u
	if spec.is_regular or spec.is_search then
		return tostring(u.path)
	end
end

-- the local paths of a list of Urls; a remote one adds nothing
local function paths_of(list)
	local paths = {}
	for _, u in ipairs(list or {}) do
		paths[#paths + 1] = path_of(u)
	end
	return paths
end

-- the second result: is it a list of search results?
local get_cwd = ya.sync(function()
	local cwd = cx.active.current.cwd
	return path_of(cwd), (cwd.spec or cwd).is_search
end)

-- the local files yanked to copy; none after a cut, which yazi doesn't link to either
local get_copied = ya.sync(function()
	local paths = {}
	for _, f in pairs(cx.yanked.is_cut and {} or cx.yanked) do
		paths[#paths + 1] = path_of(f.url or f) -- a File since yazi 26.8.15, a Url before
	end
	return paths
end)

local function run_cmd(program, args)
	local output, err = Command(program):arg(args):output()
	if err then
		return false, tostring(err)
	end
	if not (output and output.status and output.status.success) then
		local stderr = output and output.stderr or ""
		local stdout = output and output.stdout or ""
		local detail = stderr ~= "" and stderr or stdout
		return false, detail ~= "" and detail:gsub("%s+$", "") or (program .. " failed")
	end
	return true, (output.stdout or ""):gsub("%s+$", "")
end

local function path_exists(path)
	return fs.cha(Url(path)) ~= nil
end

-- a folder's path without symlinks, or nil
local function real_path(dir)
	-- -z: NUL-ended, so a folder name ending in whitespace survives run_cmd's trim
	local ok, out = run_cmd("realpath", { "-mz", "--", dir })
	return ok and out:match("^(/.-)\0$") or nil
end

-- Can mv rename from folder $1 to folder $2? findmnt too: between bind mounts of one drive mv copies, and `stat`
-- can't tell those apart
local SAME_MOUNT = [[same_mount() {
	[ "$(stat -c '%d %m' -- "$1")" = "$(stat -c '%d %m' -- "$2")" ] &&
		[ "$(findmnt -nfo TARGET -T "$1" 2>/dev/null)" = "$(findmnt -nfo TARGET -T "$2" 2>/dev/null)" ]
}
]]

-- copy ARGS: cp -a that fails only when a file isn't copied whole. cp -a exits 1 when the drive can't hold an ACL,
-- a date or an owner, where mv only warned: with no other error, go on (LC_ALL=C: the check reads its messages)
-- drop PATHS: delete them; find: rm can't empty a read-only folder
local COPY = [[copy() {
	err=$(LC_ALL=C cp -a "$@" 2>&1)
	code=$?
	if [ "$code" -gt 1 ] || { [ "$code" = 1 ] && printf '%s\n' "$err" | grep -Eqv '^cp: (preserving|failed to preserve) '; }; then
		printf %s "$err" >&2
		return 1
	fi
}
drop() {
	[ $# -gt 0 ] || return 0
	find "$@" -type d -exec chmod u+w {} + 2>/dev/null
	rm -rf -- "$@"
}
]]

-- Between two drives mv copies, and a full drive leaves a cut-off file under the real name: copy to a temp
-- name beside the target instead, and delete the source only once that copy has the real name.
-- A temp name still there after mv -n means a file appeared at the target: the source stays, which move_path reports
-- -w: a source that can't be deleted would leave both, and the second copy would be in the way of every later try
local MOVE = SAME_MOUNT .. COPY .. [[from=$1; to=$2
if same_mount "${from%/*}/" "${to%/*}/"; then
	exec mv -n -T -- "$from" "$to"
fi
[ -w "${from%/*}/" ] || exit 1
tmp=$(mktemp -u -- "${to%/*}/.ahcopy.XXXXXX") || exit 1
copy -T -- "$from" "$tmp" || { drop "$tmp"; exit 1; }
mv -n -T -- "$tmp" "$to"
if [ -e "$tmp" ] || [ -L "$tmp" ]; then drop "$tmp"; exit 0; fi
drop "$from"]]

-- MOVE for files of one folder that go to folder $1 (ending in /) on another drive and keep their names: one copy
-- into a temp folder there. Whatever it can't move keeps its source, and move_all moves that one by itself: a
-- read-only folder (can't be renamed out of the temp folder), a name taken since, or all of them when the copy
-- fails (no space for all at once, or one unreadable file).
-- -w: sources that can't be deleted would all be left in both places
local MOVE_GROUP = COPY .. [[to=$1; shift
[ -w "${1%/*}/" ] && tmp=$(mktemp -d -- "$to.ahcopy.XXXXXX") || exit 1
copy -- "$@" "$tmp" || { drop "$tmp"; exit 1; }
find "$tmp" -mindepth 1 -maxdepth 1 -exec mv -n -t "$to" -- {} +
for from; do
	shift
	name=${from##*/}
	[ -e "$tmp/$name" ] || [ -L "$tmp/$name" ] && continue
	if [ -e "$to$name" ] || [ -L "$to$name" ]; then set -- "$@" "$from"; fi
done
drop "$tmp"
drop "$@"]]

-- Can't $1 be moved to $2 (to the trash without a $2) because of a folder it can't write to? Then this fails and names it:
-- mv's own words depend on the locale, and is_blocked must know them. For a folder that is gone the nearest one left
-- counts. A folder that gets a new parent is written to itself (its "..")
local READ_ONLY = [[writable() {
	while [ ! -e "$1/" ]; do set -- "$(dirname -- "$1")"; done
	[ -w "$1/" ] || { printf "Can't write to folder: %s/" "$1" >&2; exit 1; }
}
writable "${1%/*}"
[ -z "$2" ] || writable "${2%/*}"
[ "${1%/*}" = "${2%/*}" ] || [ -L "$1" ] || [ ! -d "$1" ] || writable "$1"]]

local function read_only(from, to)
	local ok, err = run_cmd("sh", { "-c", READ_ONLY, "sh", from, to or "" })
	return not ok and err or nil
end

local function move_path(from, to)
	if not path_exists(from) then
		return false, "Source missing: " .. from
	end
	if path_exists(to) then
		return false, "Target already exists: " .. to
	end
	local parent = to:match("^(.+)/[^/]+$")
	if parent and parent ~= "" then
		fs.create("dir_all", Url(parent))
	end
	-- -T: never into a folder that appeared at `to`; -n: never over a file that did. Not
	-- --update=none-fail, which needs coreutils 9.5; -n exits 0 or 1 on a skip by version, so check the source
	-- setsid -f: the move outlives a yazi whose terminal closes. Killed mid-copy (another drive), it would
	-- leave a temp copy behind. -w: wait for it and return its exit code
	local ok, err = run_cmd("setsid", { "-f", "-w", "sh", "-c", MOVE, "sh", from, to })
	if not ok then
		return false, read_only(from, to) or err
	elseif path_exists(from) then
		return false, "Target already exists: " .. to
	end
	return true
end

local function tmp_name(path)
	return path .. ".ahswap"
end

-- from, to, from, to, ...: one mv each, up to the first error
local MOVE_PAIRS = [[while [ $# -gt 0 ]; do mv -n -T -- "$1" "$2" || exit; shift 2; done]]

-- Move each { from =, to = } of a list in order, up to the first error; moved(it) runs after each one moved.
-- move_path starts four programs per file, so neighbours that go from one folder to another on the same drive (or
-- stay in one) share a command: one mv when they keep their names, one shell with an mv for each when they don't
-- (a bulk rename). Between drives, those that keep their names share one copy (MOVE_GROUP). As in move_path, -n with
-- -t or -T never replaces a file or enters a folder that appeared at the target, and setsid lets it finish when the
-- terminal closes.
local function move_all(list, moved)
	local i = 1
	while i <= #list do
		local from_dir, to_dir = list[i].from:match("^.*/"), list[i].to:match("^.*/")
		local renamed = list[i].from:match("[^/]+$") ~= list[i].to:match("[^/]+$")
		local group, moves = {}, {}
		-- 200: fits one command line even with the longest paths
		for j = i, math.min(i + 199, #list) do
			local from, to = list[j].from, list[j].to
			local name, new_name = from:match("[^/]+$"), to:match("[^/]+$")
			local fits = from == from_dir .. name and to == to_dir .. new_name and (name ~= new_name) == renamed
			if not fits or not path_exists(from) or path_exists(to) then
				break
			end
			group[#group + 1] = from
			moves[#moves + 1] = from
			moves[#moves + 1] = to
		end
		local together = false
		if #group > 1 then
			fs.create("dir_all", Url(to_dir))
			together = run_cmd("sh", { "-c", SAME_MOUNT .. 'same_mount "$1" "$2"', "sh", from_dir, to_dir }) -- as MOVE decides it
		end
		local ok, err, shared = true, nil, true
		if together and renamed then
			run_cmd("setsid", { "-f", "-w", "sh", "-c", MOVE_PAIRS, "sh", table.unpack(moves) })
		elseif together then
			run_cmd("setsid", { "-f", "-w", "mv", "-n", "-t", to_dir, "--", table.unpack(group) })
		elseif #group > 1 and not renamed then
			run_cmd("setsid", { "-f", "-w", "sh", "-c", MOVE_GROUP, "sh", to_dir, table.unpack(group) })
		else
			shared = false
		end
		for j = i, i + math.max(#group, 1) - 1 do
			local it = list[j]
			if shared and not path_exists(it.from) then
				moved(it)
			elseif ok then -- one the shared command left: by itself it moves, or says why it can't
				ok, err = move_path(it.from, it.to)
				if ok then
					moved(it)
				end
			end
		end
		if not ok then
			return false, err
		end
		i = i + math.max(#group, 1)
	end
	return true
end

-- two names of one file (device and inode match)
-- shortcut: two hard links pass too, and the move then stops at the temp name; fine unless a renamed
-- file gets a hard link at its old name before the undo
local function same_file(a, b)
	local ok, out = run_cmd("stat", { "-c", "%d:%i", "--", a, b })
	local x, y = out:match("^(.*)\n(.*)$")
	return ok and x ~= nil and x == y
end

local function plan_moves(items, from_key, to_key)
	-- skip items already in the wanted state (idempotent retry after a partial failure)
	local pending = {}
	local seen = {}
	-- items whose file is gone since (deleted, renamed again): skipped, so they don't block the others
	local unique, missing, first_missing = 0, 0, nil
	-- p is the target of an item already moved: a swap cut off after that move left p's own file at
	-- its temp name, so phase 1 of the item moving p is done
	local function moved_in(p)
		for _, o in ipairs(items) do
			local f = o[from_key]
			if o[to_key] == p and not path_exists(f) and not path_exists(tmp_name(f)) then
				return true
			end
		end
		return false
	end
	local function is_source(p)
		for _, o in ipairs(items) do
			if o[from_key] == p then
				return true
			end
		end
		return false
	end
	-- a forced cut and paste can put two files on one path: which one is left is unknown, so it stays there
	-- and counts as missing
	local target, shared = {}, {}
	for _, it in ipairs(items) do
		local from, to = it[from_key], it[to_key]
		shared[from] = shared[from] or (target[from] or to) ~= to
		target[from] = to
	end
	for _, it in ipairs(items) do
		local from = it[from_key]
		local to = it[to_key]
		local key = from .. "\0" .. to
		if not seen[key] then
			seen[key] = true
			unique = unique + 1
			local tmp = tmp_name(from)
			local from_exists = path_exists(from)
			local to_exists = path_exists(to)
			local tmp_exists = path_exists(tmp)
			if shared[from] then
				missing = missing + 1
				first_missing = first_missing or from
			elseif from_exists then
				-- a real/leftover file at the temp name blocks the swap safely
				if tmp_exists and to ~= tmp and moved_in(from) then
					pending[#pending + 1] = { from = from, to = to, tmp = tmp, phase1_done = true }
				elseif tmp_exists and to ~= tmp then
					return nil, "Target already exists: " .. tmp
				else
					pending[#pending + 1] = { from = from, to = to, tmp = tmp, phase1_done = false, to_exists = to_exists }
				end
			elseif to_exists then
				-- already moved; keep temp if present (ambiguous interrupted swap), never delete blindly
				-- unless `to` is still to be moved itself: a swap cut off in phase 1, before `to` went to its temp
				if tmp_exists and is_source(to) and not path_exists(tmp_name(to)) then
					pending[#pending + 1] = { from = from, to = to, tmp = tmp, phase1_done = true }
				elseif tmp_exists then
					return nil, "Ambiguous move state, keep both: " .. to .. " and " .. tmp
				end
			elseif tmp_exists then
				-- phase 1 done, phase 2 pending
				pending[#pending + 1] = { from = from, to = to, tmp = tmp, phase1_done = true }
			else
				missing = missing + 1
				first_missing = first_missing or from
			end
		end
	end
	if unique > 0 and missing == unique then
		return nil, "Source missing: " .. first_missing
	end

	-- block real collisions before moving anything
	local source_set = {}
	for _, it in ipairs(pending) do
		source_set[it.from] = true
	end
	local dest_set = {}
	for _, it in ipairs(pending) do
		if it.to ~= it.from then
			if dest_set[it.to] then
				return nil, "Target already exists: " .. it.to
			end
			dest_set[it.to] = true
		end
		if it.to_exists and not source_set[it.to] and it.to ~= it.from then
			-- a case-only rename on a drive that ignores case (vfat, exfat) finds `to` taken by the file
			-- itself: refusing would block the history for good, so it moves through the temp name instead
			if not same_file(it.from, it.to) then
				return nil, "Target already exists: " .. it.to
			end
			it.via_tmp = true
		end
	end
	local has_collision = false
	for _, it in ipairs(pending) do
		if source_set[it.to] or it.via_tmp then
			has_collision = true
			break
		end
	end

	local plan = {}
	if has_collision then
		-- a folder that is read-only now would stop this halfway, with files left under their temp names
		local asked = {}
		for _, it in ipairs(pending) do
			local dirs = it.from:match("^.*/") .. "\0" .. it.to:match("^.*/")
			local err = not asked[dirs] and read_only(it.from, it.to)
			if err then
				return nil, err
			end
			asked[dirs] = true
		end
		for _, it in ipairs(pending) do
			if not it.phase1_done and it.from ~= it.to then
				plan[#plan + 1] = { from = it.from, to = it.tmp, is_tmp = true }
			end
		end
		for _, it in ipairs(pending) do
			local src = (it.phase1_done or it.from ~= it.to) and it.tmp or it.from
			if src ~= it.to then
				plan[#plan + 1] = { from = src, to = it.to }
			end
		end
	else
		for _, it in ipairs(pending) do
			if it.phase1_done then
				plan[#plan + 1] = { from = it.tmp, to = it.to }
			elseif it.from ~= it.to then
				plan[#plan + 1] = { from = it.from, to = it.to }
			end
		end
	end
	return plan, nil, missing
end

local GONE = "Target file(s) no longer exist"

local function apply_moves(items, from_key, to_key)
	local plan, err, missing = plan_moves(items, from_key, to_key)
	if not plan then
		return false, err
	end
	-- nothing left to move: the entry's files are gone and another file holds the old name (a retry
	-- after a partial failure always has a move left), so "success" would make redo move that file
	if #plan == 0 then
		return false, GONE
	end
	local moved = 0
	local ok, move_err = move_all(plan, function(it)
		if not it.is_tmp then
			moved = moved + 1
		end
	end)
	if not ok then
		return false, move_err
	end
	return true, moved, missing
end

-- an error no retry can fix (the entry's files are gone, or a pasted folder was merged): such an entry is dropped, not put back on
-- top, where it would fail again on every press and block every older entry for good
local function is_gone(msg)
	msg = tostring(msg)
	return msg == GONE or msg:find("^Source missing: ") ~= nil or msg:find("^No matching trashed item") ~= nil or msg:find("^Not undone: ") ~= nil
end

-- an error that lasts until the user makes room (or makes the folder writable)
local function is_blocked(msg)
	msg = tostring(msg)
	return msg:find("^Target already exists: ") ~= nil or msg:find("^Can't write to folder: ") ~= nil
end

local function decode_trash_path(path)
	return (path:gsub("%%(%x%x)", function(hex)
		return string.char(tonumber(hex, 16))
	end))
end

local function trash_info_dir()
	local base = xdg("XDG_DATA_HOME", "/.local/share")
	return base .. "/Trash/info", base .. "/Trash/files"
end

local uid
local function user_id()
	if not uid then
		local ok, out = run_cmd("id", { "-u" })
		uid = ok and out or ""
	end
	return uid
end

-- the tops a path's drive can have (from its nearest folder that still exists; -L: a folder reached
-- through a symlink is on its target's drive, where the restore looks for it). findmnt first: in a bind mount
-- `stat` names the top of the drive behind it. `stat` too: gio uses the top of a btrfs subvolume, which is no mount
local function mount_tops(path)
	local dir = path:match("^(.*)/[^/]*$")
	while dir and dir ~= "" and not path_exists(dir) do
		dir = dir:match("^(.*)/[^/]*$")
	end
	dir = (dir and dir ~= "") and dir or "/"
	local tops = {}
	local ok, top = run_cmd("findmnt", { "-nfo", "TARGET", "-T", dir })
	if ok then
		-- it writes control and non-ASCII bytes (by locale) as \xNN
		tops[1] = top:gsub("\\x(%x%x)", function(hex)
			return string.char(tonumber(hex, 16))
		end)
	end
	ok, top = run_cmd("stat", { "-L", "-c", "%m", "--", dir })
	if ok and top ~= tops[1] then
		tops[#tops + 1] = top
	end
	return tops
end

-- Where a trashed copy of these paths can be: the home trash, and the trash at the top of each path's
-- drive (`.Trash/<uid>`, `.Trash-<uid>`), which yazi's own trash uses on drives like /tmp.
local function trash_dirs(paths)
	local info, files = trash_info_dir()
	local dirs, seen, looked_up = { { info = info, files = files } }, {}, {}
	for _, p in ipairs(paths) do
		-- one lookup per folder, not per file: a big trash undo would start thousands
		local parent = p:match("^(.*)/") or ""
		local tops = {}
		if not looked_up[parent] and user_id() ~= "" then
			looked_up[parent] = true
			tops = mount_tops(p)
		end
		for _, top in ipairs(tops) do
			local root = top == "/" and "" or top
			for _, base in ipairs({ root .. "/.Trash/" .. user_id(), root .. "/.Trash-" .. user_id() }) do
				if not seen[base] then
					seen[base] = true
					dirs[#dirs + 1] = { info = base .. "/info", files = base .. "/files", top = root }
				end
			end
		end
	end
	return dirs
end

local function read_trash_info(path)
	local f = io.open(path, "r")
	if not f then
		return nil
	end
	local orig, date
	for line in f:lines() do
		local p = line:match("^Path=(.*)$")
		if p then
			orig = decode_trash_path(p)
		end
		local d = line:match("^DeletionDate=(.*)$")
		if d then
			date = d
		end
	end
	f:close()
	if orig and date then
		return { path = orig, date = date }
	end
	return nil
end

-- DeletionDate format (local time), so dates compare as strings; ago: seconds back from now
local function now_stamp(ago)
	return os.date("%Y-%m-%dT%H:%M:%S", os.time() - (ago or 0))
end

-- A forced paste (`paste --force`) merges a folder into one of the same name, and yazi reports only that folder:
-- trashing it would take the files it held before too. Returns an error if a pasted folder holds a name its
-- source doesn't have. A source that is gone or remote ("") can't tell, so that is an error too.
-- So is a file pasted onto itself through a symlinked folder: trashing the "copy" would take the only one.
local function check_merged(entry)
	local same_dir = {} -- one stat per pair of folders, not per file
	for i, from in ipairs(entry.from or {}) do
		local to = entry.paths[i]
		local from_dir, from_name = from:match("^(.*/)([^/]+)$")
		local to_dir, to_name = to:match("^(.*/)([^/]+)$")
		if from_name and from_name == to_name then
			local key = from_dir .. "\0" .. to_dir
			if same_dir[key] == nil then
				same_dir[key] = same_file(from_dir, to_dir)
			end
			if same_dir[key] then
				return "Not undone: " .. to .. " was pasted onto itself"
			end
		end
		local cha = fs.cha(Url(to))
		if cha and cha.is_dir then
			local ok, names = run_cmd("find", { to, "-mindepth", "1", "-printf", "%P\\0" })
			if not ok then
				return "Not undone: can't read all of " .. to
			end
			for name in names:gmatch("[^\0]+") do
				if from == "" or not path_exists(from .. "/" .. name) then
					return ("Not undone: %s holds files its source doesn't have (%s)"):format(to, name)
				end
			end
		end
	end
end

-- before: a trash entry's time, picks the copy from that trash. Without it, a copy of the same path
-- trashed earlier or later (a new file of that name, trashed by undoing its create) could come back.
-- shortcut: second resolution, and a yazi trash's time is set 3 s back (see the "trash" event), so a copy
-- of the same path trashed that close before it may win instead; fine unless one path is trashed twice in seconds
local function restore_paths_from_trash(paths, before)
	-- wanted: trashed path -> the path to restore. The trash records the real path, so a file trashed
	-- in a folder reached through a symlink is listed under the symlink's target.
	local wanted, real_paths, real_dirs = {}, {}, {}
	for _, p in ipairs(paths) do
		wanted[p] = p
		local dir, base = p:match("^(.*)/([^/]*)$")
		local real = p
		if dir then
			if real_dirs[dir] == nil then
				real_dirs[dir] = real_path(dir ~= "" and dir or "/") or false
			end
			if real_dirs[dir] then
				real = (real_dirs[dir] == "/" and "" or real_dirs[dir]) .. "/" .. base
			end
		end
		wanted[real] = wanted[real] or p
		real_paths[#real_paths + 1] = real
	end
	local matches = {}
	for _, dir in ipairs(trash_dirs(real_paths)) do
		-- NUL-separated: a trashed name may hold a newline
		local ok_ls, listing = run_cmd("find", { dir.info, "-mindepth", "1", "-maxdepth", "1", "-printf", "%T@ %f\\0" })
		if ok_ls and listing then
			for mtime, name in tostring(listing):gmatch("([^ \0]+) ([^\0]+)") do
				if name:match("%.trashinfo$") then
					local info_path = dir.info .. "/" .. name
					local info = read_trash_info(info_path)
					-- a drive's own trash may hold the path relative to the drive's top
					if info and dir.top and info.path:sub(1, 1) ~= "/" then
						info.path = dir.top .. "/" .. info.path
					end
					-- a copy trashed before `before` is not from this trash: restoring it would bring back an
					-- older version, or block the undo when this trash's copy came back another way
					if info and wanted[info.path] and not (before and info.date < before) then
						matches[#matches + 1] = {
							orig = wanted[info.path],
							date = info.date,
							mtime = mtime,
							info = info_path,
							file = dir.files .. "/" .. name:gsub("%.trashinfo$", ""),
						}
					end
				end
			end
		end
	end
	-- `before` is at or before the time that trash was written (for a yazi trash, the event's time
	-- moved back; see the "trash" event), so that trash's copy is the oldest one at or after it;
	-- copies trashed later come after it. Without `before`, the newest copy.
	-- Dates are whole seconds: of two copies in one second, the newest (its info file's time, compared as text:
	-- a number would lose digits), as undo and redo take the last action first.
	table.sort(matches, function(a, b)
		if a.date == b.date then
			return a.mtime > b.mtime
		end
		if before then
			return a.date < b.date
		end
		return a.date > b.date
	end)

	-- pick every move before making any: a path in the way stops the undo with nothing moved, so a
	-- retry finds the same copies (once one came back, an older trashed copy of it would block for good)
	local moves = {}
	local seen = {}
	for _, m in ipairs(matches) do
		if wanted[m.orig] and not seen[m.orig] then
			if path_exists(m.orig) then
				-- destination exists: only safe to skip when there is no payload left to restore
				if path_exists(m.file) then
					return false, "Target already exists: " .. m.orig
				end
				os.remove(m.info)
				seen[m.orig] = true
			elseif not path_exists(m.file) then
				os.remove(m.info)
				-- keep looking: an older matching entry may still have the payload
			else
				seen[m.orig] = true
				moves[#moves + 1] = { from = m.file, to = m.orig, info = m.info }
			end
		end
	end

	-- a folder before the files trashed out of it: restoring such a file first would make a new folder in the way
	-- (its parent's path is the shorter one); files of one folder side by side, so move_all can share an mv
	table.sort(moves, function(a, b)
		local dir_a, dir_b = a.to:match("^.*/"), b.to:match("^.*/")
		if #dir_a ~= #dir_b then
			return #dir_a < #dir_b
		end
		if dir_a ~= dir_b then
			return dir_a < dir_b
		end
		return #a.to < #b.to
	end)
	local restored = 0
	local ok_mv, move_err = move_all(moves, function(m)
		os.remove(m.info)
		restored = restored + 1
	end)
	if not ok_mv then
		return false, move_err
	end

	-- idempotent: path already present means this restore already happened. Paths gone from the trash
	-- fail the entry only when all are: else what came back would lose its redo with the dropped entry
	local missing = 0
	for _, p in ipairs(paths) do
		if not path_exists(p) then
			missing = missing + 1
		end
	end
	-- nothing came back and every path holds a file: those are new files (a retry after a failed
	-- move always has that path left to restore), so a redo must not trash them
	if missing == #paths or restored == 0 then
		return false, "No matching trashed item found for: " .. paths[1]
	end
	return true, restored, missing
end

-- ", 2 gone since" for a message, or "" for none
local function gone_note(n, what)
	return (n or 0) > 0 and (", %d %s"):format(n, what) or ""
end

local function trash_paths(paths)
	local existing = {}
	for _, p in ipairs(paths) do
		if path_exists(p) then
			table.insert(existing, p)
		end
	end
	if #existing == 0 then
		return false, GONE
	end
	-- 500 at a time: a joined entry (see push_report) can hold more paths than one command line takes
	local ok, err = true, nil
	for i = 1, #existing, 500 do
		if ok then
			ok, err = run_cmd("gio", { "trash", "--", table.unpack(existing, i, math.min(i + 499, #existing)) })
		end
	end
	if ok then
		return true, #existing
	end
	-- gio refuses drives like /tmp ("system internal mounts"): trash what is left the way yazi's own
	-- trash does there, into the drive's .Trash-<uid>. A name taken there (in files/ too: a copy whose
	-- info is gone) goes to name.2, name.3, ...
	for _, p in ipairs(existing) do
		if path_exists(p) then
			local tops = mount_tops(p)
			if #tops == 0 or user_id() == "" then
				return false, err
			end
			local encoded = p:gsub("[^%w/_.~-]", function(c)
				return ("%%%02X"):format(c:byte())
			end)
			local moved, move_err
			for _, top in ipairs(tops) do
				local dir = (top == "/" and "" or top) .. "/.Trash-" .. user_id()
				moved, move_err = run_cmd("sh", {
					"-c",
					[[mkdir -p "$1/files" "$1/info" && chmod 700 "$1" || exit 1
base=${2##*/}; name=$base; n=1
f=$1/files/$name
set -C
until [ ! -e "$f" ] && [ ! -L "$f" ] && { printf '[Trash Info]\nPath=%s\nDeletionDate=%s\n' "$3" "$(date +%Y-%m-%dT%H:%M:%S)" >"$1/info/$name.trashinfo"; } 2>/dev/null; do
	n=$((n + 1)); name=$base.$n; f=$1/files/$name
	[ "$n" -lt 1000 ] || exit 1
done
mv -n -T -- "$2" "$f" && [ ! -e "$2" ] && [ ! -L "$2" ] || { rm -f -- "$1/info/$name.trashinfo"; exit 1; }]],
					"sh",
					dir,
					p,
					encoded,
				})
				if moved then
					break
				end
			end
			if not moved then
				return false, read_only(p) or move_err
			end
		end
	end
	return true, #existing
end

-- An overwriting paste moved each original to the trash (as name.yazi-overwrite-bak): bring it back
-- to its place once the copy is out of the way. Returns how many were emptied from the trash since.
local function put_back_replaced(replaced)
	replaced = replaced or {}
	-- one restore for all: each one reads the whole trash
	local backups = {}
	for _, r in ipairs(replaced) do
		-- a retry after the move back failed: the backup is out of the trash already
		if not path_exists(r.path) and not path_exists(r.backup) then
			backups[#backups + 1] = r.backup
		end
	end
	if #backups > 0 then
		local ok, err = restore_paths_from_trash(backups)
		-- emptied from the trash: the other originals still come back, and the copies' undo stands
		if not ok and not is_gone(err) then
			return false, err
		end
	end
	local gone = 0
	for _, r in ipairs(replaced) do
		if not path_exists(r.path) then
			if not path_exists(r.backup) then
				gone = gone + 1
			else
				local ok, err = move_path(r.backup, r.path)
				if not ok then
					return false, err
				end
			end
		end
	end
	return true, gone
end

-- redo of an overwriting paste: send the originals back to the trash before the copies return
local function trash_replaced(replaced)
	local backups = {}
	for _, r in ipairs(replaced or {}) do
		if path_exists(r.path) then
			local ok, err = move_path(r.path, r.backup)
			if not ok then
				return false, err
			end
		end
		backups[#backups + 1] = r.backup
	end
	-- one trash for all; none there (all in the trash already) is fine
	local ok, err = trash_paths(backups)
	return ok or err == GONE, err
end

-- half_done (undo and redo): called between the two halves of an overwriting paste (one side trashed, the other
-- not back yet) to save entry.half. A retry then skips the first half: it would trash what already came back.
local function undo_entry(entry, half_done)
	if entry.kind == "rename" or entry.kind == "move" then
		local items = {}
		for i = #entry.items, 1, -1 do
			items[#items + 1] = entry.items[i]
		end
		local ok, moved, missing = apply_moves(items, "to", "from")
		if not ok then
			return false, moved
		end
		return true, string.format("Undid %s (%d item%s%s)", entry.kind, moved, moved == 1 and "" or "s", gone_note(missing, "gone since"))
	elseif entry.kind == "create" or entry.kind == "paste" then
		-- a retry keeps the first try's time: copies trashed then are not older than the entry's time
		local at = entry.try_at or now_stamp()
		local ok, err = false, GONE
		if not entry.half then
			local merged = check_merged(entry)
			if merged then
				return false, merged
			end
			ok, err = trash_paths(entry.paths)
		end
		local trashed = ok and err
		-- a retry after an original failed to come back: the copies are in the trash already
		if not ok and not (entry.replaced and err == GONE) then
			entry.try_at = at
			return false, err
		end
		-- as a trash entry's time: redo picks these copies, not a later trash of the same path
		if ok then
			entry.at, entry.try_at = at, nil
			if entry.replaced and half_done then
				half_done()
			end
		end
		local lost
		ok, lost = put_back_replaced(entry.replaced)
		if not ok then
			return false, lost
		end
		local n = trashed or 0
		return true,
			string.format(
				"Undid %s (trashed %d item%s%s%s)",
				entry.kind,
				n,
				n == 1 and "" or "s",
				gone_note(trashed and #entry.paths - n, "gone since"),
				gone_note(lost, "overwritten no longer in the trash")
			)
	elseif entry.kind == "trash" then
		-- no fallback to trash-undo here: it restores the newest batch, which may be unrelated files
		local ok, restored, missing = restore_paths_from_trash(entry.paths, entry.at)
		if ok then
			local note = gone_note(missing, "no longer in the trash")
			return true, string.format("Restored %d item%s%s", restored, restored == 1 and "" or "s", note)
		end
		return false, restored
	end
	return false, "Unknown history entry: " .. tostring(entry.kind)
end

local function redo_entry(entry, half_done)
	if entry.kind == "rename" or entry.kind == "move" then
		local ok, moved, missing = apply_moves(entry.items, "from", "to")
		if not ok then
			return false, moved
		end
		return true, string.format("Redid %s (%d item%s%s)", entry.kind, moved, moved == 1 and "" or "s", gone_note(missing, "gone since"))
	elseif entry.kind == "create" or entry.kind == "paste" then
		local ok, restored, missing = true, nil, nil
		if not entry.half then
			ok, restored = trash_replaced(entry.replaced)
			if ok and entry.replaced and half_done then
				half_done()
			end
		end
		-- a copy came back, now or in an earlier try: the originals are all in the trash, so it is not one of them
		local back = false
		if ok then
			ok, restored, missing = restore_paths_from_trash(entry.paths, entry.at)
			for _, r in ipairs(entry.replaced or {}) do
				back = back or path_exists(r.path)
			end
		end
		-- the originals can't be trashed or the copies can't come back: put the originals back, or they stay
		-- in the trash or under their backup name. Not once a copy is back: the next try would trash it as an
		-- original, so entry.half stays and that try only brings back the rest (none if they are gone)
		if not ok and (not back or is_gone(restored)) then
			put_back_replaced(entry.replaced)
			entry.half = nil
		end
		if ok then
			local note = gone_note(missing, "no longer in the trash")
			return true, string.format("Redid %s (%d item%s%s)", entry.kind, restored, restored == 1 and "" or "s", note)
		end
		return false, restored
	elseif entry.kind == "trash" then
		-- no fallback to trash-redo here: it re-trashes the newest trash-undo batch, which may be unrelated files
		-- taken before the trash, like a recorded trash: the next undo restores these copies
		local at = entry.try_at or now_stamp() -- a retry keeps the first try's time, as in undo
		local ok, err = trash_paths(entry.paths)
		if ok then
			entry.at, entry.try_at = at, nil
			return true, "Re-trashed selected paths"
		end
		entry.try_at = at
		return false, err
	end
	return false, "Nothing to redo for " .. tostring(entry.kind)
end

-- Is there a file at `path`? For event handlers, where fs.cha can't run: renaming a path to itself changes nothing
-- and fails with 2 (ENOENT) only if it is gone. Not io.open: it follows symlinks and waits forever on a pipe
local function still_there(path)
	local _, _, code = os.rename(path, path)
	return code ~= 2
end

local M = {}

function M:setup()
	ps.sub("rename", function(body)
		local from, to = path_of(body.from), path_of(body.to)
		-- r and Enter with the name unchanged is reported too: recorded, it would empty the redo stack for nothing
		if from and to and from ~= to then
			push_undo(self, {
				kind = "rename",
				items = { { from = from, to = to } },
			})
		end
	end)

	ps.sub("move", function(body)
		local items = body and body.items
		if items and #items > 0 then
			local list, copies, sources = {}, {}, {}
			for _, it in ipairs(items) do
				local from, to = path_of(it.from), path_of(it.to)
				-- yazi copied it to another drive but couldn't delete the original: a paste, not a move
				-- (without its target it was moved on since, and a new file may have its old name)
				if from and to and still_there(from) and still_there(to) then
					table.insert(copies, to)
					table.insert(sources, from)
				elseif from and to then
					table.insert(list, { from = from, to = to })
				end
			end
			if #copies > 0 then
				push_report(self, { kind = "paste", paths = copies, from = sources })
			end
			table.sort(list, function(a, b)
				return a.from < b.from
			end)
			if #list > 0 then
				push_report(self, { kind = "move", items = list })
			end
		end
	end)

	ps.sub("duplicate", function(body)
		local paths, from = {}, {}
		for _, it in ipairs(body and body.items or {}) do
			local to = path_of(it.to)
			if to then
				paths[#paths + 1] = to
				from[#paths] = path_of(it.from) or ""
			end
		end
		if #paths > 0 then
			push_report(self, { kind = "paste", paths = paths, from = from })
		end
	end)

	ps.sub("trash", function(body)
		local paths = paths_of(body and body.urls)
		if #paths > 0 then
			-- yazi sends this after the trash is written, batched up to 0.5 s later: the copies' time is
			-- often a second before now, and undo skips copies older than `at`
			push_report(self, { kind = "trash", paths = paths, at = now_stamp(3) })
		end
	end)

	ps.sub("delete", function(body)
		local paths = paths_of(body and body.urls)
		if #paths > 0 then
			push_report(self, { kind = "delete", paths = paths })
		end
	end)

	-- the body is an Iterator (userdata, not a table) of from -> to Urls: only pairs() reads it
	ps.sub("bulk-rename", function(body)
		local list = {}
		for f, t in pairs(body) do
			local from, to = path_of(f), path_of(t)
			if from and to then
				table.insert(list, { from = from, to = to })
			end
		end
		-- deterministic order: handle chains/swaps predictably and idempotently
		table.sort(list, function(a, b)
			return a.from < b.from
		end)
		if #list > 0 then
			push_undo(self, { kind = "rename", items = list })
		end
	end)
end

-- Create the file `value` names in folder cwd, or the folder if it ends in "/". Returns the path to record (nil if
-- nothing was made), a message (nil for just "/"), its level and the new file's Url
local function create_path(cwd, value)
	local is_dir = value:sub(-1) == "/"
	-- "a//b" would record "a/" as the folder made, which the trash lists as "a": redo couldn't find it
	local clean = value:gsub("/+", "/"):gsub("/$", "")
	if clean == "" then
		return
	end

	local target = Url(cwd):join(clean)
	if fs.cha(target) then
		return nil, "Already exists: " .. clean, "warn"
	end

	-- "new/file.txt" also makes "new": record the topmost folder made, so undo trashes it too
	local top = tostring(target)
	local parent = top:match("^(.+)/[^/]+$")
	while parent and not path_exists(parent) do
		top, parent = parent, parent:match("^(.+)/[^/]+$")
	end

	local ok, err
	if is_dir then
		ok, err = fs.create("dir_all", target)
	else
		if top ~= tostring(target) then -- some parent folders are missing
			fs.create("dir_all", Url(tostring(target):match("^(.+)/[^/]+$")))
		end
		ok, err = fs.write(target, "")
	end

	if not ok then
		-- remove the folders made for it, deepest first; "dir" removes only an empty one
		local d = is_dir and tostring(target) or tostring(target):match("^(.+)/[^/]+$")
		while d and #d >= #top do
			fs.remove("dir", Url(d))
			d = d:match("^(.+)/[^/]+$")
		end
		return nil, "Create failed: " .. tostring(err), "error"
	end
	return top, "Created: " .. clean, "info", target
end

-- Put the cursor on a new file, as yazi's own create does. It is listed first: until yazi notices the file, `reveal` alone
-- shows it at the end of the list, where j goes on to the first file
local function reveal(url)
	pcall(function() -- not every yazi since 25.12.29 has `upsert`
		ya.emit("update_files", { op = fs.op("upsert", { url = url.trail, files = { [url.key] = fs.file(url) } }) })
	end)
	ya.emit("reveal", { url, raw = true }) -- raw: it would expand a name like $HOME
end

function M:create()
	local value, event = ya.input({
		title = "Create (trailing / for dir):",
		pos = { "top-center", y = 3, w = 50 },
	})
	if event ~= 1 or not value or value == "" then
		return
	end

	local cwd = get_cwd()
	if not cwd then
		-- Url(path) of a remote folder would name the same path on the local disk
		return notify("error", "Can't create here: not a local folder")
	end
	local top, msg, level, target = create_path(cwd, tostring(value))
	if top then
		push_undo_sync({ kind = "create", paths = { top } })
		reveal(target)
	end
	if msg then
		notify(level, msg)
	end
end

-- Record what one key press made as one entry, and say how many; problems: messages about what it couldn't make
local function push_made(paths, count, problems)
	if #paths > 0 then
		push_undo_sync({ kind = "create", paths = paths })
		notify("info", ("Created %d item%s"):format(count, count == 1 and "" or "s"))
	end
	if #problems > 0 then
		-- its first line: cp writes one for every file it can't link
		notify("error", problems[1]:match("^[^\n]*") .. (#problems > 1 and (" (and %d more)"):format(#problems - 1) or ""))
	end
end

-- Ask for names as yazi's own `bulk_create` does: an editor, one name per line, then the list and a question. Prints
-- the names, NUL-ended so that run_cmd's trim can't cut the last one
local ASK_NAMES = [[exec 3>&1 <>/dev/tty >&0
cd -- "$1" && list=$(mktemp) || exit 1
${EDITOR:-vi} "$list" 2>&1 || { rm -f -- "$list"; echo "the editor failed" >&2; exit 1; }
names=$(cat -- "$list")
rm -f -- "$list"
[ -n "$names" ] || exit 0
trap 'exit 0' INT
printf '%s\nContinue to create? (y/N): ' "$names"
read -r answer
case $answer in [yY]*) printf '%s\0' "$names" >&3 ;; esac]]

function M:bulk_create()
	local cwd = get_cwd()
	if not cwd then
		return notify("error", "Can't create here: not a local folder")
	end
	local permit = ui.hide()
	local ok, names = run_cmd("sh", { "-c", ASK_NAMES, "sh", cwd })
	permit:drop()
	if not ok then
		return notify("error", "Nothing created: " .. names)
	end

	local paths, recorded, count, problems = {}, {}, 0, {}
	for name in names:gmatch("[^\n\0]+") do
		local top, msg = create_path(cwd, name)
		if top then
			count = count + 1
			-- not what is in a folder made for an earlier line: the trash takes it along
			local dir = top
			repeat
				dir = dir:match("^(.+)/[^/]+$")
			until not dir or recorded[dir]
			if not dir then
				recorded[top] = true
				paths[#paths + 1] = top
			end
		elseif msg then
			problems[#problems + 1] = msg
		end
	end
	push_made(paths, count, problems)
end

-- `path` as a symlink in folder `dir` has to name it; dir ends in "/" and has no symlinks in it
local function relative_to(dir, path)
	local up = ""
	while path:sub(1, #dir) ~= dir do
		up, dir = up .. "../", dir:match("^(.*/)[^/]+/$")
	end
	return up .. path:sub(#dir + 1)
end

-- A hard link to $1 at $2. A folder can't have one: it gets a new folder with a hard link to each of its files, or
-- nothing if one of them fails (another drive)
local HARD_LINK = COPY .. [[if [ -L "$1" ] || [ ! -d "$1" ]; then exec ln -PT -- "$1" "$2"; fi
mkdir -- "$2" || exit 1
copy -lT -- "$1" "$2" || { drop "$2"; exit 1; }]]

-- Links to the files yanked to copy, named as yazi does (f_1.txt if f.txt is taken)
function M:link(hard, relative)
	local cwd = get_cwd()
	if not cwd then
		return notify("error", "Can't link here: not a local folder")
	end
	local copied = get_copied()
	if #copied == 0 then
		return notify("warn", "No copied local files to link to")
	end
	local function slash(dir)
		return dir == "/" and dir or dir .. "/"
	end
	local dir = slash(cwd)
	local real = relative and slash(real_path(cwd) or cwd)

	local paths, problems = {}, {}
	for _, from in ipairs(copied) do
		local name = from:match("[^/]+$")
		local stem, ext = name:match("^(.+)(%.[^.]*)$")
		local to, n = dir .. name, 0
		while path_exists(to) do
			n = n + 1
			to = ("%s%s_%d%s"):format(dir, stem or name, n, ext or "")
		end
		-- ln never replaces a file: a name taken just now makes it fail
		local ok, err
		if hard then
			ok, err = run_cmd("sh", { "-c", HARD_LINK, "sh", from, to })
		else
			ok, err = run_cmd("ln", { "-sT", "--", real and relative_to(real, from) or from, to })
		end
		if ok then
			paths[#paths + 1] = to
		else
			problems[#problems + 1] = err
		end
	end
	push_made(paths, #paths, problems)
	-- as yazi does; but not out of search results, or of a folder opened meanwhile
	local now, searching = get_cwd()
	if paths[1] and now == cwd and not searching then
		reveal(Url(paths[1]))
	end
end

-- The paths trash-undo says it restored. None if a line is anything else: a name with a line break comes in
-- pieces, and redo would trash whatever file a piece names
local function restored_paths(stdout)
	local paths = {}
	for line in stdout:gmatch("([^\n]*)\n") do
		local path = line:match("^restored: (/.*)$")
		if not path and not line:find("^exists, skipped: /") then
			return {}
		end
		paths[#paths + 1] = path
	end
	return paths
end

-- End the undo or redo of the entry `start` gave: once done it goes to the stack `other`, and when no retry can help
-- it is dropped. Else it stays for the next press. A blocked one is dropped by that press if the same thing is still in
-- the way (last: the last press's message; another file there gets its own warning): room made in yazi is a new entry
-- on top of it, which u undoes first, so it could block the older ones for good.
local function settle(name, other, text, last, entry, ok, msg)
	local blocked = not ok and is_blocked(msg)
	if ok then
		finish(name, text, other, entry)
		notify("info", msg)
	elseif is_gone(msg) or (blocked and msg == last) then
		finish(name, text)
		notify("warn", msg .. " (dropped from history)")
	else
		finish(name, text, name, entry, msg)
		notify("error", msg .. (blocked and " (press again to drop it from history)" or ""))
	end
end

function M:undo()
	-- yazi reports a trash or paste up to 0.5 s after it is done: undoing at once would take the entry before it
	-- shortcut: a trash or copy still running after this is not waited for, so u undoes the entry before it
	ya.sleep(0.7)
	local text, last = start("_undo_stack", now_stamp())
	if not text then
		if undid_new_files() then
			return notify("warn", "Nothing to undo")
		end
		-- Fallback to trash-undo for batches trashed outside or before this session
		local out = Command("trash-undo"):output() or {}
		local paths = restored_paths(out.stdout or "")
		local stdout = (out.stdout or ""):gsub("%s+$", "")
		local stderr = (out.stderr or ""):gsub("%s+$", "")
		-- a partial restore exits 1 but still recorded what came back: U can re-trash that
		if #paths > 0 then
			push_redo_sync({ kind = "trash", paths = paths })
		end
		if out.status and out.status.success then
			return notify("info", stdout ~= "" and stdout or "Restored last trashed batch")
		end
		local detail = (stdout ~= "" and stderr ~= "") and (stdout .. "\n" .. stderr) or (stdout .. stderr)
		return notify("warn", detail ~= "" and detail or "Nothing to undo")
	end

	local entry = json_decode(text)
	if entry.kind == "delete" then
		-- dropped, not put back: it would sit on top and block every older entry
		finish("_undo_stack", text)
		return notify("warn", "Permanent delete cannot be undone")
	end
	local ok, msg = undo_entry(entry, function()
		entry.half = "1"
		finish("_undo_stack", text, "_undo_stack", entry)
		text = json_encode(entry)
	end)
	settle("_undo_stack", "_redo_stack", text, last, entry, ok, msg)
end

function M:redo()
	local text, last = start("_redo_stack", now_stamp())
	if not text then
		-- no fallback to trash-redo: its batches can be days old (an undo that used trash-undo put
		-- the paths it restored on the stack)
		return notify("warn", "Nothing to redo")
	end

	local entry = json_decode(text)
	local ok, msg = redo_entry(entry, function()
		entry.half = "1"
		finish("_redo_stack", text, "_redo_stack", entry)
		text = json_encode(entry)
	end)
	settle("_redo_stack", "_undo_stack", text, last, entry, ok, msg)
end

function M:entry(job)
	local action = job.args and job.args.action
	if action == "undo" or action == "redo" then
		local busy = claim(action)
		if busy then
			return notify("warn", "Still busy with the last " .. busy)
		end
		local ok, err = pcall(self[action], self)
		release()
		if not ok then
			error(err)
		end
		return
	elseif action == "create" then
		return self:create()
	elseif action == "bulk_create" then
		return self:bulk_create()
	elseif action == "link" or action == "hardlink" then
		return self:link(action == "hardlink", job.args.relative)
	elseif action == "record" then
		-- only kinds made of paths: a "rename" (made of items) would error on every u, blocking the older entries
		local kind = job.args.kind or "create"
		if kind ~= "create" and kind ~= "paste" and kind ~= "trash" and kind ~= "delete" then
			return notify("error", "Can't record history kind: " .. tostring(kind))
		end
		-- every line must be a full path: a name with a line break comes as pieces, and undo would trash
		-- whatever file a piece names, so such a record is refused whole
		local paths, replaced = {}, {}
		for line in tostring(job.args.paths or ""):gmatch("[^\n]+") do
			if line:sub(1, 1) ~= "/" then
				return notify("error", "Not recorded: not a full path: " .. line)
			end
			table.insert(paths, line)
		end
		for line in tostring(job.args.replaced or ""):gmatch("[^\n]+") do
			local path, backup = line:match("^(/.-)\t(/.+)$")
			if not path then
				return notify("error", "Not recorded: not a full path: " .. line)
			end
			table.insert(replaced, { path = path, backup = backup })
		end
		if #paths > 0 then
			push_undo_sync({
				kind = kind,
				paths = paths,
				replaced = #replaced > 0 and replaced or nil,
			})
		end
		return
	else
		return notify("error", "Unknown history action: " .. tostring(action))
	end
end

M._test = {
	apply_moves = apply_moves,
	undo_entry = undo_entry,
	redo_entry = redo_entry,
	load_state = load_state,
	save_state = save_state,
	state_file = state_file,
}

return M
