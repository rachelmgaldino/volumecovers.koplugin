--[[
Sync: makes the saved covers match the downloaded chapters.

Every trigger (a download, a deletion, opening a chapter, KOReader start,
"Refresh now") calls Sync.request(), which runs the same steps a few
seconds later:
  1. List rakuyomi's downloaded chapters (each CBZ's zip comment says which
     manga and chapter it is).
  2. Look up their chapter numbers, series titles and series cover links in
     rakuyomi's database (read-only).
  3. Work out the cover each chapter shows (vc_volmap.choose), keep those
     files, delete every other saved cover, and save an index
     (chapter file -> cover) for the sleep screen.
  4. If some series needs the network (never matched, a missing cover, or a
     map older than a week for a chapter past it) and the Kindle is already
     online, fetch in a background process, then repeat steps 1-3.

Deleting covers is the one step that can't be undone, so the sync stops
before it when its picture of the chapters may be wrong: the database
couldn't be read (rakuyomi's server can hold it locked while it writes), or
the chapters folder is missing or unreadable (storage not mounted, a wrong
path). An existing folder with no chapters is a real "no chapters".

Network pacing:
  - A series waits Sync.RETRY_AFTER (an hour) after each attempt, unless
    "Refresh now". The attempt time is saved before the background process
    starts, so a fetch that is killed or dies still counts.
  - A request that failed (no answer, not JSON) is not saved as "no match";
    the series simply tries again after the hour.
  - A fetch still running after Sync.CHILD_TIMEOUT is killed and collected
    (a network lookup can hang past the socket timeouts). The fetch saves
    its result after each series, so a kill keeps the series already done.
  - A volume whose cover MangaDex doesn't have yet (its chapters show an
    earlier cover) has MangaDex's cover list asked again at most weekly.
  - A time saved in the future (the clock was wrong, then corrected) counts
    as long past, so it can't block a series.

While a fetch runs, the menu's Fix and Delete actions wait (vc_menu), and
the sync skips, so the fetch's result can be copied straight in.
]]

local UIManager = require("ui/uimanager")
local logger = require("logger")
local lfs = require("libs/libkoreader-lfs")
local rapidjson = require("rapidjson")

local Store = require("lib/vc_store")
local Volmap = require("lib/vc_volmap")
local Zip = require("lib/vc_zip")
local Mangadex = require("lib/vc_mangadex")
local Wikipedia = require("lib/vc_wikipedia")
local Num = require("lib/vc_num")
local bit = require("bit")

local Sync = {}

Sync.DELAY = 3                 -- seconds between a trigger and the sync
Sync.WEEK = 7 * 24 * 3600      -- how stale a map may get before a re-check
Sync.RETRY_AFTER = 3600        -- wait after a network attempt
Sync.CHILD_TIMEOUT = 10 * 60   -- background fetch is killed after this (seconds)
Sync.POLL = 2                  -- seconds between checks on the background fetch
Sync.DB_BUSY_MS = 1000         -- how long a database read waits for rakuyomi's lock

local ids_cache = {}   -- CBZ path -> { size, ids } so zip comments are read once
local forced = {}      -- series keys "Refresh now" asked for
local child            -- the background fetch: { pid, started, result, killed }

-- Seconds since time `t`; a time in the future counts as long ago, and no
-- time at all as never.
function Sync.age(now, t)
    if type(t) ~= "number" or t > now then return math.huge end
    return now - t
end

-- Covers --------------------------------------------------------------------

-- When Wikipedia lists a series' volumes but not their chapters, MangaDex's
-- chapter map is used instead, capped at Wikipedia's latest volume.
function Sync.mapFor(s)
    if s.wiki and s.wiki.map then return s.wiki.map end
    if s.wiki and s.wiki.max_volume and s.md and s.md.agg_map then
        return s.md.agg_map
    end
    return nil
end

local function availableVolumes(s)
    local set = {}
    for vol in pairs((s.md and s.md.covers) or {}) do
        local n = Num.finite(vol)
        if n then set[n] = true end
    end
    return set
end

-- The file name of volume `vol`'s cover. It carries MangaDex's file name,
-- so when MangaDex's pick changes (an English edition added later) the new
-- cover gets a new path: it is downloaded, and the old one is deleted as
-- unneeded.
function Sync.coverName(vol, file)
    local stem = (tostring(file):gsub("%.[^.]*$", ""):gsub("[^%w%-]", "_"))
    if #stem > 40 then stem = stem:sub(1, 40) end
    return "vol_" .. tostring(vol) .. "_" .. stem .. "." .. Store.ext(file)
