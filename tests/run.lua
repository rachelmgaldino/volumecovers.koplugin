--[[
Unit tests for the pure modules. Run from the plugin folder with KOReader's
LuaJIT, so `rapidjson` is the same library the Kindle uses:

    cd volumecovers.koplugin
    /usr/lib/koreader/luajit tests/run.lua /usr/lib/koreader

The argument is the KOReader folder whose common/ holds rapidjson.so.
Fixtures in tests/fixtures/ are real Wikipedia and MangaDex responses saved
on 2026-12-16.
]]

local koreader = arg[1] or "/usr/lib/koreader"
package.path = "./?.lua;" .. package.path
package.cpath = koreader .. "/common/?.so;" .. koreader .. "/libs/?.so;" .. package.cpath
local rapidjson = require("rapidjson")

local Wikitext = require("lib/vc_wikitext")
local Volmap = require("lib/vc_volmap")
local Zip = require("lib/vc_zip")
local Mangadex = require("lib/vc_mangadex")
local Wikipedia = require("lib/vc_wikipedia")
local SleepCaller = require("lib/vc_sleepcaller")

local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL " .. name .. ": " .. tostring(err))
    end
end
local function eq(actual, expected, what)
    if actual ~= expected then
        error((what or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
    end
end

local function readFile(path)
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a")
    f:close()
    return s
end
local function fixture(name) return rapidjson.decode(readFile("tests/fixtures/" .. name)) end
local function wikitext(name)
    local _, text = Wikipedia.pageContent(fixture(name))
    return text
end
local function byNum(volumes)
    local t = {}
    for _, v in ipairs(volumes) do t[v.num] = v end
    return t
end
local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end

-- vc_wikitext ---------------------------------------------------------------

test("splitArgs keeps pipes inside nested templates and links", function()
    local args = Wikitext.splitArgs("Numbered list|start=4\n |{{nihongo|\"A\"|B|C}}\n |[[X|Y]]\n")
    eq(#args, 4, "arg count")
    eq(Wikitext.namedArg(args[2]), "start", "named key")
    eq(Wikitext.namedArg(args[3]), nil, "positional item")
end)

test("Marriagetoxin: 19 volumes with chapter ranges", function()
    local vols = Wikitext.parseVolumes(wikitext("wiki_marriagetoxin.json"))
    eq(#vols, 19, "volumes")
    local v = byNum(vols)
    eq(v[1].first, 1, "vol 1 first"); eq(v[1].last, 6, "vol 1 last")
    eq(v[17].first, 147, "vol 17 first"); eq(v[17].last, 155, "vol 17 last")
    eq(v[19].first, 163, "vol 19 first"); eq(v[19].last, 171, "vol 19 last")
end)

test("Frieren, Dandadan, Dorohedoro lists: every volume has chapters", function()
    for file, n in pairs({ ["wiki_list_of_frieren_chapters.json"] = 15,
                           ["wiki_list_of_dandadan_chapters.json"] = 26,
                           ["wiki_list_of_dorohedoro_chapters.json"] = 23 }) do
        local vols = Wikitext.parseVolumes(wikitext(file))
        eq(#vols, n, file .. " volumes")
        for _, v in ipairs(vols) do
            assert(v.first and v.last and v.last >= v.first, file .. " vol " .. v.num .. " has no range")
        end
    end
end)

test("Dandadan: volumes 27-29 commented out on the page are not volumes", function()
    -- The saved page parks volumes 27, 28 and 29 inside <!-- --> with "?"
    -- release dates; the released volumes end at 26, chapter 228.
    local map = Volmap.fromVolumes(Wikitext.parseVolumes(wikitext("wiki_list_of_dandadan_chapters.json")))
    eq(map.max_volume, 26, "max volume")
    eq(map.last_chapter, 228, "last chapter in a volume")
    local v, why = Volmap.volumeFor(map, 229)
    eq(v, nil, "ch 229 volume"); eq(why, "beyond", "ch 229 not in a released volume")
end)

test("comments: a commented item, a pipe in a comment, an unclosed comment", function()
    local text = table.concat({
        "{{Graphic novel list",
        " | VolumeNumber = 1",
        " | ChapterList = {{Numbered list|start=1",
        "  | Ch one <!-- note | with a pipe -->",
        "  | Ch two",
        "  <!-- | Ch three, not out yet -->",
        "  }}",
        "}}",
        "{{Graphic novel list",
        " | VolumeNumber = 2 <!-- | VolumeNumber = 9 -->",
        " | ChapterList = {{Numbered list|start=3|Ch three|Ch four}}",
        "}}",
        "<!--{{Graphic novel list | VolumeNumber = 3 | ChapterList = {{Numbered list|start=5|A}} }}",
    }, "\n")
    local vols = Wikitext.parseVolumes(text)
    eq(#vols, 2, "volumes")
    eq(vols[1].first, 1, "vol 1 first"); eq(vols[1].last, 2, "vol 1 last (commented item not counted)")
    eq(vols[2].num, 2, "vol 2 number"); eq(vols[2].first, 3, "vol 2 first"); eq(vols[2].last, 4, "vol 2 last")
    eq(Wikitext.stripComments("a<!--b-->c<!--d"), "ac", "strip")
end)

test("Fool Night lists 14 volumes without chapters", function()
    local vols = Wikitext.parseVolumes(wikitext("wiki_fool_night.json"))
    eq(#vols, 14, "volumes")
    for _, v in ipairs(vols) do eq(v.first, nil, "vol " .. v.num .. " first") end
end)

test("Frieren's main article points to its volume list", function()
    eq(Wikitext.volumeListLink(wikitext("wiki_frieren.json")), "List of Frieren chapters", "link")
    eq(#Wikitext.parseVolumes(wikitext("wiki_frieren.json")), 0, "main article volumes")
end)

test("release dates: a future volume isn't released, a past or unknown one is", function()
    local function vol(n, first, fields)
        return "{{Graphic novel list\n| VolumeNumber = " .. n .. "\n" .. fields
            .. "| ChapterList = {{Numbered list|start=" .. first .. "|A|B}}\n}}"
    end
    local text = table.concat({
        vol(1, 1, "| OriginalRelDate = March 4, 2020<ref>{{cite web|title=x|date=2099}}</ref>\n"),
        vol(2, 3, "| RelDate = ?<ref name=\"v2\" />\n| LicensedRelDate = January 1, 2099\n"),
        vol(3, 5, "| OriginalRelDate = {{Start date|2099|1|1}}\n"),
        vol(4, 7, "| LicensedRelDate = January 1, 2099\n"),
    }, "\n")
    local vols = Wikitext.parseVolumes(text)
    eq(#vols, 4, "all four listed")
    local map = Volmap.fromVolumes(vols, "2026-12-16")
    eq(map.max_volume, 2, "latest released volume (3 and 4 are dated 2099)")
    eq(map.last_chapter, 4, "last released chapter")
    local v, why = Volmap.volumeFor(map, 5)
    eq(v, nil, "ch 5 volume"); eq(why, "beyond", "ch 5 not in a released volume")
    eq(Volmap.choose(map, 6, { [1] = true, [2] = true, [3] = true }, true).vol, 2, "ch 6 -> latest released cover")
    eq(Volmap.fromVolumes(vols, "2099-06-01").max_volume, 4, "all out by mid-2099")
end)

test("release dates: an empty original date is unknown, not a reason to use the English one", function()
    local text = "{{Graphic novel list\n| VolumeNumber = 1\n| OriginalRelDate = \n| LicensedRelDate = January 1, 2099\n"
        .. "| ChapterList = {{Numbered list|start=1|A|B}}\n}}"
    local vols = Wikitext.parseVolumes(text)
    eq(vols[1].date, nil, "date unknown")
    eq(Volmap.fromVolumes(vols, "2026-12-16").max_volume, 1, "counts as released")
end)

test("release dates: the earliest date in a field wins, footnotes ignored", function()
    eq(Wikitext.parseDate("March 4, 2020{{sfn|Shueisha|2027-01-01}}"), "2020-03-04", "date before a footnote")
    eq(Wikitext.parseDate("4 June 2021, reissued December 10, 2027"), "2021-06-04", "first of two dates")
    eq(Wikitext.parseDate("{{Start date|2021|6|4}}"), "2021-06-04", "Start date still read")
end)

test("release dates: the forms Wikipedia uses", function()
    eq(Wikitext.parseDate("June 4, 2021<ref>x</ref>"), "2021-06-04", "Month D, YYYY")
    eq(Wikitext.parseDate("4 June 2021"), "2021-06-04", "D Month YYYY")
    eq(Wikitext.parseDate("2021-06-04"), "2021-06-04", "ISO")
    eq(Wikitext.parseDate("{{Start date|2021|6|4|df=y}}"), "2021-06-04", "Start date")
    eq(Wikitext.parseDate("?"), nil, "?")
    eq(Wikitext.parseDate("TBA"), nil, "TBA")
    eq(Wikitext.parseDate(""), nil, "empty")
end)

-- Round 4: one test per assertion, so each shows red on its own.
local function dateCase(name, input, want)
    test("release dates: " .. name, function() eq(Wikitext.parseDate(input), want, input) end)
end
dateCase("year only rounds to the year's end", "{{start date|2021}}", "2021-12-31")
dateCase("month only rounds to the month's end", "June 2021", "2021-06-30")
dateCase("February in a leap year", "February 2024", "2024-02-29")
dateCase("nowrap is read", "{{nowrap|June 20, 2027}}", "2027-06-20")
dateCase("date template is read", "{{date|2027-03-04}}", "2027-03-04")
dateCase("Start Date with a capital D", "{{Start Date|2027|6|20}}", "2027-06-20")
dateCase("Start date with df=y", "{{Start date|df=y|2027|6|20}}", "2027-06-20")
dateCase("efn footnote ignored", "June 4, 2021{{efn|Reissued June 20, 2027}}", "2021-06-04")
dateCase("a footnote before the date is skipped", "{{R|vol3}}June 4, 2021", "2021-06-04")
dateCase("sfn footnote ignored (round 3)", "March 4, 2020{{sfn|Shueisha|2027-01-01}}", "2020-03-04")
dateCase("first of two dates wins (round 3)", "4 June 2021, reissued December 10, 2027", "2021-06-04")

test("release dates: a volume due 'June 2027' isn't out on June 10", function()
    local text = "{{Graphic novel list\n| VolumeNumber = 1\n| OriginalRelDate = June 2027\n"
        .. "| ChapterList = {{Numbered list|start=1|A|B}}\n}}"
    eq(Volmap.fromVolumes(Wikitext.parseVolumes(text), "2027-06-10"), nil, "no released volume")
end)

test("release dates: a volume dated in {{nowrap}} after today isn't released (end to end)", function()
    local function vol(n, first, date)
        return "{{Graphic novel list\n| VolumeNumber = " .. n .. "\n| OriginalRelDate = " .. date
            .. "\n| ChapterList = {{Numbered list|start=" .. first .. "|A|B}}\n}}"
    end
    local text = vol(1, 1, "{{nowrap|March 4, 2020}}") .. "\n" .. vol(2, 3, "{{nowrap|June 20, 2027}}")
    eq(Volmap.fromVolumes(Wikitext.parseVolumes(text), "2026-12-16").max_volume, 1, "max volume")
end)

test("fixtures: every listed volume with chapters is released as of the save date", function()
    for file, n in pairs({ ["wiki_marriagetoxin.json"] = 19, ["wiki_list_of_frieren_chapters.json"] = 15,
                           ["wiki_list_of_dandadan_chapters.json"] = 26, ["wiki_list_of_dorohedoro_chapters.json"] = 23 }) do
        eq(Volmap.fromVolumes(Wikitext.parseVolumes(wikitext(file)), "2026-12-16").max_volume, n, file)
    end
end)

-- vc_volmap -----------------------------------------------------------------

local mt_map = Volmap.fromVolumes(Wikitext.parseVolumes(wikitext("wiki_marriagetoxin.json")))

test("chapter -> volume, including x.5 chapters and edges", function()
    eq(Volmap.volumeFor(mt_map, 1), 1, "ch 1")
    eq(Volmap.volumeFor(mt_map, 6), 1, "ch 6")
    eq(Volmap.volumeFor(mt_map, 7), 2, "ch 7")
    eq(Volmap.volumeFor(mt_map, 156.5), 18, "ch 156.5")
    eq(Volmap.volumeFor(mt_map, 171), 19, "ch 171")
    eq(Volmap.volumeFor(mt_map, 0), 1, "ch 0")
    local v, why = Volmap.volumeFor(mt_map, 172)
    eq(v, nil, "ch 172 volume"); eq(why, "beyond", "ch 172 reason")
    eq(mt_map.max_volume, 19, "max volume")
end)

test("choose: own volume, walk back, latest for unreleased, series, nothing", function()
    local all = {}
    for i = 1, 19 do all[i] = true end
    eq(Volmap.choose(mt_map, 100, all, true).vol, 11, "ch 100 -> vol 11 (92-100)")
    eq(Volmap.choose(mt_map, 101, all, true).vol, 12, "ch 101 -> vol 12 (101-110)")
    eq(Volmap.choose(mt_map, 172, all, true).vol, 19, "unreleased -> latest")
    eq(Volmap.choose(mt_map, 100, { [1] = true, [3] = true }, true).vol, 3, "walk back to 3")
    eq(Volmap.choose(mt_map, 1, { [3] = true }, true).kind, "series", "no earlier cover -> series")
    eq(Volmap.choose(mt_map, 1, { [3] = true }, false), nil, "nothing -> first page")
    eq(Volmap.choose(nil, 5, all, true).kind, "series", "no map -> series")
    eq(Volmap.choose(mt_map, nil, all, true).kind, "series", "unnumbered -> series")
end)

test("fromVolumes drops a start that goes backwards", function()
    -- vol 2 claims to start at chapter 0, before vol 1's start: a typo in the source.
    local map = Volmap.fromVolumes({ { num = 1, first = 1, last = 9 }, { num = 2, first = 0, last = 12 },
                                     { num = 3, first = 13, last = 20 } })
    eq(#map.starts, 2, "starts"); eq(map.starts[2].vol, 3, "second start")
end)

test("Wikipedia volumes without chapters give no map", function()
    eq(Volmap.fromVolumes(Wikitext.parseVolumes(wikitext("wiki_fool_night.json"))), nil, "map")
end)

test("fromAggregate reads the volume and chapter fields, not the keys", function()
    -- MangaDex's aggregate repeats each number in a field. When the keys run
    -- 0, 1, 2... the JSON can come as an array, so the Lua keys are 1-based
    -- positions, not chapter numbers.
    local agg = {
        { volume = "1", chapters = { { chapter = "0" }, { chapter = "1" }, { chapter = "2" } } },
        ["2"] = { volume = "2", chapters = { ["x"] = { chapter = "3" }, ["y"] = { chapter = "5.5" } } },
        ["3"] = { chapters = { ["6"] = {}, ["8"] = {} } },   -- no fields: keys
    }
    local map = Volmap.fromAggregate(agg, 3)
    eq(map.starts[1].vol, 1, "vol 1"); eq(map.starts[1].first, 0, "vol 1 starts at ch 0")
    eq(map.starts[2].first, 3, "vol 2 starts at ch 3")
    eq(Volmap.volumeFor(map, 2), 1, "ch 2 -> vol 1")
    eq(Volmap.volumeFor(map, 5.5), 2, "ch 5.5 -> vol 2")
    eq(Volmap.volumeFor(map, 7), 3, "ch 7 -> vol 3 (from keys)")
    eq(map.last_chapter, 8, "last chapter")
end)

test("fromAggregate caps at Wikipedia's latest volume", function()
    local agg = {
        ["1"] = { chapters = { ["1"] = {}, ["8"] = {} } },
        ["2"] = { chapters = { ["9"] = {}, ["17"] = {} } },
        ["14"] = { chapters = { ["117"] = {}, ["123"] = {} } },
        ["15"] = { chapters = { ["124"] = {}, ["125"] = {} } },
        ["none"] = { chapters = { ["70"] = {} } },
    }
    local map = Volmap.fromAggregate(agg, 14)
    eq(Volmap.volumeFor(map, 10), 2, "ch 10")
    local v, why = Volmap.volumeFor(map, 124)
    eq(v, nil, "ch 124 volume"); eq(why, "beyond", "ch 124 not in a released volume")
    eq(Volmap.choose(map, 124, { [14] = true, [15] = true }, true).vol, 14, "ch 124 -> latest released")
end)

test("infinite and NaN numbers from MangaDex are ignored", function()
    local files = Mangadex.coverFiles({ data = {
        { attributes = { volume = "inf", locale = "en", fileName = "a.jpg" } },
        { attributes = { volume = "Infinity", locale = "en", fileName = "b.jpg" } },
        { attributes = { volume = "nan", locale = "en", fileName = "c.jpg" } },
        { attributes = { volume = "-inf", locale = "en", fileName = "d.jpg" } },
        { attributes = { volume = "2", locale = "en", fileName = "e.jpg" } } } })
    eq(count(files), 1, "only volume 2"); eq(files[2], "e.jpg", "volume 2")
    local map = Volmap.fromAggregate({
        ["inf"] = { chapters = { ["1"] = {} } },
        { volume = "Infinity", chapters = { { chapter = "2" } } },
        ["3"] = { volume = "nan", chapters = { ["3"] = {} } },
        ["4"] = { volume = "4", chapters = { { chapter = "nan" }, { chapter = "-inf" }, { chapter = "inf" }, { chapter = "10" } } },
    })
    eq(#map.starts, 1, "only volume 4"); eq(map.starts[1].vol, 4, "volume 4")
    eq(map.starts[1].first, 10, "first chapter"); eq(map.last_chapter, 10, "last chapter")
end)

-- vc_mangadex ---------------------------------------------------------------

test("pickManga finds Marriage Toxin by normalized title", function()
    local id = Mangadex.pickManga(fixture("mdsearch_marriage_toxin.json"), "Marriage Toxin")
    eq(id, "f4397b12-137c-426f-92ff-618ddfbad51a", "id")
end)

test("pickManga with a non-Latin title falls back to relevance", function()
    local json = { data = {
        { id = "a", attributes = { title = { ja = "あ" } } },
        { id = "b", attributes = { title = { ja = "い" } } } } }
    eq(Mangadex.pickManga(json, "う"), "a", "first result")
end)

test("coverFiles prefers English, then Japanese, then any", function()
    local files = Mangadex.coverFiles(fixture("mdcovers_marriage_toxin.json"))
    eq(count(files), 19, "volumes with a cover")
    eq(files[1], "8bec221a-e945-4575-9f92-dae56607cec7.png", "vol 1 (ja over fr)")
    eq(files[19], "faf44133-c552-4512-94d1-5d267776798a.jpg", "vol 19")
    local mixed = Mangadex.coverFiles({ data = {
        { attributes = { volume = "2", locale = "fr", fileName = "fr.jpg" } },
        { attributes = { volume = "2", locale = "en", fileName = "en.jpg" } },
        { attributes = { volume = "2", locale = "ja", fileName = "ja.jpg" } },
        { attributes = { volume = nil, locale = "en", fileName = "x.jpg" } } } })
    eq(mixed[2], "en.jpg", "en wins"); eq(count(mixed), 1, "no-volume cover skipped")
end)

-- vc_wikipedia --------------------------------------------------------------

-- A fake network serving the fixtures by page title.
local pages = {
    ["Frieren"] = "wiki_frieren.json",
    ["List of Frieren chapters"] = "wiki_list_of_frieren_chapters.json",
    ["Marriagetoxin"] = "wiki_marriagetoxin.json",
    ["Fool Night"] = "wiki_fool_night.json",
}
local searches = {
    ["Frieren - Beyond Journey's End manga"] = "wikisearch_frieren.json",
}
local function urlDecode(s)
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end
local fetched
local function fakeGet(url)
    fetched[#fetched + 1] = url
    local q = url:match("srsearch=(.*)$")
    if q then
        local file = searches[urlDecode(q)]
        if file then return true, fixture(file) end
        if urlDecode(q) == "Marriage Toxin manga" then
            return true, { query = { search = { { title = "Marriagetoxin" } } } }
        end
        return true, { query = { search = {} } }
    end
    local title = urlDecode(url:match("titles=(.*)$"))
    local file = pages[title]
    if file then return true, fixture(file) end
    return true, { query = { pages = { { title = title, missing = true } } } }
end

test("Frieren: search finds the main article, which leads to the list", function()
    fetched = {}
    local found = Wikipedia.findVolumeList(fakeGet, "Frieren - Beyond Journey's End")
    eq(found.page, "List of Frieren chapters", "page")
    eq(#found.volumes, 15, "volumes")
    assert(#fetched <= Wikipedia.MAX_FETCHES + 1, "too many requests: " .. #fetched)
end)

test("Marriage Toxin: no list page, search finds the article", function()
    fetched = {}
    local found = Wikipedia.findVolumeList(fakeGet, "Marriage Toxin")
    eq(found.page, "Marriagetoxin", "page"); eq(#found.volumes, 19, "volumes")
end)

test("Fool Night: volumes without chapters come back as a partial match", function()
    fetched = {}
    local found = Wikipedia.volumeListFromPage(fakeGet, "Fool Night")
    eq(found.page, "Fool Night", "page"); eq(found.volumes[1].first, nil, "no chapters")
end)

test("unknown series: nil, no endless fetching", function()
    fetched = {}
    eq(Wikipedia.findVolumeList(fakeGet, "Nothing Like This"), nil, "result")
    assert(#fetched <= Wikipedia.MAX_FETCHES + 1, "too many requests")
end)

-- vc_zip --------------------------------------------------------------------

test("reads rakuyomi's ids from a chapter's zip comment", function()
    local ids = Zip.readRakuyomiIds("tests/fixtures/chapter.cbz", rapidjson.decode)
    eq(ids.source_id, "en.weebcentral", "source")
    eq(ids.chapter_id, "/chapters/01KJ82Z0ZSR0729KVTAS1Q30WX", "chapter")
    eq(Zip.readRakuyomiIds("tests/fixtures/mdsearch_marriage_toxin.json", rapidjson.decode), nil, "not a zip")
    eq(Zip.readRakuyomiIds("tests/fixtures/missing.cbz", rapidjson.decode), nil, "missing file")
end)

-- vc_sleepcaller ------------------------------------------------------------

local function fakeStack(sources)
    return function(level) local s = sources[level - 1] return s and { source = s } or nil end
end

test("sleep caller: sleep screen plugin and core screensaver yes, thumbnails no", function()
    eq(SleepCaller.isSleepCaller(fakeStack({ "@plugins/volumecovers.koplugin/main.lua",
        "@plugins/customisablesleepscreen.koplugin/css_infobox_background.lua" })), true, "css")
    eq(SleepCaller.isSleepCaller(fakeStack({ "@x.lua", "@frontend/ui/screensaver.lua" })), true, "core")
    eq(SleepCaller.isSleepCaller(fakeStack({ "@plugins/coverbrowser.koplugin/bookinfomanager.lua",
        "@frontend/ui/widget/screensaverwidget.lua" })), false, "thumbnails")
end)

test("sleep caller: the sleep screen plugin in a renamed folder still counts", function()
    -- A GitHub zip unpacks as "<repo>-main"; copied as is, the folder keeps that name.
    eq(SleepCaller.isSleepCaller(fakeStack({ "@x.lua",
        "@plugins/customisablesleepscreen.koplugin-main/css_lockscreen.lua" })), true, "-main folder")
    eq(SleepCaller.isSleepCaller(fakeStack({ "@/mnt/us/koreader/plugins/volumecovers.koplugin/lib/vc_hooks.lua",
        "@/mnt/us/koreader/plugins/volumecovers.koplugin/main.lua" })), false, "own files")
end)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
