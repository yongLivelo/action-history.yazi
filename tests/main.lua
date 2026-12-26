-- Self-check for action-history.yazi (runs with plain lua, stubs yazi APIs).
-- usage: lua tests/main.lua

local fails = 0
local function check(expect, got, name)
  if expect == got then return end
  io.stderr:write("FAIL: " .. name .. "\n  expect: " .. tostring(expect) .. "\n  got:    " .. tostring(got) .. "\n")
  fails = fails + 1
end

-- stubs
local root = os.getenv("TMPDIR") or "/tmp"
local work = root .. "/yazi-ah-test." .. tostring(math.random(100000,999999))
os.execute("rm -rf " .. work .. " && mkdir -p " .. work)
-- every command runs with an mv like coreutils before 9.5, which
-- rejects --update=none-fail
os.execute("mkdir -p " .. work .. "/bin")
local real_mv = io.popen("command -v mv"):read("*l")
local mvf = io.open(work .. "/bin/mv", "w")
mvf:write('#!/bin/sh\nfor a; do case $a in --update=*) echo "mv: invalid argument $a" >&2; exit 1;; esac; done\n[ -e ' .. work .. '/slow ] && sleep 1\n[ -e ' .. work .. '/full ] && exec cp "$@"\nexec ' .. real_mv .. ' "$@"\n')
mvf:close()
-- "full" on: the target drive is full, so a copy (cp, or an mv between drives) stops halfway through a file.
-- "noacl" on: the target drive can't hold ACLs: cp -a copies everything, says so and exits 1
-- "drives" on: every folder is its own drive, as `stat` tells it; "binds" on: its own bind mount of one drive,
-- which only `findmnt` tells
local real_stat = io.popen("command -v stat"):read("*l")
local real_findmnt = io.popen("command -v findmnt"):read("*l")
for name, body in pairs({
  cp = '[ -e ' .. work .. '/full ] || { ' .. io.popen("command -v cp"):read("*l") .. ' "$@" || exit; [ ! -e ' .. work .. '/noacl ] || '
    .. '{ echo "cp: preserving permissions for \'x\': Operation not supported" >&2; exit 1; }; exit 0; }\n'
    .. 'for to; do from=$last; last=$to; done; [ ! -d "$to" ] || to=$to/${from##*/}; head -c 2 "$from" >"$to" 2>/dev/null; echo "cp: No space left on device" >&2; exit 1',
  stat = '[ -e ' .. work .. '/drives ] || exec ' .. real_stat .. ' "$@"\nfor dir; do echo "$dir"; done',
  findmnt = '[ -e ' .. work .. '/binds ] || exec ' .. real_findmnt .. ' "$@"\nfor dir; do :; done; echo "$dir"',
}) do
  local f = io.open(work .. "/bin/" .. name, "w")
  f:write("#!/bin/sh\n" .. body .. "\n")
  f:close()
end
os.execute("chmod +x " .. work .. "/bin/*")

-- never touch the real trash or history: state and trash live under work, and the trash commands
-- are fakes that only record that they ran
local real_getenv = os.getenv
os.getenv = function(k)
  if k == "XDG_STATE_HOME" then return work .. "/xdg-state" end
  if k == "XDG_DATA_HOME" then return work .. "/xdg-data" end
  return real_getenv(k)
end
local calls, notes, emitted = {}, {}, {}
local gio_refuses = false
local restored_file = work .. "/restored file" -- what the fake trash-undo says it restored
local fake = { ["trash-undo"] = "restored: " .. restored_file .. "\n", ["trash-redo"] = "" }

local subs = {}
_G.ps = { sub = function(kind, fn) subs[kind] = fn end }
_G.Url = function(p)
  local trail, key = p:match("^(.*)/([^/]+)$")
  return setmetatable({ path = p, trail = trail, key = key, spec = { is_regular = true, is_search = false },
    join = function(_, c) return _G.Url(p .. "/" .. c) end }, { __tostring = function() return p end })
