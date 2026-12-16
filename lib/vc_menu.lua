--[[
The "Volume covers" menu, at the top level of Tools.

  Show volume covers on sleep screen   on/off
  Refresh now                          re-check every series (Wi-Fi must be on)
  Series                               one entry per series: what it matched,
                                       which covers are saved,
                                       fix the Wikipedia or MangaDex match
  Delete all covers (size)

Fixing a match and deleting covers wait while a background fetch runs, so
the fetch's result can't overwrite them (vc_sync).
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local util = require("util")
local T = require("ffi/util").template
local _ = require("gettext")

local Store = require("lib/vc_store")
local Sync = require("lib/vc_sync")

local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local Menu = {}

local function info(text)
    UIManager:show(InfoMessage:new({ text = text, timeout = 3 }))
end

-- Runs a menu action; an error is logged instead of stopping KOReader.
local function guarded(what, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then logger.warn("volumecovers: " .. what .. " failed:", err) end
    return ok
end

-- True (and says so) while a background fetch runs.
local function busy()
    if not Sync.isFetching() then return false end
    info(_("Updating covers, try again in a minute."))
    return true
end

local function online()
    if NetworkMgr:isConnected() then return true end
    info(_("Wi-Fi is off. Turn it on and try again."))
    return false
end

-- Asks for a search term, searches in a background process (Back cancels),
-- then lists the results; picking one calls on_pick(result).
-- search(query) -> { { label = "...", ... }, ... } runs in the background.
local function searchAndPick(title, default, search, on_pick)
    local dialog
    dialog = InputDialog:new({
        title = title,
        input = default or "",
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Search"), is_enter_default = true, callback = function()
                local query = dialog:getInputText()
                UIManager:close(dialog)
                if query == "" or not online() then return end
                Trapper:wrap(function()
                    local completed, results = Trapper:dismissableRunInSubprocess(function()
                        return search(query)
                    end, _("Searching…"))
                    if not completed then return end
                    if type(results) ~= "table" or #results == 0 then
                        info(_("No results."))
                        return
                    end
                    local picker
                    local buttons = {}
                    for i = 1, #results do
                        local r = results[i]
                        buttons[#buttons + 1] = { { text = r.label, callback = function()
                            UIManager:close(picker)
                            guarded("applying the pick", on_pick, r)
                        end } }
                    end
                    buttons[#buttons + 1] = { { text = _("Cancel"), callback = function() UIManager:close(picker) end } }
                    picker = ButtonDialog:new({ title = title, buttons = buttons })
                    UIManager:show(picker)
                end)
            end },
        } },
    })
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local function fixWikipedia(key, s)
    searchAndPick(_("Wikipedia page with the volume list"), s.title, function(query)
        local Net = require("lib/vc_net")
        local Wikipedia = require("lib/vc_wikipedia")
        local out = {}
        local titles = Wikipedia.search(Net.getJson, query) or {}
        for i = 1, #titles do out[i] = { label = titles[i], page = titles[i] } end
        return out
    end, function(picked)
        if busy() then return end
        Store.updateSeries(key, function(cur)
            -- The old map stays until the picked page is read, so its covers
            -- aren't deleted before the new ones are known.
            local old = cur.wiki or {}
            cur.wiki = { page = picked.page, manual = true, map = old.map, max_volume = old.max_volume }
            cur.wiki_checked, cur.attempt_at = nil, nil
        end)
        Sync.request(key)
        info(T(_("Using %1. Covers update in the background."), picked.page))
    end)
end

local function fixMangadex(key, s)
    searchAndPick(_("MangaDex title"), s.title, function(query)
        local Net = require("lib/vc_net")
        local Mangadex = require("lib/vc_mangadex")
        local out = {}
        local results = Mangadex.searchResults(Mangadex.search(Net.getJson, query))
        for i = 1, #results do out[i] = { label = results[i].title, id = results[i].id } end
        return out
    end, function(picked)
        if busy() then return end
        Store.updateSeries(key, function(cur)
            cur.md = { id = picked.id, title = picked.label, manual = true }
            cur.md_checked, cur.attempt_at = nil, nil
        end)
        -- The next sync deletes the rejected match's covers (no chapter
        -- needs them any more).
        Sync.request(key)
        info(T(_("Using %1. Covers update in the background."), picked.label))
    end)
end