end

-- The file name of the series cover from `url`: a short hash of the link,
-- so a changed rakuyomi cover link gets a new file, like coverName.
function Sync.seriesName(url)
    local h = 2166136261
    for i = 1, #url do
        h = bit.tobit(bit.bxor(h, url:byte(i)) * 16777619)
    end
    return "series_" .. bit.tohex(h) .. "." .. Store.ext(url)
end

-- The cover chapter number `ch` (nil if unnumbered) should show:
-- path, url (nil when it keeps its first page). The file may not be
-- downloaded yet.
function Sync.target(key, s, ch)
    local has_series = type(s.cover_url) == "string" and s.cover_url:match("^https?://") ~= nil
    local choice = Volmap.choose(Sync.mapFor(s), ch, availableVolumes(s), has_series)
    if not choice then return nil end
    local dir = Store.seriesDir(key)
    if choice.kind == "volume" then
        local file = s.md.covers[choice.vol]
        return dir .. "/" .. Sync.coverName(choice.vol, file), Mangadex.coverUrl(s.md.id, file)
    end
    return dir .. "/" .. Sync.seriesName(s.cover_url), s.cover_url
end

-- Whether chapter `ch` should show a volume whose cover MangaDex hasn't
-- listed (so it shows an earlier one, the series cover or its first page).
function Sync.coverMissing(s, ch)
    local target = Volmap.targetVolume(Sync.mapFor(s), ch)
    return target ~= nil and not availableVolumes(s)[target]
end

-- Chapters ------------------------------------------------------------------

local function idsFor(path)
    local size = lfs.attributes(path, "size")
    local cached = ids_cache[path]
    if cached and cached.size == size then return cached.ids end
    local ids = Zip.readRakuyomiIds(path, rapidjson.decode)
    ids_cache[path] = { size = size, ids = ids }
    return ids
end

-- { { path, name, key, source_id, manga_id, chapter_id }, ... }, plus
-- whether rakuyomi's chapters folder could be read (false: missing or
-- unreadable, so the list says nothing about what was deleted).
function Sync.scan()
    local chapters, seen = {}, {}
    local function add(path)
        if seen[path] then return end
        seen[path] = true
        local ids = idsFor(path)
        if ids then
            chapters[#chapters + 1] = {
                path = path, name = path:match("([^/]+)$"),
                key = Store.key(ids.source_id, ids.manga_id),
                source_id = ids.source_id, manga_id = ids.manga_id, chapter_id = ids.chapter_id,
            }
        end
    end
    local downloads = Store.downloadsDir()
    local readable = lfs.attributes(downloads, "mode") == "directory" and pcall(function()
        for name in lfs.dir(downloads) do
            if name:lower():match("%.cbz$") then add(downloads .. "/" .. name) end
        end
    end)
    for path in pairs(ids_cache) do
        if not seen[path] then ids_cache[path] = nil end
    end
    return chapters, readable
end

-- Titles, series cover links and chapter numbers for the given series,
-- from rakuyomi's database (opened read-only):
--   { [key] = { title, cover_url, numbers = { [chapter_id] = n } } }
-- or nil, error text when the database can't be read; then nothing about
-- the chapters is known, which is not the same as "no numbers".
-- `busy_ms`: how long to wait for rakuyomi's lock (default Sync.DB_BUSY_MS).
function Sync.lookup(series_ids, busy_ms)
    local info = {}
    local SQ3 = require("lua-ljsqlite3/init")
    local ok, conn = pcall(SQ3.open, Store.rakuyomi_db, "ro")
    if not ok or not conn then
        logger.warn("volumecovers: can't open rakuyomi's database:", conn)
        return nil, tostring(conn)
    end
    local done, err = pcall(function()
        -- Rakuyomi's server writes to the database while it runs; wait a
        -- moment for its lock instead of failing at once.
        conn:set_busy_timeout(busy_ms or Sync.DB_BUSY_MS)
        local manga = conn:prepare("SELECT title, cover_url FROM manga_informations WHERE source_id = ? AND manga_id = ?")
        local chapters = conn:prepare("SELECT chapter_id, chapter_number FROM chapter_informations WHERE source_id = ? AND manga_id = ?")
        for key, m in pairs(series_ids) do
            local entry = { numbers = {} }
            manga:reset()
            manga:bind(m.source_id, m.manga_id)
            local row = manga:step()
            if row then
                entry.title = row[1] and tostring(row[1])
                entry.cover_url = row[2] and tostring(row[2])
            end
            chapters:reset()
            chapters:bind(m.source_id, m.manga_id)
            for r in chapters:rows() do
                if r[1] then entry.numbers[tostring(r[1])] = Num.finite(r[2]) end
            end
            info[key] = entry
        end
        manga:close()
        chapters:close()
    end)
    pcall(conn.close, conn)
    if not done then
        logger.warn("volumecovers: database lookup failed:", err)
        return nil, tostring(err)
    end
    return info