end
_G.cx = { active = { current = { cwd = _G.Url(work) } } }
_G.clock = 0 -- ya.time(), moved by hand
_G.ya = {
  -- one plugin state shared by every synced function, as in yazi
  sync = function(fn) return function(...) return fn(_G.plugin_state, ...) end end,
  notify = function(n) table.insert(notes, n.content) end,
  emit = function(action, args) table.insert(emitted, { action, args }) end,
  input = function() return nil, 0 end,
  sleep = function() end,
  time = function() return _G.clock end,
}
-- real shell quoting: %q would let the shell expand $ and ` in arguments (like a script for sh -c)
local function sq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local function exists(p)
  local f = io.open(p, "r")
  if f then f:close() return true end
  local ok = os.execute("test -e " .. sq(p) .. " || test -L " .. sq(p)) -- like fs.cha: a link to a file that is gone exists
  return ok == true or ok == 0
end
_G.fs = {
  cha = function(url)
    local p = tostring(url.path or url)
    if exists(p) then
      local is_dir = os.execute("test -d " .. string.format('%q', p)) == true or os.execute("test -d " .. string.format('%q', p)) == 0
      return { is_dir = is_dir }
    end
    return nil
  end,
  create = function(_, url)
    local p = tostring(url.path or url)
    os.execute("mkdir -p " .. string.format('%q', p) .. " 2>/dev/null")
    return true
  end,
  write = function(url, data)
    local p = tostring(url.path or url)
    local f = io.open(p, "w")
    if not f then return false, "open failed" end
    f:write(data or "")
    f:close()
    return true
  end,
  remove = function(kind, url)
    local p = tostring(url.path or url)
    local cmd = kind == "dir" and "rmdir " or kind == "dir_all" and "rm -rf " or "rm -f "
    local ok = os.execute(cmd .. string.format('%q', p) .. " 2>/dev/null")
    return ok == true or ok == 0
  end,
}
_G.Command = function(prog)
  local t = { _prog = prog, _args = {} }
  function t:arg(a)
    if type(a) == "table" then for _,v in ipairs(a) do table.insert(self._args, v) end
    else table.insert(self._args, a) end
    return self
  end
  function t:output()
    if self._prog == "gio" and self._args[1] == "trash" then -- a real move into the sandbox trash
      table.insert(calls, "gio")
      if gio_refuses then -- as gio does on /tmp: "Trashing on system internal mounts is not supported"
        return { status = { success = false, code = 1 }, stdout = "", stderr = "not supported" }
      end
      local data = work .. "/xdg-data/Trash"
      os.execute("mkdir -p " .. data .. "/info " .. data .. "/files")
      local refused = "" -- as gio: a file it can't move is reported, the others still go
      for i = 3, #self._args do
        local p = self._args[i]
        local name = p:match("[^/]+$") .. "." .. tostring(math.random(1e9))
        local ok = os.execute("mv " .. string.format("%q", p) .. " " .. string.format("%q", data .. "/files/" .. name) .. " 2>/dev/null")
        if ok == true or ok == 0 then
          local f = io.open(data .. "/info/" .. name .. ".trashinfo", "w")
          local encoded = p:gsub("[^%w/_.-]", function(c) return ("%%%02X"):format(c:byte()) end) -- as gio writes it
          f:write("[Trash Info]\nPath=" .. encoded .. "\nDeletionDate=" .. os.date("%Y-%m-%dT%H:%M:%S") .. "\n")
          f:close()
        else
          refused = refused .. "gio: Unable to trash file " .. p .. "\n"
        end
      end
      return { status = { success = refused == "", code = refused == "" and 0 or 1 }, stdout = "", stderr = refused }
    end
    if fake[self._prog] then
      table.insert(calls, self._prog)
      -- a string is a successful run's stdout; a table gives { stdout, stderr, code }
      local r = type(fake[self._prog]) == "table" and fake[self._prog] or { stdout = fake[self._prog], code = 0 }
      return { status = { success = r.code == 0, code = r.code }, stdout = r.stdout or "", stderr = r.stderr or "" }
    end
    local cmd = "PATH=" .. sq(work .. "/bin") .. ':"$PATH" ' .. sq(self._prog)
    for _,a in ipairs(self._args) do cmd = cmd .. ' ' .. sq(a) end
    local f = io.popen(cmd .. ' 2>&1; echo "::__EXIT::$?::"', 'r')
    local out = f:read('*a') or ''
    f:close()
    local body, code = out:match('^(.*)::__EXIT::(%d+)::')
    body = body or out
    code = tonumber(code) or 1
    return { status = { success = code == 0, code = code }, stdout = body, stderr = '' }
  end
  return t
end

local M = dofile((arg[0]:match('^(.*)/tests/[^/]+$') or '.') .. '/main.lua')
local H = M._test
assert(H, "missing _test exports")

local function writef(p, s)
  local f = assert(io.open(p, 'w')); f:write(s or p); f:close()
end
local function readf(p)
  local f = io.open(p, 'r'); if not f then return nil end local s=f:read('*a'); f:close(); return s
end

-- 1) swap
os.execute("rm -rf " .. work .. "/swap && mkdir -p " .. work .. "/swap")
writef(work.."/swap/a.txt", "A")
writef(work.."/swap/b.txt", "B")
local ok, moved = H.apply_moves({{from=work.."/swap/a.txt", to=work.."/swap/b.txt"}, {from=work.."/swap/b.txt", to=work.."/swap/a.txt"}}, "from", "to")
check(true, ok, "swap ok")
check("B", readf(work.."/swap/a.txt"), "swap a has B")
check("A", readf(work.."/swap/b.txt"), "swap b has A")

-- 1b) a swap cut off after its first final move (a gone, b holds A, B at b.ahswap): a retry finishes it
os.execute("rm -rf " .. work .. "/swap && mkdir -p " .. work .. "/swap")
writef(work.."/swap/b.txt", "A")
writef(work.."/swap/b.txt.ahswap", "B")
ok, moved = H.apply_moves({{from=work.."/swap/a.txt", to=work.."/swap/b.txt"}, {from=work.."/swap/b.txt", to=work.."/swap/a.txt"}}, "from", "to")
check(true, ok, "interrupted swap: retry works")
check("B", readf(work.."/swap/a.txt"), "interrupted swap: a has B")
check("A", readf(work.."/swap/b.txt"), "interrupted swap: b has A")
check(nil, readf(work.."/swap/b.txt.ahswap"), "interrupted swap: no temp left")
-- ...and one cut off after its first temp move (A at a.txt.ahswap, b untouched)
os.execute("rm -rf " .. work .. "/swap && mkdir -p " .. work .. "/swap")
writef(work.."/swap/a.txt.ahswap", "A")
writef(work.."/swap/b.txt", "B")
ok, moved = H.apply_moves({{from=work.."/swap/a.txt", to=work.."/swap/b.txt"}, {from=work.."/swap/b.txt", to=work.."/swap/a.txt"}}, "from", "to")
check(true, ok, "swap cut off in phase 1: retry works")
check("B", readf(work.."/swap/a.txt"), "swap cut off in phase 1: a has B")
check("A", readf(work.."/swap/b.txt"), "swap cut off in phase 1: b has A")
-- 1c) a real target named *.ahswap counts as a moved item
writef(work.."/swap/x", "X")
ok, moved = H.apply_moves({{from=work.."/swap/x", to=work.."/swap/y.ahswap"}}, "from", "to")
check(1, moved, "target named .ahswap: counted")

-- 1d) a file that appears at the target after the checks (another program, a race) is never
-- replaced: the move fails and both files stay
writef(work.."/swap/late", "MOVED")
writef(work.."/swap/there", "THERE")
local real_cha = fs.cha
fs.cha = function(url) if tostring(url.path or url) == work.."/swap/there" then return nil end return real_cha(url) end
ok, moved = H.apply_moves({{from=work.."/swap/late", to=work.."/swap/there"}}, "from", "to")
fs.cha = real_cha
check("Target already exists: " .. work.."/swap/there", moved, "target appeared: move refused")
check("THERE", readf(work.."/swap/there"), "target appeared: its file kept")
check("MOVED", readf(work.."/swap/late"), "target appeared: source kept")

-- 1e) a case-only rename on a drive that ignores case (vfat): the old name finds the file itself, which
-- is not in the way; undo goes through the temp name instead of failing on top of the history for good
os.execute("rm -rf " .. work .. "/case && mkdir -p " .. work .. "/case")
writef(work.."/case/A.txt", "A")
fs.cha = function(url)
  local p = tostring(url.path or url)
  if p == work.."/case/a.txt" and not exists(p) then p = work.."/case/A.txt" end
  return real_cha(Url(p))
end
fake.stat = "2049:7\n2049:7" -- both names: one device and inode
ok, moved = H.undo_entry({ kind = "rename", items = {{from=work.."/case/a.txt", to=work.."/case/A.txt"}} })
fs.cha, fake.stat = real_cha, nil
check(true, ok, "case-only rename undo: works")
check("A", readf(work.."/case/a.txt"), "case-only rename undo: old name back")
check(false, exists(work.."/case/A.txt.ahswap"), "case-only rename undo: no temp left")

-- 2) chain a->b->c
os.execute("rm -rf " .. work .. "/chain && mkdir -p " .. work .. "/chain")
writef(work.."/chain/a", "A")
writef(work.."/chain/b", "B")
ok, moved = H.apply_moves({{from=work.."/chain/a", to=work.."/chain/b"}, {from=work.."/chain/b", to=work.."/chain/c"}}, "from", "to")
check(true, ok, "chain ok")
check(nil, readf(work.."/chain/a"), "chain a gone")
check("A", readf(work.."/chain/b"), "chain b has A")
check("B", readf(work.."/chain/c"), "chain c has B")

-- 3) idempotent retry after partial: destination already moved
os.execute("rm -rf " .. work .. "/idem && mkdir -p " .. work .. "/idem")
-- simulate first item already moved, second pending
writef(work.."/idem/dst1", "ONE")
writef(work.."/idem/src2", "TWO")
ok, moved = H.apply_moves({{from=work.."/idem/src1", to=work.."/idem/dst1"}, {from=work.."/idem/src2", to=work.."/idem/dst2"}}, "from", "to")
check(true, ok, "idempotent ok")
check("ONE", readf(work.."/idem/dst1"), "idempotent dst1 kept")
check("TWO", readf(work.."/idem/dst2"), "idempotent dst2 moved")

-- 4) missing source errors
ok, moved = H.apply_moves({{from=work.."/idem/nope", to=work.."/idem/nope2"}}, "from", "to")
check(false, ok, "missing source fails")

-- 4b) a bulk rename with one file gone since: the others are still undone, not dropped with it
os.execute("rm -rf " .. work .. "/part && mkdir -p " .. work .. "/part")
writef(work.."/part/new1", "ONE")
ok, moved = H.undo_entry({ kind = "rename", items = {{from=work.."/part/old1", to=work.."/part/new1"}, {from=work.."/part/old2", to=work.."/part/new2"}} })
check(true, ok, "partial rename undo: works")
check("Undid rename (1 item, 1 gone since)", moved, "partial rename undo: says one is gone")
check("ONE", readf(work.."/part/old1"), "partial rename undo: the file left is back")

-- 5) duplicate destination in batch is blocked
os.execute("rm -rf " .. work .. "/dup && mkdir -p " .. work .. "/dup")
writef(work.."/dup/a", "A")
writef(work.."/dup/b", "B")
ok, moved = H.apply_moves({{from=work.."/dup/a", to=work.."/dup/c"}, {from=work.."/dup/b", to=work.."/dup/c"}}, "from", "to")
check(false, ok, "duplicate destination fails")
check("A", readf(work.."/dup/a"), "duplicate destination leaves a")
check("B", readf(work.."/dup/b"), "duplicate destination leaves b")

-- 5b) undo of a rename whose old name was taken since: refused before anything moves
writef(work.."/dup/new", "RENAMED")
writef(work.."/dup/old", "OTHER")
ok, moved = H.undo_entry({ kind = "rename", items = {{from=work.."/dup/old", to=work.."/dup/new"}} })
check("Target already exists: " .. work.."/dup/old", moved, "old name taken: undo refused")
check("RENAMED", readf(work.."/dup/new"), "old name taken: the renamed file keeps its name")
check("OTHER", readf(work.."/dup/old"), "old name taken: the other file stays")

-- 6) odd file names survive the history file: quotes, backslashes, control bytes, non-UTF-8 bytes
-- (the reason it has its own JSON code instead of ya.json_encode)
local odd = { 'a"b', 'c\\d', 'e\nf', 'g\\n', 'h\255\254i', 'tab\tx', 'ctl\1z', '\\"', 'é' }
local odd_entries = {}
for _, n in ipairs(odd) do table.insert(odd_entries, { kind = "create", paths = { "/x/" .. n } }) end
H.save_state(odd_entries, { { kind = "rename", items = { { from = "/x/" .. odd[1], to = "/x/" .. odd[5] } } } })
local odd_undo, odd_redo = H.load_state()
for i, n in ipairs(odd) do
  check("/x/" .. n, odd_undo[i] and odd_undo[i].paths[1], "odd name round-trips: " .. ("%q"):format(n))
end
check("/x/" .. odd[5], odd_redo[1] and odd_redo[1].items[1].to, "odd name round-trips in redo")

-- 7) an undo or redo that can't restore its own paths fails; it must not restore the newest,
-- unrelated trash batch instead
os.execute("mkdir -p " .. work .. "/xdg-data/Trash/info " .. work .. "/xdg-data/Trash/files")
calls = {}
ok = H.undo_entry({ kind = "trash", paths = { work .. "/gone.txt" } })
check(false, ok, "undo trash: missing item fails")
ok = H.redo_entry({ kind = "paste", paths = { work .. "/gone2.txt" } })
check(false, ok, "redo paste: missing item fails")
check("", table.concat(calls, " "), "no fallback to trash-undo for a specific entry")
-- redo of a trash whose files are gone (moved, deleted) fails; trash-redo would re-trash old files
ok = H.redo_entry({ kind = "trash", paths = { work .. "/gone3.txt" } })
check(false, ok, "redo trash: missing item fails")
check("", table.concat(calls, " "), "no fallback to trash-redo for a specific entry")

-- 8) a permanent delete can't be undone, but must not block the entries below it
-- the history lives in the file (every yazi window reads it before each change)
local function fresh_state(undo, redo)
  H.save_state(undo, redo or {})
  _G.plugin_state = {}
  calls, notes, emitted = {}, {}, {}
end
-- where the last action put the cursor. raw: without it yazi would expand a name like $HOME or ~
local function shown()
  local e = emitted[#emitted] or { "", {} }
  return e[1] .. " " .. tostring(e[2][1]) .. (e[2].raw == true and " raw" or "")
end
os.execute("rm -rf " .. work .. "/del && mkdir -p " .. work .. "/del")
writef(work .. "/del/new", "R")
fresh_state({
  { kind = "rename", items = { { from = work .. "/del/old", to = work .. "/del/new" } } },
  { kind = "delete", paths = { work .. "/del/gone" } },
})
M:undo()
check(true, (notes[1] or ""):find("cannot be undone", 1, true) ~= nil, "delete: told it can't be undone")
M:undo()
check("R", readf(work .. "/del/old"), "delete: the rename below it is undone next")

-- 9) U with nothing to redo does nothing; it must not re-trash an old trash-undo batch
fresh_state({}, {})
M:redo()
check("", table.concat(calls, " "), "empty redo: trash-redo not run")
check("Nothing to redo", notes[1], "empty redo: says so")
-- but what an undo restored with trash-undo can be trashed again, by its own path: trash-redo takes whatever
-- trash-undo restored last
writef(restored_file, "OLD")
fresh_state({}, {})
M:undo()
M:redo()
check("trash-undo gio", table.concat(calls, " "), "fallback undo is redone without trash-redo")
check(nil, readf(restored_file), "fallback undo, redone: the file is in the trash again")
-- ...and a newer trash is not what the next undo of it brings back
writef(work .. "/new.txt", "NEW")
M:entry({ args = { action = "record", kind = "create", paths = work .. "/new.txt" } })
M:undo()
M:undo()
check("OLD", readf(restored_file), "fallback undo, redone and undone: the same file is back")
check(nil, readf(work .. "/new.txt"), "fallback undo, redone and undone: the newer trash stays there")
-- a partial trash-undo (some restored, one in the way, one failed) exits 1, but what came back can still be redone
local restored_line = fake["trash-undo"]
fake["trash-undo"] = { stdout = restored_line .. "exists, skipped: /b\n", stderr = "failed: /c", code = 1 }
fresh_state({}, {})
M:undo()
check(restored_line .. "exists, skipped: /b\nfailed: /c", notes[1], "partial fallback undo: shows both outputs")
M:redo()
check(nil, readf(restored_file), "partial fallback undo: what came back is trashed again")
-- nothing restored (all in the way): no redo
fake["trash-undo"] = { stdout = "exists, skipped: /a\n", code = 1 }
fresh_state({}, {})
M:undo()
check(0, #select(2, H.load_state()), "blocked fallback undo: nothing to redo")
-- a restored name with a line break comes in pieces: no redo, so U never trashes the file a piece names
for _, name in ipairs({ "two\nlines", "two\n" }) do
  fake["trash-undo"] = "restored: /x/" .. name .. "\n"
  fresh_state({}, {})
  M:undo()
  check(0, #select(2, H.load_state()), "fallback undo of a name with a line break: nothing to redo")
end
fake["trash-undo"] = restored_line
-- entries without paths, saved by older versions for a trash-undo: dropped, and the others kept
local named = { kind = "trash", paths = { "/x/named" } }
H.save_state({ { kind = "trash", paths = {} }, named }, { named, { kind = "trash", paths = {} } })
local kept_undo, kept_redo = H.load_state()
check("1 1", #kept_undo .. " " .. #kept_redo, "old entries without paths: dropped")
check("/x/named /x/named", kept_undo[1].paths[1] .. " " .. kept_redo[1].paths[1], "old entries without paths: the others stay")

-- 10) two yazi windows share one history: a change in one never drops the other's entries
fresh_state({}, {})
local window_a, window_b = {}, {}
local function record(window, name)
  _G.plugin_state = window
  M:entry({ args = { action = "record", kind = "create", paths = work .. "/" .. name } })
end
record(window_a, "one")
record(window_b, "two")
record(window_a, "three")
local undo = H.load_state()
local recorded = {}
for _, entry in ipairs(undo) do
  table.insert(recorded, (entry.paths[1]:match("[^/]+$")))
end
check("one two three", table.concat(recorded, " "), "two windows: every entry kept, in order")
-- a window remembers the text it wrote, so its next change parses nothing (the slow part)
check(readf(H.state_file()), window_a._raw, "a window's own save needs no re-parse")

-- 10b) another window records between this one's read of the history and its write: both changes are kept.
-- Every kind of write is tried; the other window writes when this one opens the temp file of its nth save
local function record_during(nth, fn)
  local real_open, mine = io.open, _G.plugin_state
  io.open = function(p, m)
    if m == "w" and p:find("history.json.tmp", 1, true) then
      nth = nth - 1
      if nth == 0 then
        io.open = real_open
        record({}, "other")
        _G.plugin_state = mine
      end
    end
    return real_open(p, m)
  end
  fn()
  io.open = real_open
end
local function history()
  local names = {}
  for i, stack in ipairs({ H.load_state() }) do
    names[i] = {}
    for _, e in ipairs(stack) do table.insert(names[i], (e.paths[1]:match("[^/]+$"))) end
    names[i] = table.concat(names[i], " ")
  end
  return names[1] .. " | " .. names[2]
end
local made = { kind = "create", paths = { work .. "/made" } }
fresh_state({ made })
record_during(1, function() record(_G.plugin_state, "mine") end)
check("made other mine | ", history(), "write race: a new action")
-- ...also when the other window saves while this one reads the file to check it
fresh_state({ made })
local reads, own_state, open0 = 0, _G.plugin_state, io.open
io.open = function(p, m)
  if m == "r" and p == H.state_file() then reads = reads + 1 end
  if reads == 3 then -- 1: before the change, 2: the check, 3: its look at the size
    io.open = open0
    record({}, "other")
    _G.plugin_state = own_state
  end
  return open0(p, m)
end
record(own_state, "mine")
io.open = open0
check("made other mine | ", history(), "write race: a save during the check")
fresh_state({ made })
M.setup(_G.plugin_state)
record_during(1, function() subs.trash({ urls = { Url(work .. "/mine") } }) end)
check("made other mine | ", history(), "write race: a report")
subs.trash({ urls = { Url(work .. "/mine2") } })
record_during(1, function() subs.trash({ urls = { Url(work .. "/mine3") } }) end)
check("made other mine other mine3 | ", history(), "write race: a report that would join the last one")
check(2, #H.load_state()[3].paths, "write race: the joined group before it is whole, and nothing is in it twice")
fresh_state({ made })
record_during(1, function() M:undo() end) -- takes the other window's entry, now the newest (its file is gone: dropped)
check("made | ", history(), "write race: the start of an undo")
writef(made.paths[1])
fresh_state({ made })
record_during(2, function() M:undo() end)
check("other | made", history(), "write race: the end of an undo")
fresh_state({}, {})
record_during(1, function() M:undo() end)
check("other | restored file", history(), "write race: the redo of a trash-undo")

-- a record of a kind that takes no paths (rename) is refused, not stored to error and vanish on u
fresh_state({}, {})
M:entry({ args = { action = "record", kind = "rename", paths = work .. "/x" } })
check(0, #H.load_state(), "record: a rename kind is not stored")
check(true, (notes[1] or ""):find("rename", 1, true) ~= nil, "record: says the kind is refused")
-- a name with a line break comes in pieces: the record is refused, so undo never trashes what a piece names
fresh_state({}, {})
M:entry({ args = { action = "record", kind = "paste", paths = work .. "/two\nlines" } })
check(0, #H.load_state(), "record: a name with a line break is not stored")

-- 11) a paste that overwrote a file: undo trashes the copy and puts the original back, redo swaps
-- them again (the record comes as sys-clipboard sends it)
os.execute("rm -rf " .. work .. "/ow && mkdir -p " .. work .. "/ow")
local dest, bak = work .. "/ow/x.txt", work .. "/ow/x.txt.yazi-overwrite-bak"
writef(bak, "OLD")
Command("gio"):arg({ "trash", "--", bak }):output() -- as sys-clipboard leaves it
writef(dest, "NEW")
fresh_state({}, {})
M:entry({ args = { action = "record", kind = "paste", paths = dest, replaced = dest .. "\t" .. bak } })
M:undo()
check("OLD", readf(dest), "overwrite undo: original back in place")
check(nil, readf(bak), "overwrite undo: no backup left")
M:redo()
check("NEW", readf(dest), "overwrite redo: copy back")
check(nil, readf(bak), "overwrite redo: original in the trash again, not beside it")
M:undo()
check("OLD", readf(dest), "overwrite undo again: original back")

-- an overwriting paste of two files: one trash read to put both originals back, one gio to trash them again
local function runs(prog, fn)
  local n, cmd0 = 0, _G.Command
  _G.Command = function(p) if p == prog then n = n + 1 end return cmd0(p) end
  fn()
  _G.Command = cmd0
  return n
end
local d1, d2 = work .. "/ow/y1", work .. "/ow/y2"
for _, d in ipairs({ d1, d2 }) do
  writef(d .. ".yazi-overwrite-bak", "OLD")
  Command("gio"):arg({ "trash", "--", d .. ".yazi-overwrite-bak" }):output()
  writef(d, "NEW")
end
local two = { kind = "paste", paths = { d1, d2 }, replaced = {
  { path = d1, backup = d1 .. ".yazi-overwrite-bak" }, { path = d2, backup = d2 .. ".yazi-overwrite-bak" } } }
check(1, runs("realpath", function() H.undo_entry(two) end), "overwrite undo of two: one trash read")
check("OLD", readf(d2), "overwrite undo of two: originals back")
check(1, runs("gio", function() H.redo_entry(two) end), "overwrite redo of two: one gio")
check("NEW", readf(d2), "overwrite redo of two: copies back")

-- redo of an overwriting paste whose trash step fails: the original gets its name back
writef(work .. "/ow/keep", "KEEP")
fake.findmnt = { stderr = "no", code = 1 }
gio_refuses, fake.stat = true, fake.findmnt -- gio fails, and so does the drive's own trash
ok = H.redo_entry({ kind = "paste", paths = { work .. "/ow/keep" }, replaced = {
  { path = work .. "/ow/keep", backup = work .. "/ow/keep.yazi-overwrite-bak" } } })
gio_refuses, fake.stat, fake.findmnt = false, nil, nil
check(false, ok, "overwrite redo, trash fails: says so")
check("KEEP", readf(work .. "/ow/keep"), "overwrite redo, trash fails: the original keeps its name")

-- 12) a drive gio won't trash on (/tmp): undo trashes into the drive's own .Trash-<uid>, as yazi's `d`
-- does there, and restores from it; a failure there must not block the older entries
local drive = work .. "/drive"
os.execute("mkdir -p " .. drive)
fake.stat, fake.findmnt = drive, drive -- stands in for the drive's top, so the real /tmp trash is never touched
gio_refuses = true
local uidv = io.popen("id -u"):read("*l")
writef(drive .. "/made.txt", "M")
ok = H.undo_entry({ kind = "create", paths = { drive .. "/made.txt" } })
check(true, ok, "drive trash: undo of a create works where gio refuses")
check(nil, readf(drive .. "/made.txt"), "drive trash: file moved out")
check("M", readf(drive .. "/.Trash-" .. uidv .. "/files/made.txt"), "drive trash: file in the drive's trash")
ok = H.redo_entry({ kind = "create", paths = { drive .. "/made.txt" } })
check("M", readf(drive .. "/made.txt"), "drive trash: redo restores it from there")
-- the name is taken in that trash (a copy, and a file whose info is gone): it goes in as name.3
writef(drive .. "/made.txt", "M3")
writef(drive .. "/.Trash-" .. uidv .. "/files/made.txt", "M1")
writef(drive .. "/.Trash-" .. uidv .. "/info/made.txt.trashinfo", "[Trash Info]\nPath=" .. drive .. "/made.txt\nDeletionDate=2026-01-01T00:00:00\n")
writef(drive .. "/.Trash-" .. uidv .. "/files/made.txt.2", "M2")
ok = H.undo_entry({ kind = "create", paths = { drive .. "/made.txt" } })
check(true, ok, "drive trash: a taken name works")
check("M3", readf(drive .. "/.Trash-" .. uidv .. "/files/made.txt.3"), "drive trash: a taken name goes to name.3")
check("M2", readf(drive .. "/.Trash-" .. uidv .. "/files/made.txt.2"), "drive trash: the file without info is kept")
os.execute("rm -f " .. drive .. "/.Trash-" .. uidv .. "/*/made.txt*")
-- a file yazi's own `d` trashed on that drive (absolute Path, as yazi writes it)
os.execute("mkdir -p " .. drive .. "/.Trash-" .. uidv .. "/files " .. drive .. "/.Trash-" .. uidv .. "/info")
writef(drive .. "/.Trash-" .. uidv .. "/files/del.txt", "D")
writef(drive .. "/.Trash-" .. uidv .. "/info/del.txt.trashinfo", "[Trash Info]\nPath=" .. drive .. "/del.txt\nDeletionDate=2026-01-01T00:00:00\n")
ok = H.undo_entry({ kind = "trash", paths = { drive .. "/del.txt" } })
check("D", readf(drive .. "/del.txt"), "drive trash: undo of yazi's trash restores from the drive's trash")
-- a trash that stores the path relative to the drive's top, as the trash spec wants there
writef(drive .. "/.Trash-" .. uidv .. "/files/p.txt", "P")
writef(drive .. "/.Trash-" .. uidv .. "/info/p.txt.trashinfo", "[Trash Info]\nPath=p.txt\nDeletionDate=2026-01-01T00:00:00\n")
H.undo_entry({ kind = "trash", paths = { drive .. "/p.txt" } })
check("P", readf(drive .. "/p.txt"), "drive trash: a path relative to the drive's top is restored")
-- many files from one folder: the drive is looked up once, not once per file
local many = {}
for i = 1, 3 do
  local name = "m" .. i .. ".txt"
  writef(drive .. "/.Trash-" .. uidv .. "/files/" .. name, "M")
  writef(drive .. "/.Trash-" .. uidv .. "/info/" .. name .. ".trashinfo", "[Trash Info]\nPath=" .. drive .. "/" .. name .. "\nDeletionDate=2026-01-01T00:00:00\n")
  table.insert(many, drive .. "/" .. name)
end
calls = {}
ok = H.undo_entry({ kind = "trash", paths = many })
check(true, ok, "drive trash: undo of three files works")
check("findmnt stat", table.concat(calls, " "), "drive trash: one lookup for three files in one folder")
-- redo of an overwriting paste there: the original goes to the drive's trash, not left renamed beside it
local odest, obak = drive .. "/ow.txt", drive .. "/ow.txt.yazi-overwrite-bak"
writef(odest, "OLD") -- as undo left it: original in place, the pasted copy in the drive's trash
writef(drive .. "/.Trash-" .. uidv .. "/files/ow.txt", "NEW")
writef(drive .. "/.Trash-" .. uidv .. "/info/ow.txt.trashinfo", "[Trash Info]\nPath=" .. odest .. "\nDeletionDate=2026-01-01T00:00:00\n")
ok = H.redo_entry({ kind = "paste", paths = { odest }, replaced = { { path = odest, backup = obak } } })
check(true, ok, "drive trash: overwrite redo works where gio refuses")
check("NEW", readf(odest), "drive trash: overwrite redo brings the copy back")
check(nil, readf(obak), "drive trash: overwrite redo leaves no renamed original")
-- a folder reached through a symlink: the drive is the target's, so stat follows the link (-L)
local stat_args, cmd0 = nil, _G.Command
_G.Command = function(prog)
  local c = cmd0(prog)
  if prog == "stat" then
    local arg0 = c.arg
    c.arg = function(self, a) stat_args = table.concat(a, " ") return arg0(self, a) end
  end
  return c
end
writef(drive .. "/viastat.txt", "S")
H.undo_entry({ kind = "create", paths = { drive .. "/viastat.txt" } })
_G.Command = cmd0
check(true, (stat_args or ""):find("-L", 1, true) ~= nil, "drive trash: the drive of a symlinked folder is its target's")
-- a bind mount of the same drive: `stat` names the drive's top, where the user can't write; only `findmnt` knows
-- the mount (it writes odd bytes as \xNN)
os.execute("mkdir -p '" .. drive .. "/bind é'")
fake.stat, fake.findmnt = "/proc", drive .. "/bind \\xc3\\xa9"
local bound = drive .. "/bind é/b.txt"
writef(bound, "B")
ok = H.undo_entry({ kind = "create", paths = { bound } })
check(true, ok, "bind mount: undo of a create works")
check("B", readf(drive .. "/bind é/.Trash-" .. uidv .. "/files/b.txt"), "bind mount: file in that mount's trash")
H.undo_entry({ kind = "trash", paths = { bound } })
check("B", readf(bound), "bind mount: undo of a trash finds it there")
-- a btrfs subvolume, the other way round: its own top for `stat` (and gio), not a mount for `findmnt`
fake.stat, fake.findmnt = drive, "/proc"
writef(drive .. "/sub.txt", "S")
ok = H.undo_entry({ kind = "create", paths = { drive .. "/sub.txt" } })
check("S", readf(drive .. "/.Trash-" .. uidv .. "/files/sub.txt"), "subvolume: file in its own trash")
H.undo_entry({ kind = "trash", paths = { drive .. "/sub.txt" } })
check("S", readf(drive .. "/sub.txt"), "subvolume: undo of a trash finds it there")
fake.stat, fake.findmnt, gio_refuses = nil, nil, false

-- a short write (full disk) keeps the history file as it was
local hist = work .. "/xdg-state/yazi-action-history/history.json"
H.save_state({ { kind = "create", paths = { "/tmp/keep" } } }, {})
local before = readf(hist)
local real_open = io.open
io.open = function(p, m)
  if m == "w" then
    local fh = real_open(p, m)
    return setmetatable({ write = function() return nil, "No space left on device" end }, {
      __index = function(_, k) return function(_, ...) return fh[k](fh, ...) end end,
    })
  end
  return real_open(p, m)
end
check(nil, H.save_state({}, {}), "short write: save reports failure")
io.open = real_open
check(before, readf(hist), "short write: history file untouched")

-- 13) `a` with "new/sub/f.txt" makes the folders too: undo trashes them all, redo brings them back
os.execute("rm -rf " .. work .. "/nest && mkdir -p " .. work .. "/nest")
local real_input, real_cwd = ya.input, cx.active.current.cwd
ya.input = function() return "new/sub/f.txt", 1 end
cx.active.current.cwd = _G.Url(work .. "/nest")
fresh_state({}, {})
fs.file = function(url) return "file " .. tostring(url) end
fs.op = function(kind, t) return kind .. " " .. t.url .. " " .. next(t.files) .. "=" .. select(2, next(t.files)) end
M:create()
fs.file, fs.op = nil, nil -- from here on as in an older yazi, where reveal has to do
check(true, exists(work .. "/nest/new/sub/f.txt"), "nested create: file made")
local listed = emitted[1] or { "", {} }
check("update_files upsert " .. work .. "/nest/new/sub f.txt=file " .. work .. "/nest/new/sub/f.txt", listed[1] .. " " .. tostring(listed[2].op),
  "nested create: listed first, or yazi shows it at the end of the list until it notices it")
check("reveal " .. work .. "/nest/new/sub/f.txt raw", shown(), "nested create: the cursor goes to the new file, as with yazi's own")
M:undo()
check(false, exists(work .. "/nest/new"), "nested create: undo trashes the folders it made")
M:redo()
check(true, exists(work .. "/nest/new/sub/f.txt"), "nested create: redo brings them back")
-- a doubled slash: the folder made is recorded as "dd", the name the trash lists it under
ya.input = function() return "dd//f.txt", 1 end
fresh_state({}, {})
M:create()
check(work .. "/nest/dd", (H.load_state()[1] or { paths = {} }).paths[1], "doubled slash: records the folder made")
-- the file can't be written: the folders made for it are removed again
local real_write = fs.write
fs.write = function() return false, "denied" end
ya.input = function() return "fail/sub/f.txt", 1 end
fresh_state({}, {})
M:create()
fs.write = real_write
check(false, exists(work .. "/nest/fail"), "failed create: no empty folders left")
check(0, #emitted, "failed create: the cursor stays")
ya.input, cx.active.current.cwd = real_input, real_cwd

-- 14) an entry whose files are gone (created file deleted since) is dropped, not put back on top,
-- where it would fail on every `u` and block the older entries for good
os.execute("rm -rf " .. work .. "/stale && mkdir -p " .. work .. "/stale")
writef(work .. "/stale/new", "R")
fresh_state({
  { kind = "rename", items = { { from = work .. "/stale/old", to = work .. "/stale/new" } } },
  { kind = "create", paths = { work .. "/stale/made-then-deleted" } },
})
M:undo()
check(true, (notes[1] or ""):find("dropped from history", 1, true) ~= nil, "gone entry: told it is dropped")
M:undo()
check("R", readf(work .. "/stale/old"), "gone entry: the rename below it is undone next")
-- the same on the redo side: a redo whose files are gone doesn't stay on top of the redo stack
os.execute("rm -f " .. work .. "/stale/new")
writef(work .. "/stale/old", "R")
fresh_state({}, {
  { kind = "rename", items = { { from = work .. "/stale/old", to = work .. "/stale/new" } } },
  { kind = "rename", items = { { from = work .. "/stale/vanished", to = work .. "/stale/x" } } },
})
M:redo()
M:redo()
check("R", readf(work .. "/stale/new"), "gone redo entry: the one below it is redone next")
-- the renamed file is gone and another file took the old name: undo moves nothing, so it is dropped,
-- not counted as done (redo would then rename that other file)
os.execute("rm -rf " .. work .. "/stale && mkdir -p " .. work .. "/stale")
writef(work .. "/stale/report.txt", "OTHER")
fresh_state({ { kind = "rename", items = { { from = work .. "/stale/report.txt", to = work .. "/stale/report-old.txt" } } } })
M:undo()
check(true, (notes[1] or ""):find("dropped from history", 1, true) ~= nil, "nothing to move: dropped")
M:redo()
check("OTHER", readf(work .. "/stale/report.txt"), "nothing to move: redo leaves the other file alone")

-- 14d) a forced cut and paste put two files of one name on c/f: which one is left is unknown, so undo leaves it,
-- moves the others back, and an entry of only such files doesn't block the older ones
os.execute("mkdir -p " .. work .. "/two/a " .. work .. "/two/b " .. work .. "/two/c")
local two_dir = work .. "/two/"
writef(two_dir .. "new", "R")
writef(two_dir .. "c/f", "F")
writef(two_dir .. "c/g", "G")
local both = { { from = two_dir .. "a/f", to = two_dir .. "c/f" }, { from = two_dir .. "b/f", to = two_dir .. "c/f" } }
fresh_state({
  { kind = "rename", items = { { from = two_dir .. "old", to = two_dir .. "new" } } },
  { kind = "move", items = both },
  { kind = "move", items = { both[1], { from = two_dir .. "a/g", to = two_dir .. "c/g" }, both[2] } },
})
M:undo()
check("G", readf(two_dir .. "a/g"), "two files on one name: the other file is back")
M:undo()
check("F", readf(two_dir .. "c/f"), "two files on one name: the one left stays")
M:undo()
check("R", readf(two_dir .. "old"), "two files on one name: the rename below is undone next")

-- 14b) a bulk rename is recorded and undone; yazi sends it as an Iterator userdata that only
-- pairs() can read (indexing it fails), faked here with a table that errors on any key
os.execute("rm -rf " .. work .. "/bulk && mkdir -p " .. work .. "/bulk")
writef(work .. "/bulk/b1", "1")
writef(work .. "/bulk/b2", "2")
fresh_state({}, {})
M.setup(_G.plugin_state)
local changes = { [Url(work .. "/bulk/a1")] = Url(work .. "/bulk/b1"), [Url(work .. "/bulk/a2")] = Url(work .. "/bulk/b2") }
subs["bulk-rename"](setmetatable({}, {
  __pairs = function() return next, changes, nil end,
  __index = function(_, k) error("attempt to index userdata (" .. tostring(k) .. ")") end,
}))
M:undo()
check("1", readf(work .. "/bulk/a1"), "bulk rename: undo puts a1 back")
check("2", readf(work .. "/bulk/a2"), "bulk rename: undo puts a2 back")

-- 14c) in search results yazi's Urls print as search://kw:1:1//dir/f: the file path is recorded
local function search_url(p)
  return setmetatable({ path = p, spec = { is_search = true } }, { __tostring = function() return "search://kw:1:1/" .. p end })
end
os.execute("rm -rf " .. work .. "/srch && mkdir -p " .. work .. "/srch")
writef(work .. "/srch/new", "S")
fresh_state({}, {})
M.setup(_G.plugin_state)
subs.rename({ from = search_url(work .. "/srch/old"), to = search_url(work .. "/srch/new") })
M:undo()
check("S", readf(work .. "/srch/old"), "search view rename: undo puts it back")
subs.trash({ urls = { search_url(work .. "/srch/old") } })
check(work .. "/srch/old", H.load_state()[1].paths[1], "search view trash: file path recorded")
-- a remote Url's path names an unrelated local file: undo would move or trash that, so nothing is recorded
local function remote_url(p)
  return setmetatable({ path = p, spec = { is_regular = false, is_search = false } },
    { __tostring = function() return "sftp://host/" .. p end })
end
fresh_state({}, {})
subs.rename({ from = remote_url(work .. "/srch/old"), to = remote_url(work .. "/srch/x") })
subs.trash({ urls = { remote_url(work .. "/srch/old") } })
subs.move({ items = { { from = remote_url(work .. "/srch/old"), to = Url(work .. "/srch/y") } } })
subs.duplicate({ items = { { from = Url(work .. "/srch/old"), to = remote_url(work .. "/srch/old") } } })
check(0, #H.load_state(), "remote Urls: nothing recorded")
local real_cwd2, real_input2 = cx.active.current.cwd, ya.input
cx.active.current.cwd = remote_url(work .. "/srch")
ya.input = function() return "made", 1 end
M:create()
check(false, exists(work .. "/srch/made"), "remote cwd: create makes no local file")
cx.active.current.cwd, ya.input = real_cwd2, real_input2

-- 15) a trash undo blocked by one path moves nothing, so a retry restores the copy trashed in that
-- action, not an older trashed copy of the same path (which would then block every retry)
local tinfo, tfiles = work .. "/xdg-data/Trash/info", work .. "/xdg-data/Trash/files"
os.execute("rm -rf " .. work .. "/tr && mkdir -p " .. work .. "/tr " .. tinfo .. " " .. tfiles)
local function trashed(name, path, date, body)
  writef(tfiles .. "/" .. name, body)
  writef(tinfo .. "/" .. name .. ".trashinfo", "[Trash Info]\nPath=" .. path .. "\nDeletionDate=" .. date .. "\n")
end
trashed("notes.txt", work .. "/tr/notes.txt", "2026-12-07T10:00:00", "MONDAY")
trashed("notes.txt.2", work .. "/tr/notes.txt", "2026-12-08T10:00:01", "TUESDAY")
trashed("a.txt", work .. "/tr/a.txt", "2026-12-08T10:00:00", "A")
writef(work .. "/tr/a.txt", "NEW A") -- made again after the trash: in the way
fresh_state({ { kind = "trash", paths = { work .. "/tr/notes.txt", work .. "/tr/a.txt" } } })
M:undo()
check(nil, readf(work .. "/tr/notes.txt"), "blocked trash undo: nothing restored")
os.execute("rm -f " .. work .. "/tr/a.txt")
M:undo()
check("TUESDAY", readf(work .. "/tr/notes.txt"), "trash undo retry: the copy from that action")
check("A", readf(work .. "/tr/a.txt"), "trash undo retry: the blocked path too")

-- 16) d notes, a notes (new, empty), u, u: the second u restores the trashed notes, not the empty
-- file the first u trashed later; the entry's time decides. A copy trashed after it still comes back
-- when it is the only one (yazi may record the event a moment before the trash is written).
os.execute("rm -rf " .. work .. "/tr " .. tinfo .. " " .. tfiles .. " && mkdir -p " .. work .. "/tr " .. tinfo .. " " .. tfiles)
trashed("n.txt", work .. "/tr/n.txt", "2026-12-08T10:00:00", "MY NOTES")
trashed("n.txt.2", work .. "/tr/n.txt", "2026-12-08T10:05:00", "")
fresh_state({ { kind = "trash", paths = { work .. "/tr/n.txt" }, at = "2026-12-08T10:00:00" } })
M:undo()
check("MY NOTES", readf(work .. "/tr/n.txt"), "trash undo: the copy from that trash, not a later one")
trashed("late.txt", work .. "/tr/late.txt", "2026-12-08T10:00:02", "LATE")
fresh_state({ { kind = "trash", paths = { work .. "/tr/late.txt" }, at = "2026-12-08T10:00:01" } })
M:undo()
check("LATE", readf(work .. "/tr/late.txt"), "trash undo: a copy written just after the event")
-- ...even when an older copy of the same path is in the trash too
trashed("r.txt", work .. "/tr/r.txt", "2026-12-07T10:00:00", "OLD")
trashed("r.txt.2", work .. "/tr/r.txt", "2026-12-08T11:00:01", "NEW")
fresh_state({ { kind = "trash", paths = { work .. "/tr/r.txt" }, at = "2026-12-08T11:00:00" } })
M:undo()
check("NEW", readf(work .. "/tr/r.txt"), "trash undo: a copy written after the event beats an older one")
-- redo trashes again now, so the next undo takes that copy, not the older one
os.execute("rm -f " .. work .. "/tr/n.txt.*")
local entry = { kind = "trash", paths = { work .. "/tr/n.txt" }, at = "2026-12-08T10:00:00" }
H.redo_entry(entry)
check(true, entry.at > "2026-12-08T10:00:00", "trash redo: entry time moves to the new trash")
-- yazi sends the trash event after the trash is written (batched, up to 0.5 s later), so the copy's
-- time is often a second before the event: undo must still bring it back, not drop the entry
fresh_state({}, {})
trashed("x", work .. "/tr/x", os.date("%Y-%m-%dT%H:%M:%S", os.time() - 1), "X")
subs.trash({ urls = { Url(work .. "/tr/x") } })
M:undo()
check("X", readf(work .. "/tr/x"), "a trash written a second before its event is undone")

-- a name with a newline is found in the trash too (a line-based listing would split it and drop the entry)
trashed("two\nlines", work .. "/tr/two%0Alines", "2026-12-08T10:00:00", "NL") -- Path= is %-encoded
ok = H.undo_entry({ kind = "trash", paths = { work .. "/tr/two\nlines" }, at = "2026-12-08T10:00:00" })
check(true, ok, "trash undo: a name with a newline is restored")
check("NL", readf(work .. "/tr/two\nlines"), "trash undo: a name with a newline comes back")

-- 16e) one of two trashed files was emptied from the trash: the other comes back and redo can re-trash it
os.execute("rm -rf " .. work .. "/tr " .. tinfo .. " " .. tfiles .. " && mkdir -p " .. work .. "/tr " .. tinfo .. " " .. tfiles)
trashed("kept.txt", work .. "/tr/kept.txt", "2026-12-08T10:00:00", "KEPT")
fresh_state({ { kind = "trash", paths = { work .. "/tr/kept.txt", work .. "/tr/emptied.txt" }, at = "2026-12-08T10:00:00" } })
M:undo()
check("KEPT", readf(work .. "/tr/kept.txt"), "partial trash undo: the copy left comes back")
check(true, (notes[1] or ""):find("1 no longer in the trash", 1, true) ~= nil, "partial trash undo: says one is gone")
M:redo()
check(nil, readf(work .. "/tr/kept.txt"), "partial trash undo: redo trashes it again")

-- 16b) the path came back as another file meanwhile: undo fails and keeps it, redo doesn't trash it
os.execute("rm -rf " .. work .. "/tr " .. tinfo .. " " .. tfiles .. " && mkdir -p " .. work .. "/tr " .. tinfo .. " " .. tfiles)
trashed("same.txt", work .. "/tr/same.txt", "2026-12-08T10:00:00", "ORIGINAL")
writef(work .. "/tr/same.txt", "OTHER")
ok = H.undo_entry({ kind = "trash", paths = { work .. "/tr/same.txt" }, at = "2026-12-08T10:00:00" })
check(false, ok, "trash undo over a new file of that name: fails")
check("OTHER", readf(work .. "/tr/same.txt"), "trash undo over a new file of that name: keeps it")
ok = H.redo_entry({ kind = "create", paths = { work .. "/tr/same.txt" } })
check(false, ok, "create redo over a new file of that name: fails")
-- 16c) redo of a create takes the copy its undo trashed, not a later trash of that path (an older
-- trash entry undone and redone meanwhile: d a, create a, u, u, U, U)
os.execute("rm -rf " .. work .. "/tr " .. tinfo .. " " .. tfiles .. " && mkdir -p " .. work .. "/tr " .. tinfo .. " " .. tfiles)
writef(work .. "/tr/c.txt", "CREATED")
local centry = { kind = "create", paths = { work .. "/tr/c.txt" } }
H.undo_entry(centry)
trashed("c.txt.2", work .. "/tr/c.txt", "2099-01-01T00:00:00", "ORIGINAL")
H.redo_entry(centry)
check("CREATED", readf(work .. "/tr/c.txt"), "create redo: the copy its undo trashed")

-- 16f) undo of a paste with one copy deleted since counts only the copy it trashed
writef(work .. "/tr/p1.txt", "P1")
local pok, pmsg = H.undo_entry({ kind = "paste", paths = { work .. "/tr/p1.txt", work .. "/tr/p2.txt" } })
check(true, pok, "paste undo with a copy gone: succeeds")
check("Undid paste (trashed 1 item, 1 gone since)", pmsg, "paste undo with a copy gone: count")

-- 16g) nothing came back (the trashed copy was emptied, a new file holds the name): undo fails as
-- gone, so it is dropped instead of a redo that would trash that new file
os.execute("rm -rf " .. work .. "/tr " .. tinfo .. " " .. tfiles .. " && mkdir -p " .. work .. "/tr " .. tinfo .. " " .. tfiles)
writef(work .. "/tr/fresh.txt", "FRESH")
fresh_state({ { kind = "trash", paths = { work .. "/tr/fresh.txt" }, at = "2026-12-08T10:00:00" } })
M:undo()
check(true, (notes[1] or ""):find("dropped from history", 1, true) ~= nil, "nothing restored: dropped")
M:redo()
check("FRESH", readf(work .. "/tr/fresh.txt"), "nothing restored: redo leaves the new file alone")
-- 16h) redo of an overwriting paste whose copy is gone from the trash: the original stays in place
writef(work .. "/tr/ow.txt", "ORIG")
ok = H.redo_entry({ kind = "paste", paths = { work .. "/tr/ow.txt" }, replaced = { { path = work .. "/tr/ow.txt", backup = work .. "/tr/ow.txt.yazi-overwrite-bak" } } })
check(false, ok, "overwrite redo with the copy gone: fails")
check("ORIG", readf(work .. "/tr/ow.txt"), "overwrite redo with the copy gone: original kept in place")

-- a retry after the original came out of the trash but its move back failed: it is moved back now
os.execute("rm -f " .. work .. "/tr/ow.txt")
writef(work .. "/tr/ow.txt.yazi-overwrite-bak", "ORIG")
ok = H.undo_entry({ kind = "paste", paths = { work .. "/tr/ow.txt" }, replaced = { { path = work .. "/tr/ow.txt", backup = work .. "/tr/ow.txt.yazi-overwrite-bak" } } })
check(true, ok, "overwrite undo retry: works")
check("ORIG", readf(work .. "/tr/ow.txt"), "overwrite undo retry: original back in place")
-- one of two originals was emptied from the trash: the other still comes back and the entry keeps its redo
os.execute("rm -rf " .. work .. "/tr " .. tinfo .. " " .. tfiles .. " && mkdir -p " .. work .. "/tr " .. tinfo .. " " .. tfiles)
writef(work .. "/tr/p1", "COPY1")
writef(work .. "/tr/p2", "COPY2")
trashed("p2.yazi-overwrite-bak", work .. "/tr/p2.yazi-overwrite-bak", "2026-12-08T10:00:00", "ORIG2")
ok = H.undo_entry({ kind = "paste", paths = { work .. "/tr/p1", work .. "/tr/p2" }, replaced = {
  { path = work .. "/tr/p1", backup = work .. "/tr/p1.yazi-overwrite-bak" },
  { path = work .. "/tr/p2", backup = work .. "/tr/p2.yazi-overwrite-bak" } } })
check(true, ok, "overwrite undo, one original emptied: works")
check("ORIG2", readf(work .. "/tr/p2"), "overwrite undo, one original emptied: the other is back")

-- 16d) a file trashed in a folder reached through a symlink: the trash records the real path
os.execute("mkdir -p " .. work .. "/realdir && ln -s " .. work .. "/realdir " .. work .. "/linkdir")
local realdir = io.popen("realpath " .. work .. "/realdir"):read("*l")
trashed("viasym.txt", realdir .. "/viasym.txt", "2026-12-08T10:00:00", "SYM")
ok = H.undo_entry({ kind = "trash", paths = { work .. "/linkdir/viasym.txt" } })
check(true, ok, "symlinked folder: trash undo finds the real path")
check("SYM", readf(realdir .. "/viasym.txt"), "symlinked folder: file back in place")

-- 17) a second u while one still runs waits its turn: it must not take the next entry mid-undo
fresh_state({}, {})
local real_command, nested = _G.Command, false
_G.Command = function(prog)
  local c = real_command(prog)
  if prog == "trash-undo" and not nested then -- the first undo is mid-way: press u again
    nested = true
    M:entry({ args = { action = "undo" } })
  end
  return c
end
M:entry({ args = { action = "undo" } })
_G.Command = real_command
check("trash-undo", table.concat(calls, " "), "busy: the second u runs nothing")
check("Still busy with the last undo", notes[1], "busy: the second u says so")
notes, nested = {}, false
_G.Command = function(prog)
  local c = real_command(prog)
  if prog == "trash-undo" and not nested then -- U pressed while the undo runs
    nested = true
    M:entry({ args = { action = "redo" } })
  end
  return c
end
fresh_state({}, {})
M:entry({ args = { action = "undo" } })
_G.Command = real_command
check("Still busy with the last undo", notes[1], "busy: U during an undo names the undo")
calls = {}
M:entry({ args = { action = "undo" } })
check("trash-undo", table.concat(calls, " "), "busy: freed once the first undo ends")

-- 17) a trash whose copy came back another way (trash-undo in a terminal) while an older copy of the
-- path sits in the trash: u drops the entry instead of blocking on it, and never restores the old copy
os.execute("rm -rf " .. work .. "/tr " .. tinfo .. " " .. tfiles .. " && mkdir -p " .. work .. "/tr " .. tinfo .. " " .. tfiles)
trashed("old.txt", work .. "/tr/old.txt", "2026-12-01T10:00:00", "LAST WEEK")
writef(work .. "/tr/old.txt", "TODAY")
fresh_state({ { kind = "create", paths = { work .. "/tr/older" } }, { kind = "trash", paths = { work .. "/tr/old.txt" }, at = "2026-12-08T10:00:00" } })
notes = {}
M:undo()
check(true, (notes[1] or ""):find("dropped from history", 1, true) ~= nil, "copy back another way: dropped, not blocking")
check(1, #H.load_state(), "copy back another way: the older entry is next")
check("TODAY", readf(work .. "/tr/old.txt"), "copy back another way: the file is untouched")
os.execute("rm -f " .. work .. "/tr/old.txt")
ok = H.undo_entry({ kind = "trash", paths = { work .. "/tr/old.txt" }, at = "2026-12-08T10:00:00" })
check(false, ok, "trash undo: never restores a copy trashed before the entry")
check(nil, readf(work .. "/tr/old.txt"), "trash undo: the older copy stays in the trash")
-- a retry of an undo that trashed some copies before failing keeps that first try's time, so redo
-- still finds the copies trashed then
trashed("first.txt", work .. "/tr/first.txt", "2026-12-08T10:00:00", "FIRST")
writef(work .. "/tr/second.txt", "SECOND")
local rentry = { kind = "create", paths = { work .. "/tr/first.txt", work .. "/tr/second.txt" }, try_at = "2026-12-08T10:00:00" }
H.undo_entry(rentry)
check("2026-12-08T10:00:00", rentry.at, "undo retry: keeps the first try's time")
check(nil, rentry.try_at, "undo retry: try time cleared once it worked")
ok = H.redo_entry(rentry)
check(true, ok, "undo retry: redo works")
check("FIRST", readf(work .. "/tr/first.txt"), "undo retry: redo brings back the copy from the first try")
check("SECOND", readf(work .. "/tr/second.txt"), "undo retry: redo brings back the copy from the retry")

-- 18) yazi reports a trash up to half a second late: u waits for the report instead of undoing the entry before it
os.execute("mkdir -p " .. work .. "/late")
writef(work .. "/late/older", "O")
trashed("aaa", work .. "/late/aaa", os.date("%Y-%m-%dT%H:%M:%S"), "A")
fresh_state({ { kind = "create", paths = { work .. "/late/older" } } })
ya.sleep = function(s) if s > 0.5 then subs.trash({ urls = { Url(work .. "/late/aaa") } }) end end
M:undo()
ya.sleep = function() end
check("A", readf(work .. "/late/aaa"), "late trash report: u restores that trash")
check("O", readf(work .. "/late/older"), "late trash report: the older entry is not undone")

-- 19) one u too many after undoing a create must not run trash-undo, which would bring the file back
writef(work .. "/late/foo", "F")
fresh_state({ { kind = "create", paths = { work .. "/late/foo" } } })
M:undo()
notes = {}
M:undo()
check("gio", table.concat(calls, " "), "u too many: trash-undo not run")
check("Nothing to undo", notes[1], "u too many: says so")
M:redo()
check("F", readf(work .. "/late/foo"), "u too many: U still brings it back")

-- 20) yazi quits halfway through an undo: the entry is still in the history, so u again does the rest.
-- An error out of Command stands in for the quit
writef(work .. "/late/n1", "1")
os.execute("mkdir -p " .. work .. "/late/2") -- its own folder: files of one folder are renamed by one command
writef(work .. "/late/2/n2", "2")
local halves = { kind = "rename", items = {
  { from = work .. "/late/o1", to = work .. "/late/n1" }, { from = work .. "/late/2/o2", to = work .. "/late/2/n2" } } }
fresh_state({ halves })
local quit_cmd, mvs = _G.Command, 0
_G.Command = function(p)
  if p == "setsid" then mvs = mvs + 1 end
  if mvs == 2 then error("quit") end
  return quit_cmd(p)
end
check(false, (pcall(M.undo, M)), "quit halfway: the undo is cut off")
_G.Command, _G.plugin_state = quit_cmd, {}
M:undo()
check("1", readf(work .. "/late/o1"), "quit halfway: u again moves the first")
check("2", readf(work .. "/late/2/o2"), "quit halfway: u again moves the second")
-- a new action recorded while an undo runs stays: only the undone entry leaves the undo stack
M:redo()
_G.Command = function(p)
  _G.Command = quit_cmd
  M:entry({ args = { action = "record", kind = "create", paths = work .. "/late/meanwhile" } })
  return quit_cmd(p)
end
M:undo()
local left, undone = H.load_state()
check("create", #left == 1 and left[1].kind, "recorded meanwhile: the new entry stays")
check("rename", #undone == 1 and undone[1].kind, "recorded meanwhile: the undone entry can be redone")
-- cut off while trashing: the retry keeps the first try's time, or redo would skip the copies trashed before it
fresh_state({ { kind = "create", paths = { work .. "/late/older" } } })
_G.Command = function(p) if p == "gio" then error("quit") end return quit_cmd(p) end
pcall(M.undo, M)
_G.Command = quit_cmd
check("string", type(H.load_state()[1].try_at), "quit while trashing: the first try's time is saved")
-- cut off halfway through an overwriting paste of two files, at the second file's move back: the retry
-- must not trash the first one's original (undo) or copy (redo), which is back in place already
local ow = { kind = "paste", paths = {}, replaced = {} }
for i = 1, 2 do
  local d = work .. "/late/ow" .. i .. "/f" -- a folder each: files of one folder come back in one command
  os.execute("mkdir -p " .. work .. "/late/ow" .. i)
  writef(d .. ".bak", "OLD")
  Command("gio"):arg({ "trash", "--", d .. ".bak" }):output()
  writef(d, "NEW")
  ow.paths[i], ow.replaced[i] = d, { path = d, backup = d .. ".bak" }
end
fresh_state({ ow })
for _, step in ipairs({ { M.undo, "OLD", "overwrite undo" }, { M.redo, "NEW", "overwrite redo" } }) do
  mvs = 0
  _G.Command = function(p)
    if p == "setsid" then mvs = mvs + 1 end
    if mvs == 4 then error("quit") end
    return quit_cmd(p)
  end
  check(false, (pcall(step[1], M)), step[3] .. " cut off")
  _G.Command, _G.plugin_state = quit_cmd, {}
  step[1](M)
  for i = 1, 2 do check(step[2], readf(ow.paths[i]), step[3] .. " cut off: the retry finishes file " .. i) end
end

-- 21) the terminal closes during a slow move: yazi's child and process group are killed, mv must still finish
writef(work .. "/late/big", "BIG")
writef(work .. "/slow", "")
_G.Command = function(p)
  return quit_cmd("timeout"):arg({ "-s", "KILL", "0.3", p })
end
H.undo_entry({ kind = "move", items = { { from = work .. "/late/small", to = work .. "/late/big" } } })
-- ...and so must one mv of several files
local slow = {}
for i = 1, 2 do
  slow[i] = { from = work .. "/late/g" .. i, to = work .. "/late/moved/g" .. i }
  os.execute("mkdir -p " .. work .. "/late/moved")
  writef(slow[i].to, "G")
end
H.undo_entry({ kind = "move", items = slow })
_G.Command = quit_cmd
os.remove(work .. "/slow")
for _, it in ipairs(slow) do check("G", readf(it.from), "terminal closed mid-move of two: finished " .. it.from) end
check("BIG", readf(work .. "/late/small"), "terminal closed mid-move: the move still finishes")

-- 22) a file trashed a second before its folder, in one event: the folder comes back first, or the file's
-- restore makes a new folder in its place
trashed("foo.txt", work .. "/tr/foo/foo.txt", "2026-12-08T10:00:00", "FILE")
trashed("foo", work .. "/tr/foo", "2026-12-08T10:00:01")
os.execute("rm -f " .. tfiles .. "/foo && mkdir " .. tfiles .. "/foo")
writef(tfiles .. "/foo/rest", "REST")
ok, moved = H.undo_entry({ kind = "trash", at = "2026-12-08T10:00:00", paths = { work .. "/tr/foo/foo.txt", work .. "/tr/foo" } })
check(true, ok, "file, then its folder trashed: undo works")
check("FILE", readf(work .. "/tr/foo/foo.txt"), "file, then its folder trashed: file back")
check("REST", readf(work .. "/tr/foo/rest"), "file, then its folder trashed: the folder's own files back")

-- 22b) a trash from two folders: the files of each go back with one mv, however their name lengths mix
local two_dirs, mix_trash = {}, work .. "/xdg-data/Trash/"
os.execute("mkdir -p " .. work .. "/mix/aa " .. work .. "/mix/bb")
for i = 1, 6 do
  for _, d in ipairs({ "aa", "bb" }) do
    local name = d .. ("x"):rep(i)
    two_dirs[#two_dirs + 1] = work .. "/mix/" .. d .. "/" .. name
    writef(mix_trash .. "files/" .. name, name)
    writef(mix_trash .. "info/" .. name .. ".trashinfo", "[Trash Info]\nPath=" .. two_dirs[#two_dirs] .. "\nDeletionDate=2026-01-01T00:00:00\n")
  end
end
check(2, runs("setsid", function() ok = H.undo_entry({ kind = "trash", paths = two_dirs }) end), "trash of two folders: one mv each")
check(true, ok, "trash of two folders: undone")
for _, p in ipairs(two_dirs) do check(p:match("[^/]+$"), readf(p), "trash of two folders: file back") end

-- 23) undo of a move between drives onto a full one: no cut-off file is left under the real name, so u
-- works once there is space
os.execute("mkdir -p " .. work .. "/usb " .. work .. "/disk")
writef(work .. "/disk/f", "WHOLE")
writef(work .. "/drives", "")
writef(work .. "/full", "")
fresh_state({ { kind = "move", items = { { from = work .. "/usb/f", to = work .. "/disk/f" } } } })
M:undo()
check(true, (notes[1] or ""):find("No space left", 1, true) ~= nil, "full drive: says why")
check("", io.popen("ls -A " .. work .. "/usb"):read("*a"), "full drive: nothing left on it")
check("WHOLE", readf(work .. "/disk/f"), "full drive: the source is whole")
os.remove(work .. "/full")
M:undo()
check("WHOLE", readf(work .. "/usb/f"), "full drive: u works once there is space")
check(false, exists(work .. "/disk/f"), "between drives: the source is gone")
check("f\n", io.popen("ls -A " .. work .. "/usb"):read("*a"), "between drives: no temp copy left")
-- a file that appears at the target meanwhile is kept, and so is the source
writef(work .. "/disk/f", "NEW")
fs.cha = function(url) if tostring(url.path or url) == work .. "/usb/f" then return nil end return real_cha(url) end
ok, moved = H.apply_moves({ { from = work .. "/disk/f", to = work .. "/usb/f" } }, "from", "to")
fs.cha = real_cha
check("Target already exists: " .. work .. "/usb/f", moved, "between drives, target appeared: refused")
check("WHOLE", readf(work .. "/usb/f"), "between drives, target appeared: its file kept")
check("NEW", readf(work .. "/disk/f"), "between drives, target appeared: source kept")
check("f\n", io.popen("ls -A " .. work .. "/usb"):read("*a"), "between drives, target appeared: no temp copy left")
-- a drive without ACLs: the copy is whole, so the undo works as it did with mv
os.remove(work .. "/usb/f")
writef(work .. "/noacl", "")
ok, moved = H.apply_moves({ { from = work .. "/disk/f", to = work .. "/usb/f" } }, "from", "to")
os.remove(work .. "/noacl")
check(1, moved, "between drives, no ACLs there: moved")
check("NEW", readf(work .. "/usb/f"), "between drives, no ACLs there: whole")
check(false, exists(work .. "/disk/f"), "between drives, no ACLs there: the source is gone")
-- a folder with a read-only folder in it (rm alone can't empty that): no second copy left to block every u
os.execute("cd " .. work .. "/disk && mkdir -p d/ro && echo RO >d/ro/f && chmod 555 d/ro")
ok = H.undo_entry({ kind = "move", items = { { from = work .. "/usb/d", to = work .. "/disk/d" } } })
check(true, ok, "between drives, read-only folder: undo works")
check("RO\n", readf(work .. "/usb/d/ro/f"), "between drives, read-only folder: moved whole")
check(false, exists(work .. "/disk/d"), "between drives, read-only folder: the source is gone")
os.execute("chmod -R u+w " .. work .. "/usb " .. work .. "/disk")
-- two files that could share one mv: they share one copy between drives
writef(work .. "/disk/m1", "M1")
writef(work .. "/disk/m2", "M2")
local function setsids(fn)
  local real, n = _G.Command, 0
  _G.Command = function(p) if p == "setsid" then n = n + 1 end return real(p) end
  fn()
  _G.Command = real
  return n
end
check(1, setsids(function()
  ok = H.apply_moves({ { from = work .. "/disk/m1", to = work .. "/usb/m1" }, { from = work .. "/disk/m2", to = work .. "/usb/m2" } }, "from", "to")
end), "between drives, two files: one command")
check(true, ok, "between drives, two files: works")
check("M1M2", (readf(work .. "/usb/m1") or "") .. (readf(work .. "/usb/m2") or ""), "between drives, two files: both moved")
-- a group with odd names, a link, a read-only folder (it can't be renamed out of the temp folder) and a name
-- that is taken after the checks: that one stays and the undo says so, the others move
os.execute("mkdir -p " .. work .. "/disk/g " .. work .. "/usb/g/late && cd " .. work .. "/disk/g && echo H >.h && echo N >-n && ln -s nowhere link"
  .. " && mkdir ro && echo RO >ro/f && chmod 555 ro && echo L >late && echo Z >'z z'")
local mixed = {}
for i, n in ipairs({ ".h", "-n", "link", "ro", "z z", "late" }) do mixed[i] = { from = work .. "/usb/g/" .. n, to = work .. "/disk/g/" .. n } end
local real_exists = fs.cha
fs.cha = function(url)
  local p = tostring(url.path or url)
  if p == work .. "/usb/g/late" then return nil end
  if p:match("/link$") then return os.execute("test -L '" .. p .. "'") and {} or nil end -- as yazi: the link itself
  return real_exists(url)
end
ok, moved = H.apply_moves(mixed, "to", "from")
fs.cha = real_exists
check("Target already exists: " .. work .. "/usb/g/late", moved, "between drives, group: says which name is taken")
check("late\n", io.popen("ls -A " .. work .. "/disk/g"):read("*a"), "between drives, group: only that source is left")
check("-n .h late link ro z z ", io.popen("cd " .. work .. "/usb/g && LC_ALL=C ls -A | tr '\\n' ' '"):read("*a"), "between drives, group: the rest moved, no temp folder left")
check("RO\n", readf(work .. "/usb/g/ro/f"), "between drives, group: the read-only folder is whole")
check("nowhere\n", io.popen("readlink " .. work .. "/usb/g/link"):read("*a"), "between drives, group: the link is still a link")
check("", io.popen("ls -A " .. work .. "/usb/g/late"):read("*a"), "between drives, group: nothing put into the folder in the way")
-- one file can't be copied: the others still move, one by one
os.execute("mkdir -p " .. work .. "/disk/e " .. work .. "/usb/e && cd " .. work .. "/disk/e && echo 1 >1 && echo 2 >2 && chmod 000 2")
ok, moved = H.apply_moves({ { from = work .. "/disk/e/1", to = work .. "/usb/e/1" }, { from = work .. "/disk/e/2", to = work .. "/usb/e/2" } }, "from", "to")
check(true, not ok and moved:find("Permission denied", 1, true) ~= nil, "between drives, group copy fails: says why")
check("1\n", io.popen("ls -A " .. work .. "/usb/e"):read("*a"), "between drives, group copy fails: the good one moved, nothing else left")
check("2\n", io.popen("ls -A " .. work .. "/disk/e"):read("*a"), "between drives, group copy fails: the bad one stays")
-- sources that can't be deleted (a drive gone read-only), alone and as a group: nothing is copied, as a second copy
-- would be in the way of every later u
os.execute("mkdir -p " .. work .. "/disk/w " .. work .. "/usb/w && cd " .. work .. "/disk/w && echo 1 >1 && echo 2 >2 && chmod 555 .")
local stuck = { { from = work .. "/disk/w/1", to = work .. "/usb/w/1" }, { from = work .. "/disk/w/2", to = work .. "/usb/w/2" } }
for _, items in ipairs({ { stuck[1] }, stuck }) do
  ok, moved = H.apply_moves(items, "from", "to")
  check("Can't write to folder: " .. work .. "/disk/w/", moved, "between drives, read-only source: says why, files: " .. #items)
  check("", io.popen("ls -A " .. work .. "/usb/w"):read("*a"), "between drives, read-only source: no second copy, files: " .. #items)
end
-- ...and u drops such an entry on a second press, so the older one is next
writef(work .. "/usb/new", "R")
fresh_state({ { kind = "rename", items = { { from = work .. "/usb/old", to = work .. "/usb/new" } } },
  { kind = "move", items = { { from = work .. "/usb/w/1", to = work .. "/disk/w/1" } } } })
for _ = 1, 3 do M:undo() end
check("Can't write to folder: " .. work .. "/disk/w/ (press again to drop it from history)", notes[1], "read-only source: u says so")
check("Can't write to folder: " .. work .. "/disk/w/ (dropped from history)", notes[2], "read-only source: a second u drops it")
check("R", readf(work .. "/usb/old"), "read-only source: the older entry is next")
os.remove(work .. "/usb/old")
os.execute("chmod -R u+w " .. work .. "/usb " .. work .. "/disk && cd " .. work .. "/usb && rm -r g e w ../disk/g ../disk/e ../disk/w")
os.remove(work .. "/drives")
-- two bind mounts of one drive that fills up: the same, alone and as a group
writef(work .. "/binds", "")
writef(work .. "/full", "")
local bind_items = { { from = work .. "/usb/m1", to = work .. "/disk/m1" }, { from = work .. "/usb/m2", to = work .. "/disk/m2" } }
for _, items in ipairs({ { bind_items[1] }, bind_items }) do
  ok = H.apply_moves(items, "from", "to")
  check(false, ok, "between bind mounts, full: fails, files: " .. #items)
  check("", io.popen("ls -A " .. work .. "/disk"):read("*a"), "between bind mounts, full: no cut-off file, files: " .. #items)
  check("M1M2", readf(work .. "/usb/m1") .. readf(work .. "/usb/m2"), "between bind mounts, full: sources kept, files: " .. #items)
  os.execute("rm -f " .. work .. "/disk/*") -- so the group is tried even when the first try left a file
end
os.remove(work .. "/full")
ok = H.apply_moves(bind_items, "from", "to")
check(true, ok, "between bind mounts: works once there is space")
os.remove(work .. "/binds")

-- 23b) files that keep their name and folder pair share one mv, with move_path's guarantees
os.execute("mkdir -p " .. work .. "/many/to")
local group = {}
for i, n in ipairs({ "a b", "-n", "late", "z" }) do
  group[i] = { from = work .. "/many/from/" .. n, to = work .. "/many/to/" .. n }
  writef(group[i].to, n)
end
-- a folder that appears at "late" after the checks: nothing goes into it, and the undo says so
os.execute("mkdir -p " .. work .. "/many/from/late")
fs.cha = function(url) if tostring(url.path or url) == group[3].from then return nil end return real_cha(url) end
check(2, setsids(function() ok, moved = H.undo_entry({ kind = "move", items = group }) end), "grouped move: one mv, and one for the file in the way")
fs.cha = real_cha
check("Target already exists: " .. group[3].from, moved, "grouped move, target appeared: says which")
check("late", readf(group[3].to), "grouped move, target appeared: source kept")
check("", io.popen("ls -A " .. work .. "/many/from/late"):read("*a"), "grouped move, target appeared: not moved into it")
os.execute("rmdir " .. work .. "/many/from/late")
ok, moved = H.undo_entry({ kind = "move", items = group })
check(true, ok, "grouped move: a retry moves the rest")
for _, it in ipairs(group) do check(it.to:match("[^/]+$"), readf(it.from), "grouped move: back: " .. it.from) end

-- 23c) a bulk rename: the files of one folder share one command, with move_path's guarantees
os.execute("mkdir -p " .. work .. "/names")
local names = {}
for i, n in ipairs({ "a b", "-n", "late", "z'$x" }) do
  names[i] = { from = work .. "/names/old" .. n, to = work .. "/names/" .. n }
  writef(names[i].to, n)
end
-- a folder that appears at "oldlate" after the checks: nothing goes into it, and the undo says so
os.execute("mkdir -p " .. names[3].from)
fs.cha = function(url) if tostring(url.path or url) == names[3].from then return nil end return real_cha(url) end
check(2, setsids(function() ok, moved = H.undo_entry({ kind = "rename", items = names }) end), "bulk rename undo: one command, and one for the file in the way")
fs.cha = real_cha
check(false, ok, "bulk rename undo, target appeared: fails")
check("late", readf(names[3].to), "bulk rename undo, target appeared: source kept")
check("", io.popen("ls -A " .. names[3].from):read("*a"), "bulk rename undo, target appeared: not moved into it")
os.execute("rmdir " .. names[3].from)
ok = H.undo_entry({ kind = "rename", items = names })
check(true, ok, "bulk rename undo: a retry moves the rest")
for _, it in ipairs(names) do check(it.to:match("[^/]+$"), readf(it.from), "bulk rename undo: back: " .. it.from) end
-- a swap goes through the temp names, all in one command per step
writef(work .. "/names/s1", "1")
writef(work .. "/names/s2", "2")
local swap = { { from = work .. "/names/s1", to = work .. "/names/s2" }, { from = work .. "/names/s2", to = work .. "/names/s1" } }
check(2, setsids(function() ok = H.redo_entry({ kind = "rename", items = swap }) end), "bulk swap: two commands")
check("2 1", tostring(readf(work .. "/names/s1")) .. " " .. tostring(readf(work .. "/names/s2")), "bulk swap: swapped")

-- 24) yazi reports one big trash, paste or move in groups half a second apart: one u undoes them all
os.execute("mkdir -p " .. work .. "/grp")
local function reset()
  fresh_state({}, {})
  M.setup(_G.plugin_state)
end
local function report(name, after)
  _G.clock = _G.clock + after
  subs.trash({ urls = { Url(work .. "/grp/" .. name) } })
end
reset()
for _, n in ipairs({ "g1", "g2", "g3" }) do
  trashed(n, work .. "/grp/" .. n, os.date("%Y-%m-%dT%H:%M:%S"), n)
  report(n, 0.5)
end
M:undo()
for _, n in ipairs({ "g1", "g2", "g3" }) do check(n, readf(work .. "/grp/" .. n), "grouped trash: one u restores " .. n) end
reset()
subs.duplicate({ items = { { from = Url("/w/1"), to = Url("/x/1") } } })
subs.duplicate({ items = { { from = Url("/w/2"), to = Url("/x/2") } } })
subs.move({ items = { { from = Url("/x/3"), to = Url("/y/3") } } })
subs.move({ items = { { from = Url("/x/4"), to = Url("/y/4") } } })
subs.delete({ urls = { Url("/x/5") } })
subs.delete({ urls = { Url("/x/6") } })
local g = H.load_state()
check("2 2 2", #g == 3 and #g[1].paths .. " " .. #g[2].items .. " " .. #g[3].paths, "grouped paste, move, delete: one entry each")
check("/w/1 /w/2", table.concat(g[1].from or {}, " "), "grouped paste: each copy keeps its source")
-- more paths than one command line takes: trashed in several gio calls, none left out
writef(work .. "/grp/m")
local many, sizes, real_command = {}, {}, Command
for i = 1, 501 do many[i] = work .. "/grp/m" end
_G.Command = function()
  return { arg = function(self, a) sizes[#sizes + 1] = #a - 2 return self end, output = function() return { status = { success = true } } end }
end
ok = H.undo_entry({ kind = "paste", paths = many })
_G.Command = real_command
check(true, ok, "501 pasted files: undo works")
check("500 1", table.concat(sizes, " "), "501 pasted files: two gio calls")
-- kept apart: a later action, an entry whose undo has started, and one another window recorded
reset()
report("a", 0)
report("b", 1)
check(2, #H.load_state(), "a later trash: its own entry")
_G.plugin_state._undo_stack[2].try_at = "2026-12-08T10:00:00"
report("c", 0.1)
check(3, #H.load_state(), "a report during an undo: its own entry")
local own = _G.plugin_state
_G.plugin_state = {}
M:entry({ args = { action = "record", kind = "trash", paths = "/x/other" } })
_G.plugin_state = own
report("d", 0.1)
check(5, #H.load_state(), "after another window's entry: its own entry")

-- 25) a redo of an overwriting paste that brings one copy back and fails on the other, twice: the copy that is
-- back is not trashed as an original, the next U brings the other one, and u puts both originals back
os.execute("mkdir -p " .. work .. "/half/b")
local h1, h2 = work .. "/half/a", work .. "/half/b/b" -- two folders: two commands, the shorter path first
for _, d in ipairs({ h1, h2 }) do
  writef(d .. ".bak", "OLD")
  Command("gio"):arg({ "trash", "--", d .. ".bak" }):output()
  writef(d, "NEW")
end
fresh_state({}, {})
M:entry({ args = { action = "record", kind = "paste", paths = h1 .. "\n" .. h2, replaced = h1 .. "\t" .. h1 .. ".bak\n" .. h2 .. "\t" .. h2 .. ".bak" } })
M:undo()
_G.Command = function(p)
  local c = real_command(p)
  local run = c.output
  function c:output()
    if p == "setsid" and self._args[#self._args] == h2 then
      return { status = { success = false, code = 1 }, stdout = "", stderr = "No space left on device" }
    end
    return run(self)
  end
  return c
end
for try = 1, 2 do
  M:redo()
  check("No space left on device", notes[#notes], "half redo, try " .. try .. ": says why")
  check("NEW", readf(h1), "half redo, try " .. try .. ": the copy that came back stays")
end
_G.Command = real_command
M:redo()
check("NEW NEW", tostring(readf(h1)) .. " " .. tostring(readf(h2)), "half redo: the next U brings the rest")
M:undo()
check("OLD OLD", tostring(readf(h1)) .. " " .. tostring(readf(h2)), "half redo: u then puts both originals back")

-- 26) copies of one path trashed in the same second: the newest comes back, by its info file's time
local tinfo, tfiles = work .. "/xdg-data/Trash/info/", work .. "/xdg-data/Trash/files/"
for _, at in ipairs({ false, "2026-12-08T10:00:00" }) do
  for i = 1, 8 do
    local n = (i * 5) % 8 -- 5 is the newest, neither first nor last written
    writef(tfiles .. "tie" .. n, tostring(n))
    writef(tinfo .. "tie" .. n .. ".trashinfo", "[Trash Info]\nPath=" .. work .. "/half/tie\nDeletionDate=2026-12-08T10:00:00\n")
    os.execute("touch -d '2026-12-08 10:00:00.00000010" .. (n == 5 and 9 or n) .. "' " .. tinfo .. "tie" .. n .. ".trashinfo")
  end
  H.undo_entry({ kind = "trash", paths = { work .. "/half/tie" }, at = at or nil })
  check("5", readf(work .. "/half/tie"), "same second: the newest copy, at " .. tostring(at))
  os.execute("rm -f " .. work .. "/half/tie " .. tinfo .. "tie* " .. tfiles .. "tie*")
end

-- 27) a forced paste merges a folder into one of the same name: undo leaves it, for the files it held before
os.execute("mkdir -p " .. work .. "/mg/src/d/sub " .. work .. "/mg/dst/d/sub")
local md, ms = work .. "/mg/dst/d", work .. "/mg/src/d"
local function paste(from, to)
  fresh_state({}, {})
  subs.duplicate({ items = { { from = Url(from), to = Url(to) } } })
  M:undo()
  return notes[1]
end
for _, d in ipairs({ md, ms }) do writef(d .. "/sub/new one", "NEW") end
writef(md .. "/sub/old", "OLD")
check("Not undone: " .. md .. " holds files its source doesn't have (sub/old) (dropped from history)", paste(ms, md), "merged paste: says why")
check("OLD", readf(md .. "/sub/old"), "merged paste: the older file stays")
check(0, #H.load_state(), "merged paste: dropped, so it doesn't block older entries")
os.remove(md .. "/sub/old")
check("Undid paste (trashed 1 item)", paste(ms, md), "folder paste, not merged: undone")
check(false, exists(md), "folder paste, not merged: the copy is gone")
-- the source is gone: a folder stays, as nothing tells what was pasted; a file is still undone
os.execute("mkdir -p " .. md)
writef(md .. "/f", "F")
paste(work .. "/mg/nowhere", md)
check("F", readf(md .. "/f"), "folder paste, source gone: stays")
paste(work .. "/mg/nowhere", md .. "/f")
check(nil, readf(md .. "/f"), "file paste, source gone: undone")

-- 28) a cut whose original yazi couldn't delete is a copy: u trashes it and leaves the original, a file that did
-- move goes back, and neither blocks the older entry
local cut = work .. "/cut/"
os.execute("mkdir -p " .. cut .. "a " .. cut .. "b && ln -s nowhere " .. cut .. "a/link")
writef(cut .. "new", "R")
for _, f in ipairs({ "a/kept", "b/kept", "b/link", "b/moved" }) do writef(cut .. f, f) end
local function cut_items(...)
  local items = {}
  for i, n in ipairs({ ... }) do items[i] = { from = Url(cut .. "a/" .. n), to = Url(cut .. "b/" .. n) } end
  return { items = items }
end
fresh_state({ { kind = "rename", items = { { from = cut .. "old", to = cut .. "new" } } } }, {})
subs.move(cut_items("kept", "link", "moved"))
M:undo()
check("b/moved", readf(cut .. "a/moved"), "cut, original kept: the moved file is back")
M:undo()
check("a/kept", readf(cut .. "a/kept"), "cut, original kept: the original stays")
check("", io.popen("ls -A " .. cut .. "b"):read("*a"), "cut, original kept: the copies are gone, also of a dangling link")
M:undo()
check("R", readf(cut .. "old"), "cut, original kept: the older entry is undone next")
-- a forced cut and paste of a file onto itself, through a symlinked folder: the "copy" is the only one
os.execute("ln -s a " .. cut .. "alias")
fresh_state({}, {})
subs.move({ items = { { from = Url(cut .. "alias/kept"), to = Url(cut .. "a/kept") } } })
M:undo()
check("a/kept", readf(cut .. "a/kept"), "cut and paste onto itself: the file stays")
check(0, #H.load_state(), "cut and paste onto itself: dropped, so it doesn't block older entries")

-- 29) something in the way of an undo or redo: it says so, moves nothing and keeps the entry for when there is room.
-- A second press in a row drops it, or it would block the older entries for good: room made in yazi (here with a
-- rename) is an entry on top of it, which u undoes first
local way = work .. "/way/"
os.execute("mkdir -p " .. way)
trashed("way-f", way .. "f", "2026-12-08T10:00:00", "MINE")
local in_way = "Target already exists: " .. way .. "f"
for _, side in ipairs({ { M.undo, "undo", "new", "old" }, { M.redo, "redo", "old", "new" } }) do
  local press, what = side[1], side[2]
  writef(way .. "f", "IN THE WAY")
  writef(way .. side[3], "R")
  local older = { kind = "rename", items = { { from = way .. "old", to = way .. "new" } } }
  -- undone, a trash brings the file back; redone, a create does
  local blocked = { kind = what == "undo" and "trash" or "create", paths = { way .. "f" }, at = "2026-12-08T10:00:00" }
  fresh_state(what == "undo" and { older, blocked } or {}, what == "redo" and { older, blocked } or {})
  local function left() return #select(what == "undo" and 1 or 2, H.load_state()) end
  press(M)
  check(in_way .. " (press again to drop it from history)", notes[#notes], "in the way, " .. what .. ": says so")
  check(2, left(), "in the way, " .. what .. ": the entry is kept")
  if what == "undo" then -- a redo stack would be emptied by the new action
    M.setup(_G.plugin_state)
    os.rename(way .. "f", way .. "f2")
    subs.rename({ from = Url(way .. "f"), to = Url(way .. "f2") })
    M:undo()
    check("IN THE WAY", readf(way .. "f"), "in the way, undo: the rename made since is undone first")
    M:undo()
    check(2, left(), "in the way, undo: not dropped after an undo of something else")
  end
  press(M)
  check(in_way .. " (dropped from history)", notes[#notes], "in the way, " .. what .. ": a second press in a row drops it")
  check("IN THE WAY", readf(way .. "f"), "in the way, " .. what .. ": the file there is untouched")
  check("MINE", readf(work .. "/xdg-data/Trash/files/way-f"), "in the way, " .. what .. ": the trashed one is still in the trash")
  press(M)
  check("R", readf(way .. side[4]), "in the way, " .. what .. ": the older entry is next")
end
-- ...but only if the same file is still in the way: room made for the one it named must not cost the undo of them all
-- because of another one, which no message named yet
for _, n in ipairs({ "x", "y" }) do
  trashed("way-" .. n, way .. n, "2026-12-08T10:00:00", "MINE")
  writef(way .. n, "IN THE WAY")
end
fresh_state({ { kind = "trash", paths = { way .. "x", way .. "y" }, at = "2026-12-08T10:00:00" } })
for i = 1, 2 do
  M:undo()
  local named = notes[i]:match("^Target already exists: (.*) %(press again to drop it from history%)$")
  check(true, named ~= nil, "two files in the way: a warning for each, press " .. i)
  os.remove(named or "")
end
M:undo()
check("MINE MINE", tostring(readf(way .. "x")) .. " " .. tostring(readf(way .. "y")), "two files in the way: room made for both, both come back")

-- 30) r and Enter with the name unchanged: yazi reports that as a rename too. Recorded, it would empty the redo stack
fresh_state({}, { made })
M.setup(_G.plugin_state)
subs.rename({ from = Url(way .. "f"), to = Url(way .. "f") })
local none, still = H.load_state()
check("0 1", #none .. " " .. #still, "rename to the same name: not recorded, U still works")

-- 31) yazi shows no message at all if it isn't valid UTF-8, as with some file names: u would seem to do nothing
for name, shown in pairs({ ["h\255\254i"] = "h??i", ["\195\169"] = "\195\169" }) do
  writef(way .. name, "NEW")
  trashed("odd", way .. name, "2026-12-08T10:00:00", "OLD")
  fresh_state({ { kind = "trash", paths = { way .. name }, at = "2026-12-08T10:00:00" } })
  M:undo()
  check("Target already exists: " .. way .. shown .. " (press again to drop it from history)", notes[1], "message about " .. shown)
end

-- 32) a history file cut off inside a path (a power loss, a partial copy): u must not trash the folder that half a path
-- names; the older entries still work
os.execute("mkdir -p " .. way .. "docs")
writef(way .. "new", "R")
os.remove(way .. "old")
fresh_state({ { kind = "rename", items = { { from = way .. "old", to = way .. "new" } } }, { kind = "create", paths = { way .. "docs/f" } } })
writef(H.state_file(), (readf(H.state_file()):gsub("/f\"%]}%]}$", "")))
M:undo()
check(true, exists(way .. "docs"), "cut-off history: the folder half a path names stays")
check("R", readf(way .. "old"), "cut-off history: the older entry is undone")

-- 33) a folder that turned read-only since the action: u names it and moves nothing, a second press in a row drops the
-- entry, or it would block the older ones for good, and u works once the folder can be written to again
local lock = work .. "/lock/"
local function lock_item(from, to) return { from = lock .. from, to = lock .. to } end
fake.stat, fake.findmnt = drive, drive -- as in 12
for name, c in pairs({
  ["create"] = { "in", { kind = "create", paths = { lock .. "in/f" } } },
  ["created folder, itself read-only"] = { "in", { kind = "create", paths = { lock .. "in" } } },
  ["move, its new folder"] = { "in", { kind = "move", items = { lock_item("out/f", "in/f") } } },
  ["move, its old folder"] = { "out", { kind = "move", items = { lock_item("out/f", "in/f") } } },
  ["move of two"] = { "in", { kind = "move", items = { lock_item("out/f", "in/f"), lock_item("out/g", "in/g") } } },
  ["move, a folder on the way back gone too"] = { "out", { kind = "move", items = { lock_item("out/sub/f", "in/f") } } },
  ["moved folder, itself read-only"] = { "in", { kind = "move", items = { lock_item("out/in", "in") } } },
  ["rename"] = { "in", { kind = "rename", items = { lock_item("in/e", "in/f") } } },
  ["bulk rename"] = { "in", { kind = "rename", items = { lock_item("in/d", "in/f"), lock_item("in/e", "in/g") } } },
  ["swap between two folders"] = { "in", { kind = "rename", items = { lock_item("out/s", "in/f"), lock_item("in/f", "out/s") } } },
  ["trash"] = { "in", { kind = "trash", paths = { lock .. "in/t" }, at = "2026-12-08T10:00:00" } },
}) do
  os.execute("mkdir -p " .. lock .. "in " .. lock .. "out")
  writef(lock .. "in/f", "F")
  writef(lock .. "in/g", "G")
  writef(lock .. "out/s", "S")
  writef(lock .. "new", "R")
  trashed("lock-t", lock .. "in/t", "2026-12-08T10:00:00", "T")
  fresh_state({ { kind = "rename", items = { lock_item("old", "new") } }, c[2] })
  local says = "Can't write to folder: " .. lock .. c[1] .. "/"
  local function tree() return io.popen("find " .. lock .. " " .. drive .. " " .. work .. "/xdg-data -type f | sort"):read("*a") end
  local before = tree()
  os.execute("chmod 555 " .. lock .. c[1])
  M:undo()
  check(says .. " (press again to drop it from history)", notes[1], "read-only, " .. name .. ": says which folder")
  check(before, tree(), "read-only, " .. name .. ": nothing moved")
  M:undo()
  check(says .. " (dropped from history)", notes[2], "read-only, " .. name .. ": a second u drops it")
  M:undo()
  check("R", readf(lock .. "old"), "read-only, " .. name .. ": the older entry is next")
  fresh_state({ c[2] })
  M:undo()
  os.execute("chmod 755 " .. lock .. c[1])
  M:undo()
  check("0 1", #H.load_state() .. " " .. #select(2, H.load_state()), "read-only, " .. name .. ": undone once it can be written to")
  os.execute("rm -rf " .. lock)
end
-- the same for U: a create whose folder turned read-only while it was undone
os.execute("mkdir -p " .. lock .. "in")
trashed("lock-t", lock .. "in/t", "2026-12-08T10:00:00", "T")
writef(lock .. "old", "R")
fresh_state({}, { { kind = "rename", items = { lock_item("old", "new") } }, { kind = "create", paths = { lock .. "in/t" } } })
os.execute("chmod 555 " .. lock .. "in")
for _ = 1, 3 do M:redo() end
os.execute("chmod 755 " .. lock .. "in")
check("Can't write to folder: " .. lock .. "in/ (dropped from history)", notes[2], "read-only, redo: a second U drops it")
check("R", readf(lock .. "new"), "read-only, redo: the older entry is next")
fake.stat, fake.findmnt = nil, nil

-- 34) links: yazi reports none of its own, so the plugin makes them. One u trashes the links of one key press, not what
-- they point to
local links = work .. "/links/"
local function sh(cmd) return (io.popen(cmd):read("*a")) end
local function yank(cut, ...)
  local list = {}
  for i, p in ipairs({ ... }) do list[i] = i % 2 == 0 and Url(p) or { url = Url(p) } end -- a File since yazi 26.8.15, a Url before
  cx.yanked = setmetatable(list, { __index = { is_cut = cut } })
end
-- name in src = the name its link gets: "taken" ones as yazi numbers them
local named = { ["f.txt"] = "f_2.txt", [".hid"] = ".hid", ["dir.d"] = "dir_1.d", ["a\nb'\"$x"] = "a\nb'\"$x", ["-rf"] = "-rf", ["caf\xe9.x"] = "caf\xe9.x" }
real_cwd = cx.active.current.cwd
for what, args in pairs({ full = { action = "link" }, relative = { action = "link", relative = true }, hard = { action = "hardlink" } }) do
  os.execute("mkdir -p " .. links .. "src/dir.d/sub " .. links .. "deep/real/dir.d && ln -s deep/real " .. links .. "here")
  writef(links .. "src/dir.d/sub/g", "G")
  local sources = {}
  for name in pairs(named) do
    sources[#sources + 1] = links .. "src/" .. name
    if name ~= "dir.d" then writef(links .. "src/" .. name, "F") end
  end
  writef(links .. "here/f.txt", "MINE")
  writef(links .. "here/f_1.txt", "MINE")
  local before = sh("cd " .. links .. " && find . -type f -printf '%p %i\\n' | sort")
  cx.active.current.cwd = Url(links .. "here") -- reached through a link: a relative path must count from the real folder
  yank(false, table.unpack(sources))
  fresh_state({})
  M:entry({ args = args })
  for name, new in pairs(named) do
    local from, to = links .. "src/" .. name, links .. "here/" .. new
    local file = name == "dir.d" and "/sub/g" or ""
    check(sh("stat -Lc %i -- " .. sq(from .. file)), sh("stat -Lc %i -- " .. sq(to .. file)), what .. " link: the file itself, " .. name)
    local text = what == "full" and from or what == "relative" and "../../src/" .. name or ""
    check(text, sh("readlink -n -- " .. sq(to)), what .. " link: its path, " .. name)
  end
  check("Created 6 items", table.concat(notes, "|"), what .. " link: says so")
  check("reveal " .. links .. "here/" .. named[sources[1]:match("[^/]+$")] .. " raw", shown(), what .. " link: the cursor goes to the first")
  check(1, #H.load_state(), what .. " link: one entry")
  local all = sh("cd " .. links .. " && find . -printf '%p %y %l\\n' | sort")
  M:undo()
  check(before, sh("cd " .. links .. " && find . -type f -printf '%p %i\\n' | sort"), what .. " link: u leaves every other file")
  check("", sh("cd " .. links .. "src/../deep && find . -type l"), what .. " link: u takes all links")
  M:redo()
  check(all, sh("cd " .. links .. " && find . -printf '%p %y %l\\n' | sort"), what .. " link: U brings them back")
  os.execute("rm -rf " .. links)
end
os.execute("mkdir -p " .. links .. "src/dir/sub " .. links .. "here")
writef(links .. "src/dir/f", "F")
writef(links .. "src/g", "G")
cx.active.current.cwd = Url(links .. "here")
-- a folder that can't be linked whole leaves nothing half made; what was linked before it is still one u away
yank(false, links .. "src/g", links .. "src/dir")
fresh_state({})
writef(work .. "/full", "")
M:entry({ args = { action = "hardlink" } })
os.remove(work .. "/full")
check("g\n", sh("ls " .. links .. "here"), "hard link fails halfway: the part made is removed")
check("F", readf(links .. "src/dir/f"), "hard link fails halfway: the original stays")
check(true, (notes[2] or ""):find("No space left", 1, true) ~= nil, "hard link fails halfway: says why")
M:undo()
check("", sh("ls " .. links .. "here"), "hard link fails halfway: the one made before is undone")
-- the cursor stays in search results, which `reveal` would leave, and in a folder opened while the links were made
yank(false, links .. "src/g")
cx.active.current.cwd = search_url(links .. "here")
fresh_state({})
M:entry({ args = { action = "link" } })
check("g 0", sh("ls " .. links .. "here"):gsub("\n", " ") .. #emitted, "link from search results: made, and they stay")
M:undo()
cx.active.current.cwd = Url(links .. "here")
fs.cha = function(url)
  cx.active.current.cwd = Url(links .. "src")
  return real_cha(url)
end
fresh_state({})
M:entry({ args = { action = "link" } })
fs.cha = real_cha
check("g 0", sh("ls " .. links .. "here"):gsub("\n", " ") .. #emitted, "link, another folder opened meanwhile: made, and that one stays")
M:undo()
cx.active.current.cwd = Url(links .. "here")
-- as in yazi, a cut leaves nothing to link to
yank(true, links .. "src/g")
fresh_state({})
M:entry({ args = { action = "link" } })
check("0 ", #H.load_state() .. " " .. sh("ls " .. links .. "here"), "link after a cut: nothing made or recorded")
check("No copied local files to link to", notes[1], "link after a cut: says so")
yank(false, links .. "src/g")
cx.active.current.cwd = remote_url(links .. "here")
M:entry({ args = { action = "link" } })
check("", sh("ls " .. links .. "here"), "link in a remote folder: no local link made")

-- 35) `A`: yazi reports none of the files it makes, so the plugin asks for the names itself, as yazi does: an editor, then
-- the list and a question. `script` gives those a terminal of their own
local many = work .. "/asked/"
local hidden, answer, screen = false, "y", nil
_G.ui = { hide = function() hidden = true return { drop = function() hidden = false end } end }
local real_command = Command
_G.Command = function(prog)
  local c = real_command(prog)
  local real_output = c.output
  function c:output()
    if not tostring(self._args[2]):find("/dev/tty", 1, true) then return real_output(self) end
    check(true, hidden, "bulk create: yazi is hidden for the editor")
    writef(work .. "/ask", self._args[2])
    local run = ("TMPDIR=%s sh %s/ask %s >%s/out 2>%s/err; echo $? >%s/code"):format(many, work, self._args[4], work, work, work)
    os.execute(("printf '%s\\n' | EDITOR=%s/bin/ed script -qec '%s' /dev/null >%s/screen"):format(answer, work, run, work))
    screen = readf(work .. "/screen"):gsub("\r", "")
    local code = tonumber(readf(work .. "/code"))
    return { status = { success = code == 0, code = code }, stdout = readf(work .. "/out"), stderr = readf(work .. "/err") }
  end
  return c
end
local function bulk_create(text, editor)
  writef(work .. "/ask.names", text)
  writef(work .. "/bin/ed", editor or "#!/bin/sh\ncat " .. work .. "/ask.names >\"$1\"\n")
  os.execute("chmod +x " .. work .. "/bin/ed; mkdir -p " .. many)
  writef(many .. "taken", "MINE")
  cx.active.current.cwd = Url(work .. "/asked")
  fresh_state({})
  M:entry({ args = { action = "bulk_create" } })
end
local function tree() return sh("cd " .. many .. " && find . -mindepth 1 -printf '%P %y|' | tr '|' '\\n' | LC_ALL=C sort | tr '\\n' '|'") end
local names = "one.txt\nnew/a\n\nnew/sub/\ntaken\nnew/sub/b\n/\nsp ace "
bulk_create(names)
local made_all = "new d|new/a f|new/sub d|new/sub/b f|one.txt f|sp ace  f|taken f|"
check(made_all, tree(), "bulk create: every name made, no temp file left")
check("MINE", readf(many .. "taken"), "bulk create: a file already there stays")
check("Created 5 items|Already exists: taken", table.concat(notes, "|"), "bulk create: says what it did")
check(true, screen:find(names .. "\nContinue to create? (y/N): ", 1, true) ~= nil, "bulk create: shows the list and asks")
check(false, hidden, "bulk create: yazi is back")
M:undo()
check("Undid create (trashed 3 items)", notes[3], "bulk create: one u for all, each new folder as one item")
check("taken f|", tree(), "bulk create: u trashes what it made")
M:redo()
check(made_all, tree(), "bulk create: U brings it back")
os.execute("rm -rf " .. many)
answer = "n"
bulk_create("one.txt")
check("taken f| 0 ", tree() .. " " .. #H.load_state() .. " " .. table.concat(notes, "|"), "bulk create: n makes nothing")
answer = "y"
bulk_create("")
check("taken f| 0 ", tree() .. " " .. #H.load_state() .. " " .. table.concat(notes, "|"), "bulk create: nor does an empty list")
check(nil, screen:find("Continue", 1, true), "bulk create: an empty list asks nothing")
bulk_create("one.txt", "#!/bin/sh\necho one.txt >\"$1\"; exit 1\n")
check("taken f|", tree(), "bulk create: nor does an editor that fails")
check("Nothing created: the editor failed", notes[1], "bulk create: a failed editor is reported")
_G.Command, cx.active.current.cwd = real_command, real_cwd

os.execute("rm -rf " .. work)
if fails == 0 then print("ok: yazi action-history") else os.exit(1) end
