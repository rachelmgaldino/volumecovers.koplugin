--[[
MangaDex: finds a series, lists its volume covers, and (as a fallback map)
reads which chapters each volume holds.

The network is passed in as `get(url) -> ok, decoded_json_or_error`, so the
parsing runs in the unit tests against saved responses. search, covers and
aggregate return nil, error text when the request failed, and an answer
(possibly empty) otherwise, so the caller can tell "no match" from
"couldn't ask".
API: https://api.mangadex.org/docs/
]]

local Num = require("lib/vc_num")

local M = {}

M.API = "https://api.mangadex.org"
M.UPLOADS = "https://uploads.mangadex.org/covers/"

-- Cover editions in order of preference (decided 16/12/2026).
M.LOCALES = { "en", "ja" }

local RATINGS = "&contentRating%5B%5D=safe&contentRating%5B%5D=suggestive"
    .. "&contentRating%5B%5D=erotica&contentRating%5B%5D=pornographic"

local function urlEncode(s)
    return (s:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end
M.urlEncode = urlEncode

-- Lowercase letters and digits only, so "MARRIAGETOXIN" == "Marriage Toxin".
function M.normalize(s)
    return (tostring(s or ""):lower():gsub("[^%w]", ""))
end

local function allTitles(manga)
    local attrs = manga.attributes or {}
    local titles = {}
    for _, t in pairs(attrs.title or {}) do titles[#titles + 1] = t end
    for _, alt in ipairs(attrs.altTitles or {}) do
        for _, t in pairs(alt) do titles[#titles + 1] = t end
    end
    return titles
end

-- Display title: English if present, else the first one.
function M.displayTitle(manga)
    local attrs = manga.attributes or {}
    local t = attrs.title or {}
    if t.en then return t.en end
    for _, v in pairs(t) do return v end
    return manga.id
end

-- Search results -> list of { id, title } in MangaDex's relevance order.
function M.searchResults(json)
    local out = {}
    for _, m in ipairs((json and json.data) or {}) do
        out[#out + 1] = { id = m.id, title = M.displayTitle(m) }
    end
    return out
end

-- Best match for `title`: a result whose title or alt title matches exactly
-- (ignoring case, spaces and punctuation), else the most relevant result.
function M.pickManga(json, title)
    local data = (json and json.data) or {}
    local want = M.normalize(title)
    -- A title with no Latin letters or digits normalizes to "", which would
    -- "match" every other such title, so it skips straight to relevance.
    if want ~= "" then
        for _, m in ipairs(data) do
            for _, t in ipairs(allTitles(m)) do
                if M.normalize(t) == want then return m.id, M.displayTitle(m) end
            end
        end
    end
    if data[1] then return data[1].id, M.displayTitle(data[1]) end
    return nil
end

-- Cover list -> { [volume number] = fileName }, preferring M.LOCALES in order.
function M.coverFiles(json)
    local rank = {}
    for i, loc in ipairs(M.LOCALES) do rank[loc] = i end
    local other = #M.LOCALES + 1
    local best, best_rank = {}, {}
    for _, c in ipairs((json and json.data) or {}) do
        local a = c.attributes or {}
        local vol = Num.finite(a.volume)
        if vol and a.fileName then
            local r = rank[a.locale] or other
            if not best_rank[vol] or r < best_rank[vol] then
                best[vol], best_rank[vol] = a.fileName, r
            end
        end
    end
    return best
end

function M.coverUrl(manga_id, file_name)
    return M.UPLOADS .. manga_id .. "/" .. file_name
end

function M.searchUrl(title)
    return M.API .. "/manga?limit=10&title=" .. urlEncode(title) .. RATINGS
        .. "&order%5Brelevance%5D=desc"
end

function M.search(get, title)
    local ok, json = get(M.searchUrl(title))
    if not ok then return nil, json end
    return json
end

-- Every cover of a manga (paged, 100 per request).
function M.covers(get, manga_id)
    local all = { data = {} }
    local offset = 0
    repeat
        local ok, json = get(M.API .. "/cover?limit=100&offset=" .. offset
            .. "&manga%5B%5D=" .. urlEncode(manga_id) .. "&order%5Bvolume%5D=asc")
        if not ok then return nil, json end
        for _, c in ipairs(json.data or {}) do all.data[#all.data + 1] = c end
        offset = offset + 100
    until offset >= (Num.finite(json.total) or 0)
    return M.coverFiles(all)
end

-- The aggregate's "volumes" table (see vc_volmap.fromAggregate); empty
-- when MangaDex lists none.
function M.aggregate(get, manga_id)
    local ok, json = get(M.API .. "/manga/" .. urlEncode(manga_id) .. "/aggregate")
    if not ok then return nil, json end
    return type(json.volumes) == "table" and json.volumes or {}
end

return M
