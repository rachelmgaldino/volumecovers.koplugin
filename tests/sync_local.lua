--[[
Headless test of the sync's local part (scan, database, keep/delete, index)
against real rakuyomi data: a downloads folder of chapter CBZs and a copy of
rakuyomi's database.db. No network (the network check is stubbed offline).

    cd /usr/lib/koreader
    ./luajit <plugin>/tests/sync_local.lua /usr/lib/koreader <scratch> <plugin> <downloads> <database.db>

<scratch> must be empty and must already hold a copy of the database files
(database.db plus -wal/-shm), passed as the last argument, so the original
is never opened. The test writes its own <scratch>/rakuyomi/settings.json
whose storage_path points at <downloads>, the way rakuyomi's "Chapter
storage path" setting does; rakuyomi's real settings.json is never read.
]]

local tmp, plugin, downloads, db = arg[2], arg[3], arg[4], arg[5]
assert(tmp and plugin and downloads and db, "see the usage at the top")

require("setupkoenv")
package.path = plugin .. "/?.lua;" .. package.path
package.cpath = "./?.so;" .. package.cpath

local scheduled = {}
package.loaded["ui/uimanager"] = {
    scheduleIn = function(_, _, fn) scheduled[#scheduled + 1] = fn end,
    unschedule = function() end,
}
package.loaded["device"] = { model = "headless-test" }
package.loaded["datastorage"] = {
    getDataDir = function() return tmp end,
    getSettingsDir = function() return tmp end,
}
package.loaded["ui/network/manager"] = { isConnected = function() return false end }
local lfs = require("libs/libkoreader-lfs")

local Store = require("lib/vc_store")
lfs.mkdir(tmp .. "/rakuyomi")
local sf = assert(io.open(tmp .. "/rakuyomi/settings.json", "wb"))
sf:write(require("rapidjson").encode({ storage_path = downloads }))
sf:close()
Store.rakuyomi_db = db
local Sync = require("lib/vc_sync")

local fails = 0
local function check(cond, what)
    print((cond and "ok   " or "FAIL ") .. what)
    if not cond then fails = fails + 1 end
end
local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end

-- 1. First run, nothing known yet: series appear, nothing indexed, offline.
local chapters = Sync.scan()
check(#chapters > 0, "scan found " .. #chapters .. " rakuyomi chapters")
Sync.run()
local series = Store.series()
local mt_key
for key, s in pairs(series) do
    if s.title == "Marriage Toxin" then mt_key = key end
end
check(mt_key ~= nil, "Marriage Toxin series created from the database (" .. count(series) .. " series)")
check(series[mt_key] and series[mt_key].cover_url ~= nil, "series cover link read from the database")
check(count(Store.index()) == 0, "nothing indexed before any cover exists")

-- 2. Pretend a fetch happened: give Marriage Toxin the real Wikipedia map
-- (saved fixture) and a cover list, create the covers its chapters need, plus
-- two strays (vol 3, vol 19) that no downloaded chapter uses.
local rapidjson = require("rapidjson")
local Wikitext = require("lib/vc_wikitext")
local Wikipedia = require("lib/vc_wikipedia")
local Volmap = require("lib/vc_volmap")
local fh = assert(io.open(plugin .. "/tests/fixtures/wiki_marriagetoxin.json", "rb"))
local _, text = Wikipedia.pageContent(rapidjson.decode(fh:read("*a")))
fh:close()
local s = series[mt_key]
local covers = {}
for v = 1, 19 do covers[v] = "file" .. v .. ".jpg" end
s.wiki = { page = "Marriagetoxin", map = Volmap.fromVolumes(Wikitext.parseVolumes(text)), max_volume = 19 }
s.wiki_checked, s.md_checked, s.attempt_at = os.time(), os.time(), os.time()
s.md = { id = "f4397b12-137c-426f-92ff-618ddfbad51a", title = "MARRIAGETOXIN", covers = covers }
Store.save(series)
local dir = Store.seriesDir(mt_key)
Store.makeDir(dir)
-- Where volume v's cover is saved (the name carries MangaDex's file name).
local function cov(v) return dir .. "/" .. Sync.coverName(v, covers[v]) end
for _, v in ipairs({ 3, 15, 16, 17, 18, 19 }) do
    local h = io.open(cov(v), "wb") h:write("x") h:close()
end

Sync.run()
local index = Store.index()
-- Expected volume, from Wikipedia's ranges (15: 129-137, 16: 138-146,
-- 17: 147-155, 18: 156-162), written out here rather than computed.
local function expectedVolume(n)
    if n >= 129 and n <= 137 then return 15 end
    if n >= 138 and n <= 146 then return 16 end
    if n >= 147 and n <= 155 then return 17 end
    if n >= 156 and n <= 162 then return 18 end