end

-- The saved cover for a chapter file, from the sync's index, or nil
-- (first page). A chapter the sync hasn't seen yet (the few seconds after a
-- download or an open) keeps its first page.
function Sync.coverFor(file)
    local name = file:match("([^/]+)$")
    local indexed = name and Store.index()[name]
    if indexed and Store.exists(indexed) then return indexed end
    return nil
end

-- Network decision ----------------------------------------------------------

-- A title as read from rakuyomi's database: trimmed, and nil when empty.
function Sync.cleanTitle(t)
    if type(t) ~= "string" then return nil end
    t = t:gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" then return nil end
    return t
end

-- Whether the series has a title to look up on Wikipedia and MangaDex.
function Sync.titled(s) return Sync.cleanTitle(s.title) ~= nil end

-- What a series needs from the network: { wiki, md, files, force } or nil.
-- `missing_file`: a cover it shows is missing.
-- `cover_missing`: a chapter's volume has no cover on MangaDex yet.
-- A series without a title (none in rakuyomi's database) can't be looked
-- up: only its series cover is downloaded.
local function needs(s, numbers, missing_file, cover_missing, now, force)
    if force then return { wiki = true, md = true, files = true, force = true } end
    if Sync.age(now, s.attempt_at) < Sync.RETRY_AFTER then return nil end
    local titled = Sync.titled(s)
    local want = { wiki = titled and not s.wiki_checked, md = titled and not s.md_checked, files = missing_file }
    if titled and cover_missing and s.md_checked and Sync.age(now, s.md_checked) > Sync.WEEK then
        want.md = true
    end
    local map = Sync.mapFor(s)
    if titled and s.wiki_checked and Sync.age(now, s.wiki_checked) > Sync.WEEK then
        for _, n in ipairs(numbers) do
            -- `false` marks an unnumbered chapter; it always shows the series cover.
            if n and (not map or (map.last_chapter and n > map.last_chapter)) then
                want.wiki, want.md = true, true
                break
            end
        end
    end
    if want.wiki or want.md or want.files then return want end
    return nil
end

-- Background fetch ----------------------------------------------------------

-- Runs in the background process: matches, maps, cover lists, downloads.
-- Writes { [key] = series state } to result_path after each series (to a
-- temporary file, then renamed over it), so if the process is killed the
-- parent still gets the series already done.
function Sync.fetch(work, result_path)
    local Net = require("lib/vc_net")
    local dump = require("dump")
    local get = Net.getJson
    local results = {}
    local function save()
        local tmp = result_path .. ".tmp"
        local f = io.open(tmp, "wb")
        if not f then return end
        f:write("return " .. dump(results))
        f:close()
        os.rename(tmp, result_path)
    end
    for _, w in ipairs(work) do
        local s = w.state
        local now = os.time()
        s.attempt_at = now
        results[w.key] = s
        local ok, err = pcall(function()
            if w.need.wiki and Sync.titled(s) then
                local found, failed
                if s.wiki and s.wiki.manual and s.wiki.page then
                    found, failed = Wikipedia.volumeListFromPage(get, s.wiki.page)
                else
                    found, failed = Wikipedia.findVolumeList(get, s.title)
                end
                if found then
                    -- Volumes dated after today aren't out yet: their
                    -- chapters show the latest released cover.
                    local released = Volmap.releasedVolumes(found.volumes)
                    local max_volume
                    for _, v in ipairs(released) do
                        if not max_volume or v.num > max_volume then max_volume = v.num end
                    end
                    s.wiki = { page = found.page, manual = s.wiki and s.wiki.manual,
                               map = Volmap.fromVolumes(released), max_volume = max_volume }
                elseif not failed and s.wiki and s.wiki.manual then
                    -- The picked page answered with no volume list: drop the
                    -- previous page's map, which the pick kept until now.
                    s.wiki = { page = s.wiki.page, manual = true }
                end
                if failed then
                    logger.warn("volumecovers: Wikipedia didn't answer for", w.key, failed)
                else
                    s.wiki_checked = now
                end
            end
            if (w.need.md or w.need.files) and Sync.titled(s) then
                local failed
                if not (s.md and s.md.id) then
                    local json, e = Mangadex.search(get, s.title)
                    if json then
                        local id, title = Mangadex.pickManga(json, s.title)
                        if id then s.md = { id = id, title = title } end
                    else
                        failed = e or "search failed"
                    end
                end
                if s.md and s.md.id and (w.need.md or not s.md.covers) then
                    local covers, e = Mangadex.covers(get, s.md.id)
                    if covers then s.md.covers = covers else failed = failed or e or "cover list failed" end
                    if s.wiki and not s.wiki.map and s.wiki.max_volume then
                        local agg, e2 = Mangadex.aggregate(get, s.md.id)
                        if agg then
                            s.md.agg_map = Volmap.fromAggregate(agg, s.wiki.max_volume)
                        else
                            failed = failed or e2 or "aggregate failed"
                        end
                    end
                end
                if failed then
                    logger.warn("volumecovers: MangaDex didn't answer for", w.key, failed)
                else
                    s.md_checked = now
                end
            end
            local done = {}
            for _, n in ipairs(w.numbers) do
                local path, url = Sync.target(w.key, s, n ~= false and n or nil)
                if path and url and not done[path] and not Store.exists(path) then
                    done[path] = true
                    Store.makeDir(Store.seriesDir(w.key))
                    Net.download(url, path)
                end
            end
        end)
        if not ok then logger.warn("volumecovers: fetch failed for", w.key, err) end
        save()
    end
end

local function readResult(path)
    local fn = loadfile(path)
    os.remove(path)
    if not fn then return nil end
    local ok, results = pcall(fn)
    return ok and type(results) == "table" and results or nil
end

-- Copies a fetch's results into the saved series. Nothing else changes a
-- series while a fetch runs (the sync skips, the menu waits).
local function applyResult(results)
    local series = Store.series()
    for key, fetched in pairs(results) do
        if series[key] then series[key] = fetched end
    end
    Store.save(series)
end

local safePoll

local function pollChild()
    if not child then return end
    local ffiutil = require("ffi/util")
    if not ffiutil.isSubProcessDone(child.pid) then
        if not child.killed and os.time() - child.started > Sync.CHILD_TIMEOUT then
            logger.warn("volumecovers: background fetch took too long, stopping it")
            ffiutil.terminateSubProcess(child.pid)
            child.killed = true
        end
        -- A killed process still has to be collected (isSubProcessDone) so
        -- it doesn't stay a zombie; keep polling until it is.
        UIManager:scheduleIn(Sync.POLL, safePoll)
        return
    end
    local done = child
    child = nil
    local results = readResult(done.result)
    if results then applyResult(results) end
    -- Keep/delete with the new data; the series just fetched won't go back
    -- to the network for an hour.
    Sync.run()
end

-- UIManager doesn't catch errors in scheduled tasks: one would stop KOReader.
safePoll = function()
    local ok, err = pcall(pollChild)
    if not ok then
        logger.warn("volumecovers: background fetch check failed:", err)
        child = nil
    end
end

local function spawn(work)
    local ffiutil = require("ffi/util")
    Store.makeDir(Store.cache_dir)
    local result = Store.cache_dir .. "/.fetch_result.lua"
    os.remove(result)
    os.remove(result .. ".tmp")
    -- The attempt is saved before the fork: if the fetch is killed or dies
    -- before writing its result, these series still wait RETRY_AFTER.
    local now = os.time()
    for _, w in ipairs(work) do w.state.attempt_at = now end
    Store.save(Store.series())
    local pid = ffiutil.runInSubProcess(function() Sync.fetch(work, result) end)
    if not pid then
        logger.warn("volumecovers: could not start the background fetch")
        return
    end
    child = { pid = pid, started = os.time(), result = result }
    UIManager:scheduleIn(Sync.POLL, safePoll)
end

-- The sync ------------------------------------------------------------------

local function deleteUnneeded(needed)
    if lfs.attributes(Store.cache_dir, "mode") ~= "directory" then return end
    for dir in lfs.dir(Store.cache_dir) do
        local p = Store.cache_dir .. "/" .. dir
        if dir ~= "." and dir ~= ".." and lfs.attributes(p, "mode") == "directory" then
            local left = 0
            for f in lfs.dir(p) do
                if f ~= "." and f ~= ".." then
                    local fp = p .. "/" .. f
                    if needed[fp] then left = left + 1 else os.remove(fp) end
                end
            end
            if left == 0 then lfs.rmdir(p) end
        end
    end
end

function Sync.run()
    if not Store.isEnabled() then return end
    -- While a background fetch runs, skip: its results trigger a run anyway,
    -- and deleting now could remove a cover it's still writing.
    if child then return end
    local now = os.time()
    local chapters, readable = Sync.scan()
    if not readable then
        -- A missing or unreadable chapters folder (storage not mounted, a
        -- wrong path) isn't "no chapters": keep every cover.
        logger.warn("volumecovers: can't read rakuyomi's chapters folder", Store.downloadsDir(),
            "; keeping the covers")
        return
    end
    local ids = {}
    for _, c in ipairs(chapters) do ids[c.key] = { source_id = c.source_id, manga_id = c.manga_id } end
    local info, err = Sync.lookup(ids)
    if not info then
        -- Without chapter numbers every chapter would look unnumbered and
        -- every volume cover unneeded: change nothing until the next sync.
        logger.warn("volumecovers: sync skipped, rakuyomi's database can't be read:", err)
        return
    end
    local series = Store.series()
    local by_key = {}
    for _, c in ipairs(chapters) do
        by_key[c.key] = by_key[c.key] or {}
        table.insert(by_key[c.key], c)
    end
    local needed, index, work = {}, {}, {}
    for key, list in pairs(by_key) do
        local s = series[key] or {}
        s.source_id, s.manga_id = ids[key].source_id, ids[key].manga_id
        local db = info[key]
        if db then
            s.title = Sync.cleanTitle(db.title) or Sync.cleanTitle(s.title)
            s.cover_url = db.cover_url or s.cover_url
        end
        series[key] = s
        local numbers, missing, cover_missing = {}, false, false
        for _, c in ipairs(list) do
            local n = db and db.numbers[c.chapter_id]
            numbers[#numbers + 1] = n or false
            local path = Sync.target(key, s, n)
            if path then
                needed[path] = true
                if Store.exists(path) then index[c.name] = path else missing = true end
            end
            if n and Sync.coverMissing(s, n) then cover_missing = true end
        end
        local need = needs(s, numbers, missing, cover_missing, now, forced[key])
        if need then
            work[#work + 1] = { key = key, state = s, numbers = numbers, need = need }
        end
    end
    forced = {}
    deleteUnneeded(needed)
    Store.save(series, index)
    if #work > 0 then
        local NetworkMgr = require("ui/network/manager")
        if NetworkMgr:isConnected() then
            spawn(work)
        else
            logger.dbg("volumecovers: offline, fetching later")
        end
    end
end

-- Asks for a sync Sync.DELAY seconds after the first ask; asks made while
-- one is pending join it (a burst like Cleaner's deletions is one sync, and
-- a long burst can't keep pushing it back).
-- `key`: a series to fetch now even if it tried recently ("Refresh now").
local pending = false
local function runPending()
    pending = false
    local ok, err = pcall(Sync.run)
    if not ok then logger.warn("volumecovers: sync failed:", err) end
end

function Sync.request(key)
    if key then forced[key] = true end
    if pending then return end
    pending = true
    UIManager:scheduleIn(Sync.DELAY, runPending)
end

-- "Delete all covers": empties the cache and forgets maps and cover lists,
-- keeping the matches (Wikipedia page, MangaDex title) so nothing is re-matched.
function Sync.deleteAll()
    deleteUnneeded({})
    local series = Store.series()
    for _, s in pairs(series) do
        s.wiki_checked, s.md_checked, s.attempt_at = nil, nil, nil
        if s.md then s.md.covers, s.md.agg_map = nil, nil end
    end
    Store.save(series, {})
end

function Sync.isFetching() return child ~= nil end

return Sync
