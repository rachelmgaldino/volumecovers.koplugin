--[[
Where volumecovers keeps things, and its saved state.

  settings/volumecovers.lua       enabled flag, per-series matches and maps,
                                  and the index of which cover each chapter shows
  cache/volumecovers/<series>/    downloaded covers: vol_<n>_<MangaDex file>.<ext>,
                                  series_<hash of the link>.<ext>

Covers sit under KOReader's cache folder: if anything clears it, the next
sync downloads them again.

Per series (key "<source_id>|<manga_id>"):
  { source_id, manga_id, title, cover_url,
    wiki = { page, manual, map, max_volume },  wiki_checked = time,
    md = { id, title, manual, covers = { [vol] = fileName }, agg_map },
    md_checked = time, attempt_at = time }

Rakuyomi's chapters folder is its "Chapter storage path" setting when set
(see M.downloadsDir), else <rakuyomi>/downloads.
]]

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local lfs = require("libs/libkoreader-lfs")
local rapidjson = require("rapidjson")

local M = {}

M.cache_dir = DataStorage:getDataDir() .. "/cache/volumecovers"
M.settings_path = DataStorage:getSettingsDir() .. "/volumecovers.lua"
M.rakuyomi_home = DataStorage:getDataDir() .. "/rakuyomi"
M.default_downloads_dir = M.rakuyomi_home .. "/downloads"
M.rakuyomi_db = M.rakuyomi_home .. "/database.db"
M.rakuyomi_settings = M.rakuyomi_home .. "/settings.json"

-- The folder rakuyomi saves chapters in. Its "Chapter storage path"
-- setting (key `storage_path` in rakuyomi's settings.json) is that folder
-- itself: rakuyomi's Settings.lua shows <rakuyomi>/downloads as the
-- setting's default value. Only that key is used; the file also holds
-- account tokens, so nothing else from it is kept or logged.
function M.downloadsDir()
    local f = io.open(M.rakuyomi_settings, "rb")
    if f then
        local ok, decoded = pcall(rapidjson.decode, f:read("*a"))
        f:close()
        local path = ok and type(decoded) == "table" and decoded.storage_path
        if type(path) == "string" and path:match("^/") then
            return (path:gsub("(.)/+$", "%1"))
        end
    end
    return M.default_downloads_dir
end

local settings

function M.settings()
    if not settings then settings = LuaSettings:open(M.settings_path) end
    return settings
end

function M.isEnabled() return M.settings():nilOrTrue("enabled") end

function M.setEnabled(on)
    M.settings():saveSetting("enabled", on)
    M.settings():flush()
end

function M.series() return M.settings():readSetting("series") or {} end
function M.index() return M.settings():readSetting("index") or {} end

function M.save(series, index)
    if series then M.settings():saveSetting("series", series) end
    if index then M.settings():saveSetting("index", index) end
    M.settings():flush()
end

-- Applies a user change to the series' current saved state (re-read now: a
-- background sync may have saved newer data since a menu opened). False
-- when the series is gone.
function M.updateSeries(key, change)
    local series = M.series()
    local s = series[key]
    if not s then return false end
    change(s)
    M.save(series)
    return true
end

function M.key(source_id, manga_id) return source_id .. "|" .. manga_id end

-- A folder name for a series key (ids contain "/" and other characters).
function M.dirName(key)
    local s = key:gsub("[^%w%-%.]", "_")
    if #s > 120 then s = s:sub(1, 60) .. s:sub(-60) end
    return s
end

function M.seriesDir(key) return M.cache_dir .. "/" .. M.dirName(key) end

-- File extension from a file name or URL; anything unusual becomes "jpg".
function M.ext(name)
    local e = tostring(name or ""):match("%.(%w+)$") or tostring(name or ""):match("%.(%w+)[?#]")
    e = e and e:lower()
    if e == "jpg" or e == "jpeg" or e == "png" or e == "webp" then return e end
    return "jpg"
end

function M.exists(path) return lfs.attributes(path, "mode") == "file" end

function M.makeDir(path)
    if lfs.attributes(path, "mode") == "directory" then return true end
    return require("util").makePath(path)
end

-- Total size of saved covers, in bytes.
function M.cacheSize()
    local total = 0
    if lfs.attributes(M.cache_dir, "mode") ~= "directory" then return 0 end
    for dir in lfs.dir(M.cache_dir) do
        local p = M.cache_dir .. "/" .. dir
        if dir ~= "." and dir ~= ".." and lfs.attributes(p, "mode") == "directory" then
            for f in lfs.dir(p) do
                local size = lfs.attributes(p .. "/" .. f, "size")
                if f ~= "." and f ~= ".." and size then total = total + size end
            end
        end
    end
    return total
end

return M