-- "Covers saved: volumes 15, 16, series cover", from the files in the
-- series' cover folder (names from Sync.coverName and Sync.seriesName;
-- downloads still in progress, *.part, are skipped).
local function savedLine(key)
    local dir = Store.seriesDir(key)
    local vols, has_series = {}, false
    if lfs.attributes(dir, "mode") == "directory" then
        for f in lfs.dir(dir) do
            if not f:match("%.part$") then
                local vol = f:match("^vol_([%d.]+)_")
                if vol then
                    vols[#vols + 1] = vol
                elseif f:match("^series_") then
                    has_series = true
                end
            end
        end
    end
    table.sort(vols, function(a, b) return tonumber(a) < tonumber(b) end)
    local parts = {}
    if #vols > 0 then
        parts[1] = T(#vols == 1 and _("volume %1") or _("volumes %1"), table.concat(vols, ", "))
    end
    if has_series then parts[#parts + 1] = _("series cover") end
    if #parts == 0 then return _("Covers saved: none") end
    return T(_("Covers saved: %1"), table.concat(parts, ", "))
end

local function seriesItems()
    local series = Store.series()
    local keys = {}
    for key in pairs(series) do keys[#keys + 1] = key end
    table.sort(keys, function(a, b)
        return (series[a].title or a):lower() < (series[b].title or b):lower()
    end)
    local items = {}
    for i = 1, #keys do
        local key, s = keys[i], series[keys[i]]
        local map = Sync.mapFor(s)
        local wiki_line
        if s.wiki and s.wiki.page then
            wiki_line = T(_("Wikipedia: %1"), s.wiki.page)
            if not (s.wiki.map) then
                wiki_line = wiki_line .. (map and _(" (volumes only; chapters from MangaDex)") or _(" (no chapter list)"))
            end
        else
            wiki_line = s.wiki_checked and _("Wikipedia: no match") or _("Wikipedia: not checked yet")
        end
        local md_line
        if s.md and s.md.id then
            md_line = T(_("MangaDex: %1"), s.md.title or s.md.id)
        else
            md_line = s.md_checked and _("MangaDex: no match") or _("MangaDex: not checked yet")
        end
        items[#items + 1] = {
            text = s.title or key,
            sub_item_table = {
                { text = wiki_line, enabled = false },
                { text = md_line, enabled = false },
                { text = savedLine(key), enabled = false, separator = true },
                { text = _("Fix Wikipedia match"), keep_menu_open = true,
                  callback = function() fixWikipedia(key, s) end },
                { text = _("Fix MangaDex match"), keep_menu_open = true,
                  callback = function() fixMangadex(key, s) end },
            },
        }
    end
    if #items == 0 then
        items[1] = { text = _("No series yet: download a rakuyomi chapter first."), enabled = false }
    end
    return items
end

function Menu.addTo(menu_items)
    menu_items.volume_covers = {
        text = _("Volume covers"),
        sorting_hint = "tools",
        sub_item_table_func = function()
            return {
                {
                    text = _("Show volume covers on sleep screen"),
                    checked_func = function() return Store.isEnabled() end,
                    callback = function()
                        Store.setEnabled(not Store.isEnabled())
                        if Store.isEnabled() then Sync.request() end
                    end,
                },
                {
                    text = _("Refresh now"),
                    keep_menu_open = true,
                    callback = function()
                        if not online() then return end
                        for key in pairs(Store.series()) do Sync.request(key) end
                        Sync.request()
                        info(_("Refreshing in the background."))
                    end,
                },
                {
                    text_func = function()
                        return T(_("Series (%1)"), util.tableSize(Store.series()))
                    end,
                    sub_item_table_func = seriesItems,
                },
                {
                    text_func = function()
                        return T(_("Delete all covers (%1)"), util.getFriendlySize(Store.cacheSize()))
                    end,
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        if busy() then return end
                        UIManager:show(ConfirmBox:new({
                            text = _("Delete every saved volume cover?\n\nSeries matches are kept. Covers for chapters still downloaded come back at the next sync while Wi-Fi is on."),
                            ok_text = _("Delete"),
                            ok_callback = function()
                                if busy() then return end
                                guarded("deleting covers", Sync.deleteAll)
                                if touchmenu_instance then touchmenu_instance:updateItems() end
                            end,
                        }))
                    end,
                },
            }
        end,
    }
end

return Menu