end
local numbers = Sync.lookup({ [mt_key] = { source_id = s.source_id, manga_id = s.manga_id } })[mt_key].numbers
local mt_files, right, per_volume = 0, 0, {}
for _, c in ipairs(chapters) do
    if c.key == mt_key then
        mt_files = mt_files + 1
        local want = expectedVolume(numbers[c.chapter_id])
        if want and index[c.name] == cov(want) then
            right = right + 1
            per_volume[want] = (per_volume[want] or 0) + 1
        else
            print("     ch " .. tostring(numbers[c.chapter_id]) .. " -> " .. tostring(index[c.name]))
        end
    end
end
check(mt_files > 0 and right == mt_files, string.format(
    "%d of %d Marriage Toxin chapters point at the right volume (15: %d, 16: %d, 17: %d, 18: %d)",
    right, mt_files, per_volume[15] or 0, per_volume[16] or 0, per_volume[17] or 0, per_volume[18] or 0))
check(not Store.exists(cov(3)) and not Store.exists(cov(19)),
    "covers no chapter uses (vol 3, vol 19) deleted")
check(Store.exists(cov(15)) and Store.exists(cov(18)), "needed covers kept")

-- After deleting chapters 147-156 (as Cleaner would), vol 17 and 18 go too.
local kept = {}
for _, c in ipairs(chapters) do
    local n = c.key == mt_key and numbers[c.chapter_id]
    if not (n and n >= 147) then kept[#kept + 1] = c end
end
local real_scan = Sync.scan
Sync.scan = function() return kept, true end
Sync.run()
Sync.scan = real_scan
check(not Store.exists(cov(17)) and not Store.exists(cov(18)),
    "deleting chapters 147-156 removes the vol 17 and 18 covers")
check(Store.exists(cov(15)) and Store.exists(cov(16)), "vol 15 and 16 still kept")
Sync.run()

-- 3. The sleep screen's lookup for one chapter file (a chapter of vol 15):
-- from the index only; a chapter not indexed yet keeps its first page.
local one
for _, c in ipairs(chapters) do
    local n = c.key == mt_key and numbers[c.chapter_id]
    if n and n >= 129 and n <= 137 then one = c break end
end
local want = cov(15)
check(Sync.coverFor(one.path) == want, "coverFor(chapter " .. numbers[one.chapter_id] .. ") -> volume 15 cover from the index")
local saved_index = Store.index()
Store.save(nil, {})
check(Sync.coverFor(one.path) == nil, "not in the index yet: first page")
Store.save(nil, saved_index)
check(Sync.coverFor(plugin .. "/tests/fixtures/mdcovers_marriage_toxin.json") == nil, "not a CBZ -> first page")

-- 4. The cover swap: a stand-in for rakuyomi's CbzDocument whose own cover is
-- "first page". Called from code whose source looks like the sleep screen
-- plugin it returns the saved cover; called from a thumbnail module it
-- doesn't. Volume 15's cover file is replaced by a real 40x60 image made here.
local Blitbuffer = require("ffi/blitbuffer")
local img = Blitbuffer.new(40, 60, Blitbuffer.TYPE_BB8)
img:fill(Blitbuffer.COLOR_GRAY)
img:writePNG(want)
img:free()
local first_page = { tag = "first page" }
local FakeCbz = { getCoverPageImage = function() return first_page end }
package.loaded["extensions/CbzDocument"] = FakeCbz
local Hooks = require("lib/vc_hooks")
Hooks.install()
local function callFrom(source)
    -- Same shape as the sleep screen plugin's own calls. Not "return
    -- doc:getCoverPageImage()": a tail call drops the caller from the stack.
    local chunk = assert(load("local doc = ... local ok, img = pcall(doc.getCoverPageImage, doc) return img", "@" .. source))
    return chunk(setmetatable({ file = one.path }, { __index = FakeCbz }))
end
local bb = callFrom("plugins/customisablesleepscreen.koplugin/css_infobox_background.lua")
check(type(bb) == "cdata" and bb:getWidth() == 40 and bb:getHeight() == 60, "sleep screen plugin gets the 40x60 saved cover")
check(callFrom("frontend/ui/screensaver.lua") ~= first_page, "core screensaver gets the saved cover")
check(callFrom("plugins/coverbrowser.koplugin/bookinfomanager.lua") == first_page, "thumbnails keep the first page")
Store.setEnabled(false)
check(callFrom("plugins/customisablesleepscreen.koplugin/css_lockscreen.lua") == first_page, "turned off: first page")
Store.setEnabled(true)
local other = { file = plugin .. "/tests/fixtures/chapter.cbz" }
local other_doc = setmetatable(other, { __index = FakeCbz })
local chunk = assert(load("local doc = ... local ok, img = pcall(doc.getCoverPageImage, doc) return img",
    "@plugins/customisablesleepscreen.koplugin/x.lua"))
-- tests/fixtures/chapter.cbz is a Marriage Toxin chapter not in <downloads>,
-- so the sync never indexed it.
check(chunk(other_doc) == first_page, "chapter the sync hasn't seen: first page")
check(#Hooks.missing == 3, "missing rakuyomi parts logged, not fatal: " .. table.concat(Hooks.missing, ", "))

print(fails .. " failed")
os.exit(fails == 0 and 0 or 1)
