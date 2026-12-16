--[[
Turns a series' volume list into a chapter -> volume map, and picks which
cover a chapter shows.

A map stores where each volume starts, not every chapter:
    { starts = { {vol = 1, first = 1}, {vol = 2, first = 7}, ... },
      last_chapter = 171,   -- last chapter placed in any volume
      max_volume = 19 }     -- highest volume the source lists
So a chapter numbered 156.5, or an extra the source numbers differently,
still lands in the volume whose range holds it.

Volumes whose release date is after today are left out (M.releasedVolumes),
so their chapters count as not yet in a volume and show the latest released
cover: a pre-release cover never shows. A volume with no readable date
counts as released.

Pure Lua (plus vc_num), so it runs in the unit tests.
]]

local Num = require("lib/vc_num")

local M = {}

-- `volumes` without the ones released after `today` ("YYYY-MM-DD", default
-- the device's date). A volume with no `date` is kept.
function M.releasedVolumes(volumes, today)
    today = today or os.date("%Y-%m-%d")
    local out = {}
    for _, v in ipairs(volumes or {}) do
        if not (type(v.date) == "string" and v.date > today) then out[#out + 1] = v end
    end
    return out
end

local function byNum(a, b) return a.num < b.num end

-- Keeps only starts that rise with the volume number, so one bad entry in
-- the source can't put a later volume before an earlier one.
local function build(volumes, max_volume)
    table.sort(volumes, byNum)
    local starts, last_chapter = {}, nil
    for _, v in ipairs(volumes) do
        if v.first then
            local prev = starts[#starts]
            if not prev or v.first > prev.first then
                starts[#starts + 1] = { vol = v.num, first = v.first }
                if not last_chapter or v.last > last_chapter then last_chapter = v.last end
            end
        end
    end
    if #starts == 0 then return nil end
    return { starts = starts, last_chapter = last_chapter, max_volume = max_volume or starts[#starts].vol }
end

-- From vc_wikitext.parseVolumes(). Volumes listed without chapters still
-- count toward max_volume (the latest released volume Wikipedia knows of).
-- `today`: see releasedVolumes.
function M.fromVolumes(volumes, today)
    volumes = M.releasedVolumes(volumes, today)
    local max_volume
    for _, v in ipairs(volumes) do
        if not max_volume or v.num > max_volume then max_volume = v.num end
    end
    local copy = {}
    for _, v in ipairs(volumes) do copy[#copy + 1] = v end
    return build(copy, max_volume)
end

-- From MangaDex's /manga/{id}/aggregate "volumes" table:
--   { ["1"] = { volume = "1", chapters = { ["1"] = { chapter = "1", ... }, ... } },
--     ["none"] = { volume = "none", ... } }
-- Numbers come from each entry's `volume` / `chapter` field, and from the
-- key only when the field is missing: a JSON object whose keys run 0, 1,
-- 2... can arrive as an array, and then the Lua keys are positions.
-- Volumes above `cap` (the latest volume Wikipedia lists) are left out, so
-- their chapters count as not yet in a volume.
function M.fromAggregate(agg_volumes, cap)
    local volumes = {}
    for vol_key, vol in pairs(agg_volumes or {}) do
        local num = type(vol) == "table" and Num.finite(vol.volume or vol_key)
        if num and (not cap or num <= cap) then
            local first, last
            for ch_key, chapter in pairs(type(vol.chapters) == "table" and vol.chapters or {}) do
                local ch = Num.finite(type(chapter) == "table" and chapter.chapter or ch_key)
                if ch then
                    if not first or ch < first then first = ch end
                    if not last or ch > last then last = ch end
                end
            end
            if first then volumes[#volumes + 1] = { num = num, first = first, last = last } end
        end
    end
    return build(volumes, cap)
end

-- The volume holding chapter `ch`, or nil plus "beyond" when the chapter is
-- past every listed volume (not in a released volume yet).
function M.volumeFor(map, ch)
    if not (map and ch and map.starts and #map.starts > 0) then return nil end
    if map.last_chapter and ch > map.last_chapter then return nil, "beyond" end
    local found = map.starts[1].vol
    for _, s in ipairs(map.starts) do
        if ch >= s.first then found = s.vol else break end
    end
    return found
end

-- The volume whose cover chapter `ch` should show: its own volume, or the
-- latest listed volume when it isn't in one yet. Nil without a map or a
-- number.
function M.targetVolume(map, ch)
    local vol, why = M.volumeFor(map, ch)
    if vol then return vol end
    if why == "beyond" then return map.max_volume end
    return nil
end

-- Which cover chapter `ch` shows:
--   { kind = "volume", vol = n } or { kind = "series" } or nil (first page).
-- `available`: set of volume numbers that have a cover ({ [3] = true }).
-- In a volume -> that volume, else the closest earlier one with a cover.
-- Not in a volume yet -> the latest listed volume, same walk-back.
function M.choose(map, ch, available, has_series_cover)
    local target = M.targetVolume(map, ch)
    if target and available then
        local best
        for v in pairs(available) do
            if v <= target and (not best or v > best) then best = v end
        end
        if best then return { kind = "volume", vol = best } end
    end
    if has_series_cover then return { kind = "series" } end
    return nil
end

return M
